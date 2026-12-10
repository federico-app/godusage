import type { Handler } from "../context";
import { badRequest, json, noContent, notFound, readJSONObject } from "../http";
import { recordPulse } from "../momentum";
import { storeDetectedPlans } from "../planDetection";
import { storeQuotaWindows } from "../quota";
import { requireUser } from "../session";
import type { Env } from "../context";
import type { Queryable } from "../db";
import { userTeamIDs } from "../teamCache";
import { parseUsageUpload, type AccountExclusion, type UsageUpload } from "../usagePayload";

const DEVICE_ID_PATTERN = /^[A-Za-z0-9-]{8,64}$/;

export function requireDeviceID(value: string | undefined): string {
  if (!value || !DEVICE_ID_PATTERN.test(value)) throw badRequest("Invalid device id.");
  return value;
}

/**
 * PUT /v1/devices/:deviceID/usage — replaces this device's days from the upload's window start on,
 * atomically, and keeps its older days, so the server holds the full history.
 */
export const putDeviceUsage: Handler = async ({ request, env, params, deps }) => {
  const user = await requireUser(request, env.db);
  const deviceID = requireDeviceID(params.deviceID);
  const now = deps.now();
  const upload = parseUsageUpload(await readJSONObject(request), now);
  await storeDeviceUsage(env, user.id, deviceID, upload, now);
  // `partialUploads` tells the app it may send partial uploads (older servers would drop the days a
  // partial upload leaves out).
  return json({ deviceID, days: upload.days.length, models: upload.models.length, updatedAt: now.toISOString(), partialUploads: true });
};

/**
 * Writes one upload in one transaction and returns the rows it changed. Only rows that changed are
 * written: rows the upload no longer has are deleted, and the rest are upserted, skipping any that are
 * identical (most of an upload repeats the last one; only today moves). All rows go in through
 * `jsonb_to_recordset`, so the upload is a fixed handful of statements however many days and models
 * it carries. A full upload replaces its window; a partial one only the provider-days it carries.
 * When stored usage changed, the user's teams' cached stats count as stale.
 */
