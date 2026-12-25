BEGIN;

LOCK TABLE public.account_best_scores IN ACCESS EXCLUSIVE MODE;
LOCK TABLE public.account_trophy_totals IN ACCESS EXCLUSIVE MODE;

-- 1. Drop old triggers while adding/backfilling trophy_points and upgrading trigger scope
DROP TRIGGER IF EXISTS account_best_scores_lock_trophy_refresh ON public.account_best_scores;
DROP TRIGGER IF EXISTS account_best_scores_sync_trophies ON public.account_best_scores;

-- 2. Add trophy_points directly onto account_best_scores
ALTER TABLE public.account_best_scores
  ADD COLUMN IF NOT EXISTS trophy_points integer NOT NULL DEFAULT 0;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'account_best_scores_trophy_points_check'
      AND conrelid = 'public.account_best_scores'::regclass
  ) THEN
    ALTER TABLE public.account_best_scores
      ADD CONSTRAINT account_best_scores_trophy_points_check
      CHECK (trophy_points BETWEEN 0 AND 100);
  END IF;
END $$;

GRANT SELECT (trophy_points)
  ON public.account_best_scores
  TO anon, authenticated;

-- 3. Backfill trophy_points on all existing Top-100 rows using exact tie-aware rank()
WITH ranked AS (
  SELECT
    sub.id,
    CASE
      WHEN sub.placement_rank <= 100 THEN (101 - sub.placement_rank)::integer
      ELSE 0
    END AS computed_points
  FROM (
    SELECT
      score.id,
      pg_catalog.rank() OVER (
        PARTITION BY score.maze_id
        ORDER BY score.time_ms ASC
      ) AS placement_rank
    FROM public.account_best_scores AS score
  ) AS sub
)
UPDATE public.account_best_scores AS score
SET trophy_points = ranked.computed_points
FROM ranked
WHERE score.id = ranked.id
  AND score.trophy_points IS DISTINCT FROM ranked.computed_points;

-- 4. Reconcile account_trophy_totals directly from account_best_scores.trophy_points
DELETE FROM public.account_trophy_totals AS total
WHERE NOT EXISTS (
  SELECT 1
  FROM public.account_best_scores AS score
  WHERE score.player_id = total.player_id
    AND score.trophy_points > 0
);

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
WHERE score.trophy_points > 0
GROUP BY score.player_id
ON CONFLICT (player_id) DO UPDATE
  SET total_trophies = EXCLUDED.total_trophies,
      updated_at = EXCLUDED.updated_at
  WHERE existing.total_trophies IS DISTINCT FROM EXCLUDED.total_trophies;

-- 5. Replace single-arg refresh function cleanly (avoiding overloaded ambiguity)
DROP FUNCTION IF EXISTS public.refresh_turbo_maze_trophy_scores(text);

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
BEGIN
  IF p_maze_id IS NULL
     OR p_maze_id !~ '^(std_lvl_[1-9][0-9]*|dark_lvl_[1-9][0-9]*)$' THEN
    RAISE EXCEPTION 'Invalid maze identifier for trophy refresh.';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('turbo-maze-trophy-total-refresh', 0)
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_maze_id, 0)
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
  SELECT COALESCE(pg_catalog.array_agg(DISTINCT affected.player_id), ARRAY[]::uuid[])
  INTO v_affected_players
  FROM (
    SELECT updated_scores.player_id
    FROM updated_scores

    UNION

    SELECT extra_player_id AS player_id
    FROM pg_catalog.unnest(COALESCE(p_extra_players, ARRAY[]::uuid[])) AS extra_player_id
    WHERE extra_player_id IS NOT NULL

    UNION

    -- When invoked manually without p_extra_players, reconcile all players on p_maze_id
    SELECT s.player_id
    FROM public.account_best_scores AS s
    WHERE COALESCE(pg_catalog.cardinality(p_extra_players), 0) = 0
      AND s.maze_id = p_maze_id
  ) AS affected;

  IF COALESCE(pg_catalog.cardinality(v_affected_players), 0) = 0 THEN
    RETURN;
  END IF;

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

-- 6. Update trigger sync function to pass affected player IDs (including deleted rows)
CREATE OR REPLACE FUNCTION public.sync_turbo_maze_trophies_after_score_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM public.refresh_turbo_maze_trophy_scores(NEW.maze_id, ARRAY[NEW.player_id]);
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public.refresh_turbo_maze_trophy_scores(OLD.maze_id, ARRAY[OLD.player_id]);
  ELSIF OLD.maze_id = NEW.maze_id THEN
    PERFORM public.refresh_turbo_maze_trophy_scores(NEW.maze_id, ARRAY[OLD.player_id, NEW.player_id]);
  ELSIF OLD.maze_id < NEW.maze_id THEN
    PERFORM public.refresh_turbo_maze_trophy_scores(OLD.maze_id, ARRAY[OLD.player_id]);
    PERFORM public.refresh_turbo_maze_trophy_scores(NEW.maze_id, ARRAY[NEW.player_id]);
  ELSE
    PERFORM public.refresh_turbo_maze_trophy_scores(NEW.maze_id, ARRAY[NEW.player_id]);
    PERFORM public.refresh_turbo_maze_trophy_scores(OLD.maze_id, ARRAY[OLD.player_id]);
  END IF;

  RETURN NULL;
END;
$function$;

-- 7. Recreate triggers scoped to score columns (excluding trophy_points to prevent recursion)
CREATE TRIGGER account_best_scores_lock_trophy_refresh
  BEFORE INSERT OR DELETE OR UPDATE OF player_id, maze_id, time_ms, created_at
  ON public.account_best_scores
  FOR EACH ROW
  EXECUTE FUNCTION public.lock_turbo_maze_trophy_refresh();

CREATE TRIGGER account_best_scores_sync_trophies
  AFTER INSERT OR DELETE OR UPDATE OF player_id, maze_id, time_ms, created_at
  ON public.account_best_scores
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_turbo_maze_trophies_after_score_change();

-- 8. Drop redundant account_level_trophies table
DROP TABLE IF EXISTS public.account_level_trophies;

NOTIFY pgrst, 'reload schema';

COMMIT;
