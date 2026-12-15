import type { Handler } from "../context";
import { badRequest, forbidden, json, notFound, nowISO, readJSONObject } from "../http";
import type { PlanPace } from "../livePace";
import { covers, keepUnsentFields, MAX_HIDDEN_ACCOUNTS, parseAccountKey, parsePlans, planReports, withoutHidden, type PlanReport, type PlanRow } from "../plans";
import { termsOn } from "../planChanges";
import { parseClaimDismissal, setClaimDismissal, teamClaimDismissals } from "../claimDismissals";
import { teamQuotaReadings, teamQuotaWindows } from "../quota";
import { dayBounds, unionHours } from "../livePace";
import { loadMemberHours, parseTimeZone } from "../schedules";
import { DEFAULT_HISTORY_WEEKS, MAX_HISTORY_WEEKS, planHistory, type AccountWeek } from "../quotaHistory";
import { addDays } from "../usagePayload";
import { teamDetections, type Detection } from "../planDetection";
import { requireUser } from "../session";
import type { Env } from "../context";
import type { Queryable } from "../db";
import { cachedTeamResult } from "../teamCache";
import { viewerToday } from "./challenges";
import { DEFAULT_REPORT_CYCLES, DEFAULT_REPORT_DAYS, DEFAULT_REPORT_WEEKS, MAX_REPORT_CYCLES, MAX_REPORT_DAYS, usageReport } from "../usageReport";
import { parseWorkingDays, storedWorkingDays, type WorkingDays } from "../workingDays";

type Role = "owner" | "member";

interface Membership {
  role: Role;
  /** False for an owner who left themself out of the team's usage and plans. */
  countsUsage: boolean;
}

async function membership(db: Queryable, teamID: string, userID: string): Promise<Membership> {
  const row = await db.first<{ role: Role; counts_usage: boolean }>("SELECT role, counts_usage FROM team_members WHERE team_id = $1 AND user_id = $2", [
    teamID,
    userID,
  ]);
  if (!row) throw notFound("Team not found.");
  return { role: row.role, countsUsage: row.counts_usage };
}

async function loadPlans(db: Queryable, teamID: string): Promise<PlanRow[]> {
  const [rows, changes] = await Promise.all([
    db.query<{
      id: string; provider: string; name: string; monthly_cost_usd: number; renewal_day: number; member_ids: string | null;
      detected_plan: string | null; ignored_plans: string | null; hidden_accounts: string | null;
    }>(
      `SELECT id, provider, name, monthly_cost_usd, renewal_day, member_ids, detected_plan, ignored_plans, hidden_accounts
       FROM team_plans WHERE team_id = $1 ORDER BY position`,
      [teamID],
    ),
    db.query<{ plan_id: string; effective_from: string; name: string; monthly_cost_usd: number }>(
      `SELECT c.plan_id, c.effective_from, c.name, c.monthly_cost_usd FROM team_plan_changes c
       JOIN team_plans p ON p.id = c.plan_id WHERE p.team_id = $1 ORDER BY c.plan_id, c.effective_from`,
      [teamID],
    ),
  ]);
  return rows.map((row) => ({
    id: row.id,
    provider: row.provider,
    base: { name: row.name, monthlyCostUSD: row.monthly_cost_usd },
    changes: changes
      .filter((change) => change.plan_id === row.id)
      .map((change) => ({ effectiveFrom: change.effective_from, name: change.name, monthlyCostUSD: change.monthly_cost_usd })),
    renewalDay: row.renewal_day,
    memberIDs: row.member_ids === null ? null : (JSON.parse(row.member_ids) as string[]),
    detectedPlan: row.detected_plan,
    ignoredPlans: row.ignored_plans === null ? [] : (JSON.parse(row.ignored_plans) as string[]),
    hiddenAccounts: row.hidden_accounts === null ? [] : (JSON.parse(row.hidden_accounts) as string[]),
  }));
}

/**
 * The zone Live Pace runs in: the team's (see teams.ts). Apps from before Live Pace send no `tz`
 * and get no pace, as before.
 */
async function paceTimeZone(db: Queryable, teamID: string, url: URL): Promise<string | null> {
  if (parseTimeZone(url.searchParams.get("tz")) === null) return null;
  const row = await db.first<{ time_zone: string }>("SELECT time_zone FROM teams WHERE id = $1", [teamID]);
  return row?.time_zone ?? null;
}

async function loadWorkingDays(db: Queryable, teamID: string): Promise<WorkingDays> {
  const row = await db.first<{ working_days: string }>("SELECT working_days FROM teams WHERE id = $1", [teamID]);
  return storedWorkingDays(row?.working_days ?? null);
}

