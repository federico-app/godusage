import { badRequest, isRecord } from "./http";
import type { QuotaRow } from "./quota";
import { isValidDay } from "./usagePayload";

const HOUR_MS = 3_600_000;
/** At most this many claimed resets per window are kept (the latest); more are dropped and logged. */
export const MAX_CLAIMS = 20;
/** Two Macs' claims whose times come this close (or overlap) are the same claim; allows for clocks off by minutes. */
export const SAME_CLAIM_SLACK_MS = 30 * 60_000;
/**
 * Ends this close name the same window: ends are rounded to the hour, and Codex counts a reset from
 * the reading, so two Macs can name one window an hour apart.
 */
export const SAME_WINDOW_MS = HOUR_MS;

/**
 * A claimed limit reset as one Mac saw it (see the app's TeamQuotaLog). Claude keeps the window's
 * reset time when a reset is claimed, so the same window gets another 100% of the limit. `after` is
 * the Mac's last reading before the claim and `at` the claim itself (a claim GodUsage made: both its
 * time) or the first reading after the drop (a claim made elsewhere and inferred from it).
 */
export interface QuotaClaim {
  at: string;
  after: string;
  /** The highest share seen used before the claim. */
  percent: number;
  /** The Mac's local day of `at`. */
  day: string;
  /** GodUsage made the claim; otherwise it was inferred from a drop in the share used. */
  recorded: boolean;
}

/** Validates a window's claims (the system boundary). Missing: an app from before claims, null. */
export function parseClaims(value: unknown): QuotaClaim[] | null {
  if (value === undefined || value === null) return null;
  if (!Array.isArray(value)) throw badRequest("claims must be a list.");
  // Far more claims than a week can hold is a client bug, not a reason to refuse the whole upload.
  if (value.length > MAX_CLAIMS) console.warn(JSON.stringify({ event: "quota_claims_truncated", sent: value.length, kept: MAX_CLAIMS }));
  return value.slice(-MAX_CLAIMS).map((entry) => {
    if (!isRecord(entry)) throw badRequest("Each claim must be an object.");
    const at = instant(entry.at, "A claim's at");
    const after = instant(entry.after ?? entry.at, "A claim's after");
    if (typeof entry.percent !== "number" || !Number.isFinite(entry.percent) || entry.percent < 0 || entry.percent > 1000) {
      throw badRequest("A claim's percent must be a number from 0.");
    }
    if (typeof entry.day !== "string" || !isValidDay(entry.day)) throw badRequest("A claim's day must be YYYY-MM-DD.");
    if (entry.recorded !== undefined && typeof entry.recorded !== "boolean") throw badRequest("A claim's recorded must be true or false.");
    return {
      at: new Date(at).toISOString(),
      after: new Date(Math.min(after, at)).toISOString(),
      percent: entry.percent,
      day: entry.day,
      recorded: entry.recorded === true,
    };
  });
}

function instant(value: unknown, field: string): number {
  const time = typeof value === "string" && value.length <= 40 ? Date.parse(value) : Number.NaN;
  if (Number.isNaN(time)) throw badRequest(`${field} must be an ISO 8601 date and time.`);
  return time;
}

/** A claimed reset as every Mac's reports of it agree. */
export interface Claim {
  at: number;
  after: number;
  /** The highest share any Mac saw used before it. */
  percent: number;
  day: string;
  recorded: boolean;
}

/**
 * One account's limit window, merged across the Macs that read it. Shares are in points of the limit
 * (100 = one full limit). `used` counts every segment between claimed resets, so a week with one claim
 * can reach 200 of a `capacity` of 200.
 */
export interface MergedWindow {
  account: string;
  startsAt: number;
  endsAt: number;
  periodMs: number;
  /** The raw `ends_at` of the rows merged here: readings name their window by one of them. */
  keys: Set<string>;
  rows: QuotaRow[];
  /** The claimed resets in the window, oldest first, without the ones the team marked as not a reset. */
  claims: Claim[];
  /** Inferred claims the team marked as not a reset (see `mergeRows`), oldest first. */
  dismissed: Claim[];
  /** The share used in each stretch between claims, the peak before each claim then the use since the last. */
  segments: number[];
  /** Used in all: the sum of the segments (at least what an app from before claims saw). */
  used: number;
  /** 100 per limit: 100 plus 100 per claim. */
  capacity: number;
  /** The latest reading of any Mac. */
  observedAt: number;
  /** The share used so far at the end of each day, all segments counted, the highest any Mac saw. */
  days: Map<string, number>;
  /** Some member who reported it is covered. */
  covered: boolean;
  /** One Mac's reading of the share used so far (`device` is user|device), with the claims it missed added. */
  correct(device: string, at: number, value: number): number;
}

