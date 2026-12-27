BEGIN;

-- 1. Remove leftover 1-hour (< 3600000 ms) CHECK constraints while preserving > 0 validation
ALTER TABLE public.account_best_scores
  DROP CONSTRAINT IF EXISTS account_best_scores_time_ms_check;
ALTER TABLE public.account_best_scores
  ADD CONSTRAINT account_best_scores_time_ms_check
  CHECK (time_ms > 0);

ALTER TABLE public.turbo_maze_verified_runs
  DROP CONSTRAINT IF EXISTS turbo_maze_verified_runs_final_time_ms_check;
ALTER TABLE public.turbo_maze_verified_runs
  ADD CONSTRAINT turbo_maze_verified_runs_final_time_ms_check
  CHECK (final_time_ms IS NULL OR final_time_ms > 0);

-- 2. Optimize player_profiles INSERT RLS policy to evaluate auth.uid() once per statement (InitPlan)
ALTER POLICY "Players may insert their own profile"
  ON public.player_profiles
  TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id);

-- 3. Drop unused legacy global-lock trigger function
DROP FUNCTION IF EXISTS public.lock_turbo_maze_trophy_refresh();

NOTIFY pgrst, 'reload schema';

COMMIT;
