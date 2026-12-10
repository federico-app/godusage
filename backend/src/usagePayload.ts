import { badRequest, isRecord, requireName } from "./http";
import { parseQuotaWindows, type QuotaWindowInput } from "./quota";
import { parseTimeZone } from "./schedules";

export const USAGE_SCHEMA = "godusage.team-usage.v1";
/** Uploads carry the app's 30-day window; a little slack covers time zones and clock skew. */
export const UPLOAD_WINDOW_DAYS = 40;
const MAX_PROVIDERS = 40;
const MAX_MODELS_PER_DAY = 100;
const MAX_TOKENS = 1e13;
const MAX_COST_USD = 1e6;

export type Scope = "device" | "account";

export interface DayRow {
  provider: string;
  day: string;
  scope: Scope;
  /** The account's anonymous fingerprint, for account-scope rows whose app sent one. */
  accountKey: string | null;
  /**
   * '' for a provider's folded accounts; an account's fingerprint when the Mac sent it on its own
   * (`split`), because the member leaves it out of a team.
   */
  slot: string;
  tokens: number;
  costUSD: number | null;
}

export interface ModelRow extends DayRow {
  model: string;
}

export interface UsageUpload {
  deviceName: string;
  /** The GodUsage version that sent the upload; null from apps before 1.0.8. */
  appVersion: string | null;
  /**
   * The first day this upload speaks for. The device's stored days from here on are replaced; older
   * days are kept, so history outlives the app's 30-day window. Null when the upload covers no days,
   * and for a partial upload.
   */
  replaceFrom: string | null;
  /**
   * A partial upload carries only the provider-days that changed since the Mac's last upload; each one
   * it carries is replaced whole (models included), and every other stored day is kept. It saves the
   * reads of replacing the whole window when only today moved.
   */
  partial: boolean;
  days: DayRow[];
  models: ModelRow[];
  /**
   * The address each split account shows on the Mac (e.g. "dev@example.com (Dev)"), for the split
   * entries that sent one. A full upload replaces the Mac's stored labels; a partial one only adds or
   * changes the ones it carries.
   */
  labels: AccountLabel[];
  /**
   * The plan GodUsage detected per provider on this Mac (e.g. "Max 20x"). Null from apps that don't
   * send it: the stored detections are then left as they are.
   */
  detectedPlans: { provider: string; plan: string }[] | null;
  /**
   * How much of each account's quota windows this Mac saw used (see quota.ts). Null from apps that
   * don't send them: the stored windows are then left as they are.
   */
  quotaWindows: QuotaWindowInput[] | null;
  /** The Mac's IANA time zone, for Live Pace's working hours (see schedules.ts). Null when not sent or unknown. */
  timeZone: string | null;
  /**
   * Which split accounts this Mac leaves out of which team. Null from apps that don't send it: the
   * stored exclusions are then left as they are.
   */
  excludedAccounts: AccountExclusion[] | null;
  /** The Mac's calendar day when it sent the upload; the UTC day when it didn't say. */
  localDay: string;
}

export interface AccountLabel {
  provider: string;
  /** The split account's fingerprint (its `slot`). */
  slot: string;
  label: string;
}

export interface AccountExclusion {
  teamID: string;
  provider: string;
  accountKey: string;
}

const MAX_EXCLUSIONS = 400;
export const MAX_LABEL_LENGTH = 200;
const TEAM_ID_PATTERN = /^[A-Za-z0-9_-]{1,64}$/;
const DAY_PATTERN = /^\d{4}-\d{2}-\d{2}$/;
const PROVIDER_PATTERN = /^[a-z0-9][a-z0-9-]{0,39}$/;
const ACCOUNT_KEY_PATTERN = /^[a-f0-9]{32,64}$/;

export function dayKey(date: Date): string {
  return date.toISOString().slice(0, 10);
}

export function addDays(day: string, delta: number): string {
  const date = new Date(`${day}T00:00:00Z`);
  date.setUTCDate(date.getUTCDate() + delta);
  return dayKey(date);
}

export function isValidDay(value: unknown): value is string {
  if (typeof value !== "string" || !DAY_PATTERN.test(value)) return false;
  // A month past 12 is an invalid Date, which can't be formatted.
  const date = new Date(`${value}T00:00:00Z`);
  return !Number.isNaN(date.getTime()) && dayKey(date) === value;
}

const APP_VERSION_PATTERN = /^[0-9A-Za-z.+-]{1,32}$/;

/**
 * Validates one device's upload (the system boundary for usage data) and flattens it into rows.
 * Shape: { schema, deviceName, appVersion?, timeZone?, windowStart?, partial?, localDay?, detectedPlans?: [{ provider, plan }],
 *   quotaWindows?: [{ provider, kind?, account, endsAt, periodHours, percent, observedAt, days?, perDevice? }],
 *   excludedAccounts?: [{ team, provider, account }],
 *   providers: [{ provider, scope, account?, split?, label?, days: [{ date, tokens, costUSD, models? }] }] }
 *
 * A provider comes once with its folded accounts, plus once per `split` account: one account sent on
 * its own (named by `account`), so a team it is left out of can drop it and teammates can see its
 * spend apart under its `label`.
 */