export const deviceKey = (row: Pick<QuotaRow, "user_id" | "device_id">) => `${row.user_id}|${row.device_id}`;

interface Cluster extends Claim {
  /** Each Mac that saw this claim, with the share it saw used before it. */
  members: Map<string, number>;
}

/**
 * Merges one window's rows. Each Mac's claims are matched by time (a claim GodUsage made is exact; an
 * inferred one spans the gap between two readings), each Mac's own share after its last claim goes
 * into the stretch its last reading falls in, and every stretch counts at the highest share any Mac saw
 * in it. Rows from apps before claims (`claims` null) know no claims: they only set a floor.
 *
 * A claim the team marked as not a reset (`dismissals`, see `dismissedIndex`) was a rescale or a
 * glitch, not a reset: the share read before the drop was wrong (say, against a smaller plan's limit
 * while the account switched plans), and the provider's share after it is the truth. So the stretch
 * before it is discarded (its share leaves the window's use and every later reading), it adds no
 * limit, and readings inside that stretch count as the share at the stretch's start. Day readings
 * before the drop's day in that stretch are scaled down so none exceeds the share on the drop's day:
 * the week's days then add up to what the provider says, and no later day shows negative growth.
 */
export function mergeRows(
  rows: QuotaRow[], dismissals: readonly ClaimSpan[] = [],
): Pick<MergedWindow, "claims" | "segments" | "used" | "capacity" | "days" | "correct" | "dismissed"> {
  // Whether the row's stretch since its last claim began before `claim`, which it didn't see: its share
  // may then be from before the claim. Without a start (no stretch_since), any claim it missed counts.
  const spans = (row: QuotaRow, claim: Cluster) => {
    if (claim.members.has(deviceKey(row))) return false;
    const since = row.stretch_since === null ? Number.NEGATIVE_INFINITY : Date.parse(row.stretch_since);
    return since < claim.at;
  };
  const entries = rows.flatMap((row) =>
    (row.claims ?? []).map((claim) => ({
      device: deviceKey(row), at: Date.parse(claim.at), after: Date.parse(claim.after), percent: claim.percent, day: claim.day, recorded: claim.recorded,
    })));
  // The most precise claims first, so a wide inferred one joins the claim it spans rather than seeding its own.
  entries.sort((a, b) => a.at - a.after - (b.at - b.after) || a.at - b.at);
  const clusters: Cluster[] = [];
  for (const entry of entries) {
    const cluster = clusters.find((candidate) =>
      !candidate.members.has(entry.device)
      && entry.after - SAME_CLAIM_SLACK_MS <= candidate.at && candidate.after - SAME_CLAIM_SLACK_MS <= entry.at);
    if (!cluster) {
      clusters.push({ at: entry.at, after: entry.after, percent: entry.percent, day: entry.day, recorded: entry.recorded, members: new Map([[entry.device, entry.percent]]) });
      continue;
    }
    const after = Math.max(cluster.after, entry.after);
    const at = Math.min(cluster.at, entry.at);
    if (after <= at) {
      cluster.after = after;
      cluster.at = at;
    }
    if (entry.recorded && !cluster.recorded) cluster.day = entry.day;
    cluster.recorded = cluster.recorded || entry.recorded;
    cluster.percent = Math.max(cluster.percent, entry.percent);
    cluster.members.set(entry.device, entry.percent);
  }
  clusters.sort((a, b) => a.at - b.at);

  // Claims marked as not a reset.
  const marked = new Set(dismissals.map((dismissal) => dismissedIndex(clusters, dismissal)).filter((index) => index >= 0));
  const lastMarked = Math.max(Number.NEGATIVE_INFINITY, ...[...marked].map((index) => clusters[index]!.at));
  const segments = Array.from({ length: clusters.length + 1 }, (_, index) => clusters[index]?.percent ?? 0);
  const stretch = (time: number) => clusters.filter((claim) => claim.at <= time).length;
  let floor = 0;
  for (const row of rows) {
    const observedAt = Date.parse(row.observed_at);
    if (row.claims === null) {
      // An app from before claims reports the highest share it saw in the whole window. After a claim
      // it only sets a floor, and only once read after every dismissed drop: before one, its share may
      // be the wrong one.
      if (clusters.length === 0 || observedAt < clusters[0]!.at) segments[0] = Math.max(segments[0]!, row.percent);
      else if (observedAt >= lastMarked) floor = Math.max(floor, row.percent);
      continue;
    }
    const device = deviceKey(row);
    const known = clusters.reduce((last, claim, index) => (claim.members.has(device) ? index + 1 : last), 0);
    // A Mac whose stretch began before a claim it never saw may still hold the share from before that
    // claim, so its share counts in the stretch where its own began (never twice). A dismissed drop it
    // read past is no reset: its share after it is the provider's, in the stretch after the drop.
    const spanned = clusters.findIndex((claim, index) =>
      index >= known && spans(row, claim) && !(marked.has(index) && observedAt >= claim.at));
    const index = spanned >= 0 ? spanned : Math.max(stretch(observedAt), known);
    segments[index] = Math.max(segments[index]!, row.percent);
  }

  // The share used at the start of the stretch each dismissed claim discards.
  const base = (index: number) => segments.slice(0, index).reduce((sum, value, at) => (marked.has(at) ? sum : sum + value), 0);
  const aware = new Map(rows.filter((row) => row.claims !== null).map((row) => [deviceKey(row), row]));
  const missed = (claim: Cluster, device: string) => claim.percent - (claim.members.get(device) ?? 0);
  // Only a claim a Mac missed while it wasn't reading (its stretch began after it) is added to its readings.
  const adds = (claim: Cluster, device: string) => !spans(aware.get(device)!, claim);
  const correct = (device: string, at: number, value: number) => {
    if (!aware.has(device)) return value;
    let total = value;
    clusters.forEach((claim, index) => {
      if (claim.at > at) return;
      // A Mac that saw a dismissed drop counted its share from before it: that share was wrong.
      if (marked.has(index)) total -= claim.members.get(device) ?? 0;
      else if (adds(claim, device)) total += missed(claim, device);
    });
    for (const index of marked) {
      const start = index === 0 ? Number.NEGATIVE_INFINITY : clusters[index - 1]!.at;
      if (at > start && at < clusters[index]!.at) total = Math.min(total, base(index));
    }
    return Math.max(0, total);
  };
  const days = new Map<string, number>();
  for (const row of rows) {
    const device = deviceKey(row);
    for (const reading of row.days ?? []) {
      let value = reading.percent;
      if (aware.has(device)) {
        clusters.forEach((claim, index) => {
          if (marked.has(index)) {
            if (claim.members.has(device) && claim.day <= reading.day) value -= claim.members.get(device)!;
            return;
          }
          // A day's reading of a claim's own day may come from before it, unless the Mac saw the claim.
          if (!adds(claim, device)) return;
          if (claim.day < reading.day || (claim.day === reading.day && claim.members.has(device))) value += missed(claim, device);
        });
      }
      days.set(reading.day, Math.max(days.get(reading.day) ?? 0, Math.max(0, value)));
    }
  }
  const used = Math.max(segments.reduce((sum, value, index) => (marked.has(index) ? sum : sum + value), 0), floor);
  if (marked.size > 0) rescaleDays(days, clusters, marked, base, used);
  capDays(days, used);
  const plain = (claim: Cluster): Claim => ({ at: claim.at, after: claim.after, percent: claim.percent, day: claim.day, recorded: claim.recorded });
  const kept = clusters.filter((_, index) => !marked.has(index));
  return {
    claims: kept.map(plain),
    segments: segments.filter((_, index) => !marked.has(index)),
    used,
    capacity: 100 * (kept.length + 1),
    days,
    correct,
    dismissed: clusters.filter((_, index) => marked.has(index)).map(plain),
  };
}

