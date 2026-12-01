import type { Queryable } from "./db";
import { badRequest, isRecord, requireName } from "./http";
import {
  cyclePeriods, parseCost, parseDetectedPlan, parseIgnoredPlans, parsePriceHistory, termsOn, wireChanges, withCurrentTerms,
  type PriceHistory, type Terms, type WireChange,
} from "./planChanges";
import { planMismatches, type Detection, type Mismatch } from "./planDetection";
import { teamClaimDismissals } from "./claimDismissals";
import { planQuota, teamQuotaWindows, UNDERUSED_PERCENT, type PlanQuota } from "./quota";
import { perDeviceAccounts, planDaily, planSessions, type PlanDaily, type PlanSessions } from "./quotaDaily";
import { planBudget, type AccountWeek, type PlanBudget } from "./quotaHistory";
import { planPace, type PaceContext, type PlanPace } from "./livePace";
import { daysBetween } from "./stats";
import { teamUsage, type TeamUsage } from "./teamUsage";
import { addDays } from "./usagePayload";
import { isWorkingDay, workingDaysBetween, type WorkingDays } from "./workingDays";

export const MAX_PLANS = 30;
const PROVIDER_PATTERN = /^[a-z0-9][a-z0-9-]{0,39}$/;

export interface PlanInput extends PriceHistory {
  provider: string;
  renewalDay: number;
  /** The members the plan covers. Null covers every member. */
  memberIDs: string[] | null;
  /** The detected plan label this plan stands for, e.g. "Max 20x". */
  detectedPlan: string | null;
  /** Detected labels the owner chose not to be told about for this plan. */
  ignoredPlans: string[];
  /**
   * Account keys the owner hid from this plan (say, a member's own login beside the shared one). They
   * stay out of its quota figures; usage still counts. See `withoutHidden`.
   */
  hiddenAccounts: string[];
}

export const MAX_HIDDEN_ACCOUNTS = 50;

export interface PlanRow extends PlanInput {
  id: string;
}

export interface Cycle {
  /** The last renewal on or before today. */
  from: string;
  /** The day before the next renewal. */
  to: string;
  daysElapsed: number;
  daysTotal: number;
  daysLeft: number;
  /** The team's working days from `from` to today, today included. */
  workingDaysElapsed: number;
  /** The team's working days after today, to `to`. */
  workingDaysLeft: number;
}

/** One stretch of the cycle at one price, with its share of the cycle's cost and value. */
export interface ReportPeriod extends Terms {
  from: string;
  to: string;
  costUSD: number;
  valueUSD: number;
}

export interface PlanReport extends Terms {
  id: string;
  provider: string;
  renewalDay: number;
  memberIDs: string[] | null;
  detectedPlan: string | null;
  ignoredPlans: string[];
  hiddenAccounts: string[];
  /** Every price change, past and future, with the terms each replaces. */
  changes: WireChange[];
  cycle: Cycle;
  /** What the cycle costs: each price prorated by the days it applies in the cycle. */
  cycleCostUSD: number;
  /** The cycle at one price per stretch; more than one when a change falls inside it. */
  periods: ReportPeriod[];
  /** The covered members' usage of this provider in the cycle so far, at API prices. */
  valueUSD: number;
  /** `valueUSD` plus the rest of the cycle's working days at the pace of the ones so far. */
  projectedValueUSD: number;
  /** Projected value per dollar the cycle costs, e.g. 9.2 means $9.20 of API value per $1. */
  projectedMultiple: number;
  /**
   * How much of the plan's quota its covered accounts use in the cycle (see quota.ts). Null for
   * providers GodUsage reads no quota for, or until a covered Mac reports one.
   */
  quota: PlanQuota | null;
  /** The share of the weekly limit the covered accounts use per day (see quotaDaily.ts). */
  daily: PlanDaily | null;
  /** The covered accounts' 5-hour sessions in the cycle (see quotaDaily.ts). */
  sessions: PlanSessions | null;
  /**
   * What today can use of the open weekly limit and keep the week on pace (see quotaHistory.ts), with
   * Live Pace's working-hours budget when the request named a time zone (see livePace.ts).
   */
  budget: (PlanBudget & { pace: PlanPace | null }) | null;
  /** The hidden accounts that have an open week, as `budget.perAccount` lists the others. Owners only. */
  hiddenPerAccount: AccountWeek[];
  /**
   * Covered accounts behind `quota`, `daily`, or `sessions` named per Mac: one of them used on several
   * Macs counts more than once, so the app warns that the figures may be off.
   */
  perDeviceAccounts: number;
  /** On pace to use less than half its quota; without quota data, to be worth less than it costs. */
  underused: boolean;
  /** Covered members whose Mac detects another plan. Shown to owners only. */
  mismatches: Mismatch[];
}

