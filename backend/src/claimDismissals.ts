import type { Queryable } from "./db";
import { badRequest, notFound } from "./http";
import { parseAccountKey } from "./plans";
import { HISTORY_DAYS, teamQuotaWindows } from "./quota";
import {
  accountWindows, dismissedIndex, SAME_CLAIM_SLACK_MS, SAME_WINDOW_MS, type ClaimDismissal, type ClaimSpan, type MergedWindow,
} from "./quotaClaims";
import { addDays } from "./usagePayload";

const PROVIDER_PATTERN = /^[a-z0-9][a-z0-9-]{0,39}$/;
const DAY_MS = 86_400_000;

/**
 * An owner's request to mark an inferred claimed reset as not a reset, or to count it again. It names
 * the claim as the plan report shows it: the account, its window's end, and the claim's time (`after`
 * is the same instant: a point inside the claim's span).
 */
export interface ClaimDismissalInput extends ClaimDismissal {
  dismissed: boolean;
}

/** Validates the request body (the system boundary). */
export function parseClaimDismissal(body: Record<string, unknown>): ClaimDismissalInput {
  if (typeof body.provider !== "string" || !PROVIDER_PATTERN.test(body.provider)) throw badRequest("Invalid provider id.");
  const account = parseAccountKey(body.account);
  const windowEndsAt = instant(body.windowEndsAt, "windowEndsAt");
  const at = instant(body.at, "at");
  if (typeof body.dismissed !== "boolean") throw badRequest("dismissed must be true or false.");
  return { provider: body.provider, account, windowEndsAt, after: at, at, dismissed: body.dismissed };
}

function instant(value: unknown, field: string): number {
  const time = typeof value === "string" && value.length <= 40 ? Date.parse(value) : Number.NaN;
  if (Number.isNaN(time)) throw badRequest(`${field} must be an ISO 8601 date and time.`);
  return time;
}

const retentionStart = (now: Date) => new Date(now.getTime() - HISTORY_DAYS * DAY_MS).toISOString();

interface StoredDismissal {
  provider: string;
  account_key: string;
  window_ends_at: string;
  claim_at: string;
  claim_after: string;
}

const STORED_COLUMNS = "provider, account_key, window_ends_at, claim_at, claim_after";

const fromStored = (row: StoredDismissal): ClaimDismissal => ({
  provider: row.provider, account: row.account_key, windowEndsAt: Date.parse(row.window_ends_at),
  after: Date.parse(row.claim_after), at: Date.parse(row.claim_at),
});

/** Two spans overlap with `SAME_CLAIM_SLACK_MS` to spare (as `mergeRows` matches two Macs' copies of a claim). */
const overlaps = (a: ClaimSpan, b: ClaimSpan) => a.after - SAME_CLAIM_SLACK_MS <= b.at && b.after - SAME_CLAIM_SLACK_MS <= a.at;

/** The team's dismissed claims, for every place that merges its quota windows (see `accountWindows`). */
export async function teamClaimDismissals(db: Queryable, teamID: string, now: Date): Promise<ClaimDismissal[]> {
  const rows = await db.query<StoredDismissal>(
    `SELECT ${STORED_COLUMNS} FROM quota_claim_dismissals WHERE team_id = $1 AND window_ends_at >= $2`,
    [teamID, retentionStart(now)],
  );
  return rows.map(fromStored);
}

const sameWindow = (window: MergedWindow, end: number) =>
  [window.endsAt, ...[...window.keys].map(Date.parse)].some((key) => Math.abs(key - end) <= SAME_WINDOW_MS);

/** The account's merged window the request names, as the team's Macs reported it, the stored dismissals applied. */
async function namedWindow(db: Queryable, teamID: string, input: ClaimDismissal, dismissals: ClaimDismissal[]): Promise<MergedWindow | undefined> {
  const from = addDays(new Date(input.windowEndsAt).toISOString().slice(0, 10), -1);
  const rows = await teamQuotaWindows(db, teamID, from);
  const windows = accountWindows(rows, { provider: input.provider, covered: () => true, dismissals }).get(input.account) ?? [];
  return windows.find((window) => sameWindow(window, input.windowEndsAt));
}

/**
 * Marks an inferred claimed reset as not a reset for the team, or counts it again. Only a claim the
 * team's Macs inferred from a drop can be dismissed: one GodUsage made is a real reset. Counting one
 * again removes every stored dismissal that names it. Dismissals older than the quota history go.
 */
export async function setClaimDismissal(tx: Queryable, teamID: string, userID: string, input: ClaimDismissalInput, now: Date): Promise<void> {
  if (input.windowEndsAt < now.getTime() - HISTORY_DAYS * DAY_MS) throw badRequest("This week is older than the quota history.");
  await tx.run("DELETE FROM quota_claim_dismissals WHERE team_id = $1 AND window_ends_at < $2", [teamID, retentionStart(now)]);
  const stored = await tx.query<StoredDismissal>(
    `SELECT ${STORED_COLUMNS} FROM quota_claim_dismissals WHERE team_id = $1 AND provider = $2 AND account_key = $3`,
    [teamID, input.provider, input.account],
  );
  const window = await namedWindow(tx, teamID, input, stored.map(fromStored));
  if (!input.dismissed) {
    // The stored dismissals that took this claim out, however each named it: those whose span picks
    // the same dismissed claim, else (the claim is gone) those whose span holds the request's time.
    const index = window === undefined ? -1 : dismissedIndex(window.dismissed, input);
    const names = (dismissal: ClaimDismissal) => Math.abs(dismissal.windowEndsAt - input.windowEndsAt) <= SAME_WINDOW_MS
      && (index >= 0 ? dismissedIndex(window!.dismissed, dismissal) === index : overlaps(dismissal, input));
    for (const row of stored.filter((row) => names(fromStored(row)))) {
      await tx.run(
        "DELETE FROM quota_claim_dismissals WHERE team_id = $1 AND provider = $2 AND account_key = $3 AND window_ends_at = $4 AND claim_at = $5",
        [teamID, row.provider, row.account_key, row.window_ends_at, row.claim_at],
      );
    }
    return;
  }
  if (window === undefined) throw notFound("This week isn't in the team's quota anymore. Reload and try again.");
  // Already dismissed: nothing to do.
  if (dismissedIndex(window.dismissed, input) >= 0) return;
  const index = dismissedIndex(window.claims, input);
  if (index < 0) {
    const recorded = window.claims.some((claim) => claim.recorded && overlaps(claim, input));
    if (recorded) throw badRequest("GodUsage claimed this reset, so it can't be marked as not a reset.");
    throw notFound("This claimed reset isn't in the team's quota anymore. Reload and try again.");
  }
  // The claim's whole span is stored: another Mac's copy may later narrow it and move its time by hours.
  const claim = window.claims[index]!;
  await tx.run(
    `INSERT INTO quota_claim_dismissals (team_id, provider, account_key, window_ends_at, claim_at, claim_after, dismissed_by, created_at)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8) ON CONFLICT DO NOTHING`,
    [
      teamID, input.provider, input.account, new Date(window.endsAt).toISOString(), new Date(claim.at).toISOString(),
      new Date(claim.after).toISOString(), userID, now.toISOString(),
    ],
  );
}

