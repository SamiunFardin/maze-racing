BEGIN;

LOCK TABLE public.account_best_scores IN ACCESS EXCLUSIVE MODE;

ALTER TABLE public.account_best_scores
  DISABLE TRIGGER account_best_scores_lock_trophy_refresh;
ALTER TABLE public.account_best_scores
  DISABLE TRIGGER account_best_scores_sync_trophies;

WITH ranked_scores AS (
  SELECT
    id,
    pg_catalog.row_number() OVER (
      PARTITION BY maze_id
      ORDER BY time_ms ASC, created_at ASC, id ASC
    ) AS position
  FROM public.account_best_scores
)
DELETE FROM public.account_best_scores AS score
USING ranked_scores
WHERE score.id = ranked_scores.id
  AND ranked_scores.position > 100;

ALTER TABLE public.account_best_scores
  ENABLE TRIGGER account_best_scores_lock_trophy_refresh;
ALTER TABLE public.account_best_scores
  ENABLE TRIGGER account_best_scores_sync_trophies;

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
     OR p_time_ms <= 0
     OR p_time_ms >= 3600000 THEN
    RAISE EXCEPTION 'Invalid verified score.';
  END IF;

  UPDATE public.turbo_maze_verified_runs
  SET finished_at = pg_catalog.clock_timestamp(),
      final_time_ms = p_time_ms
  WHERE id = p_run_id
    AND player_id = p_player_id
    AND maze_id = p_maze_id
    AND finished_at IS NULL
    AND paused_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Race run is missing, paused, or already completed.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.player_profiles
    WHERE user_id = p_player_id
  ) THEN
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

CREATE OR REPLACE FUNCTION public.record_turbo_maze_verified_score(
  p_run_id uuid,
  p_player_id uuid,
  p_maze_id text,
  p_time_ms integer
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_outcome jsonb;
BEGIN
  v_outcome := public.record_turbo_maze_verified_score_v2(
    p_run_id,
    p_player_id,
    p_maze_id,
    p_time_ms
  );
  RETURN (v_outcome ->> 'improved')::boolean;
END;
$function$;

REVOKE ALL ON FUNCTION public.record_turbo_maze_verified_score_v2(uuid, uuid, text, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_turbo_maze_verified_score_v2(uuid, uuid, text, integer)
  TO service_role;

REVOKE ALL ON FUNCTION public.record_turbo_maze_verified_score(uuid, uuid, text, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_turbo_maze_verified_score(uuid, uuid, text, integer)
  TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
