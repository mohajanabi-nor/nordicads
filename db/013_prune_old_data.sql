-- Stop the database filling up: prune what nothing reads any more.
--
-- worker_job_logs held ~410 MB of a 500 MB database. The `products` job (every
-- 2 hours) and the `customers` job print their whole result as ONE line,
-- `PRODUCTS_JSON {...}` / `CUSTOMERS_JSON {...}` (up to 4 MB). The runner posts
-- that payload straight to the dashboard, so the copy in the log is dead weight
-- — and the table was append-only, so nothing could ever delete it.
--
-- This migration
--   1. lets worker_job_logs be deleted from (logs are diagnostics, not an audit
--      trail — updates stay forbidden),
--   2. adds prune_old_data(), and
--   3. runs it hourly with pg_cron.
--
-- Run once in the Supabase SQL editor. Safe to re-run.


-- 1. Deletable, but still not editable. ---------------------------------------

drop trigger if exists worker_job_logs_immutable on worker_job_logs;
drop trigger if exists worker_job_logs_no_update on worker_job_logs;
create trigger worker_job_logs_no_update
  before update on worker_job_logs
  for each row execute function forbid_mutation();


-- 2. The prune. ---------------------------------------------------------------

create or replace function prune_old_data()
returns void
language plpgsql
as $$
begin
  -- The payload lines are consumed within minutes; an hour is generous.
  delete from worker_job_logs
   where (line like 'PRODUCTS\_JSON %' or line like 'CUSTOMERS\_JSON %')
     and at < now() - interval '1 hour';

  -- Ordinary job output is only useful while someone is watching a run.
  delete from worker_job_logs
   where at < now() - interval '30 days';

  -- Finished jobs, unless a drop still points at them. Their logs go with them.
  delete from worker_jobs j
   where j.created_at < now() - interval '90 days'
     and j.status in ('done', 'failed', 'cancelled')
     and not exists (select 1 from drops d where d.job_id = j.id);

  -- The comparison reads only the newest 12 runs (snapshot.py, history=12).
  delete from snapshot_runs
   where id not in (select id from snapshot_runs order by id desc limit 30);
end;
$$;


-- 3. Hourly. ------------------------------------------------------------------

create extension if not exists pg_cron;

select cron.unschedule(jobid) from cron.job where jobname = 'prune_old_data';
select cron.schedule('prune_old_data', '17 * * * *', 'select prune_old_data()');
