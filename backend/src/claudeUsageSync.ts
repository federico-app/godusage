import type { Queryable } from "./db";
import { badRequest, isRecord } from "./http";

/**
 * Claude usage sync: teammates who use one Claude account share its usage readings, so only one Mac
 * per account calls Anthropic's usage endpoint (which rate-limits per account) about every 15 minutes.
 *
 * Each Mac asks POST /v1/claude-usage/sync before it would call Anthropic, and reports what that call
 * returned. The server answers `use` (a fresh reading is here), `wait` (another Mac is fetching, or the
 * account is rate-limited), or `fetch` (this Mac fetches now and holds a 2-minute lease meanwhile).
 * Readings are shared only with the requester's own Macs and with users who share a team with them.
 * Each account is decided under one advisory lock, so of many simultaneous callers exactly one fetches.
 */

export const SYNC_BODY_MAX_BYTES = 16 * 1024;
/** A reading this old (15 minutes, less 30 seconds of slack for the Macs' timers) is fetched again. */
export const FRESH_MS = 15 * 60_000 - 30_000;
/** How long a Mac told to fetch holds the account before another one may. */
export const FETCH_LEASE_MS = 120_000;
/** How long peers wait after a Mac's fetch failed (not a 429), so they don't all retry at once. */
export const FAILED_BACKOFF_MS = 60_000;
/** A rate limit without Retry-After blocks for 5 minutes (stretched by repeated 429s). */
export const DEFAULT_RETRY_AFTER_S = 300;
/**
 * One report's Retry-After counts up to an hour (Anthropic's longest seen), so one Mac can block its
 * teammates for at most 2 hours (the 2× stretch) however long a wait it reports.
 */
export const MAX_RETRY_AFTER_S = 3600;
/** A block lasts at least a minute, so a Retry-After of 0 doesn't send every peer to fetch at once. */
export const MIN_BLOCK_MS = 60_000;
/** How old a reported reading may say it is (the app retries a pending report for up to 10 minutes). */
export const MAX_REPORT_AGE_S = 600;
/** The reset-grant status is checked again once it is an hour old. */
export const GRANTS_STALE_MS = 3_600_000;
/** Rows no Mac updated for 8 days are deleted. */
export const ROW_TTL_MS = 8 * 86_400_000;

const ACCOUNT = /^[a-f0-9]{64}$/;
/**
 * Window keys: Anthropic's plain windows (`five_hour`, `seven_day`, `seven_day_opus`, …) and the
 * per-model weekly windows (`weekly_scoped:<Model>`). Add a pattern here for a new kind of window.
 */
const WINDOW_KEYS = [/^[a-z0-9_]{1,40}$/, /^weekly_scoped:[A-Za-z0-9 ._-]{1,40}$/];
const MAX_WINDOWS = 8;
const MAX_GRANTS = 20;
const MAX_CLEARS = 8;
const MAX_CENTS = 1e9;
const HOUR = 3_600_000;
const DAY = 86_400_000;

export type SyncIntent = "auto" | "manual" | "afterClaim";
export type SyncAction = "use" | "wait" | "fetch";

export interface UsageReading {
  schema: 1;
  windows: { key: string; percent: number; resetsAt: string | null }[];
  extraUsage: { usedCents: number; monthlyLimitCents: number | null } | null;
}

/** Anthropic's reset-grant block (`cedar_ember`), as the Mac reads it: only these keys are kept. */
export interface GrantStatus {
  eligible: boolean;
  grants: { id: string; resets_left: number; ends_at: string | null; clears: string[] }[];
  next_grant_id: string | null;
}

export interface SyncReport {
  outcome: "ok" | "rateLimited" | "failed";
  reading: UsageReading | null;
  /** Undefined when the Mac didn't check grants; null when it did and the account isn't in the program. */
  grants: GrantStatus | null | undefined;
  retryAfterSeconds: number | null;
  /** How long before the request the reading was taken (0 when not sent). */
  ageSeconds: number;
}

export interface SyncRequest {
  deviceID: string;
  account: string;
  intent: SyncIntent;
  report: SyncReport | null;
}

export interface SyncResponse {
  serverNow: string;
  action: SyncAction;
  reading: UsageReading | null;
  observedAt: string | null;
  grants: GrantStatus | null;
  grantsCheckedAt: string | null;
  blockedUntil: string | null;
  retryAt: string | null;
  checkGrants: boolean;
}

/** Validates a sync request body (device id checked by the route). Throws 400 on anything malformed. */
export function parseSyncRequest(body: Record<string, unknown>, deviceID: string, now: Date): SyncRequest {
  if (typeof body.account !== "string" || !ACCOUNT.test(body.account)) throw badRequest("account must be 64 lowercase hex characters.");
  const intent = body.intent;
  if (intent !== "auto" && intent !== "manual" && intent !== "afterClaim") throw badRequest("intent must be auto, manual, or afterClaim.");
  const report = body.report === undefined || body.report === null ? null : parseReport(body.report, now);
  return { deviceID, account: body.account, intent, report };
}

