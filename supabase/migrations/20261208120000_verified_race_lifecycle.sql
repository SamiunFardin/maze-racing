BEGIN;

ALTER TABLE public.turbo_maze_verified_runs
  ADD COLUMN IF NOT EXISTS status text;
ALTER TABLE public.turbo_maze_verified_runs
  ADD COLUMN IF NOT EXISTS failure_reason text;
ALTER TABLE public.turbo_maze_verified_runs
  ADD COLUMN IF NOT EXISTS verified_at timestamptz;
ALTER TABLE public.turbo_maze_verified_runs
  ADD COLUMN IF NOT EXISTS abandoned_at timestamptz;

UPDATE public.turbo_maze_verified_runs
SET status = CASE
  WHEN finished_at IS NOT NULL THEN 'completed'
  WHEN abandoned_at IS NOT NULL THEN 'abandoned'
  ELSE 'active'
END
WHERE status IS NULL;

ALTER TABLE public.turbo_maze_verified_runs
  ALTER COLUMN status SET DEFAULT 'active';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'turbo_maze_verified_runs_status_check'
      AND conrelid = 'public.turbo_maze_verified_runs'::regclass
  ) THEN
    ALTER TABLE public.turbo_maze_verified_runs
      ADD CONSTRAINT turbo_maze_verified_runs_status_check
      CHECK (status IN ('active', 'completed', 'abandoned', 'failed'));
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS turbo_maze_verified_runs_player_status_idx
  ON public.turbo_maze_verified_runs (player_id, status);

CREATE TABLE IF NOT EXISTS public.turbo_maze_pending_verifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id uuid NOT NULL,
  player_id uuid NOT NULL,
  maze_id text NOT NULL,
  trace jsonb NOT NULL,
  attempts integer NOT NULL DEFAULT 0,
  next_attempt_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  last_error text,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (run_id)
);

CREATE INDEX IF NOT EXISTS turbo_maze_pending_verifications_due_idx
  ON public.turbo_maze_pending_verifications (next_attempt_at, created_at);

ALTER TABLE public.turbo_maze_pending_verifications ENABLE ROW LEVEL SECURITY;

CREATE TABLE IF NOT EXISTS public.account_notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  player_id uuid NOT NULL,
  kind text NOT NULL,
  title text NOT NULL,
  message text NOT NULL,
  read_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE INDEX IF NOT EXISTS account_notifications_player_created_idx
  ON public.account_notifications (player_id, created_at DESC);

ALTER TABLE public.account_notifications ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'account_notifications'
      AND policyname = 'Players may read their own notifications'
  ) THEN
    CREATE POLICY "Players may read their own notifications"
      ON public.account_notifications
      FOR SELECT
      TO authenticated
      USING (player_id = auth.uid());
  END IF;
END $$;

GRANT SELECT ON public.account_notifications TO authenticated;
REVOKE ALL ON public.turbo_maze_pending_verifications FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.turbo_maze_pending_verifications TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
