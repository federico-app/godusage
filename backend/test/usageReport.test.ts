import { describe, expect, it } from "vitest";
import { lastCycles } from "../src/usageReport";
import { api, NOW, signIn, teamWith, upload } from "./support";

const A = "a".repeat(64);
const at = (iso: string) => new Date(iso).toISOString();

function weekly(account: string, endsAt: string, days: [string, number][]) {
  return {
    provider: "claude", kind: "limit", account, endsAt: at(endsAt), periodHours: 168,
    percent: Math.max(...days.map(([, percent]) => percent)), observedAt: NOW.toISOString(),
    days: days.map(([day, percent]) => ({ day, percent })),
  };
}

/**
 * Today is Monday Oct 5. Daily shares of the weekly limit: Sep 30 and Oct 1 15% each (spread,
 * estimated), Oct 2 10%, Oct 3 2%, Oct 4 0%, Oct 5 18%. Claude usage: $9 on Sep 30, $30 on Oct 2.
 */
async function setUp(plans: object[]) {
  const { owner, team } = await teamWith([]);
  const response = await api("PUT", "/v1/devices/device-aaaa-0001/usage", {
    token: owner.token,
    body: {
      ...upload([
        { provider: "claude", days: [{ date: "2026-09-30", tokens: 10, costUSD: 9 }, { date: "2026-10-02", tokens: 10, costUSD: 30 }] },
        { provider: "cursor", days: [{ date: "2026-10-02", tokens: 10, costUSD: 50 }] },
      ]),
      quotaWindows: [
        weekly(A, "2026-10-02T00:00:00Z", [["2026-09-29", 50], ["2026-10-01", 80]]),
        weekly(A, "2026-10-09T00:00:00Z", [["2026-10-02", 10], ["2026-10-03", 12], ["2026-10-04", 12], ["2026-10-05", 30]]),
      ],
    },
  });
  expect(response.status).toBe(200);
  expect((await api("PUT", `/v1/teams/${team.id}/plans`, { token: owner.token, body: { plans } })).status).toBe(200);
  return { owner, team };
}

const report = async (token: string, teamID: string, query: string) =>
  api("GET", `/v1/teams/${teamID}/plans/usage-report?today=2026-10-05&${query}`, { token });