/**
 * Scales the day readings in each stretch a dismissed claim discards (from the previous claim's day,
 * which can hold readings from the stretch too, to before the drop's day) so the highest is the share
 * on the drop's day, above the stretch's start (`base`): their shares were read against the wrong
 * limit, and the provider's share after the drop already holds that use. Newest first, so each stretch
 * scales to a day already corrected. `capDays` then keeps every day under the window's use.
 */
function rescaleDays(
  days: Map<string, number>, clusters: readonly Claim[], marked: ReadonlySet<number>, base: (index: number) => number, used: number,
): void {
  const ordered = () => [...days.entries()].sort(([a], [b]) => (a < b ? -1 : 1));
  for (const index of [...marked].sort((a, b) => b - a)) {
    const claim = clusters[index]!;
    const previous = index === 0 ? "" : clusters[index - 1]!.day;
    const earlier = ordered().filter(([day]) => day >= previous && day < claim.day);
    if (earlier.length === 0) continue;
    const target = ordered().find(([day]) => day >= claim.day)?.[1] ?? used;
    const peak = Math.max(...earlier.map(([, value]) => value));
    if (peak <= target) continue;
    const start = Math.min(base(index), target);
    const factor = peak <= start ? 0 : Math.max(0, target - start) / (peak - start);
    for (const [day, value] of earlier) days.set(day, Math.min(value, start + Math.max(0, value - start) * factor));
  }
}