/** Readings this old still tell the pace of the last working hour (see livePace.ts). */
const READINGS_LOOKBACK_MS = 36 * 3_600_000;

async function report(db: Queryable, teamID: string, today: string, now: Date, timeZone: string | null = null) {
  const [detections, workingDays, members] = await Promise.all([
    teamDetections(db, teamID),
    loadWorkingDays(db, teamID),
    db.query<{ user_id: string; display_name: string }>(
      "SELECT m.user_id, u.display_name FROM team_members m JOIN users u ON u.id = m.user_id WHERE m.team_id = $1",
      [teamID],
    ),
  ]);
  // Live Pace needs the viewer's time zone; apps from before it send none and get no pace.
  const pace = timeZone === null
    ? null
    : {
        timeZone,
        teamDays: workingDays,
        readings: await teamQuotaReadings(db, teamID, new Date(now.getTime() - READINGS_LOOKBACK_MS).toISOString()),
        hours: await loadMemberHours(db, teamID, members.map((member) => member.user_id)),
      };
  const plans = await planReports(db, teamID, await loadPlans(db, teamID), today, detections, now, workingDays, pace);
  // Each member's working hours today, in the viewer's day, for the viewer's own (see `forViewer`).
  const day = timeZone === null ? null : dayBounds(today, timeZone);
  const hoursToday: Record<string, { from: string; to: string }[]> = {};
  if (pace !== null && day !== null) {
    for (const member of members) {
      hoursToday[member.user_id] = unionHours([member.user_id], pace, day.from, day.to)
        .map((interval) => ({ from: new Date(interval.from).toISOString(), to: new Date(interval.to).toISOString() }));
    }
  }
  const names = Object.fromEntries(members.map((member) => [member.user_id, member.display_name]));
  const totals = plans.reduce(
    (sum, plan) => ({
      monthlyCostUSD: sum.monthlyCostUSD + plan.monthlyCostUSD,
      cycleCostUSD: sum.cycleCostUSD + plan.cycleCostUSD,
      valueUSD: sum.valueUSD + plan.valueUSD,
      projectedValueUSD: sum.projectedValueUSD + plan.projectedValueUSD,
    }),
    { monthlyCostUSD: 0, cycleCostUSD: 0, valueUSD: 0, projectedValueUSD: 0 },
  );
  const round = (value: number) => Math.round(value * 100) / 100;
  // The quota share across the plans that have one, each weighted by what its cycle costs.
  const metered = plans.filter((plan) => plan.quota !== null);
  const meteredCost = metered.reduce((sum, plan) => sum + plan.cycleCostUSD, 0);
  const quota =
    metered.length === 0 || meteredCost === 0
      ? null
      : {
          usedPercent: Math.round((metered.reduce((sum, plan) => sum + plan.quota!.usedPercent * plan.cycleCostUSD, 0) / meteredCost) * 10) / 10,
          cycleCostUSD: round(meteredCost),
          wastedUSD: round(metered.reduce((sum, plan) => sum + plan.quota!.wastedUSD, 0)),
        };
  return {
    plans,
    totals: {
      monthlyCostUSD: round(totals.monthlyCostUSD),
      cycleCostUSD: round(totals.cycleCostUSD),
      valueUSD: round(totals.valueUSD),
      projectedValueUSD: round(totals.projectedValueUSD),
      quota,
    },
    detections,
    workingDays,
    hoursToday,
    names,
  };
}

/**
 * The cached report is the same for every member: this marks the plans that cover the viewer, and
 * keeps the members' detected plans (and the mismatches they cause) and the account keys (which an
 * owner hides accounts by) for owners only. A plan never
 * covers a viewer who doesn't count toward the team.
 */
function forViewer(
  result: {
    plans: PlanReport[]; totals: object; detections: Detection[]; workingDays: WorkingDays;
    hoursToday: Record<string, { from: string; to: string }[]>; names: Record<string, string>;
  },
  userID: string,
  viewer: Membership,
) {
  const owner = viewer.role === "owner";
  return {
    plans: result.plans.map((plan) => ({
      ...plan,
      hiddenAccounts: owner ? plan.hiddenAccounts : [],
      hiddenPerAccount: owner ? withAccountNames(plan.hiddenPerAccount, userID, result.names, true) : [],
      budget: plan.budget === null ? null : {
        ...plan.budget,
        perAccount: withAccountNames(plan.budget.perAccount, userID, result.names, owner),
        pace: withSharers(plan.budget.pace, userID, result.names),
      },
      mismatches: owner ? plan.mismatches : [],
      includesYou: viewer.countsUsage && covers(plan, userID),
    })),
    yourHours: result.hoursToday[userID] ?? null,
    totals: result.totals,
    detectedPlans: owner ? result.detections.map(({ userID: id, provider, plan, detectedAt, detectedOn }) => ({ userID: id, provider, plan, detectedAt, detectedOn })) : [],
    workingDays: result.workingDays,
    canEdit: owner,
  };
}

