BEGIN;

-- ============================================================================
-- Free-Tier High-Concurrency Race Verification & Leaderboard Scaling Migration
-- ============================================================================
-- 1. Adds idempotent finish receipt caching + queue-table autovacuum/HOT tuning
--    and supporting indexes on turbo_maze_verified_runs, account_best_scores,
--    and account_trophy_totals.
-- 2. Removes the game-wide 'turbo-maze-trophy-total-refresh' advisory lock and
--    BEFORE ROW lock trigger, replacing them with a deadlock-free 2-tier lock
--    hierarchy (per-maze lock -> sorted per-player locks) and single-pass
--    trophy recalculation.
-- 3. Fixes the Top-100 cutoff query sort direction (ASC OFFSET 99 instead of
--    DESC OFFSET 99, which previously compared challengers against #1 instead
--    of #100 once a level reached 100 scores).
-- 4. Adds direct PostgREST RPCs (start_turbo_maze_run, sync_turbo_maze_run) so
--    start, pause, resume, and abandon consume 0 Edge Function invocations and
--    0 GoTrue HTTP calls on the Supabase Free Tier.
-- ============================================================================

-- 1. Defensive columns, indexes, and queue-table storage tuning
ALTER TABLE public.turbo_maze_verified_runs
  ADD COLUMN IF NOT EXISTS final_time_ms integer,
  ADD COLUMN IF NOT EXISTS result_payload jsonb;

CREATE INDEX IF NOT EXISTS turbo_maze_verified_runs_player_idx
  ON public.turbo_maze_verified_runs (player_id);

CREATE INDEX IF NOT EXISTS turbo_maze_verified_runs_started_at_idx
  ON public.turbo_maze_verified_runs (started_at);

ALTER TABLE public.turbo_maze_verified_runs SET (
  fillfactor = 80,
  autovacuum_vacuum_scale_factor = 0.02,
  autovacuum_vacuum_threshold = 50,
  autovacuum_analyze_scale_factor = 0.05,
  autovacuum_analyze_threshold = 50
);

CREATE INDEX IF NOT EXISTS account_best_scores_maze_rank_idx
  ON public.account_best_scores (maze_id, time_ms ASC, created_at ASC, id ASC);

CREATE INDEX IF NOT EXISTS account_best_scores_player_trophies_idx
  ON public.account_best_scores (player_id)
  INCLUDE (trophy_points)
  WHERE trophy_points > 0;

CREATE INDEX IF NOT EXISTS account_trophy_totals_rank_idx
  ON public.account_trophy_totals (total_trophies DESC, player_id ASC);

-- 2. Drop the legacy BEFORE ROW global lock trigger so different levels run in parallel
DROP TRIGGER IF EXISTS account_best_scores_lock_trophy_refresh ON public.account_best_scores;

-- 3. Deadlock-free per-maze -> sorted per-player trophy refresh
CREATE OR REPLACE FUNCTION public.refresh_turbo_maze_trophy_scores(
  p_maze_id text,
  p_extra_players uuid[] DEFAULT ARRAY[]::uuid[]
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_affected_players uuid[];
  v_pid uuid;
BEGIN
  IF p_maze_id IS NULL
     OR p_maze_id !~ '^(std_lvl_[1-9][0-9]*|dark_lvl_[1-9][0-9]*)$' THEN
    RAISE EXCEPTION 'Invalid maze identifier for trophy refresh.';
  END IF;

  -- Tier 1 lock: serialize score/trophy updates for this specific maze only
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('turbo-maze-score-cap:' || p_maze_id, 0)
  );

  WITH ranked AS (
    SELECT
      score.id,
      CASE
        WHEN sub.placement_rank <= 100 THEN (101 - sub.placement_rank)::integer
        ELSE 0
      END AS new_trophy_points
    FROM public.account_best_scores AS score
    JOIN (
      SELECT
        s.id,
        pg_catalog.rank() OVER (ORDER BY s.time_ms ASC) AS placement_rank
      FROM public.account_best_scores AS s
      WHERE s.maze_id = p_maze_id
    ) AS sub ON sub.id = score.id
  ),
  updated_scores AS (
    UPDATE public.account_best_scores AS score
    SET trophy_points = ranked.new_trophy_points
    FROM ranked
    WHERE score.id = ranked.id
      AND score.trophy_points IS DISTINCT FROM ranked.new_trophy_points
    RETURNING score.player_id
  )
  SELECT COALESCE(
    pg_catalog.array_agg(affected.player_id ORDER BY affected.player_id ASC),
    ARRAY[]::uuid[]
  )
  INTO v_affected_players
  FROM (
    SELECT DISTINCT player_id
    FROM (
      SELECT updated_scores.player_id
      FROM updated_scores

      UNION ALL

      SELECT extra_player_id AS player_id
      FROM pg_catalog.unnest(COALESCE(p_extra_players, ARRAY[]::uuid[])) AS extra_player_id
      WHERE extra_player_id IS NOT NULL

      UNION ALL

      -- When invoked manually without p_extra_players, reconcile all players on p_maze_id
      SELECT s.player_id
      FROM public.account_best_scores AS s
      WHERE COALESCE(pg_catalog.cardinality(p_extra_players), 0) = 0
        AND s.maze_id = p_maze_id
    ) AS raw_affected
  ) AS affected;

  IF COALESCE(pg_catalog.cardinality(v_affected_players), 0) = 0 THEN
    RETURN;
  END IF;

  -- Tier 2 locks: lock affected players in strict ascending UUID order so
  -- concurrent finishes on other mazes never deadlock and fresh READ COMMITTED
  -- statement snapshots below always see committed changes from prior transactions.
  FOREACH v_pid IN ARRAY v_affected_players LOOP
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('turbo-maze-player-trophy:' || v_pid::text, 0)
    );
  END LOOP;

  INSERT INTO public.account_trophy_totals AS existing (
    player_id,
    total_trophies,
    updated_at
  )
  SELECT
    score.player_id,
    pg_catalog.sum(score.trophy_points)::integer,
    pg_catalog.clock_timestamp()
  FROM public.account_best_scores AS score
  WHERE score.player_id = ANY(v_affected_players)
    AND score.trophy_points > 0
  GROUP BY score.player_id
  ON CONFLICT (player_id) DO UPDATE
    SET total_trophies = EXCLUDED.total_trophies,
        updated_at = EXCLUDED.updated_at
    WHERE existing.total_trophies IS DISTINCT FROM EXCLUDED.total_trophies;

  DELETE FROM public.account_trophy_totals AS total
  WHERE total.player_id = ANY(v_affected_players)
    AND NOT EXISTS (
      SELECT 1
      FROM public.account_best_scores AS score
      WHERE score.player_id = total.player_id
        AND score.trophy_points > 0
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.refresh_turbo_maze_trophy_scores(text, uuid[])
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_turbo_maze_trophy_scores(text, uuid[])
  TO service_role;

-- 4. Trigger wrapper that stays active for manual SQL/Dashboard edits while
--    allowing record_turbo_maze_verified_score_v2 to refresh once per transaction
CREATE OR REPLACE FUNCTION public.sync_turbo_maze_trophies_after_score_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF pg_catalog.current_setting('turbo_maze.skip_auto_trophy_trigger', true) = 'on' THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'INSERT' THEN
    PERFORM public.refresh_turbo_maze_trophy_scores(NEW.maze_id, ARRAY[NEW.player_id]);
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public.refresh_turbo_maze_trophy_scores(OLD.maze_id, ARRAY[OLD.player_id]);
  ELSIF OLD.maze_id = NEW.maze_id THEN
    PERFORM public.refresh_turbo_maze_trophy_scores(NEW.maze_id, ARRAY[OLD.player_id, NEW.player_id]);
  ELSIF OLD.maze_id < NEW.maze_id THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('turbo-maze-score-cap:' || OLD.maze_id, 0)
    );
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('turbo-maze-score-cap:' || NEW.maze_id, 0)
    );
    PERFORM public.refresh_turbo_maze_trophy_scores(OLD.maze_id, ARRAY[OLD.player_id]);
    PERFORM public.refresh_turbo_maze_trophy_scores(NEW.maze_id, ARRAY[NEW.player_id]);
  ELSE
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('turbo-maze-score-cap:' || NEW.maze_id, 0)
    );
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('turbo-maze-score-cap:' || OLD.maze_id, 0)
    );
    PERFORM public.refresh_turbo_maze_trophy_scores(NEW.maze_id, ARRAY[NEW.player_id]);
    PERFORM public.refresh_turbo_maze_trophy_scores(OLD.maze_id, ARRAY[OLD.player_id]);
  END IF;

  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS account_best_scores_sync_trophies ON public.account_best_scores;
