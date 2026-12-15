-- Retention for race_data (Free plan DB is 500MB; the previous incident filled the disk).
--
-- Keeps: races, sources, sync_tasks, race_prediction.* (small; races are referenced by prediction tables).
-- Deletes, for race dates older than the cutoff: the heavy per-race detail (components, projections,
-- entries, payouts, previews, results, snapshot_races) and per-date ingestion records.
--
-- Safety design:
--   * every call is bounded (p_max_races races + one date of ingestion records) -> small WAL per call
--   * pg_try_advisory_xact_lock prevents overlapping runs
--   * FK order is bottom-up (all race_data FKs are NO ACTION)
--   * p_keep_days must be >= 3
--   * not executable by anon/authenticated

create or replace function race_data.prune_old_data(
  p_keep_days integer default 14,
  p_max_races integer default 200
)
returns jsonb
language plpgsql
security definer
set search_path = race_data, pg_catalog
as $$
declare
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_cutoff date;
  v_race_ids uuid[];
  v_proj_ids uuid[];
  v_date date;
  v_n integer;
  v_out jsonb := '{}'::jsonb;
begin
  if p_keep_days is null or p_keep_days < 3 then raise exception 'keep_days_must_be_at_least_3'; end if;
  if p_max_races is null or p_max_races < 1 or p_max_races > 2000 then raise exception 'max_races_out_of_range'; end if;
  if not pg_try_advisory_xact_lock(hashtext('race_data.prune_old_data')) then
    return jsonb_build_object('status', 'locked');
  end if;
  v_cutoff := v_today - p_keep_days;

  -- Phase A: heavy per-race detail, oldest races first, bounded batch.
  select coalesce(array_agg(id), '{}') into v_race_ids from (
    select r.id from race_data.races r
    where r.race_date < v_cutoff
      and exists (select 1 from race_data.race_components c where c.race_id = r.id)
    order by r.race_date, r.id
    limit p_max_races
  ) s;

  if cardinality(v_race_ids) > 0 then
    select coalesce(array_agg(p.id), '{}') into v_proj_ids
      from race_data.component_projections p
      join race_data.race_components c on c.id = p.component_id
     where c.race_id = any(v_race_ids);

    delete from race_data.snapshot_races where race_id = any(v_race_ids);
    get diagnostics v_n = row_count; v_out := v_out || jsonb_build_object('snapshot_races', v_n);

    delete from race_data.payouts where projection_id = any(v_proj_ids);
    get diagnostics v_n = row_count; v_out := v_out || jsonb_build_object('payouts', v_n);
    delete from race_data.refunds where projection_id = any(v_proj_ids);
    delete from race_data.result_entries where projection_id = any(v_proj_ids);
    get diagnostics v_n = row_count; v_out := v_out || jsonb_build_object('result_entries', v_n);
    delete from race_data.race_results where projection_id = any(v_proj_ids);
    delete from race_data.preview_entries where projection_id = any(v_proj_ids);
    get diagnostics v_n = row_count; v_out := v_out || jsonb_build_object('preview_entries', v_n);
    delete from race_data.race_previews where projection_id = any(v_proj_ids);
    delete from race_data.race_entries where projection_id = any(v_proj_ids);
    get diagnostics v_n = row_count; v_out := v_out || jsonb_build_object('race_entries', v_n);
    delete from race_data.race_programs where projection_id = any(v_proj_ids);

    delete from race_data.component_projections where id = any(v_proj_ids);
    get diagnostics v_n = row_count; v_out := v_out || jsonb_build_object('component_projections', v_n);
    delete from race_data.race_components where race_id = any(v_race_ids);
    get diagnostics v_n = row_count; v_out := v_out || jsonb_build_object('race_components', v_n);
  end if;
  v_out := v_out || jsonb_build_object('races_processed', cardinality(v_race_ids));

  -- Phase B: per-date ingestion records, only for dates that no longer have race detail left.
  if cardinality(v_race_ids) < p_max_races then
    select min(d) into v_date from (
      select race_date d from race_data.source_snapshots where race_date < v_cutoff
      union select race_date from race_data.ingestion_runs where race_date < v_cutoff
      union select race_date from race_data.snapshot_observations where race_date < v_cutoff
      union select race_date from race_data.day_heads where race_date < v_cutoff
    ) t;
    if v_date is not null then
      delete from race_data.snapshot_observations where race_date = v_date;
      delete from race_data.quarantines where run_id in (select id from race_data.ingestion_runs where race_date = v_date);
      delete from race_data.day_heads where race_date = v_date;
      delete from race_data.coverage where batch_id in (
        select b.id from race_data.normalization_batches b
          join race_data.source_snapshots s on s.id = b.snapshot_id where s.race_date = v_date);
      delete from race_data.ingestion_runs where race_date = v_date;
      delete from race_data.normalization_batches where snapshot_id in (
        select id from race_data.source_snapshots where race_date = v_date);
      delete from race_data.source_snapshots where race_date = v_date;
      get diagnostics v_n = row_count;
      v_out := v_out || jsonb_build_object('date_cleaned', v_date, 'source_snapshots', v_n);
    end if;
  end if;

  return v_out || jsonb_build_object('status', 'ok', 'cutoff', v_cutoff);
end;
$$;

revoke all on function race_data.prune_old_data(integer, integer) from public, anon, authenticated;
grant execute on function race_data.prune_old_data(integer, integer) to service_role;

create or replace function public.race_data_prune_old_data(p_keep_days integer default 14, p_max_races integer default 200)
returns jsonb
language sql
security definer
set search_path = public, race_data, pg_catalog
as $$ select race_data.prune_old_data($1, $2); $$;

revoke all on function public.race_data_prune_old_data(integer, integer) from public, anon, authenticated;
grant execute on function public.race_data_prune_old_data(integer, integer) to service_role;

-- Runs inside the database (no HTTP, no secrets). Cheap no-op when nothing is old.
select cron.unschedule(jobid) from cron.job where jobname = 'race-data-retention-every-30-min';
select cron.schedule('race-data-retention-every-30-min', '7,37 * * * *', $cron$ select race_data.prune_old_data(14, 200); $cron$);