export async function storeDeviceUsage(env: Pick<Env, "db" | "cache">, userID: string, deviceID: string, upload: UsageUpload, now: Date): Promise<number> {
  const NONE = "9999-12-31";
  const sentDays = upload.days.map((row) => row.day).sort();
  // Full: days from the window start on. Partial: only the provider-days sent (none for day rows,
  // since every provider-day sent is upserted). "9999-12-31" matches no stored day.
  const dayFrom = upload.replaceFrom ?? NONE;
  const modelFrom = upload.partial ? (sentDays[0] ?? NONE) : dayFrom;
  const modelTo = upload.partial ? (sentDays[sentDays.length - 1] ?? NONE) : NONE;
  const dayRows = JSON.stringify(
    upload.days.map((row) => ({ provider: row.provider, day: row.day, scope: row.scope, tokens: row.tokens, cost_usd: row.costUSD, account_key: row.accountKey, slot: row.slot })),
  );
  const modelRows = JSON.stringify(
    upload.models.map((row) => ({
      provider: row.provider,
      day: row.day,
      model: row.model,
      scope: row.scope,
      tokens: row.tokens,
      cost_usd: row.costUSD,
      account_key: row.accountKey,
      slot: row.slot,
    })),
  );

  const { written, usageChanged, plansChanged, exclusionsChanged } = await env.db.transaction(async (tx) => {
    // Before anything is stored: how much the Mac's today grew. A device's first upload is skipped.
    const known = await tx.first("SELECT 1 AS known FROM devices WHERE user_id = $1 AND id = $2", [userID, deviceID]);
    if (known) await recordPulse(tx, userID, deviceID, upload.days, upload.localDay, now);
    const device = await tx.run(
      `INSERT INTO devices (user_id, id, name, updated_at, app_version) VALUES ($1, $2, $3, $4, $5)
       ON CONFLICT (user_id, id) DO UPDATE SET name = excluded.name, updated_at = excluded.updated_at, app_version = excluded.app_version`,
      [userID, deviceID, upload.deviceName, now.toISOString(), upload.appVersion],
    );
    const usage = [
      await tx.run(
        `DELETE FROM usage_days u WHERE u.user_id = $1 AND u.device_id = $2 AND u.day >= $3
         AND NOT EXISTS (SELECT 1 FROM jsonb_to_recordset($4::jsonb) AS r(provider text, slot text, day text) WHERE r.provider = u.provider AND r.slot = u.slot AND r.day = u.day)`,
        [userID, deviceID, dayFrom, dayRows],
      ),
      await tx.run(
        `DELETE FROM usage_model_days u WHERE u.user_id = $1 AND u.device_id = $2 AND u.day BETWEEN $3 AND $4
         AND (NOT $5::boolean OR EXISTS (SELECT 1 FROM jsonb_to_recordset($6::jsonb) AS r(provider text, slot text, day text)
                                         WHERE r.provider = u.provider AND r.slot = u.slot AND r.day = u.day))
         AND NOT EXISTS (SELECT 1 FROM jsonb_to_recordset($7::jsonb) AS r(provider text, slot text, day text, model text)
                         WHERE r.provider = u.provider AND r.slot = u.slot AND r.day = u.day AND r.model = u.model)`,
        [userID, deviceID, modelFrom, modelTo, upload.partial, dayRows, modelRows],
      ),
      await tx.run(
        `INSERT INTO usage_days (user_id, device_id, provider, slot, day, scope, tokens, cost_usd, account_key)
         SELECT $1, $2, r.provider, r.slot, r.day, r.scope, r.tokens, r.cost_usd, r.account_key
         FROM jsonb_to_recordset($3::jsonb) AS r(provider text, slot text, day text, scope text, tokens bigint, cost_usd double precision, account_key text)
         ON CONFLICT (user_id, device_id, provider, slot, day) DO UPDATE SET
           scope = excluded.scope, tokens = excluded.tokens, cost_usd = excluded.cost_usd, account_key = excluded.account_key
         WHERE (usage_days.scope, usage_days.tokens, usage_days.cost_usd, usage_days.account_key)
           IS DISTINCT FROM (excluded.scope, excluded.tokens, excluded.cost_usd, excluded.account_key)`,
        [userID, deviceID, dayRows],
      ),
      await tx.run(
        `INSERT INTO usage_model_days (user_id, device_id, provider, slot, day, model, scope, tokens, cost_usd, account_key)
         SELECT $1, $2, r.provider, r.slot, r.day, r.model, r.scope, r.tokens, r.cost_usd, r.account_key
         FROM jsonb_to_recordset($3::jsonb) AS r(provider text, slot text, day text, model text, scope text, tokens bigint, cost_usd double precision, account_key text)
         ON CONFLICT (user_id, device_id, provider, slot, day, model) DO UPDATE SET
           scope = excluded.scope, tokens = excluded.tokens, cost_usd = excluded.cost_usd, account_key = excluded.account_key
         WHERE (usage_model_days.scope, usage_model_days.tokens, usage_model_days.cost_usd, usage_model_days.account_key)
           IS DISTINCT FROM (excluded.scope, excluded.tokens, excluded.cost_usd, excluded.account_key)`,
        [userID, deviceID, modelRows],
      ),
    ];
    usage.push(await storeAccountLabels(tx, userID, deviceID, upload));
    const keys = await syncAccountKeys(tx, userID, dayRows);
    const plans = upload.detectedPlans === null ? 0 : await storeDetectedPlans(tx, userID, deviceID, upload.detectedPlans, now, upload.localDay);
    const quota = upload.quotaWindows === null ? 0 : await storeQuotaWindows(tx, userID, deviceID, upload.quotaWindows, now);
    // The working hours of Live Pace are in the member's time zone, so a new one moves their pace at once.
    const zone = upload.timeZone === null
      ? 0
      : await tx.run("UPDATE users SET time_zone = $2 WHERE id = $1 AND time_zone IS DISTINCT FROM $2", [userID, upload.timeZone]);
    const exclusions = upload.excludedAccounts === null ? 0 : await storeExclusions(tx, userID, deviceID, upload.excludedAccounts);
    const changed = usage.reduce((total, count) => total + count, 0);
    return {
      written: device + changed + keys + plans + quota + zone + exclusions,
      usageChanged: changed > 0,
      plansChanged: plans + quota + zone > 0,
      exclusionsChanged: exclusions > 0,
    };
  });
  if (usageChanged || plansChanged || exclusionsChanged) {
    const teamIDs = await userTeamIDs(env.db, userID);
    // A member leaving an account out (or back in) is a setting, so it shows at once, like plans.
    if (exclusionsChanged) await env.cache.forgetTeams(teamIDs);
    else if (usageChanged) await env.cache.bumpTeams(teamIDs);
    // A new detected plan flags the owner's Plans report at once; new quota readings show there too.
    if (plansChanged && !exclusionsChanged) await env.cache.forgetTeams(teamIDs, "plans|");
  }
  return written;
}

/**
 * Stores the upload's split-account labels. A full upload replaces the Mac's labels (an account it no
 * longer sends, or sends without a label, loses its label); a partial upload only adds or changes the
 * ones it carries. Returns the rows it changed.
 */
