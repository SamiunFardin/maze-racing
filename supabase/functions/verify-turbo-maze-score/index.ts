import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

type Maze = {
  cols: number;
  rows: number;
  grid: number[][];
  start: { x: number; y: number };
  finish: { x: number; y: number };
};

type TracePoint = {
  x: number;
  y: number;
  t_ms: number;
};

type ScoreOutcome = {
  status: "saved" | "not_better" | "not_qualified";
  improved: boolean;
};

type RunRow = {
  id: string;
  player_id: string;
  maze_id: string;
  started_at: string;
  paused_at: string | null;
  paused_duration_ms: number | string | null;
  finished_at: string | null;
  final_time_ms?: number | null;
  result_payload?: Partial<ScoreOutcome> | null;
};

type CachedAuthEntry = {
  userId: string;
  expiresAtMs: number;
};

class RequestError extends Error {
  status: number;

  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

const supabaseUrl = Deno.env.get("SUPABASE_URL");
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
const jwtSecret = Deno.env.get("SUPABASE_JWT_SECRET") ?? Deno.env.get("JWT_SECRET") ?? "";
if (!supabaseUrl || !serviceRoleKey) {
  throw new Error("Missing Supabase Edge Function environment configuration.");
}

const normalizedSupabaseUrl = supabaseUrl.replace(/\/+$/, "");

const admin = createClient(supabaseUrl, serviceRoleKey, {
  auth: { autoRefreshToken: false, persistSession: false },
});

const RUNS_TABLE = "turbo_maze_verified_runs";
const TILE_SIZE = 70;
const MAX_SPEED_PX_PER_SECOND = 13 * 60;
const MAX_SEGMENT_DISTANCE = 240;
const TRACE_POSITION_TOLERANCE_PX = 2;
const WALL_COLLISION_MARGIN = 20;
const MAX_REQUEST_BODY_BYTES = 2_500_000;
const MAX_TRACE_POINTS = 60_000;
const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

// Auth caches to eliminate redundant GoTrue HTTP round-trips on Free Tier
const AUTH_CACHE_TTL_MS = 5 * 60_000;
const AUTH_CACHE_MAX_ENTRIES = 4_000;
const JWKS_CACHE_TTL_MS = 15 * 60_000;
const verifiedTokenCache = new Map<string, CachedAuthEntry>();
let jwksKeyCache: Map<string, CryptoKey> | null = null;
let jwksCacheExpiresAtMs = 0;
let jwksFetchPromise: Promise<Map<string, CryptoKey>> | null = null;
let hmacKeyPromise: Promise<CryptoKey | null> | null = null;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function jsonResponse(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function decodeBase64UrlBytes(input: string): Uint8Array {
  const normalized = input.replace(/-/g, "+").replace(/_/g, "/");
  const padding = normalized.length % 4 === 0 ? "" : "=".repeat(4 - (normalized.length % 4));
  const binary = atob(normalized + padding);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

function parseJwtSegment(segment: string): Record<string, unknown> | null {
  try {
    const decoded = new TextDecoder().decode(decodeBase64UrlBytes(segment));
    const parsed: unknown = JSON.parse(decoded);
    if (typeof parsed === "object" && parsed !== null && !Array.isArray(parsed)) {
      return parsed as Record<string, unknown>;
    }
  } catch {
    // Handled by caller
  }
  return null;
}

async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function getHmacSecretKey(): Promise<CryptoKey | null> {
  if (!jwtSecret) return Promise.resolve(null);
  if (!hmacKeyPromise) {
    hmacKeyPromise = crypto.subtle
      .importKey(
        "raw",
        new TextEncoder().encode(jwtSecret),
        { name: "HMAC", hash: "SHA-256" },
        false,
        ["verify"],
      )
      .catch(() => null);
  }
  return hmacKeyPromise;
}

async function loadJwksKeys(forceRefresh = false): Promise<Map<string, CryptoKey>> {
  const now = Date.now();
  if (!forceRefresh && jwksKeyCache && now < jwksCacheExpiresAtMs) {
    return jwksKeyCache;
  }
  if (!forceRefresh && jwksFetchPromise) {
    return jwksFetchPromise;
  }

  jwksFetchPromise = (async () => {
    const map = new Map<string, CryptoKey>();
    try {
      const response = await fetch(`${normalizedSupabaseUrl}/auth/v1/.well-known/jwks.json`, {
        headers: { apikey: serviceRoleKey },
      });
      if (response.ok) {
        const payload = (await response.json()) as { keys?: Array<JsonWebKey & { kid?: string; alg?: string }> };
        for (const jwk of payload.keys ?? []) {
          if (!jwk.kid || !jwk.kty) continue;
          try {
            if (jwk.kty === "EC") {
              const key = await crypto.subtle.importKey(
                "jwk",
                jwk,
                { name: "ECDSA", namedCurve: jwk.crv ?? "P-256" },
                false,
                ["verify"],
              );
              map.set(jwk.kid, key);
            } else if (jwk.kty === "RSA") {
              const key = await crypto.subtle.importKey(
                "jwk",
                jwk,
                { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
                false,
                ["verify"],
              );
              map.set(jwk.kid, key);
            }
          } catch {
            // Ignore unsupported JWK entries
          }
        }
      }
    } catch {
      // Fallback to GoTrue getUser if JWKS endpoint is unreachable
    }
    jwksKeyCache = map;
    jwksCacheExpiresAtMs = Date.now() + JWKS_CACHE_TTL_MS;
    jwksFetchPromise = null;
    return map;
  })();

  return jwksFetchPromise;
}

async function resolveAuthenticatedPlayerId(accessToken: string): Promise<string> {
  const parts = accessToken.split(".");
  if (parts.length !== 3) {
    throw new RequestError(401, "Your sign-in session is invalid or expired.");
  }

  const header = parseJwtSegment(parts[0]);
  const payload = parseJwtSegment(parts[1]);
  if (!header || !payload) {
    throw new RequestError(401, "Your sign-in session is invalid or expired.");
  }

  const nowSec = Date.now() / 1000;
  const expSec = typeof payload.exp === "number" ? payload.exp : 0;
  const nbfSec = typeof payload.nbf === "number" ? payload.nbf : 0;
  if (expSec > 0 && expSec <= nowSec) {
    throw new RequestError(401, "Your sign-in session is invalid or expired.");
  }
  if (nbfSec > nowSec + 30) {
    throw new RequestError(401, "Your sign-in session is invalid or expired.");
  }

  const sub = typeof payload.sub === "string" ? payload.sub : "";
  const role = typeof payload.role === "string" ? payload.role : "";
  const iss = typeof payload.iss === "string" ? payload.iss : "";
  const alg = typeof header.alg === "string" ? header.alg : "";
  const kid = typeof header.kid === "string" ? header.kid : "";

  // 1. Check isolate in-memory verified token cache first
  const tokenHash = await sha256Hex(accessToken);
  const cached = verifiedTokenCache.get(tokenHash);
  if (cached) {
    if (cached.expiresAtMs > Date.now()) {
      return cached.userId;
    }
    verifiedTokenCache.delete(tokenHash);
  }

  const cacheVerifiedUser = (userId: string) => {
    const jwtExpMs = expSec > 0 ? expSec * 1000 : Date.now() + AUTH_CACHE_TTL_MS;
    const expiresAtMs = Math.min(jwtExpMs, Date.now() + AUTH_CACHE_TTL_MS);
    if (expiresAtMs > Date.now()) {
      if (verifiedTokenCache.size >= AUTH_CACHE_MAX_ENTRIES) {
        const oldestKey = verifiedTokenCache.keys().next().value;
        if (oldestKey) verifiedTokenCache.delete(oldestKey);
      }
      verifiedTokenCache.set(tokenHash, { userId, expiresAtMs });
    }
  };

  // 2. Local cryptographic verification (0 GoTrue network calls)
  if (
    UUID_REGEX.test(sub)
    && expSec > nowSec
    && role === "authenticated"
    && iss.endsWith("/auth/v1")
  ) {
    const signedBytes = new TextEncoder().encode(`${parts[0]}.${parts[1]}`);
    let signatureBytes: Uint8Array | null = null;
    try {
      signatureBytes = decodeBase64UrlBytes(parts[2]);
    } catch {
      signatureBytes = null;
    }

    if (signatureBytes) {
      if ((alg === "ES256" || alg === "RS256") && kid) {
        let keys = await loadJwksKeys(false);
        let cryptoKey = keys.get(kid);
        if (!cryptoKey) {
          keys = await loadJwksKeys(true);
          cryptoKey = keys.get(kid);
        }
        if (cryptoKey) {
          const verifyAlg = alg === "ES256"
            ? { name: "ECDSA", hash: "SHA-256" }
            : { name: "RSASSA-PKCS1-v1_5" };
          const valid = await crypto.subtle
            .verify(verifyAlg, cryptoKey, signatureBytes, signedBytes)
            .catch(() => false);
          if (valid) {
            cacheVerifiedUser(sub);
            return sub;
          }
        }
      } else if (alg === "HS256" && jwtSecret) {
        const hmacKey = await getHmacSecretKey();
        if (hmacKey) {
          const valid = await crypto.subtle
            .verify("HMAC", hmacKey, signatureBytes, signedBytes)
            .catch(() => false);
          if (valid) {
            cacheVerifiedUser(sub);
            return sub;
          }
        }
      }
    }
  }

  // 3. Fallback to GoTrue getUser (cached for up to 5 minutes per session token)
  const { data: authData, error: authError } = await admin.auth.getUser(accessToken);
  if (authError || !authData.user) {
    throw new RequestError(401, "Your sign-in session is invalid or expired.");
  }
  cacheVerifiedUser(authData.user.id);
  return authData.user.id;
}

function getMazeSpec(mazeId: string): { level: number; size: number; seed: number; mode: "standard" | "dark" } {
  const match = /^(std|dark)_lvl_([1-9][0-9]*)$/.exec(mazeId);
  if (!match) throw new RequestError(400, "Invalid maze identifier.");

  const mode = match[1] === "dark" ? "dark" : "standard";
  const level = Number(match[2]);
  const maxLevel = mode === "dark" ? 1010 : 10100;
  if (!Number.isSafeInteger(level) || level > maxLevel) {
    throw new RequestError(400, "Maze level is out of range.");
  }

  const thresholds = mode === "dark"
    ? [[1, 10], [5, 20], [14, 30], [30, 40], [55, 50], [91, 60], [140, 70], [204, 80], [285, 90], [385, 100], [610, 150]]
    : [[10, 10], [50, 20], [140, 30], [300, 40], [550, 50], [910, 60], [1400, 70], [2040, 80], [2850, 90], [3850, 100], [6100, 150]];
  const size = thresholds.find(([max]) => level <= max)?.[1] ?? 200;

  return {
    level,
    size,
    seed: (mode === "dark" ? 99999 : 1000) + level * 7919,
    mode,
  };
}

function generateMaze(cols: number, rows: number, seed: number): Maze {
  let state = seed;
  const random = () => {
    state = (state * 1664525 + 1013904223) % 4294967296;
    return state / 4294967296;
  };
  const gridCols = cols % 2 === 0 ? cols + 1 : cols;
  const gridRows = rows % 2 === 0 ? rows + 1 : rows;
  const grid = Array.from({ length: gridRows }, () => Array<number>(gridCols).fill(1));
  const visited = Array.from({ length: gridRows }, () => Array<boolean>(gridCols).fill(false));
  const stack: Array<[number, number]> = [[1, 1]];
  const directions = [[-2, 0], [2, 0], [0, -2], [0, 2]] as const;

  grid[1][1] = 0;
  visited[1][1] = true;

  while (stack.length > 0) {
    const [row, col] = stack[stack.length - 1];
    const neighbors: Array<[number, number, number, number]> = [];
    for (const [dr, dc] of directions) {
      const nextRow = row + dr;
      const nextCol = col + dc;
      if (
        nextRow > 0 && nextRow < gridRows - 1
        && nextCol > 0 && nextCol < gridCols - 1
        && !visited[nextRow][nextCol]
      ) {
        neighbors.push([nextRow, nextCol, dr / 2, dc / 2]);
      }
    }

    if (neighbors.length === 0) {
      stack.pop();
      continue;
    }

    const [nextRow, nextCol, wallRow, wallCol] = neighbors[Math.floor(random() * neighbors.length)];
    grid[row + wallRow][col + wallCol] = 0;
    grid[nextRow][nextCol] = 0;
    visited[nextRow][nextCol] = true;
    stack.push([nextRow, nextCol]);
  }

  grid[1][1] = 0;
  grid[1][2] = 0;
  grid[2][1] = 0;
  grid[gridRows - 2][gridCols - 2] = 0;
  grid[gridRows - 2][gridCols - 3] = 0;
  grid[gridRows - 3][gridCols - 2] = 0;

  return {
    grid,
    cols: gridCols,
    rows: gridRows,
    start: { x: 1, y: 1 },
    finish: { x: gridCols - 2, y: gridRows - 2 },
  };
}

function isWalkableAt(maze: Maze, x: number, y: number): boolean {
  const col = Math.floor(x / TILE_SIZE);
  const row = Math.floor(y / TILE_SIZE);
  if (row < 0 || row >= maze.rows || col < 0 || col >= maze.cols) return false;
  if (maze.grid[row][col] === 0) return true;

  for (let nearRow = Math.max(0, row - 1); nearRow <= Math.min(maze.rows - 1, row + 1); nearRow++) {
    for (let nearCol = Math.max(0, col - 1); nearCol <= Math.min(maze.cols - 1, col + 1); nearCol++) {
      if (maze.grid[nearRow][nearCol] !== 0) continue;
      const left = nearCol * TILE_SIZE;
      const right = left + TILE_SIZE;
      const top = nearRow * TILE_SIZE;
      const bottom = top + TILE_SIZE;
      const dx = Math.max(left - x, 0, x - right);
      const dy = Math.max(top - y, 0, y - bottom);
      if (dx * dx + dy * dy <= WALL_COLLISION_MARGIN * WALL_COLLISION_MARGIN) return true;
    }
  }
  return false;
}

function parseTrace(value: unknown): TracePoint[] {
  if (!Array.isArray(value) || value.length < 2) {
    throw new RequestError(400, "Race trace is missing or invalid.");
  }
  if (value.length > MAX_TRACE_POINTS) {
    throw new RequestError(400, "Race trace exceeds the maximum allowed length.");
  }

  return value.map((entry, index) => {
    if (typeof entry !== "object" || entry === null) {
      throw new RequestError(400, `Invalid race trace point ${index}.`);
    }
    const point = entry as Record<string, unknown>;
    if (
      typeof point.x !== "number" || !Number.isFinite(point.x)
      || typeof point.y !== "number" || !Number.isFinite(point.y)
      || typeof point.t_ms !== "number" || !Number.isFinite(point.t_ms)
      || point.t_ms < 0
    ) {
      throw new RequestError(400, `Invalid race trace point ${index}.`);
    }
    return { x: point.x, y: point.y, t_ms: point.t_ms };
  });
}

function verifyTrace(trace: TracePoint[], maze: Maze, elapsedMs: number): void {
  const mapWidth = maze.cols * TILE_SIZE;
  const mapHeight = maze.rows * TILE_SIZE;
  const first = trace[0];
  const last = trace[trace.length - 1];
  const inCell = (point: TracePoint, cell: { x: number; y: number }) =>
    Math.floor(point.x / TILE_SIZE) === cell.x && Math.floor(point.y / TILE_SIZE) === cell.y;

  if (!inCell(first, maze.start) || !inCell(last, maze.finish)) {
    throw new RequestError(400, "Race trace does not travel from the start to the finish.");
  }

  let totalDistance = 0;
  for (let index = 0; index < trace.length; index++) {
    const point = trace[index];
    if (point.x < 0 || point.y < 0 || point.x >= mapWidth || point.y >= mapHeight) {
      throw new RequestError(400, "Race trace leaves the maze.");
    }
    if (!isWalkableAt(maze, point.x, point.y)) {
      throw new RequestError(400, "Race trace passes through a wall.");
    }

    if (index === 0) continue;
    const previous = trace[index - 1];
    const dx = point.x - previous.x;
    const dy = point.y - previous.y;
    const distance = Math.hypot(dx, dy);
    const deltaTime = point.t_ms - previous.t_ms;
    if (deltaTime < 0 || distance > MAX_SEGMENT_DISTANCE) {
      throw new RequestError(400, "Race trace contains an invalid movement step.");
    }
    if (deltaTime === 0 && distance > 1) {
      throw new RequestError(400, "Race trace movement is too fast.");
    }
    if (
      deltaTime > 0
      && distance > (MAX_SPEED_PX_PER_SECOND * deltaTime) / 1000 + TRACE_POSITION_TOLERANCE_PX
    ) {
      throw new RequestError(400, "Race trace movement is too fast.");
    }

    const steps = Math.ceil(distance / 10);
    for (let step = 1; step <= steps; step++) {
      const fraction = step / steps;
      if (!isWalkableAt(maze, previous.x + dx * fraction, previous.y + dy * fraction)) {
        throw new RequestError(400, "Race trace passes through a wall.");
      }
    }
    totalDistance += distance;
  }

  const maximumPlausibleDistance =
    (MAX_SPEED_PX_PER_SECOND * elapsedMs) / 1000 + TRACE_POSITION_TOLERANCE_PX;
  if (totalDistance > maximumPlausibleDistance) {
    throw new RequestError(400, "Race trace is not possible within the recorded time.");
  }
}

async function loadOwnedRun(
  runId: string,
  playerId: string,
  allowFinishedReceipt = false,
): Promise<RunRow> {
  let { data, error } = await admin
    .from(RUNS_TABLE)
    .select("id,player_id,maze_id,started_at,paused_at,paused_duration_ms,finished_at,final_time_ms,result_payload")
    .eq("id", runId)
    .eq("player_id", playerId)
    .maybeSingle();

  // Graceful fallback if deployed before the result_payload SQL migration runs
  if (error && error.code === "42703") {
    const fallback = await admin
      .from(RUNS_TABLE)
      .select("id,player_id,maze_id,started_at,paused_at,paused_duration_ms,finished_at")
      .eq("id", runId)
      .eq("player_id", playerId)
      .maybeSingle();
    data = fallback.data as typeof data;
    error = fallback.error;
  }

  if (error) {
    console.error("Could not load verified race run:", error);
    throw new RequestError(500, "Could not load the race session.");
  }
  if (!data) throw new RequestError(404, "Race session was not found.");
  if (data.finished_at && !allowFinishedReceipt) {
    throw new RequestError(409, "Race session has already been completed.");
  }
  return data as RunRow;
}

async function startRun(playerId: string, mazeId: string, startPaused = true): Promise<Response> {
  getMazeSpec(mazeId);

  // Starting a new race replaces any previous run or finished receipt for this player.
  const { error: cleanupError } = await admin
    .from(RUNS_TABLE)
    .delete()
    .eq("player_id", playerId);
  if (cleanupError) {
    console.error("Could not clean up previous race runs:", cleanupError);
    throw new RequestError(500, "Could not start a verified race.");
  }

  const nowIso = new Date().toISOString();
  const { data, error } = await admin
    .from(RUNS_TABLE)
    .insert({
      player_id: playerId,
      maze_id: mazeId,
      started_at: nowIso,
      paused_at: startPaused ? nowIso : null,
      paused_duration_ms: 0,
    })
    .select("id,started_at")
    .single();
  if (error) {
    if (error.code === "23505") {
      throw new RequestError(409, "A verified race is already active for this account.");
    }
    console.error("Could not create verified race run:", error);
    throw new RequestError(500, "Could not start a verified race.");
  }

      return jsonResponse({
    run_id: data.id,
    started_at: data.started_at,
    paused: startPaused,
  });
}

async function updatePauseState(runId: string, playerId: string, action: "pause" | "resume"): Promise<Response> {
  const run = await loadOwnedRun(runId, playerId);
  if (action === "pause") {
    if (run.paused_at) return jsonResponse({ ok: true, paused: true });
    const { error } = await admin
      .from(RUNS_TABLE)
      .update({ paused_at: new Date().toISOString() })
      .eq("id", runId)
      .eq("player_id", playerId)
      .is("finished_at", null)
      .is("paused_at", null);
    if (error) {
      console.error("Could not pause verified race run:", error);
      throw new RequestError(500, "Could not pause the verified race.");
    }
    return jsonResponse({ ok: true, paused: true });
  }

  if (!run.paused_at) return jsonResponse({ ok: true, paused: false });
  const pauseMs = Math.max(0, Date.now() - Date.parse(run.paused_at));
  const { error } = await admin
    .from(RUNS_TABLE)
    .update({
      paused_at: null,
      paused_duration_ms: Number(run.paused_duration_ms ?? 0) + pauseMs,
    })
    .eq("id", runId)
    .eq("player_id", playerId)
    .eq("paused_at", run.paused_at)
    .is("finished_at", null);
  if (error) {
    console.error("Could not resume verified race run:", error);
    throw new RequestError(500, "Could not resume the verified race.");
  }
  return jsonResponse({ ok: true, paused: false });
}

function isValidScoreOutcome(outcome: Partial<ScoreOutcome> | null | undefined): outcome is ScoreOutcome {
  return Boolean(
    outcome
      && ["saved", "not_better", "not_qualified"].includes(outcome.status ?? "")
      && typeof outcome.improved === "boolean",
  );
}

async function finishRun(
  runId: string,
  playerId: string,
  rawTrace: unknown,
): Promise<Response> {
  const run = await loadOwnedRun(runId, playerId, true);

  // Idempotent retry path: if this run already finished and recorded a receipt, return it
  if (run.finished_at) {
    if (isValidScoreOutcome(run.result_payload)) {
      return jsonResponse({
        ok: true,
        score_status: run.result_payload.status,
        improved: run.result_payload.improved,
        time_ms: typeof run.final_time_ms === "number" ? run.final_time_ms : 0,
      });
    }
    throw new RequestError(409, "Race session has already been completed.");
  }

  if (run.paused_at) throw new RequestError(409, "Resume the race before submitting its result.");

  const startedAtMs = Date.parse(run.started_at);
  const elapsedMs = Math.floor(Date.now() - startedAtMs - Number(run.paused_duration_ms ?? 0));
  if (!Number.isSafeInteger(elapsedMs) || elapsedMs <= 0 || elapsedMs > 2_147_483_647) {
    throw new RequestError(400, "Verified race time is outside the allowed range.");
  }

  const trace = parseTrace(rawTrace);
  const mazeSpec = getMazeSpec(run.maze_id);
  const maze = generateMaze(mazeSpec.size, mazeSpec.size, mazeSpec.seed);
  verifyTrace(trace, maze, elapsedMs);

  const { data, error } = await admin.rpc("record_turbo_maze_verified_score_v2", {
    p_run_id: runId,
    p_player_id: playerId,
    p_maze_id: run.maze_id,
    p_time_ms: elapsedMs,
  });
  if (error) {
    console.error("Could not record verified race score:", error);
    throw new RequestError(409, "The verified result could not be recorded.");
  }

  const outcome = data as Partial<ScoreOutcome> | null;
  if (!isValidScoreOutcome(outcome)) {
    console.error("Score recording returned an invalid outcome:", data);
    throw new RequestError(500, "The verified result returned an invalid score status.");
  }

  return jsonResponse({
    ok: true,
    score_status: outcome.status,
    improved: outcome.improved,
    time_ms: elapsedMs,
  });
}

async function abandonRun(runId: string, playerId: string): Promise<Response> {
  const { error } = await admin
    .from(RUNS_TABLE)
    .delete()
    .eq("id", runId)
    .eq("player_id", playerId)
    .is("finished_at", null);
  if (error) {
    console.error("Could not abandon verified race run:", error);
    throw new RequestError(500, "Could not close the race session.");
  }
  return jsonResponse({ ok: true });
}

Deno.serve(async (request: Request): Promise<Response> => {
  if (request.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (request.method !== "POST") {
    return jsonResponse({ error: "Method not allowed." }, 405);
  }

  try {
    const contentLengthHeader = request.headers.get("Content-Length");
    if (contentLengthHeader) {
      const declaredBytes = Number(contentLengthHeader);
      if (Number.isFinite(declaredBytes) && declaredBytes > MAX_REQUEST_BODY_BYTES) {
        throw new RequestError(413, "Race verification payload is too large.");
      }
    }

    const rawBody = await request.text();
    if (rawBody.length > MAX_REQUEST_BODY_BYTES) {
      throw new RequestError(413, "Race verification payload is too large.");
    }

    let body: Record<string, unknown>;
    try {
      const parsed: unknown = JSON.parse(rawBody);
      if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
        throw new Error("Expected an object body.");
      }
      body = parsed as Record<string, unknown>;
    } catch {
      throw new RequestError(400, "Invalid JSON request.");
    }

    const authorization = request.headers.get("Authorization");
    const accessToken = authorization?.replace(/^Bearer\s+/i, "");
    if (!accessToken) throw new RequestError(401, "Sign in to submit a global score.");

    const playerId = await resolveAuthenticatedPlayerId(accessToken);

    if (body.action === "start") {
      if (typeof body.maze_id !== "string") throw new RequestError(400, "Maze identifier is required.");
      const startPaused = typeof body.start_paused === "boolean" ? body.start_paused : true;
      return await startRun(playerId, body.maze_id, startPaused);
    }

    if (
      body.action === "pause" || body.action === "resume"
      || body.action === "finish" || body.action === "abandon"
    ) {
      if (typeof body.run_id !== "string" || !UUID_REGEX.test(body.run_id)) {
        throw new RequestError(400, "Race session identifier is invalid.");
      }
      if (body.action === "pause" || body.action === "resume") {
        return await updatePauseState(body.run_id, playerId, body.action);
      }
      if (body.action === "abandon") return await abandonRun(body.run_id, playerId);
      return await finishRun(body.run_id, playerId, body.trace);
    }

    throw new RequestError(400, "Unsupported score verification action.");
  } catch (error) {
    if (error instanceof RequestError) {
      return jsonResponse({ error: error.message }, error.status);
    }
    console.error("Unexpected score verification failure:", error);
    return jsonResponse({ error: "Score verification failed unexpectedly." }, 500);
  }
});
