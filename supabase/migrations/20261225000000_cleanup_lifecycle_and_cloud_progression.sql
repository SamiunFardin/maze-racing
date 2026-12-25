BEGIN;

-- 1. Drop unused race-lifecycle tables and columns (Note 4)
DROP TABLE IF EXISTS public.turbo_maze_pending_verifications CASCADE;
DROP TABLE IF EXISTS public.account_notifications CASCADE;

DROP INDEX IF EXISTS public.turbo_maze_verified_runs_player_status_idx;

ALTER TABLE public.turbo_maze_verified_runs
  DROP CONSTRAINT IF EXISTS turbo_maze_verified_runs_status_check;

ALTER TABLE public.turbo_maze_verified_runs
  DROP COLUMN IF EXISTS status,
  DROP COLUMN IF EXISTS failure_reason,
  DROP COLUMN IF EXISTS verified_at,
  DROP COLUMN IF EXISTS abandoned_at;

-- 2. Add lightweight cloud progression columns to player_profiles (Note 5)
ALTER TABLE public.player_profiles
  ADD COLUMN IF NOT EXISTS standard_unlocked_level integer NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS dark_unlocked_level integer NOT NULL DEFAULT 1;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'player_profiles_standard_unlocked_level_check'
      AND conrelid = 'public.player_profiles'::regclass
  ) THEN
    ALTER TABLE public.player_profiles
      ADD CONSTRAINT player_profiles_standard_unlocked_level_check
      CHECK (standard_unlocked_level BETWEEN 1 AND 10100);
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'player_profiles_dark_unlocked_level_check'
      AND conrelid = 'public.player_profiles'::regclass
  ) THEN
    ALTER TABLE public.player_profiles
      ADD CONSTRAINT player_profiles_dark_unlocked_level_check
      CHECK (dark_unlocked_level BETWEEN 1 AND 1010);
  END IF;
END $$;

GRANT SELECT (standard_unlocked_level, dark_unlocked_level)
  ON public.player_profiles
  TO authenticated;

-- Backfill existing players from their highest saved Top-100 level (+1)
WITH best_levels AS (
  SELECT
    player_id,
    MAX(
      CASE
        WHEN maze_id ~ '^std_lvl_[1-9][0-9]*$'
          THEN substring(maze_id FROM '^std_lvl_([0-9]+)$')::integer
      END
    ) AS max_std,
    MAX(
      CASE
        WHEN maze_id ~ '^dark_lvl_[1-9][0-9]*$'
          THEN substring(maze_id FROM '^dark_lvl_([0-9]+)$')::integer
      END
    ) AS max_dark
  FROM public.account_best_scores
  GROUP BY player_id
)
UPDATE public.player_profiles AS p
SET
  standard_unlocked_level = GREATEST(
    p.standard_unlocked_level,
    LEAST(10100, COALESCE(b.max_std, 0) + 1)
  ),
  dark_unlocked_level = GREATEST(
    p.dark_unlocked_level,
    LEAST(1010, COALESCE(b.max_dark, 0) + 1)
  )
FROM best_levels AS b
WHERE p.user_id = b.player_id;

-- 3. Advance server-verified level progression automatically on race completion
CREATE OR REPLACE FUNCTION public.record_turbo_maze_verified_score_v2(
  p_run_id uuid,
  p_player_id uuid,
  p_maze_id text,
  p_time_ms integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_existing_time_ms integer;
  v_cutoff_time_ms integer;
  v_level_num integer;
  v_outcome jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Only the score verifier may record a verified result.';
  END IF;

  IF p_player_id IS NULL
     OR p_run_id IS NULL
     OR p_maze_id IS NULL
     OR p_maze_id !~ '^(std_lvl_[1-9][0-9]*|dark_lvl_[1-9][0-9]*)$'
     OR p_time_ms IS NULL
     OR p_time_ms <= 0 THEN
    RAISE EXCEPTION 'Invalid verified score.';
  END IF;

  DELETE FROM public.turbo_maze_verified_runs
  WHERE id = p_run_id
    AND player_id = p_player_id
    AND maze_id = p_maze_id
    AND finished_at IS NULL
    AND paused_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Race run is missing, paused, or already completed.';
  END IF;

  IF p_maze_id LIKE 'dark_lvl_%' THEN
    v_level_num := pg_catalog.substring(p_maze_id FROM '^dark_lvl_([0-9]+)$')::integer;
    UPDATE public.player_profiles
    SET dark_unlocked_level = CASE
      WHEN v_level_num <= dark_unlocked_level
        THEN GREATEST(dark_unlocked_level, LEAST(1010, v_level_num + 1))
      ELSE dark_unlocked_level
    END
    WHERE user_id = p_player_id;
  ELSE
    v_level_num := pg_catalog.substring(p_maze_id FROM '^std_lvl_([0-9]+)$')::integer;
    UPDATE public.player_profiles
    SET standard_unlocked_level = CASE
      WHEN v_level_num <= standard_unlocked_level
        THEN GREATEST(standard_unlocked_level, LEAST(10100, v_level_num + 1))
      ELSE standard_unlocked_level
    END
    WHERE user_id = p_player_id;
  END IF;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Player profile is missing.';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('turbo-maze-score-cap:' || p_maze_id, 0)
  );

  SELECT score.time_ms
  INTO v_existing_time_ms
  FROM public.account_best_scores AS score
  WHERE score.player_id = p_player_id
    AND score.maze_id = p_maze_id
  FOR UPDATE;

  IF FOUND THEN
    IF p_time_ms >= v_existing_time_ms THEN
      RETURN pg_catalog.jsonb_build_object(
        'status', 'not_better',
        'improved', false
      );
    END IF;

    UPDATE public.account_best_scores
    SET time_ms = p_time_ms,
        created_at = pg_catalog.clock_timestamp()
    WHERE player_id = p_player_id
      AND maze_id = p_maze_id;

    RETURN pg_catalog.jsonb_build_object(
      'status', 'saved',
      'improved', true
    );
  END IF;

  SELECT score.time_ms
  INTO v_cutoff_time_ms
  FROM public.account_best_scores AS score
  WHERE score.maze_id = p_maze_id
  ORDER BY score.time_ms DESC, score.created_at DESC, score.id DESC
  LIMIT 1
  OFFSET 99;

  IF FOUND AND p_time_ms >= v_cutoff_time_ms THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'not_qualified',
      'improved', false
    );
  END IF;

  INSERT INTO public.account_best_scores (player_id, maze_id, time_ms)
  VALUES (p_player_id, p_maze_id, p_time_ms);

  WITH ranked_scores AS (
    SELECT
      id,
      pg_catalog.row_number() OVER (
        PARTITION BY maze_id
        ORDER BY time_ms ASC, created_at ASC, id ASC
      ) AS position
    FROM public.account_best_scores
    WHERE maze_id = p_maze_id
  )
  DELETE FROM public.account_best_scores AS score
  USING ranked_scores
  WHERE score.id = ranked_scores.id
    AND ranked_scores.position > 100;

  v_outcome := pg_catalog.jsonb_build_object(
    'status', 'saved',
    'improved', true
  );
  RETURN v_outcome;
END;
$function$;

NOTIFY pgrst, 'reload schema';

COMMIT;
