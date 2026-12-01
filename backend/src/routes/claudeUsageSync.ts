import { parseSyncRequest, SYNC_BODY_MAX_BYTES, syncClaudeUsage } from "../claudeUsageSync";
import type { Handler } from "../context";
import { forbidden, json, readJSONObject } from "../http";
import { requireSession } from "../session";
import { requireDeviceID } from "./usage";

/**
 * POST /v1/claude-usage/sync — a Mac asks whether to call Anthropic for its Claude account's usage, and
 * reports what its last call returned. See `claudeUsageSync.ts`. Macs only: a paired iPhone or iPad
 * gets 403.
 */
export const syncClaudeUsageRoute: Handler = async ({ request, env, deps }) => {
  const { user, pairedDevice } = await requireSession(request, env.db);
  if (pairedDevice !== null) throw forbidden("Only a Mac signed in to GodUsage reads Claude usage.");
  const body = await readJSONObject(request, SYNC_BODY_MAX_BYTES);
  const now = deps.now();
  const sync = parseSyncRequest(body, requireDeviceID(typeof body.deviceID === "string" ? body.deviceID : undefined), now);
  return json(await env.db.transaction((tx) => syncClaudeUsage(tx, user.id, sync, now)));
};