/**
 * Validates the owner's plan list (the system boundary). `name` and `monthlyCostUSD` are the terms in
 * effect `today`; `changes` carries the price history (see `parsePriceHistory`).
 */
export function parsePlans(body: Record<string, unknown>, today: string): ParsedPlan[] {
  if (!Array.isArray(body.plans)) throw badRequest("plans must be an array.");
  if (body.plans.length > MAX_PLANS) throw badRequest(`At most ${MAX_PLANS} plans per team.`);
  return body.plans.map((entry) => {
    if (!isRecord(entry)) throw badRequest("Each plan must be an object.");
    if (typeof entry.provider !== "string" || !PROVIDER_PATTERN.test(entry.provider)) throw badRequest("Invalid provider id.");
    const current = { name: requireName(entry.name, "name", 60), monthlyCostUSD: parseCost(entry.monthlyCostUSD, "monthlyCostUSD") };
    const day = entry.renewalDay;
    if (typeof day !== "number" || !Number.isInteger(day) || day < 1 || day > 31) throw badRequest("renewalDay must be 1 to 31.");
    return {
      provider: entry.provider,
      renewalDay: day,
      memberIDs: parseMemberIDs(entry.memberIDs),
      ...(entry.changes === undefined ? { base: current, changes: [] } : parsePriceHistory(current, entry.changes, today)),
      detectedPlan: parseDetectedPlan(entry.detectedPlan),
      ignoredPlans: parseIgnoredPlans(entry.ignoredPlans),
      hiddenAccounts: parseHiddenAccounts(entry.hiddenAccounts),
      current,
      sent: {
        changes: "changes" in entry, detectedPlan: "detectedPlan" in entry, ignoredPlans: "ignoredPlans" in entry, hiddenAccounts: "hiddenAccounts" in entry,
      },
    };
  });
}

/** A plan as the owner sent it, and which of the fields older apps don't know about it carried. */
export interface ParsedPlan extends PlanInput {
  current: Terms;
  sent: { changes: boolean; detectedPlan: boolean; ignoredPlans: boolean; hiddenAccounts: boolean };
}

/** An account key as quota windows name it. */
export function parseAccountKey(value: unknown): string {
  if (typeof value !== "string" || value.length === 0 || value.length > 128) throw badRequest("account must be an account key.");
  return value;
}

/** Missing or null hides nothing; otherwise distinct account keys. */
function parseHiddenAccounts(value: unknown): string[] {
  if (value === undefined || value === null) return [];
  if (!Array.isArray(value)) throw badRequest("hiddenAccounts must be a list of account keys.");
  if (value.length > MAX_HIDDEN_ACCOUNTS) throw badRequest(`At most ${MAX_HIDDEN_ACCOUNTS} hidden accounts per plan.`);
  return [...new Set(value.map(parseAccountKey))];
}

/** The quota rows that count for `plan`: its provider's rows without the accounts it hides. */
export function withoutHidden<Row extends { provider: string; account_key: string }>(rows: Row[], plan: { provider: string; hiddenAccounts: string[] }): Row[] {
  if (plan.hiddenAccounts.length === 0) return rows;
  const hidden = new Set(plan.hiddenAccounts);
  return rows.filter((row) => row.provider !== plan.provider || !hidden.has(row.account_key));
}

/**
 * Apps from before plan changes send plans without `changes`, `detectedPlan`, and `ignoredPlans`.
 * Saving from one must not wipe them, so a field that is absent (not null, not empty) keeps the stored
 * plan's value, with the sent name and price as the terms in effect today. Plan ids change on every
 * save and old apps don't send them, so a sent plan matches the stored plan of its provider whose
 * current name is the same (what the old app showed it), else the stored plan at its position when
 * that one is of the same provider. Each stored plan matches at most once; an unmatched plan starts
 * fresh.
 */
export function keepUnsentFields(parsed: ParsedPlan[], stored: PlanRow[], today: string): PlanInput[] {
  const used = new Set<number>();
  const match = (plan: ParsedPlan, position: number): PlanRow | undefined => {
    let index = stored.findIndex((row, at) => !used.has(at) && row.provider === plan.provider && termsOn(row, today).name === plan.current.name);
    if (index < 0 && stored[position]?.provider === plan.provider && !used.has(position)) index = position;
    if (index < 0) return undefined;
    used.add(index);
    return stored[index];
  };
  return parsed.map((plan, position) => {
    const { current, sent, ...input } = plan;
    if (sent.changes && sent.detectedPlan && sent.ignoredPlans && sent.hiddenAccounts) return input;
    const old = match(plan, position);
    if (!old) return input;
    return {
      ...input,
      ...(sent.changes ? {} : withCurrentTerms(old, current, today)),
      detectedPlan: sent.detectedPlan ? input.detectedPlan : old.detectedPlan,
      ignoredPlans: sent.ignoredPlans ? input.ignoredPlans : old.ignoredPlans,
      hiddenAccounts: sent.hiddenAccounts ? input.hiddenAccounts : old.hiddenAccounts,
    };
  });
}