function parseReport(value: unknown, now: Date): SyncReport {
  if (!isRecord(value)) throw badRequest("report must be an object or null.");
  const outcome = value.outcome;
  if (outcome !== "ok" && outcome !== "rateLimited" && outcome !== "failed") throw badRequest("report.outcome must be ok, rateLimited, or failed.");
  const reading = value.reading === undefined || value.reading === null ? null : parseReading(value.reading, now);
  if (outcome === "ok" && reading === null) throw badRequest("An ok report needs a reading.");
  let grants: GrantStatus | null | undefined;
  if (value.grants !== undefined && value.grants !== null) {
    if (!isRecord(value.grants) || typeof value.grants.checked !== "boolean") throw badRequest("report.grants must be { checked, status }.");
    if (value.grants.checked) grants = value.grants.status === undefined || value.grants.status === null ? null : parseGrantStatus(value.grants.status, now);
  }
  const retry = value.retryAfterSeconds;
  if (retry !== undefined && retry !== null && !(typeof retry === "number" && Number.isFinite(retry) && retry >= 0 && retry <= 86_400)) {
    throw badRequest("report.retryAfterSeconds must be 0–86400 or null.");
  }
  const age = value.ageSeconds ?? 0;
  if (!(typeof age === "number" && Number.isFinite(age) && age >= 0 && age <= MAX_REPORT_AGE_S)) {
    throw badRequest(`report.ageSeconds must be 0–${MAX_REPORT_AGE_S}.`);
  }
  return { outcome, reading, grants, retryAfterSeconds: typeof retry === "number" ? retry : null, ageSeconds: age };
}

function parseReading(value: unknown, now: Date): UsageReading {
  if (!isRecord(value) || value.schema !== 1) throw badRequest("reading.schema must be 1.");
  if (!Array.isArray(value.windows) || value.windows.length > MAX_WINDOWS) throw badRequest(`reading.windows must be a list of at most ${MAX_WINDOWS}.`);
  const seen = new Set<string>();
  const windows = value.windows.map((window) => {
    if (!isRecord(window)) throw badRequest("Each window must be an object.");
    const { key, percent, resetsAt } = window;
    if (typeof key !== "string" || !WINDOW_KEYS.some((pattern) => pattern.test(key))) throw badRequest("Unknown window key.");
    if (seen.has(key)) throw badRequest("A window key is repeated.");
    seen.add(key);
    if (typeof percent !== "number" || !Number.isFinite(percent) || percent < 0 || percent > 1000) throw badRequest("Window percent must be 0–1000.");
    let resets: string | null = null;
    if (resetsAt !== undefined && resetsAt !== null) {
      const date = parseDate(resetsAt);
      if (!date || date.getTime() < now.getTime() - HOUR || date.getTime() > now.getTime() + 8 * DAY) {
        throw badRequest("Window resetsAt must be an ISO time from an hour ago to 8 days ahead.");
      }
      resets = date.toISOString();
    }
    return { key, percent, resetsAt: resets };
  });
  let extraUsage: UsageReading["extraUsage"] = null;
  if (value.extraUsage !== undefined && value.extraUsage !== null) {
    const extra = value.extraUsage;
    if (!isRecord(extra) || !isCents(extra.usedCents)) throw badRequest("extraUsage.usedCents must be a whole number of cents.");
    const limit = extra.monthlyLimitCents ?? null;
    if (limit !== null && !isCents(limit)) throw badRequest("extraUsage.monthlyLimitCents must be a whole number of cents or null.");
    extraUsage = { usedCents: extra.usedCents as number, monthlyLimitCents: limit as number | null };
  }
  return { schema: 1, windows, extraUsage };
}