/**
 * Keeps the day readings under the window's use and each under the days after it, so the days only
 * grow and add up to the share the provider reports. A Mac can send a day above the window's use: one
 * that counted a drop as a claimed reset, then found it a glitch once the share came back, kept the day
 * it read with the claim (16 + 10 = 26 on a week at 16), and its share before today would read as used
 * today. The window's use counts every claim the Macs still report, so no real day is above it.
 */
function capDays(days: Map<string, number>, used: number): void {
  let ceiling = used;
  for (const [day, value] of [...days.entries()].sort(([a], [b]) => (a < b ? 1 : -1))) {
    ceiling = Math.min(ceiling, value);
    days.set(day, ceiling);
  }
}

/**
 * An inferred claimed reset a team owner marked as not a reset (say, a plan switched down and back up
 * between two readings, so the share used dropped though no reset was used). It names the claim by
 * its account's window (`windowEndsAt`, within `SAME_WINDOW_MS`) and the claim's span when it was
 * marked (`after` to `at`), which every Mac's copy of the claim overlaps. See claimDismissals.ts.
 */
export interface ClaimDismissal {
  provider: string;
  account: string;
  windowEndsAt: number;
  /** The claim's span when it was marked: the last reading before the drop, and the first after it. */
  after: number;
  at: number;
}

/** A claim's span, from the last reading before the drop (`after`) to the first after it (`at`). */
export type ClaimSpan = Pick<Claim, "after" | "at">;

/**
 * The inferred claim of `claims` that `span` names, or -1: the closest one whose span overlaps it with
 * `SAME_CLAIM_SLACK_MS` to spare, as `mergeRows` matches two Macs' copies of a claim. The merged span
 * only narrows as more Macs report the claim (the latest `after`, the earliest `at`), so it keeps
 * overlapping the span a dismissal stored, however far its `at` moves. Recorded claims (GodUsage made
 * them) never match.
 */
export function dismissedIndex(claims: readonly Claim[], span: ClaimSpan): number {
  const distance = (claim: Claim) => Math.max(0, claim.after - span.at, span.after - claim.at);
  let best = -1;
  claims.forEach((claim, index) => {
    if (claim.recorded || distance(claim) > SAME_CLAIM_SLACK_MS) return;
    if (best < 0 || distance(claim) < distance(claims[best]!)) best = index;
  });
  return best;
}

/**
 * The covered accounts' limit windows of `provider` (only weekly ones with `weekly`), merged across
 * Macs, each account's oldest first. Windows whose ends come within an hour are one window. A window
 * that starts well before an earlier one ends means that one reset early (Codex starts a new week when
 * a reset is claimed), so the earlier one ends where the new one starts, even when the Mac that read it
 * never saw the new one. Each window starts no earlier than the account's previous one ends. The
 * claims the team marked as not a reset (`plan.dismissals`) are taken out (see `mergeRows`).
 */