/** Missing or null covers everyone; otherwise a non-empty list of distinct ids. */
function parseMemberIDs(value: unknown): string[] | null {
  if (value === undefined || value === null) return null;
  if (!Array.isArray(value) || !value.every((id) => typeof id === "string" && id.length > 0 && id.length <= 64)) {
    throw badRequest("memberIDs must be a list of member ids.");
  }
  if (value.length === 0) throw badRequest("A plan must cover at least one member.");
  return [...new Set(value as string[])];
}

/** Whether `plan` covers `userID`. */
export function covers(plan: { memberIDs: string[] | null }, userID: string): boolean {
  return plan.memberIDs === null || plan.memberIDs.includes(userID);
}

/** A renewal on day 31 falls on the last day of shorter months. */
function renewalIn(year: number, month: number, day: number): string {
  const last = new Date(Date.UTC(year, month + 1, 0)).getUTCDate();
  return new Date(Date.UTC(year, month, Math.min(day, last))).toISOString().slice(0, 10);
}

/** The billing cycle (renewal to the day before the next) that contains `day`. */
export function cycleContaining(renewalDay: number, day: string): { from: string; to: string } {
  const year = Number(day.slice(0, 4));
  const month = Number(day.slice(5, 7)) - 1;
  const thisMonth = renewalIn(year, month, renewalDay);
  const from = thisMonth <= day ? thisMonth : renewalIn(year, month - 1, renewalDay);
  const next = renewalIn(Number(from.slice(0, 4)), Number(from.slice(5, 7)), renewalDay);
  return { from, to: addDays(next, -1) };
}

/** The billing cycle that contains `today`. */
export function currentCycle(renewalDay: number, today: string, workingDays: WorkingDays): Cycle {
  const { from, to } = cycleContaining(renewalDay, today);
  const daysTotal = daysBetween(from, to) + 1;
  const daysElapsed = daysBetween(from, today) + 1;
  return {
    from, to, daysElapsed, daysTotal, daysLeft: daysTotal - daysElapsed,
    workingDaysElapsed: workingDaysBetween(from, today, workingDays),
    workingDaysLeft: workingDaysBetween(addDays(today, 1), to, workingDays),
  };
}

/**
 * Each plan's value per day: its covered members' usage of its provider at API prices, counted like
 * the leaderboard (shared accounts once). A shared account counts when any member who shares it is
 * covered. Several plans of one provider that cover a day's usage split it by what each costs that
 * day. Returns one map (day → USD, unrounded) per plan, in the order of `plans`; days without value
 * are absent. `planReports` and the usage report (see usageReport.ts) both read value from here.
 */
export function planDayValues(plans: PlanRow[], usage: Pick<TeamUsage, "days" | "sharedDays" | "sharedMembers">): Map<string, number>[] {
  const sharers = new Map<string, string[]>();
  for (const row of usage.sharedMembers) sharers.set(row.account_key, [...(sharers.get(row.account_key) ?? []), row.user_id]);
  const days = [
    ...usage.days.map((row) => ({ ...row, users: [row.user_id] })),
    ...usage.sharedDays.map((row) => ({ ...row, users: sharers.get(row.account_key) ?? [] })),
  ];
  return plans.map((plan) => {
    const values = new Map<string, number>();
    for (const row of days) {
      if (row.provider !== plan.provider || !row.users.some((user) => covers(plan, user))) continue;
      const sharing = plans.filter((other) => other.provider === plan.provider && row.users.some((user) => covers(other, user)));
      const cost = sharing.reduce((total, other) => total + termsOn(other, row.day).monthlyCostUSD, 0);
      values.set(row.day, (values.get(row.day) ?? 0) + (row.cost * termsOn(plan, row.day).monthlyCostUSD) / cost);
    }
    return values;
  });
}

/**
 * Each plan against its covered members' usage of its provider in its current cycle, counted like
 * the leaderboard (shared accounts once). A shared account counts when any member who shares it is
 * covered. Several plans of one provider split their common usage by what each costs that day. A
 * cycle with a price change costs each price for the days it applies (daily rate = monthly price /
 * the cycle's days), and its usage counts against the price in effect the day it was spent. Each
 * plan's quota share counts its covered accounts' quota windows in the cycle (see `planQuota`).
 * Forecasts count only the team's working days: the projection adds the rest of the cycle's working
 * days at the value per working day so far, and usage on other days counts but sets no pace.
 */