export function parseUsageUpload(body: Record<string, unknown>, now: Date): UsageUpload {
  if (body.schema !== USAGE_SCHEMA) throw badRequest(`schema must be "${USAGE_SCHEMA}". Update GodUsage.`);
  const deviceName = requireName(body.deviceName, "deviceName", 80);
  let appVersion: string | null = null;
  if (body.appVersion !== undefined) {
    if (typeof body.appVersion !== "string" || !APP_VERSION_PATTERN.test(body.appVersion)) {
      throw badRequest("appVersion must be a short version string like 1.0.8.");
    }
    appVersion = body.appVersion;
  }
  if (!Array.isArray(body.providers)) throw badRequest("providers must be an array.");
  if (body.providers.length > MAX_PROVIDERS) throw badRequest(`At most ${MAX_PROVIDERS} providers per upload.`);

  const today = dayKey(now);
  const earliest = addDays(today, -UPLOAD_WINDOW_DAYS);
  const latest = addDays(today, 1);
  let windowStart: string | null = null;
  if (body.windowStart !== undefined) {
    if (!isValidDay(body.windowStart) || body.windowStart < earliest || body.windowStart > latest) {
      throw badRequest("windowStart must be a recent YYYY-MM-DD date.");
    }
    windowStart = body.windowStart;
  }

  if (body.partial !== undefined && typeof body.partial !== "boolean") throw badRequest("partial must be true or false.");
  const partial = body.partial === true;
  if (partial && windowStart !== null) throw badRequest("A partial upload has no windowStart.");

  const seenProviders = new Set<string>();
  const days: DayRow[] = [];
  const models: ModelRow[] = [];
  const labels: AccountLabel[] = [];

  for (const entry of body.providers) {
    if (!isRecord(entry)) throw badRequest("Each provider entry must be an object.");
    const provider = entry.provider;
    if (typeof provider !== "string" || !PROVIDER_PATTERN.test(provider)) throw badRequest("Invalid provider id.");
    if (entry.scope !== "device" && entry.scope !== "account") throw badRequest(`Invalid scope for ${provider}.`);
    const scope: Scope = entry.scope;
    if (entry.split !== undefined && typeof entry.split !== "boolean") throw badRequest(`split must be true or false (${provider}).`);
    const split = entry.split === true;
    let account: string | null = null;
    if (entry.account !== undefined && entry.account !== null) {
      if (scope !== "account" && !split) throw badRequest(`account is only allowed on account-scope or split usage (${provider}).`);
      if (typeof entry.account !== "string" || !ACCOUNT_KEY_PATTERN.test(entry.account)) {
        throw badRequest(`Invalid account for ${provider}.`);
      }
      account = entry.account;
    }
    if (split && account === null) throw badRequest(`A split entry needs its account (${provider}).`);
    const slot = split ? account! : "";
    const label = parseLabel(entry.label, provider);
    if (label !== null) {
      if (!split) throw badRequest(`label is only allowed on split usage (${provider}).`);
      labels.push({ provider, slot, label });
    }
    // Only account-scope fingerprints name an account across Macs (and find shared accounts).
    const accountKey = scope === "account" ? account : null;
    const entryKey = `${provider}\u0000${slot}`;
    if (seenProviders.has(entryKey)) throw badRequest(split ? `Duplicate account for ${provider}.` : `Duplicate provider ${provider}.`);
    seenProviders.add(entryKey);
    if (!Array.isArray(entry.days)) throw badRequest(`days must be an array for ${provider}.`);
    if (entry.days.length > UPLOAD_WINDOW_DAYS + 2) throw badRequest(`Too many days for ${provider}.`);

    const seenDays = new Set<string>();
    for (const dayEntry of entry.days) {
      if (!isRecord(dayEntry)) throw badRequest("Each day must be an object.");
      const day = dayEntry.date;
      if (!isValidDay(day)) throw badRequest(`Invalid date for ${provider}.`);
      if (seenDays.has(day)) throw badRequest(`Duplicate date ${day} for ${provider}.`);
      seenDays.add(day);
      // Days outside the window are dropped, not rejected: the client's window can drift by a day.
      if (day < earliest || day > latest) continue;

      days.push({ provider, day, scope, accountKey, slot, tokens: parseTokens(dayEntry.tokens), costUSD: parseCost(dayEntry.costUSD) });

      const dayModels = dayEntry.models ?? [];
      if (!Array.isArray(dayModels)) throw badRequest(`models must be an array (${provider} ${day}).`);
      if (dayModels.length > MAX_MODELS_PER_DAY) throw badRequest(`Too many models (${provider} ${day}).`);
      const seenModels = new Set<string>();
      for (const modelEntry of dayModels) {
        if (!isRecord(modelEntry)) throw badRequest("Each model must be an object.");
        const model = requireName(modelEntry.model, "model", 120);
        const key = model.toLowerCase();
        if (seenModels.has(key)) throw badRequest(`Duplicate model ${model} (${provider} ${day}).`);
        seenModels.add(key);
        models.push({
          provider,
          day,
          scope,
          accountKey,
          slot,
          model,
          tokens: parseTokens(modelEntry.tokens),
          costUSD: parseCost(modelEntry.costUSD),
        });
      }
    }
  }
  // Without an explicit window (older apps), the earliest day sent marks it.
  const earliestSent = days.reduce<string | null>((min, row) => (min === null || row.day < min ? row.day : min), null);
  const replaceFrom = partial ? null : (windowStart ?? earliestSent);
  let localDay = today;
  if (body.localDay !== undefined) {
    if (!isValidDay(body.localDay) || body.localDay < addDays(today, -1) || body.localDay > latest) {
      throw badRequest("localDay must be today's YYYY-MM-DD date.");
    }
    localDay = body.localDay;
  }
  return {
    deviceName,
    appVersion,
    replaceFrom,
    partial,
    days,
    models,
    labels,
    detectedPlans: parseDetectedPlans(body.detectedPlans),
    quotaWindows: parseQuotaWindows(body.quotaWindows, now),
    timeZone: parseTimeZone(body.timeZone),
    excludedAccounts: parseExcludedAccounts(body.excludedAccounts),
    localDay,
  };
}