CREATE TRIGGER account_best_scores_sync_trophies
  AFTER INSERT OR DELETE OR UPDATE OF player_id, maze_id, time_ms, created_at
  ON public.account_best_scores
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_turbo_maze_trophies_after_score_change();

-- 5. Direct PostgREST RPC: start_turbo_maze_run (0 Edge Function calls)
CREATE OR REPLACE FUNCTION public.start_turbo_maze_run(
  p_maze_id text,
  p_start_paused boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_player_id uuid := auth.uid();
  v_is_dark boolean;
  v_level_num integer;
  v_max_level integer;
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_run_id uuid;
  v_started_at timestamptz;
  v_player_best_ms integer;
  v_cutoff_time_ms integer;
  v_unlocked_level integer;
  v_needs_unlock boolean := true;
BEGIN
  IF v_player_id IS NULL THEN
    RAISE EXCEPTION 'Sign in to start a verified race.';
  END IF;

  IF p_maze_id IS NULL
     OR p_maze_id !~ '^(std_lvl_[1-9][0-9]*|dark_lvl_[1-9][0-9]*)$' THEN
    RAISE EXCEPTION 'Invalid maze identifier.';
  END IF;

  v_is_dark := p_maze_id LIKE 'dark_lvl_%';
  IF v_is_dark THEN
    v_level_num := pg_catalog.replace(p_maze_id, 'dark_lvl_', '')::integer;
    v_max_level := 1010;
  ELSE
    v_level_num := pg_catalog.replace(p_maze_id, 'std_lvl_', '')::integer;
    v_max_level := 10100;
  END IF;

  IF v_level_num < 1 OR v_level_num > v_max_level THEN
    RAISE EXCEPTION 'Maze level is out of range.';
  END IF;

  -- Opportunistic non-blocking sweep of abandoned/old run rows (>48h) so
  -- closed browser tabs never accumulate dead sessions on Free Tier.
  DELETE FROM public.turbo_maze_verified_runs
  WHERE id IN (
    SELECT r.id
    FROM public.turbo_maze_verified_runs AS r
    WHERE r.started_at < v_now - interval '48 hours'
    LIMIT 20
    FOR UPDATE SKIP LOCKED
  );

  -- Replace any prior active run or cached finish receipt for this player
  DELETE FROM public.turbo_maze_verified_runs
  WHERE player_id = v_player_id;

  INSERT INTO public.turbo_maze_verified_runs (
    player_id,
    maze_id,
    started_at,
    paused_at,
    paused_duration_ms
  )
  VALUES (
    v_player_id,
    p_maze_id,
    v_now,
    CASE WHEN COALESCE(p_start_paused, false) THEN v_now ELSE NULL END,
    0
  )
  RETURNING id, started_at INTO v_run_id, v_started_at;

  SELECT score.time_ms
  INTO v_player_best_ms
  FROM public.account_best_scores AS score
  WHERE score.player_id = v_player_id
    AND score.maze_id = p_maze_id;

  SELECT score.time_ms
  INTO v_cutoff_time_ms
  FROM public.account_best_scores AS score
  WHERE score.maze_id = p_maze_id
  ORDER BY score.time_ms ASC, score.created_at ASC, score.id ASC
  LIMIT 1
  OFFSET 99;

  IF v_is_dark THEN
    SELECT p.dark_unlocked_level
    INTO v_unlocked_level
    FROM public.player_profiles AS p
    WHERE p.user_id = v_player_id;
  ELSE
    SELECT p.standard_unlocked_level
    INTO v_unlocked_level
    FROM public.player_profiles AS p
    WHERE p.user_id = v_player_id;
  END IF;

  IF FOUND AND v_unlocked_level IS NOT NULL THEN
    v_needs_unlock := (v_level_num = v_unlocked_level AND v_level_num < v_max_level);
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'run_id', v_run_id,
    'started_at', v_started_at,
    'player_best_ms', v_player_best_ms,
    'cutoff_time_ms', v_cutoff_time_ms,
    'needs_unlock', v_needs_unlock
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.start_turbo_maze_run(text, boolean)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_turbo_maze_run(text, boolean)
  TO authenticated, service_role;

-- 6. Direct PostgREST RPC: sync_turbo_maze_run (idempotent pause/resume/abandon)
CREATE OR REPLACE FUNCTION public.sync_turbo_maze_run(
  p_run_id uuid,
  p_action text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_player_id uuid := auth.uid();
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_paused_at timestamptz;
  v_paused_duration_ms bigint;
  v_finished_at timestamptz;
  v_delta_ms bigint;
BEGIN
  IF v_player_id IS NULL THEN
    RAISE EXCEPTION 'Sign in to synchronize a verified race.';
  END IF;

  IF p_run_id IS NULL
     OR p_action IS NULL
     OR p_action NOT IN ('pause', 'resume', 'abandon') THEN
    RAISE EXCEPTION 'Invalid race session synchronization request.';
  END IF;

  IF p_action = 'abandon' THEN
    DELETE FROM public.turbo_maze_verified_runs
    WHERE id = p_run_id
      AND player_id = v_player_id
      AND finished_at IS NULL;

    RETURN pg_catalog.jsonb_build_object('ok', true);
  END IF;

  SELECT r.paused_at, COALESCE(r.paused_duration_ms, 0), r.finished_at
  INTO v_paused_at, v_paused_duration_ms, v_finished_at
  FROM public.turbo_maze_verified_runs AS r
  WHERE r.id = p_run_id
    AND r.player_id = v_player_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Race session was not found.';
  END IF;

  IF v_finished_at IS NOT NULL THEN
    RAISE EXCEPTION 'Race session has already been completed.';
  END IF;

  IF p_action = 'pause' THEN
    IF v_paused_at IS NULL THEN
      UPDATE public.turbo_maze_verified_runs
      SET paused_at = v_now
      WHERE id = p_run_id;
    END IF;

    RETURN pg_catalog.jsonb_build_object('ok', true, 'paused', true);
  END IF;

  -- p_action = 'resume' (idempotent if already active)
  IF v_paused_at IS NOT NULL THEN
    v_delta_ms := GREATEST(
      0,
      pg_catalog.floor(EXTRACT(EPOCH FROM (v_now - v_paused_at)) * 1000)::bigint
    );

    UPDATE public.turbo_maze_verified_runs
    SET paused_at = NULL,
        paused_duration_ms = v_paused_duration_ms + v_delta_ms
    WHERE id = p_run_id;
  END IF;

  RETURN pg_catalog.jsonb_build_object('ok', true, 'paused', false);
END;
$function$;

REVOKE ALL ON FUNCTION public.sync_turbo_maze_run(uuid, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_turbo_maze_run(uuid, text)
  TO authenticated, service_role;

-- 7. Upgraded record_turbo_maze_verified_score_v2:
--    * Idempotent finish receipt support for dropped network responses
--    * Correct ASC OFFSET 99 Top-100 cutoff check
--    * Single-pass deadlock-free trophy refresh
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
  v_run_paused_at timestamptz;
  v_run_finished_at timestamptz;
  v_cached_result jsonb;
  v_existing_time_ms integer;
  v_cutoff_time_ms integer;
  v_level_num integer;
  v_evicted_players uuid[];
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

  SELECT r.paused_at, r.finished_at, r.result_payload
  INTO v_run_paused_at, v_run_finished_at, v_cached_result
  FROM public.turbo_maze_verified_runs AS r
  WHERE r.id = p_run_id
    AND r.player_id = p_player_id
    AND r.maze_id = p_maze_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Race run is missing, paused, or already completed.';
  END IF;

  -- Idempotent retry: return the exact outcome if this run already finished
  IF v_run_finished_at IS NOT NULL THEN
    IF v_cached_result IS NOT NULL THEN
      RETURN v_cached_result;
    END IF;
    RAISE EXCEPTION 'Race run is missing, paused, or already completed.';
  END IF;

  IF v_run_paused_at IS NOT NULL THEN
    RAISE EXCEPTION 'Race run is missing, paused, or already completed.';
  END IF;

  -- Remove any older finished receipt for this player so at most 1 row/player remains
  DELETE FROM public.turbo_maze_verified_runs
  WHERE player_id = p_player_id
    AND id <> p_run_id
    AND finished_at IS NOT NULL;

  IF p_maze_id LIKE 'dark_lvl_%' THEN
    v_level_num := pg_catalog.replace(p_maze_id, 'dark_lvl_', '')::integer;
    UPDATE public.player_profiles
    SET dark_unlocked_level = CASE
      WHEN v_level_num <= dark_unlocked_level
        THEN GREATEST(dark_unlocked_level, LEAST(1010, v_level_num + 1))
      ELSE dark_unlocked_level
    END
    WHERE user_id = p_player_id;
  ELSE
    v_level_num := pg_catalog.replace(p_maze_id, 'std_lvl_', '')::integer;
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

  PERFORM pg_catalog.set_config('turbo_maze.skip_auto_trophy_trigger', 'on', true);

  SELECT score.time_ms
  INTO v_existing_time_ms
  FROM public.account_best_scores AS score
  WHERE score.player_id = p_player_id
    AND score.maze_id = p_maze_id
  FOR UPDATE;

  IF FOUND THEN
    IF p_time_ms >= v_existing_time_ms THEN
      v_outcome := pg_catalog.jsonb_build_object(
        'status', 'not_better',
        'improved', false
      );
    ELSE
      UPDATE public.account_best_scores
      SET time_ms = p_time_ms,
          created_at = pg_catalog.clock_timestamp()
      WHERE player_id = p_player_id
        AND maze_id = p_maze_id;

      PERFORM public.refresh_turbo_maze_trophy_scores(p_maze_id, ARRAY[p_player_id]);

      v_outcome := pg_catalog.jsonb_build_object(
        'status', 'saved',
        'improved', true
      );
    END IF;
  ELSE
    SELECT score.time_ms
    INTO v_cutoff_time_ms
    FROM public.account_best_scores AS score
    WHERE score.maze_id = p_maze_id
    ORDER BY score.time_ms ASC, score.created_at ASC, score.id ASC
    LIMIT 1
    OFFSET 99;

    IF FOUND AND p_time_ms >= v_cutoff_time_ms THEN
      v_outcome := pg_catalog.jsonb_build_object(
        'status', 'not_qualified',
        'improved', false
      );
    ELSE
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
      ),
      deleted_scores AS (
        DELETE FROM public.account_best_scores AS score
        USING ranked_scores
        WHERE score.id = ranked_scores.id
          AND ranked_scores.position > 100
        RETURNING score.player_id
      )
      SELECT COALESCE(pg_catalog.array_agg(deleted_scores.player_id), ARRAY[]::uuid[])
      INTO v_evicted_players
      FROM deleted_scores;

      PERFORM public.refresh_turbo_maze_trophy_scores(
        p_maze_id,
        pg_catalog.array_append(COALESCE(v_evicted_players, ARRAY[]::uuid[]), p_player_id)
      );

      v_outcome := pg_catalog.jsonb_build_object(
        'status', 'saved',
        'improved', true
      );
    END IF;
  END IF;

  PERFORM pg_catalog.set_config('turbo_maze.skip_auto_trophy_trigger', 'off', true);

  UPDATE public.turbo_maze_verified_runs
  SET finished_at = pg_catalog.clock_timestamp(),
      final_time_ms = p_time_ms,
      result_payload = v_outcome
  WHERE id = p_run_id;

  RETURN v_outcome;
END;
$function$;

REVOKE ALL ON FUNCTION public.record_turbo_maze_verified_score_v2(uuid, uuid, text, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_turbo_maze_verified_score_v2(uuid, uuid, text, integer)
  TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