/** The other people whose working hours a plan's pace counts, by name, in place of their ids. */
function withSharers(pace: PlanPace | null, userID: string, names: Record<string, string>) {
  if (pace === null) return null;
  const { people, ...rest } = pace;
  return { ...rest, sharedWith: people.filter((id) => id !== userID).map((id) => names[id] ?? "Someone") };
}

/**
 * Who reads each of a plan's accounts, by name in place of their ids: "You" first, then the others. The
 * account key goes to owners only.
 */
function withAccountNames(accounts: AccountWeek[], userID: string, names: Record<string, string>, withKeys: boolean) {
  return accounts.map(({ people, account, ...rest }) => ({
    ...rest,
    ...(withKeys ? { account } : {}),
    people: [
      ...(people.includes(userID) ? ["You"] : []),
      ...people.filter((id) => id !== userID).map((id) => names[id] ?? "Someone").sort((a, b) => a.localeCompare(b)),
    ],
  }));
}

/**
 * The plan report from the cache (see `teamCache.ts`), recomputed at most every 10 minutes and after
 * every new quota reading. Live Pace depends on the viewer's time zone, so each one has its own entry.
 */
function cachedReport(env: Pick<Env, "db" | "cache">, now: Date, teamID: string, today: string, timeZone: string | null) {
  // The key names the report's shape: a report cached before the account keys must not be served.
  return cachedTeamResult(env.cache, now, teamID, `plans|v4|${today}|${timeZone ?? ""}`, 10 * 60_000, () => report(env.db, teamID, today, now, timeZone));
}

/** GET /v1/teams/:teamID/plans?today=&tz= — the team's plans and their report, for any member. */
export const getPlans: Handler = async ({ request, env, url, params, deps }) => {
  const user = await requireUser(request, env.db);
  const viewer = await membership(env.db, params.teamID!, user.id);
  const result = await cachedReport(env, deps.now(), params.teamID!, viewerToday(url, deps.now()), await paceTimeZone(env.db, params.teamID!, url));
  return json(forViewer(result.value, user.id, viewer));
};

/**
 * The plans' last `weeks` weekly windows of quota use (see quotaHistory.ts), the same for every member.
 * Plan ids change on every save, so each plan also carries its provider and current name.
 */
async function history(db: Queryable, teamID: string, today: string, now: Date, weeks: number) {
  const [plans, workingDays] = await Promise.all([loadPlans(db, teamID), loadWorkingDays(db, teamID)]);
  // The open window plus `weeks` - 1 before it, with a week to spare for windows cut short by a reset.
  const [rows, dismissals] = plans.length === 0
    ? [[], []]
    : await Promise.all([teamQuotaWindows(db, teamID, addDays(today, -7 * weeks)), teamClaimDismissals(db, teamID, now)]);
  return {
    plans: plans.map((plan) => ({
      id: plan.id,
      provider: plan.provider,
      name: termsOn(plan, today).name,
      weeks: planHistory(withoutHidden(rows, plan), { provider: plan.provider, covered: (userID) => covers(plan, userID), dismissals }, today, now, weeks, workingDays),
    })),
    workingDays,
  };
}

/** GET /v1/teams/:teamID/plans/history?today=&weeks= — the plans' weekly history, for any member. */
export const getPlanHistory: Handler = async ({ request, env, url, params, deps }) => {
  const user = await requireUser(request, env.db);
  await membership(env.db, params.teamID!, user.id);
  const requested = url.searchParams.get("weeks");
  const weeks = requested === null ? DEFAULT_HISTORY_WEEKS : Number(requested);
  if (!Number.isInteger(weeks) || weeks < 1 || weeks > MAX_HISTORY_WEEKS) throw badRequest(`weeks must be a whole number from 1 to ${MAX_HISTORY_WEEKS}.`);
  const now = deps.now();
  const today = viewerToday(url, now);
  const result = await cachedTeamResult(env.cache, now, params.teamID!, `plans|history|${today}|${weeks}`, 10 * 60_000, () => history(env.db, params.teamID!, today, now, weeks));
  return json(result.value);
};

