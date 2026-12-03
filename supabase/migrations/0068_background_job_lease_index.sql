-- Keep lease recovery bounded even when the completed-job history is large.
CREATE INDEX IF NOT EXISTS idx_background_jobs_running_lease
  ON public.background_jobs (locked_at)
  WHERE status = 'running';