export async function planReports(
  db: Queryable,
  teamID: string,
  plans: PlanRow[],
  today: string,
  detections: Detection[],
  now: Date,
  workingDays: WorkingDays,
  pace: PaceContext | null = null,
): Promise<PlanReport[]> {
  if (plans.length === 0) return [];
  const cycles = plans.map((plan) => currentCycle(plan.renewalDay, today, workingDays));
  // The daily chart looks back a week, which can reach before every cycle.
  const earliest = cycles.reduce((min, cycle) => (cycle.from < min ? cycle.from : min), addDays(today, -7));
  const [usage, quotaRows, dismissals] = await Promise.all([
    teamUsage(db, teamID, earliest, today, { models: false }),
    teamQuotaWindows(db, teamID, earliest),
    teamClaimDismissals(db, teamID, now),
  ]);
  const dayValues = planDayValues(plans, usage);

  return plans.map((plan, index) => {
    const cycle = cycles[index]!;
    const periods = cyclePeriods(plan, cycle.from, cycle.to);
    const values = periods.map(() => 0);
    let workingValue = 0;
    for (const [day, share] of dayValues[index]!) {
      if (day < cycle.from || day > today) continue;
      const period = periods.findIndex((stretch) => day >= stretch.from && day <= stretch.to);
      values[period] = values[period]! + share;
      if (isWorkingDay(day, workingDays)) workingValue += share;
    }
    const value = values.reduce((sum, amount) => sum + amount, 0);
    const periodCost = (stretch: { monthlyCostUSD: number; days: number }) => (stretch.monthlyCostUSD * stretch.days) / cycle.daysTotal;
    const cycleCost = periods.reduce((sum, stretch) => sum + periodCost(stretch), 0);
    const projected = cycle.workingDaysElapsed === 0 ? value : value + (workingValue / cycle.workingDaysElapsed) * cycle.workingDaysLeft;
    const multiple = projected / cycleCost;
    const covered = (user: string) => covers(plan, user);
    // The quota figures' view of the plan: its covered members, without the claims marked as not a reset.
    const quotaPlan = { provider: plan.provider, covered, dismissals };
    // Usage above counts every account; the quota figures leave out the ones the owner hid.
    const rows = withoutHidden(quotaRows, plan);
    const hiddenRows = plan.hiddenAccounts.length === 0 ? [] : quotaRows.filter((row) => row.provider === plan.provider && plan.hiddenAccounts.includes(row.account_key));
    const quota = planQuota(rows, { ...quotaPlan, cycleFrom: cycle.from, cycleCostUSD: cycleCost }, now, workingDays);
    return {
      id: plan.id,
      provider: plan.provider,
      ...termsOn(plan, today),
      renewalDay: plan.renewalDay,
      memberIDs: plan.memberIDs,
      detectedPlan: plan.detectedPlan,
      ignoredPlans: plan.ignoredPlans,
      hiddenAccounts: plan.hiddenAccounts,
      changes: wireChanges(plan),
      cycle,
      cycleCostUSD: round2(cycleCost),
      periods: periods.map((stretch, at) => ({
        name: stretch.name,
        monthlyCostUSD: stretch.monthlyCostUSD,
        from: stretch.from,
        to: stretch.to,
        costUSD: round2(periodCost(stretch)),
        valueUSD: round2(values[at]!),
      })),
      valueUSD: round2(value),
      projectedValueUSD: round2(projected),
      projectedMultiple: Math.round(multiple * 100) / 100,
      quota,
      daily: planDaily(rows, quotaPlan, today, workingDays),
      sessions: planSessions(rows, { ...quotaPlan, cycleFrom: cycle.from }),
      budget: withPace(planBudget(rows, quotaPlan, today, now, workingDays, pace?.timeZone ?? null), () =>
        pace === null ? null : planPace(rows, quotaPlan, today, now, pace)),
      hiddenPerAccount: planBudget(hiddenRows, quotaPlan, today, now, workingDays)?.perAccount ?? [],
      perDeviceAccounts: perDeviceAccounts(rows, quotaPlan, cycle.from < addDays(today, -7) ? cycle.from : addDays(today, -7)),
      // Claimed resets are free: a plan is underused by what it used of its paid limit, not of its capacity.
      underused: quota === null ? multiple < 1 : (quota.paidPercent ?? quota.usedPercent) < UNDERUSED_PERCENT,
      mismatches: planMismatches(plan, (userID) => covers(plan, userID), cycle.from, detections),
    };
  });
}

function withPace(budget: PlanBudget | null, pace: () => PlanPace | null): (PlanBudget & { pace: PlanPace | null }) | null {
  return budget === null ? null : { ...budget, pace: pace() };
}

export function round2(value: number): number {
  return Math.round(value * 100) / 100;
}
