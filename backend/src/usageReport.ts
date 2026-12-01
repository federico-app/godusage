import type { Queryable } from "./db";
import { cyclePeriods, termsOn } from "./planChanges";
import { covers, currentCycle, cycleContaining, planDayValues, round2, withoutHidden, type PlanRow } from "./plans";
import { teamClaimDismissals } from "./claimDismissals";
import { teamQuotaWindows } from "./quota";
import { accountDailyUse, dayShare, round1, type Plan } from "./quotaDaily";
import { planHistory, type HistoryWeek } from "./quotaHistory";
import { daysBetween } from "./stats";
import { teamUsage } from "./teamUsage";
import { addDays } from "./usagePayload";
import { isWorkingDay, type WorkingDays } from "./workingDays";

/** The providers whose plans have a weekly limit that the Macs report (see quotaHistory.ts). */
export const WEEKLY_LIMIT_PROVIDERS = new Set(["claude", "codex"]);

export const DEFAULT_REPORT_DAYS = 14;
export const MAX_REPORT_DAYS = 60;
export const DEFAULT_REPORT_WEEKS = 8;
export const DEFAULT_REPORT_CYCLES = 4;
export const MAX_REPORT_CYCLES = 12;

export interface ReportDay {
  day: string;
  /** The share of the weekly limit used that day, as in `planDaily` (null without data). */
  percent: number | null;
  estimated: boolean;
  working: boolean;
  accounts: number;
  /** The covered members' usage of the plan's provider that day, at API prices (see `planDayValues`). */
  valueUSD: number;
}

export type ReportWeek = Omit<HistoryWeek, "days"> & { valueUSD: number };

export interface ReportCycle {
  from: string;
  to: string;
  current: boolean;
  daysElapsed: number;
  daysTotal: number;
  /** The cycle's daily shares of the weekly limit, up to today, summed, in weekly limits (1 = 100%). */
  limitsUsed: number;
  /** Weekly limits the cycle holds: its days ÷ 7. */
  limitsAvailable: number;
  /** Current cycle only: `limitsUsed` plus its working days left at the mean share per finished working day. */
  projectedLimitsUsed: number | null;
  valueUSD: number;
  /** Current cycle only: `valueUSD` plus its working days left at the value per working day so far. */
  projectedValueUSD: number | null;
  /** What the cycle costs, each price prorated by its days. */
  costUSD: number;
  /** Prices that start inside the cycle after its first day (a plan change mid-cycle). */
  changes: { name: string; monthlyCostUSD: number; from: string }[];
}

export interface PlanUsageReport {
  id: string;
  provider: string;
  name: string;
  days: ReportDay[];
  weeks: ReportWeek[];
  cycles: ReportCycle[];
}

/**
 * Each weekly-limit plan's share of its weekly limit against the API value of the members it covers:
 * the last `days` days, the last `weeks` weekly windows, and the last `cycles` billing cycles, oldest
 * first. Quota figures leave out the accounts the plan hides; value counts them (as `planReports`).
 */