function parseGrantStatus(value: unknown, now: Date): GrantStatus {
  if (!isRecord(value)) throw badRequest("grants.status must be an object or null.");
  if (typeof value.eligible !== "boolean") throw badRequest("grants.status.eligible must be a boolean.");
  const list = value.grants ?? [];
  if (!Array.isArray(list) || list.length > MAX_GRANTS) throw badRequest(`grants.status.grants must be a list of at most ${MAX_GRANTS}.`);
  const grants = list.map((grant) => {
    if (!isRecord(grant) || typeof grant.id !== "string" || grant.id.length === 0 || grant.id.length > 128) throw badRequest("Each grant needs an id of at most 128 characters.");
    const left = grant.resets_left;
    if (typeof left !== "number" || !Number.isFinite(left) || left < 0 || left > 1000) throw badRequest("Grant resets_left must be 0–1000.");
    let endsAt: string | null = null;
    if (grant.ends_at !== undefined && grant.ends_at !== null) {
      const date = parseDate(grant.ends_at);
      if (!date || date.getTime() > now.getTime() + 400 * DAY) throw badRequest("Grant ends_at must be an ISO time at most 400 days ahead.");
      endsAt = date.toISOString();
    }
    const clears = grant.clears ?? [];
    if (!Array.isArray(clears) || clears.length > MAX_CLEARS || !clears.every((item) => typeof item === "string" && item.length <= 40)) {
      throw badRequest(`Grant clears must be at most ${MAX_CLEARS} names of at most 40 characters.`);
    }
    return { id: grant.id, resets_left: left, ends_at: endsAt, clears: clears as string[] };
  });
  const next = value.next_grant_id ?? null;
  if (next !== null && (typeof next !== "string" || next.length > 128)) throw badRequest("grants.status.next_grant_id must be at most 128 characters.");
  return { eligible: value.eligible, grants, next_grant_id: next as string | null };
}

function isCents(value: unknown): boolean {
  return typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= MAX_CENTS;
}

function parseDate(value: unknown): Date | null {
  if (typeof value !== "string" || !/^\d{4}-\d{2}-\d{2}T/.test(value)) return null;
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? null : date;
}

interface SyncRow {
  user_id: string;
  device_id: string;
  reading: UsageReading | null;
  observed_at: string | null;
  grants: GrantStatus | null;
  grants_checked_at: string | null;
  lease_until: string | null;
  blocked_until: string | null;
  /** When the block was set; an ok reading clears only blocks set before it was taken. */
  blocked_at: string | null;
  consecutive_429: number;
}

const ms = (iso: string | null) => (iso === null ? Number.NaN : Date.parse(iso));