/** A whole-number query parameter from `min` to `max`, `fallback` when absent. */
function countParam(url: URL, name: string, fallback: number, min: number, max: number): number {
  const requested = url.searchParams.get(name);
  const value = requested === null ? fallback : Number(requested);
  if (!Number.isInteger(value) || value < min || value > max) throw badRequest(`${name} must be a whole number from ${min} to ${max}.`);
  return value;
}

/**
 * GET /v1/teams/:teamID/plans/usage-report?today=&days=&weeks=&cycles= — each weekly-limit plan's share
 * of its weekly limit against its covered members' API value, per day, week, and cycle (see
 * usageReport.ts), for any member.
 */
export const getPlanUsageReport: Handler = async ({ request, env, url, params, deps }) => {
  const user = await requireUser(request, env.db);
  const teamID = params.teamID!;
  await membership(env.db, teamID, user.id);
  const counts = {
    days: countParam(url, "days", DEFAULT_REPORT_DAYS, 1, MAX_REPORT_DAYS),
    weeks: countParam(url, "weeks", DEFAULT_REPORT_WEEKS, 1, MAX_HISTORY_WEEKS),
    cycles: countParam(url, "cycles", DEFAULT_REPORT_CYCLES, 1, MAX_REPORT_CYCLES),
  };
  const now = deps.now();
  const today = viewerToday(url, now);
  const key = `plans|usage-report|${today}|${counts.days}|${counts.weeks}|${counts.cycles}`;
  const result = await cachedTeamResult(env.cache, now, teamID, key, 10 * 60_000, async () => {
    const [plans, workingDays] = await Promise.all([loadPlans(env.db, teamID), loadWorkingDays(env.db, teamID)]);
    return { plans: await usageReport(env.db, teamID, plans, today, now, counts, workingDays), workingDays };
  });
  return json(result.value);
};

/**
 * PUT /v1/teams/:teamID/plans?today= { plans: [...], workingDays? } — replaces the list, price
 * histories included, and the working days when sent. Owner only.
 */
export const putPlans: Handler = async ({ request, env, url, params, deps }) => {
  const user = await requireUser(request, env.db);
  const teamID = params.teamID!;
  const viewer = await membership(env.db, teamID, user.id);
  if (viewer.role !== "owner") throw forbidden("Only team owners can change plans.");
  const today = viewerToday(url, deps.now());
  const body = await readJSONObject(request);
  const parsed = parsePlans(body, today);
  const workingDays = parseWorkingDays(body.workingDays);
  const members = await env.db.query<{ user_id: string }>("SELECT user_id FROM team_members WHERE team_id = $1 AND counts_usage", [teamID]);
  const memberIDs = new Set(members.map((row) => row.user_id));
  if (parsed.some((plan) => plan.memberIDs?.some((id) => !memberIDs.has(id)))) {
    throw badRequest("A plan covers someone who is not in the team, or who doesn't count toward it.");
  }
  const updatedAt = nowISO();
  await env.db.transaction(async (tx) => {
    // Locks the plans, so a hide (see `putHiddenAccount`) can't land between reading and rewriting them.
    await tx.query("SELECT id FROM team_plans WHERE team_id = $1 FOR UPDATE", [teamID]);
    // Fields an older app leaves out keep their stored values (see `keepUnsentFields`).
    const plans = keepUnsentFields(parsed, await loadPlans(tx, teamID), today);
    if (workingDays !== null) await tx.run("UPDATE teams SET working_days = $1 WHERE id = $2", [JSON.stringify(workingDays), teamID]);
    // Changes go with their plans (ON DELETE CASCADE).
    await tx.run("DELETE FROM team_plans WHERE team_id = $1", [teamID]);
    for (const [position, plan] of plans.entries()) {
      const id = crypto.randomUUID();
      await tx.run(
        `INSERT INTO team_plans (id, team_id, provider, name, monthly_cost_usd, renewal_day, member_ids, position, updated_at, detected_plan, ignored_plans, hidden_accounts)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)`,
        [
          id, teamID, plan.provider, plan.base.name, plan.base.monthlyCostUSD, plan.renewalDay,
          plan.memberIDs === null ? null : JSON.stringify(plan.memberIDs), position, updatedAt,
          plan.detectedPlan, plan.ignoredPlans.length === 0 ? null : JSON.stringify(plan.ignoredPlans),
          plan.hiddenAccounts.length === 0 ? null : JSON.stringify(plan.hiddenAccounts),
        ],
      );
      if (plan.changes.length > 0) {
        await tx.run(
          `INSERT INTO team_plan_changes (plan_id, effective_from, name, monthly_cost_usd)
           SELECT $1, r."effectiveFrom", r.name, r."monthlyCostUSD"
           FROM jsonb_to_recordset($2::jsonb) AS r("effectiveFrom" text, name text, "monthlyCostUSD" double precision)`,
          [id, JSON.stringify(plan.changes)],
        );
      }
    }
  });
  await env.cache.forgetTeams([teamID], "plans|");
  const fresh = await report(env.db, teamID, today, deps.now(), await paceTimeZone(env.db, teamID, url));
  return json(forViewer(fresh, user.id, viewer));
};