export async function usageReport(
  db: Queryable, teamID: string, plans: PlanRow[], today: string, now: Date, counts: { days: number; weeks: number; cycles: number }, workingDays: WorkingDays,
): Promise<PlanUsageReport[]> {
  const weekly = plans.filter((plan) => WEEKLY_LIMIT_PROVIDERS.has(plan.provider));
  if (weekly.length === 0) return [];
  const cycleSpans = weekly.map((plan) => lastCycles(plan.renewalDay, today, counts.cycles));
  // The weekly history looks back as the history route does; the cycles and the days may reach further.
  const earliest = [addDays(today, -(counts.days - 1)), addDays(today, -7 * counts.weeks), ...cycleSpans.map((spans) => spans[0]!.from)]
    .reduce((min, day) => (day < min ? day : min));
  const [usage, quotaRows, dismissals] = await Promise.all([
    teamUsage(db, teamID, earliest, today, { models: false }),
    teamQuotaWindows(db, teamID, earliest),
    teamClaimDismissals(db, teamID, now),
  ]);
  // Split value between every plan of a provider, weekly-limit or not, as `planReports` does.
  const allValues = planDayValues(plans, usage);

  return weekly.map((plan, index) => {
    const values = allValues[plans.indexOf(plan)]!;
    const valueBetween = (from: string, to: string) => {
      let sum = 0;
      for (const [day, value] of values) if (day >= from && day <= to) sum += value;
      return sum;
    };
    const quotaPlan: Plan = { provider: plan.provider, covered: (userID) => covers(plan, userID), dismissals };
    const rows = withoutHidden(quotaRows, plan);
    const used = accountDailyUse(rows, quotaPlan);
    const share = (day: string) => dayShare(used, day);

    const days = Array.from({ length: counts.days }, (_, at) => addDays(today, at - counts.days + 1)).map((day): ReportDay => {
      const { percent, estimated, accounts } = share(day);
      return { day, percent, estimated, working: isWorkingDay(day, workingDays), accounts: accounts.length, valueUSD: round2(values.get(day) ?? 0) };
    });

    // A window starts and ends mid-day, so its value is that of its calendar days `from`…`to`
    // (see `windowDays`): an approximation that counts each day's usage in one window.
    const weeks = planHistory(rows, quotaPlan, today, now, counts.weeks, workingDays)
      .map(({ days: _days, ...week }): ReportWeek => ({ ...week, valueUSD: round2(valueBetween(week.from, week.to)) }));

    const cycles = cycleSpans[index]!.map(({ from, to }): ReportCycle => {
      const current = from <= today && today <= to;
      const last = current ? today : to;
      const daysTotal = daysBetween(from, to) + 1;
      let percentSum = 0;
      for (let day = from; day <= last; day = addDays(day, 1)) percentSum += share(day).percent ?? 0;
      const value = valueBetween(from, last);
      const periods = cyclePeriods(plan, from, to);
      return {
        from, to, current,
        daysElapsed: daysBetween(from, last) + 1,
        daysTotal,
        limitsUsed: round3(percentSum / 100),
        limitsAvailable: round1(daysTotal / 7),
        projectedLimitsUsed: current ? round3(projectedLimits(percentSum, from, today, to, share, workingDays) / 100) : null,
        valueUSD: round2(value),
        projectedValueUSD: current ? round2(projectedValue(value, from, today, values, plan.renewalDay, workingDays)) : null,
        costUSD: round2(periods.reduce((sum, stretch) => sum + (stretch.monthlyCostUSD * stretch.days) / daysTotal, 0)),
        changes: periods.slice(1).map((stretch) => ({ name: stretch.name, monthlyCostUSD: stretch.monthlyCostUSD, from: stretch.from })),
      };
    });

    return { id: plan.id, provider: plan.provider, name: termsOn(plan, today).name, days, weeks, cycles };
  });
}

/** The last `count` billing cycles up to the one containing `today`, oldest first. */
export function lastCycles(renewalDay: number, today: string, count: number): { from: string; to: string }[] {
  const cycles = [cycleContaining(renewalDay, today)];
  while (cycles.length < count) cycles.unshift(cycleContaining(renewalDay, addDays(cycles[0]!.from, -1)));
  return cycles;
}

/**
 * The share used so far (percent, summed) plus the working days after today, to `to`, at the mean
 * share per finished working day of the cycle with data. Without such a day there is no pace yet, so
 * the projection is the share used so far.
 */
function projectedLimits(
  percentSum: number, from: string, today: string, to: string,
  share: (day: string) => { percent: number | null }, workingDays: WorkingDays,
): number {
  const finished: number[] = [];
  for (let day = from; day < today; day = addDays(day, 1)) {
    const percent = share(day).percent;
    if (isWorkingDay(day, workingDays) && percent !== null) finished.push(percent);
  }
  if (finished.length === 0) return percentSum;
  let workingLeft = 0;
  for (let day = addDays(today, 1); day <= to; day = addDays(day, 1)) if (isWorkingDay(day, workingDays)) workingLeft += 1;
  return percentSum + (finished.reduce((sum, percent) => sum + percent, 0) / finished.length) * workingLeft;
}

/** `planReports`' projection: the value so far plus the working days left at the value per working day so far. */
function projectedValue(value: number, from: string, today: string, values: Map<string, number>, renewalDay: number, workingDays: WorkingDays): number {
  const cycle = currentCycle(renewalDay, today, workingDays);
  if (cycle.workingDaysElapsed === 0) return value;
  let workingValue = 0;
  for (const [day, amount] of values) if (day >= from && day <= today && isWorkingDay(day, workingDays)) workingValue += amount;
  return value + (workingValue / cycle.workingDaysElapsed) * cycle.workingDaysLeft;
}

/** Weekly limits keep three decimals: the app divides value by them, so a coarser figure skews what a full limit is worth. */
function round3(value: number): number {
  return Math.round(value * 1000) / 1000;
}