export function accountWindows(
  rows: QuotaRow[],
  plan: { provider: string; covered: (userID: string) => boolean; dismissals?: readonly ClaimDismissal[] },
  options: { weekly?: boolean } = {},
): Map<string, MergedWindow[]> {
  const groups = new Map<string, QuotaRow[]>();
  for (const row of rows) {
    if (row.provider !== plan.provider || row.kind !== "limit" || (options.weekly && row.period_hours !== 168)) continue;
    const key = `${row.account_key}|${row.period_hours}`;
    groups.set(key, [...(groups.get(key) ?? []), row]);
  }
  const accounts = new Map<string, MergedWindow[]>();
  for (const group of groups.values()) {
    const periodMs = group[0]!.period_hours * HOUR_MS;
    const ends = [...new Set(group.map((row) => Date.parse(row.ends_at)))].sort((a, b) => a - b);
    // A stale copy: no Mac read it after a later window started inside it. (A Mac that saw the new
    // window already ended its copy there, and its end then names no real start, so only the reading
    // times tell a stale copy from it.)
    const lastRead = (end: number) => Math.max(...group.filter((row) => Date.parse(row.ends_at) === end).map((row) => Date.parse(row.observed_at)));
    const effective = new Map(ends.map((end) => {
      const cut = ends
        .filter((later) => later > end + SAME_WINDOW_MS && later - periodMs < end - SAME_WINDOW_MS && lastRead(end) <= later - periodMs + SAME_WINDOW_MS)
        .map((later) => later - periodMs);
      return [end, cut.length === 0 ? end : Math.max(Math.min(...cut), end - periodMs + HOUR_MS)];
    }));
    const sorted = [...group].sort((a, b) => effective.get(Date.parse(a.ends_at))! - effective.get(Date.parse(b.ends_at))!);
    const clusters: QuotaRow[][] = [];
    for (const row of sorted) {
      const end = effective.get(Date.parse(row.ends_at))!;
      const last = clusters[clusters.length - 1];
      if (last && end - effective.get(Date.parse(last[last.length - 1]!.ends_at))! <= SAME_WINDOW_MS) last.push(row);
      else clusters.push([row]);
    }
    const windows = clusters.map((cluster): MergedWindow => {
      const latest = cluster.reduce((best, row) => (row.observed_at > best.observed_at ? row : best));
      const endsAt = effective.get(Date.parse(latest.ends_at))!;
      const keys = new Set(cluster.map((row) => row.ends_at));
      const dismissals = (plan.dismissals ?? []).filter((dismissal) =>
        dismissal.provider === plan.provider && dismissal.account === latest.account_key
        && [endsAt, ...[...keys].map(Date.parse)].some((end) => Math.abs(end - dismissal.windowEndsAt) <= SAME_WINDOW_MS));
      return {
        account: latest.account_key,
        // A copy a Mac ended early names no real start; the latest start any copy names is the window's.
        startsAt: Math.max(...cluster.map((row) => Date.parse(row.ends_at))) - periodMs,
        endsAt,
        periodMs,
        keys,
        rows: cluster,
        observedAt: Math.max(...cluster.map((row) => Date.parse(row.observed_at))),
        covered: cluster.some((row) => plan.covered(row.user_id)),
        ...mergeRows(cluster, dismissals),
      };
    });
    for (let index = 1; index < windows.length; index += 1) {
      windows[index]!.startsAt = Math.max(windows[index]!.startsAt, windows[index - 1]!.endsAt);
    }
    const covered = windows.filter((window) => window.covered);
    if (covered.length > 0) accounts.set(covered[0]!.account, [...(accounts.get(covered[0]!.account) ?? []), ...covered].sort((a, b) => a.endsAt - b.endsAt));
  }
  return accounts;
}

/** The share used of the window's capacity, 0–100 (more when over it): what older apps read as its share. */
export function shareOfCapacity(window: Pick<MergedWindow, "used" | "capacity">): number {
  return (window.used / window.capacity) * 100;
}

/**
 * The window's latest claim from `from` to `to` (epoch ms), with the share used so far at it. Every
 * "claimed today" check uses this with the viewer's day, so a claim's time decides it, not a Mac's day.
 */
export function latestClaimBetween(window: MergedWindow, from: number, to: number): { claim: Claim; usedAt: number } | null {
  let index = -1;
  window.claims.forEach((claim, at) => { if (claim.at >= from && claim.at <= to) index = at; });
  if (index < 0) return null;
  return { claim: window.claims[index]!, usedAt: window.segments.slice(0, index + 1).reduce((sum, value) => sum + value, 0) };
}

/**
 * The share used so far that a reading before `time` (epoch ms) already saw: each claim whose last
 * reading before it (`after`) came before `time` had the stretches up to it used. A claim marked as
 * not a reset tells nothing: the share read before it was wrong.
 */
export function usedBefore(window: Pick<MergedWindow, "claims" | "segments">, time: number): number {
  let seen = 0;
  window.claims.forEach((claim, index) => {
    if (claim.after < time) seen = Math.max(seen, window.segments.slice(0, index + 1).reduce((sum, value) => sum + value, 0));
  });
  return seen;
}