/**
 * PUT /v1/teams/:teamID/plans/:planID/hidden-accounts?today=&tz= { account, hidden } — hides one account
 * from a plan's quota figures, or shows it again. Owner only. Unlike saving the list, the plan keeps
 * its id. Returns the fresh report.
 */
export const putHiddenAccount: Handler = async ({ request, env, url, params, deps }) => {
  const user = await requireUser(request, env.db);
  const teamID = params.teamID!;
  const viewer = await membership(env.db, teamID, user.id);
  if (viewer.role !== "owner") throw forbidden("Only team owners can hide accounts from a plan.");
  const body = await readJSONObject(request);
  const account = parseAccountKey(body.account);
  if (typeof body.hidden !== "boolean") throw badRequest("hidden must be true or false.");
  const hidden = body.hidden;
  const now = deps.now();
  const today = viewerToday(url, now);
  await env.db.transaction(async (tx) => {
    const row = await tx.first<{ provider: string; member_ids: string | null; hidden_accounts: string | null }>(
      "SELECT provider, member_ids, hidden_accounts FROM team_plans WHERE id = $1 AND team_id = $2 FOR UPDATE",
      [params.planID!, teamID],
    );
    // Plan ids change on every save of the list, so an app showing an older report gets this.
    if (!row) throw notFound("This plan was just changed. Reload and try again.");
    const current: string[] = row.hidden_accounts === null ? [] : JSON.parse(row.hidden_accounts);
    const next = hidden ? [...new Set([...current, account])] : current.filter((key) => key !== account);
    if (hidden) {
      // Hiding every open week would leave the plan without one, and the app nowhere to show it again.
      const plan = { memberIDs: row.member_ids === null ? null : (JSON.parse(row.member_ids) as string[]) };
      const left = (await teamQuotaWindows(tx, teamID, today)).some((window) =>
        window.provider === row.provider && window.kind === "limit" && window.period_hours === WEEK_HOURS
        && Date.parse(window.ends_at) > now.getTime() && covers(plan, window.user_id) && !next.includes(window.account_key));
      if (!left) throw badRequest("Keep at least one account with an open week in the plan.");
    }
    if (next.length > MAX_HIDDEN_ACCOUNTS) throw badRequest(`At most ${MAX_HIDDEN_ACCOUNTS} hidden accounts per plan.`);
    await tx.run("UPDATE team_plans SET hidden_accounts = $1 WHERE id = $2", [next.length === 0 ? null : JSON.stringify(next), params.planID!]);
  });
  await env.cache.forgetTeams([teamID], "plans|");
  const fresh = await report(env.db, teamID, today, now, await paceTimeZone(env.db, teamID, url));
  return json(forViewer(fresh, user.id, viewer));
};

/**
 * PUT /v1/teams/:teamID/plans/claim-dismissals?today=&tz= { provider, account, windowEndsAt, at, dismissed }
 * — marks a claimed reset the team's Macs inferred from a drop as not a reset for this team, or counts
 * it again (see claimDismissals.ts). Owner only. Every plan figure that merges quota windows leaves it
 * out, so the cached results go. Returns the fresh report.
 */
export const putClaimDismissal: Handler = async ({ request, env, url, params, deps }) => {
  const user = await requireUser(request, env.db);
  const teamID = params.teamID!;
  const viewer = await membership(env.db, teamID, user.id);
  if (viewer.role !== "owner") throw forbidden("Only team owners can mark a claimed reset as not a reset.");
  const input = parseClaimDismissal(await readJSONObject(request));
  const now = deps.now();
  await env.db.transaction((tx) => setClaimDismissal(tx, teamID, user.id, input, now));
  await env.cache.forgetTeams([teamID], "plans|");
  const fresh = await report(env.db, teamID, viewerToday(url, now), now, await paceTimeZone(env.db, teamID, url));
  return json(forViewer(fresh, user.id, viewer));
};

const WEEK_HOURS = 168;