/** A split account's label: trimmed, null when absent or empty. */
function parseLabel(value: unknown, provider: string): string | null {
  if (value === undefined || value === null) return null;
  if (typeof value !== "string") throw badRequest(`label must be a string (${provider}).`);
  const label = value.trim();
  if (label.length === 0) return null;
  if ([...label].length > MAX_LABEL_LENGTH) throw badRequest(`label must be at most ${MAX_LABEL_LENGTH} characters (${provider}).`);
  if (/[\u0000-\u001f\u007f-\u009f]/.test(label)) throw badRequest(`label contains invalid characters (${provider}).`);
  return label;
}

function parseDetectedPlans(value: unknown): { provider: string; plan: string }[] | null {
  if (value === undefined) return null;
  if (!Array.isArray(value)) throw badRequest("detectedPlans must be an array.");
  if (value.length > MAX_PROVIDERS) throw badRequest(`At most ${MAX_PROVIDERS} detected plans per upload.`);
  const seen = new Set<string>();
  return value.map((entry) => {
    if (!isRecord(entry)) throw badRequest("Each detected plan must be an object.");
    const provider = entry.provider;
    if (typeof provider !== "string" || !PROVIDER_PATTERN.test(provider)) throw badRequest("Invalid provider id.");
    if (seen.has(provider)) throw badRequest(`Duplicate detected plan for ${provider}.`);
    seen.add(provider);
    return { provider, plan: requireName(entry.plan, "plan", 60) };
  });
}

function parseExcludedAccounts(value: unknown): AccountExclusion[] | null {
  if (value === undefined) return null;
  if (!Array.isArray(value)) throw badRequest("excludedAccounts must be an array.");
  if (value.length > MAX_EXCLUSIONS) throw badRequest(`At most ${MAX_EXCLUSIONS} excluded accounts per upload.`);
  const seen = new Set<string>();
  return value.map((entry) => {
    if (!isRecord(entry)) throw badRequest("Each excluded account must be an object.");
    const { team, provider, account } = entry;
    if (typeof team !== "string" || !TEAM_ID_PATTERN.test(team)) throw badRequest("Invalid team id in excludedAccounts.");
    if (typeof provider !== "string" || !PROVIDER_PATTERN.test(provider)) throw badRequest("Invalid provider id in excludedAccounts.");
    if (typeof account !== "string" || !ACCOUNT_KEY_PATTERN.test(account)) throw badRequest("Invalid account in excludedAccounts.");
    const key = `${team}\u0000${account}`;
    if (seen.has(key)) throw badRequest("Duplicate excluded account.");
    seen.add(key);
    return { teamID: team, provider, accountKey: account };
  });
}

function parseTokens(value: unknown): number {
  if (typeof value !== "number" || !Number.isInteger(value) || value < 0 || value > MAX_TOKENS) {
    throw badRequest("tokens must be a non-negative integer.");
  }
  return value;
}

function parseCost(value: unknown): number | null {
  if (value === null || value === undefined) return null;
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0 || value > MAX_COST_USD) {
    throw badRequest("costUSD must be a non-negative number or null.");
  }
  return value;
}