export async function storeAccountLabels(tx: Queryable, userID: string, deviceID: string, upload: UsageUpload): Promise<number> {
  const rows = JSON.stringify(upload.labels);
  const removed = upload.partial
    ? 0
    : await tx.run(
        `DELETE FROM account_labels l WHERE l.user_id = $1 AND l.device_id = $2
         AND NOT EXISTS (SELECT 1 FROM jsonb_to_recordset($3::jsonb) AS r(provider text, slot text) WHERE r.provider = l.provider AND r.slot = l.slot)`,
        [userID, deviceID, rows],
      );
  const added = upload.labels.length === 0
    ? 0
    : await tx.run(
        `INSERT INTO account_labels (user_id, device_id, provider, slot, label)
         SELECT $1, $2, r.provider, r.slot, r.label FROM jsonb_to_recordset($3::jsonb) AS r(provider text, slot text, label text)
         ON CONFLICT (user_id, device_id, provider, slot) DO UPDATE SET label = excluded.label
         WHERE account_labels.label IS DISTINCT FROM excluded.label`,
        [userID, deviceID, rows],
      );
  return removed + added;
}

/**
 * Keeps `account_keys` in step with the user's stored usage: adds the upload's fingerprints and drops
 * any that no stored day carries any more. `dayRows` is an upload's JSON day rows, or "[]". Returns
 * the rows it changed.
 */
export async function syncAccountKeys(tx: Queryable, userID: string, dayRows: string): Promise<number> {
  const added = await tx.run(
    `INSERT INTO account_keys (user_id, account_key, provider)
     SELECT DISTINCT $1, r.account_key, r.provider FROM jsonb_to_recordset($2::jsonb) AS r(provider text, account_key text)
     WHERE r.account_key IS NOT NULL
     ON CONFLICT DO NOTHING`,
    [userID, dayRows],
  );
  const removed = await tx.run(
    `DELETE FROM account_keys k WHERE k.user_id = $1 AND NOT EXISTS (
       SELECT 1 FROM usage_days u WHERE u.account_key = k.account_key AND u.user_id = $1 AND u.provider = k.provider)`,
    [userID],
  );
  return added + removed;
}

/**
 * Replaces this Mac's account exclusions with the upload's. Teams the user isn't in are skipped, so
 * a stale team id never fails an upload. Returns the rows it changed.
 */
export async function storeExclusions(tx: Queryable, userID: string, deviceID: string, exclusions: AccountExclusion[]): Promise<number> {
  const rows = JSON.stringify(exclusions.map((row) => ({ team_id: row.teamID, provider: row.provider, account_key: row.accountKey })));
  const removed = await tx.run(
    `DELETE FROM account_exclusions x WHERE x.user_id = $1 AND x.device_id = $2
     AND NOT EXISTS (SELECT 1 FROM jsonb_to_recordset($3::jsonb) AS r(team_id text, provider text, account_key text)
                     WHERE r.team_id = x.team_id AND r.provider = x.provider AND r.account_key = x.account_key)`,
    [userID, deviceID, rows],
  );
  const added = await tx.run(
    `INSERT INTO account_exclusions (user_id, device_id, team_id, provider, account_key)
     SELECT $1, $2, r.team_id, r.provider, r.account_key
     FROM jsonb_to_recordset($3::jsonb) AS r(team_id text, provider text, account_key text)
     JOIN team_members m ON m.team_id = r.team_id AND m.user_id = $1
     ON CONFLICT (user_id, device_id, team_id, account_key) DO UPDATE SET provider = excluded.provider
     WHERE account_exclusions.provider IS DISTINCT FROM excluded.provider`,
    [userID, deviceID, rows],
  );
  return removed + added;
}

/**
 * DELETE /v1/devices/:deviceID — removes this Mac, its usage and account labels (which cascade), and its
 * Claude usage sync rows (the user signed out on it). 404 when the server has none of them.
 */
export const deleteDevice: Handler = async ({ request, env, params }) => {
  const user = await requireUser(request, env.db);
  const deviceID = requireDeviceID(params.deviceID);
  const removed = await env.db.transaction(async (tx) => {
    const count = await tx.run("DELETE FROM devices WHERE user_id = $1 AND id = $2", [user.id, deviceID]);
    const synced = await tx.run("DELETE FROM claude_usage_sync WHERE user_id = $1 AND device_id = $2", [user.id, deviceID]);
    await syncAccountKeys(tx, user.id, "[]");
    return count + synced;
  });
  if (removed === 0) throw notFound("Device not found.");
  // The Mac's usage leaves the boards at once (signing out of it is rare).
  await env.cache.forgetTeams(await userTeamIDs(env.db, user.id));
  return noContent();
};

/** GET /v1/devices — the user's Macs that have shared usage. */
export const listDevices: Handler = async ({ request, env }) => {
  const user = await requireUser(request, env.db);
  const rows = await env.db.query<{ id: string; name: string; updated_at: string }>(
    "SELECT id, name, updated_at FROM devices WHERE user_id = $1 ORDER BY updated_at DESC",
    [user.id],
  );
  return json({ devices: rows.map((row) => ({ id: row.id, name: row.name, updatedAt: row.updated_at })) });
};
