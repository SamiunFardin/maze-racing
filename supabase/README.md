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

This migration only caps `account_best_scores`.

## Free-Tier High-Concurrency Scaling Deployment (`20261227000000`)

To maximize concurrency and stay well within Supabase Free-Tier limits (500K
monthly Edge Function invocations, shared Nano CPU, and 5 GB egress), deploy in
this order:

1. Run `migrations/20261227000000_scale_free_tier_race_verification.sql` in the
   Supabase SQL Editor as the database owner. This adds:
   - Direct PostgREST RPCs (`start_turbo_maze_run`, `sync_turbo_maze_run`) so
     starting, pausing, resuming, and abandoning races use **0 Edge Function
     invocations** and **0 GoTrue HTTP calls**.
   - Deadlock-free 2-tier advisory locking (per-maze lock -> sorted per-player
     locks) instead of the previous game-wide trophy refresh lock.
   - Fixed `ORDER BY time_ms ASC ... OFFSET 99` Top-100 cutoff query,
     idempotent finish receipts (`result_payload`), opportunistic 48-hour
     abandoned-run cleanup, and aggressive autovacuum/HOT `fillfactor = 80` on
     `turbo_maze_verified_runs`.
2. Run `migrations/20261228000000_relax_time_constraints_and_rls_initplan.sql` in
   the Supabase SQL Editor to remove the legacy `< 3600000` ms (1-hour) table
   `CHECK` constraints, apply the `(SELECT auth.uid())` RLS `InitPlan` policy,
   and drop the unused `lock_turbo_maze_trophy_refresh()` trigger function.
3. Deploy `functions/verify-turbo-maze-score/index.ts` (adds local Web Crypto
   JWKS/HMAC JWT verification + SHA-256 session caching, 2.5 MB / 60K-point
   payload caps, and idempotent finish retries).
4. Deploy the updated frontend (`index.html` and `sw.js`).
