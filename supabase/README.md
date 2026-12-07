# Supabase score leaderboard deployment

The score cap is enforced by `record_turbo_maze_verified_score_v2` in the
migration, not by the browser. The legacy boolean RPC remains as a wrapper so
the current Edge Function keeps working between deployments.

Deploy in this order:

1. Preview how many score rows will be removed:

   ```sql
   WITH ranked_scores AS (
     SELECT
       pg_catalog.row_number() OVER (
         PARTITION BY maze_id
         ORDER BY time_ms ASC, created_at ASC, id ASC
       ) AS position
     FROM public.account_best_scores
   )
   SELECT count(*) AS rows_to_remove
   FROM ranked_scores
   WHERE position > 100;
   ```
2. Back up the production database and schedule the migration for a low-traffic
   period. It takes an exclusive lock on `account_best_scores` while removing
   rows beyond the top 100 for each level. It temporarily disables the two
   score-table trophy refresh triggers and leaves `account_level_trophies` and
   `account_trophy_totals` untouched during that cleanup.
3. Run `migrations/20261207180000_cap_level_scoreboards.sql` in the Supabase
   SQL Editor as the database owner.
4. Deploy `functions/verify-turbo-maze-score/index.ts`.
5. Deploy the updated game frontend.

The database function serializes score submissions per level. Ties at the
100-score cutoff retain the earlier `created_at`, then lower score `id`. A
player without a retained row has no server-side personal best; their next run
is compared with the current cutoff.

After migration, this query should return no rows:

```sql
SELECT maze_id, count(*) AS score_count
FROM public.account_best_scores
GROUP BY maze_id
HAVING count(*) > 100;
```

Trophy totals remain dynamically recalculated on later score changes, matching
the existing behavior. The trophy leaderboard continues to retain all players
with positive totals, show the top 100, and calculate the signed-in player's
rank against the full totals table.

This migration only caps `account_best_scores`. The verifier also retains one
`turbo_maze_verified_runs` row per race attempt, and no retention policy was
provided for that history. It does not store the submitted movement trace, but
the table can still grow with play volume; choose and implement a retention
window separately before treating total database growth as bounded.