describe("plan usage report", () => {
  it("lists weekly-limit plans only, splitting a day's value between a provider's plans by price", async () => {
    const { owner, team } = await setUp([
      { provider: "claude", name: "Max", monthlyCostUSD: 200, renewalDay: 1 },
      { provider: "cursor", name: "Ultra", monthlyCostUSD: 200, renewalDay: 1 },
      { provider: "claude", name: "Pro", monthlyCostUSD: 100, renewalDay: 1 },
    ]);
    const response = await report(owner.token, team.id, "days=7&weeks=2&cycles=2");
    expect(response.status).toBe(200);
    expect(response.body.workingDays).toEqual([1, 2, 3, 4, 5]);
    const [max, pro, ...rest] = response.body.plans;
    expect(rest).toEqual([]);
    expect(max).toMatchObject({ provider: "claude", name: "Max" });
    expect(pro).toMatchObject({ provider: "claude", name: "Pro" });

    // Days: Sep 29 … Oct 5, today last. $30 on Oct 2 splits 2:1, $9 on Sep 30 too.
    expect(max.days.map((day: { day: string }) => day.day)).toEqual(["2026-09-29", "2026-09-30", "2026-10-01", "2026-10-02", "2026-10-03", "2026-10-04", "2026-10-05"]);
    expect(max.days.map((day: { valueUSD: number }) => day.valueUSD)).toEqual([0, 6, 0, 20, 0, 0, 0]);
    expect(pro.days.map((day: { valueUSD: number }) => day.valueUSD)).toEqual([0, 3, 0, 10, 0, 0, 0]);
    expect(max.days.map((day: { percent: number | null }) => day.percent)).toEqual([null, 15, 15, 10, 2, 0, 18]);
    expect(max.days[1]).toEqual({ day: "2026-09-30", percent: 15, estimated: true, working: true, accounts: 1, valueUSD: 6 });
    expect(max.days[5]).toMatchObject({ day: "2026-10-04", working: false, estimated: false });

    // Weeks: the history's windows without their days, plus the value of their calendar days.
    const [last, current] = max.weeks;
    expect(last).toMatchObject({ from: "2026-09-25", to: "2026-10-01", open: false, percent: 80, accounts: 1, valueUSD: 6 });
    expect(current).toMatchObject({ from: "2026-10-02", to: "2026-10-08", open: true, percent: 30, valueUSD: 20 });
    expect(current).not.toHaveProperty("days");

    // Cycles: September (past) and October (current, 5 of 31 days).
    const [september, october] = max.cycles;
    expect(september).toEqual({
      from: "2026-09-01", to: "2026-09-30", current: false, daysElapsed: 30, daysTotal: 30,
      limitsUsed: 0.15, limitsAvailable: 4.3, projectedLimitsUsed: null,
      valueUSD: 6, projectedValueUSD: null, costUSD: 200, changes: [],
    });
    // 15 + 10 + 2 + 0 + 18 = 45% used. The finished working days (Oct 1, Oct 2) average 12.5%, for
    // the 19 working days after today: 45 + 237.5 = 282.5%. Value: Friday's $20 over 3 working days
    // so far, for 19 more.
    expect(october).toEqual({
      from: "2026-10-01", to: "2026-10-31", current: true, daysElapsed: 5, daysTotal: 31,
      limitsUsed: 0.45, limitsAvailable: 4.4, projectedLimitsUsed: 2.825,
      valueUSD: 20, projectedValueUSD: 146.67, costUSD: 200, changes: [],
    });
    // The plan report counts the same value.
    const plans = (await api("GET", `/v1/teams/${team.id}/plans?today=2026-10-05`, { token: owner.token })).body.plans;
    expect(plans.map((plan: { valueUSD: number }) => plan.valueUSD)).toEqual([20, 50, 10]);
  });

  it("prorates a cycle's cost across a mid-cycle price change and lists the change", async () => {
    const { owner, team } = await setUp([{
      // Pro today, Max from Oct 11.
      provider: "claude", name: "Pro", monthlyCostUSD: 100, renewalDay: 1,
      changes: [{ effectiveFrom: "2026-10-11", name: "Max", monthlyCostUSD: 200, previousName: "Pro", previousMonthlyCostUSD: 100 }],
    }]);
    const response = await report(owner.token, team.id, "cycles=2");
    const [plan] = response.body.plans;
    expect(plan.name).toBe("Pro");
    expect(plan.days).toHaveLength(14);
    expect(plan.cycles[0]).toMatchObject({ from: "2026-09-01", costUSD: 100, changes: [] });
    // 10 days at $100 and 21 at $200 of a 31-day cycle.
    expect(plan.cycles[1]).toMatchObject({ from: "2026-10-01", costUSD: 167.74, changes: [{ name: "Max", monthlyCostUSD: 200, from: "2026-10-11" }] });
  });

  it("returns no plans without a weekly-limit provider, and empty figures without data", async () => {
    const { owner, team } = await teamWith([]);
    await api("PUT", `/v1/teams/${team.id}/plans`, {
      token: owner.token,
      body: { plans: [{ provider: "cursor", name: "Ultra", monthlyCostUSD: 200, renewalDay: 1 }, { provider: "codex", name: "Pro", monthlyCostUSD: 200, renewalDay: 15 }] },
    });
    const [codex, ...rest] = (await report(owner.token, team.id, "days=2&cycles=1")).body.plans;
    expect(rest).toEqual([]);
    expect(codex).toMatchObject({ provider: "codex", weeks: [] });
    expect(codex.days).toEqual([
      { day: "2026-10-04", percent: null, estimated: false, working: false, accounts: 0, valueUSD: 0 },
      { day: "2026-10-05", percent: null, estimated: false, working: true, accounts: 0, valueUSD: 0 },
    ]);
    expect(codex.cycles).toEqual([{
      from: "2026-09-15", to: "2026-10-14", current: true, daysElapsed: 21, daysTotal: 30,
      limitsUsed: 0, limitsAvailable: 4.3, projectedLimitsUsed: 0, valueUSD: 0, projectedValueUSD: 0, costUSD: 200, changes: [],
    }]);
  });

  it("validates its counts and is for members only", async () => {
    const { owner, team } = await teamWith([]);
    for (const query of ["days=0", "days=61", "days=1.5", "weeks=0", "weeks=57", "cycles=0", "cycles=13", "cycles=x"]) {
      expect((await report(owner.token, team.id, query)).status, query).toBe(400);
    }
    expect((await report(owner.token, team.id, "days=60&weeks=56&cycles=12")).status).toBe(200);
    const stranger = await signIn("Stranger");
    expect((await report(stranger.token, team.id, "")).status).toBe(404);
  });

  it("walks back whole billing cycles, renewals on the 31st included", () => {
    expect(lastCycles(31, "2026-03-15", 3)).toEqual([
      { from: "2025-12-31", to: "2026-01-30" },
      { from: "2026-01-31", to: "2026-02-27" },
      { from: "2026-02-28", to: "2026-03-30" },
    ]);
  });
});