/** Applies the request's report and decides what the Mac does next. Runs in one transaction per call. */
export async function syncClaudeUsage(tx: Queryable, userID: string, request: SyncRequest, now: Date): Promise<SyncResponse> {
  const { account, deviceID, intent, report } = request;
  const t = now.getTime();
  const iso = (at: number) => new Date(at).toISOString();
  await tx.run("SELECT pg_advisory_xact_lock(hashtext('claude-sync:' || $1))", [account]);
  // Rows no Mac touched for 8 days go. Rows another call holds are skipped (a later call takes them),
  // so two calls never wait on each other here.
  await tx.run(
    `DELETE FROM claude_usage_sync WHERE (account_key, user_id, device_id) IN (
       SELECT account_key, user_id, device_id FROM claude_usage_sync WHERE updated_at < $1 FOR UPDATE SKIP LOCKED)`,
    [iso(t - ROW_TTL_MS)],
  );

  // Peers: the requester's own Macs and those of anyone sharing a team with them (membership alone
  // counts, whatever accounts they left out of the team). Other users' rows stay invisible.
  const peers = await tx.query<SyncRow>(
    `SELECT user_id, device_id, reading, observed_at, grants, grants_checked_at, lease_until, blocked_until, blocked_at, consecutive_429
     FROM claude_usage_sync
     WHERE account_key = $1 AND (user_id = $2 OR user_id IN (
       SELECT o.user_id FROM team_members m JOIN team_members o ON o.team_id = m.team_id WHERE m.user_id = $2))`,
    [account, userID],
  );
  const isOwn = (row: SyncRow) => row.user_id === userID && row.device_id === deviceID;
  let own = peers.find(isOwn);
  if (!own) {
    own = { user_id: userID, device_id: deviceID, reading: null, observed_at: null, grants: null, grants_checked_at: null, lease_until: null, blocked_until: null, blocked_at: null, consecutive_429: 0 };
    peers.push(own);
  }

  if (report) {
    if (report.grants !== undefined) {
      own.grants = report.grants;
      own.grants_checked_at = iso(t);
    }
    if (report.outcome === "ok") {
      // A report the app retried late carries its age, so it neither poses as newer than it is nor
      // clears a block another Mac's 429 set after the reading was taken.
      const observed = t - report.ageSeconds * 1000;
      if (own.observed_at === null || ms(own.observed_at) <= observed) {
        own.reading = report.reading;
        own.observed_at = iso(observed);
      }
      own.lease_until = null;
      const cleared = peers.filter((row) => row.blocked_at === null || ms(row.blocked_at) < observed);
      for (const row of cleared) {
        row.blocked_until = null;
        row.blocked_at = null;
        row.consecutive_429 = 0;
      }
      await tx.run(
        `UPDATE claude_usage_sync SET blocked_until = NULL, blocked_at = NULL, consecutive_429 = 0
         WHERE account_key = $1 AND (blocked_until IS NOT NULL OR consecutive_429 <> 0)
         AND (user_id, device_id) IN (SELECT r.user_id, r.device_id FROM jsonb_to_recordset($2::jsonb) AS r(user_id text, device_id text))`,
        [account, JSON.stringify(cleared.map((row) => ({ user_id: row.user_id, device_id: row.device_id })))],
      );
    } else if (report.outcome === "rateLimited") {
      const count = Math.max(...peers.map((row) => row.consecutive_429)) + 1;
      const stretch = Math.min(2, 1 + 0.5 * (count - 1));
      const retryAfter = Math.min(MAX_RETRY_AFTER_S, report.retryAfterSeconds ?? DEFAULT_RETRY_AFTER_S);
      own.blocked_until = iso(t + Math.max(MIN_BLOCK_MS, retryAfter * 1000 * stretch));
      own.blocked_at = iso(t);
      own.consecutive_429 = count;
      own.lease_until = null;
    } else {
      own.lease_until = iso(t + FAILED_BACKOFF_MS);
    }
  }

  const newest = (rows: SyncRow[], field: "observed_at" | "grants_checked_at") =>
    rows.filter((row) => row[field] !== null).sort((a, b) => ms(b[field]) - ms(a[field]))[0] ?? null;
  const best = newest(peers.filter((row) => row.reading !== null), "observed_at");
  const grantsBest = newest(peers, "grants_checked_at");
  const latest = (values: (string | null)[]) => {
    const future = values.map(ms).filter((at) => at > t);
    return future.length === 0 ? null : Math.max(...future);
  };
  const block = latest(peers.map((row) => row.blocked_until));
  const lease = latest(peers.filter((row) => !isOwn(row)).map((row) => row.lease_until));
  const fresh =
    best !== null &&
    t - ms(best.observed_at) < FRESH_MS &&
    // A window that resets between the reading and now makes it stale. One already past its reset when
    // read (Anthropic can lag) doesn't, or every Mac would fetch until the next reading.
    !best.reading!.windows.some((window) => window.resetsAt !== null && ms(window.resetsAt) > ms(best.observed_at) && ms(window.resetsAt) <= t);

  let action: SyncAction;
  let retryAt: number | null = null;
  let checkGrants = false;
  if (block !== null) {
    action = "wait";
    retryAt = block;
  } else if (report?.outcome === "ok") {
    action = "use";
  } else if (fresh && (intent === "auto" || report?.outcome === "failed")) {
    action = "use";
  } else if (report?.outcome === "failed") {
    // The Mac just failed to fetch: it backs off like everyone else instead of fetching again at once.
    action = "wait";
    retryAt = Math.max(ms(own.lease_until), lease ?? 0);
  } else if (lease !== null && intent === "auto") {
    action = "wait";
    retryAt = lease;
  } else {
    action = "fetch";
    own.lease_until = iso(t + FETCH_LEASE_MS);
    checkGrants = intent === "afterClaim" || grantsBest === null || t - ms(grantsBest.grants_checked_at) >= GRANTS_STALE_MS;
  }

  await tx.run(
    `INSERT INTO claude_usage_sync (account_key, user_id, device_id, reading, observed_at, grants, grants_checked_at, lease_until, blocked_until, blocked_at, consecutive_429, updated_at)
     VALUES ($1, $2, $3, $4::jsonb, $5, $6::jsonb, $7, $8, $9, $10, $11, $12)
     ON CONFLICT (account_key, user_id, device_id) DO UPDATE SET
       reading = excluded.reading, observed_at = excluded.observed_at, grants = excluded.grants, grants_checked_at = excluded.grants_checked_at,
       lease_until = excluded.lease_until, blocked_until = excluded.blocked_until, blocked_at = excluded.blocked_at, consecutive_429 = excluded.consecutive_429, updated_at = excluded.updated_at`,
    [
      account,
      userID,
      deviceID,
      own.reading === null ? null : JSON.stringify(own.reading),
      own.observed_at,
      // JSON null (not SQL NULL) once checked: "checked, not in the program".
      own.grants_checked_at === null ? null : JSON.stringify(own.grants),
      own.grants_checked_at,
      own.lease_until,
      own.blocked_until,
      own.blocked_at,
      own.consecutive_429,
      iso(t),
    ],
  );

  return {
    serverNow: iso(t),
    action,
    reading: best?.reading ?? null,
    observedAt: best?.observed_at ?? null,
    grants: grantsBest?.grants ?? null,
    grantsCheckedAt: grantsBest?.grants_checked_at ?? null,
    blockedUntil: block === null ? null : iso(block),
    retryAt: retryAt === null ? null : iso(retryAt),
    checkGrants,
  };
}
