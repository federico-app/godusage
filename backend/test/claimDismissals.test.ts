import { describe, expect, it } from "vitest";
import { planPace, type PaceContext } from "../src/livePace";
import { planQuota, type QuotaReading, type QuotaRow } from "../src/quota";
import { accountWindows, mergeRows, type ClaimDismissal, type ClaimSpan, type QuotaClaim } from "../src/quotaClaims";
import { planBudget, planHistory } from "../src/quotaHistory";
import { api, NOW, teamWith, upload } from "./support";

const A = "a".repeat(64);
const WEEKDAYS = [1, 2, 3, 4, 5];
const iso = (value: string) => new Date(value).toISOString();
const END = iso("2026-10-09T00:00:00Z");

/** A Mac's row for A's week from Friday Oct 2 to Friday Oct 9, 00:00 UTC. Today is Monday Oct 5. */
function row(overrides: Partial<QuotaRow> = {}): QuotaRow {
  return {
    user_id: "u1", device_id: "d1", provider: "claude", kind: "limit", account_key: A, ends_at: END,
    period_hours: 168, percent: 0, observed_at: iso("2026-10-05T12:00:00Z"), days: null, per_device: false, claims: [], stretch_since: null, ...overrides,
  };
}

/** The drop a plan switch nobody read causes: 16 before Monday's 09:00 reading, 0 then 5 after. */
const inferred = (overrides: Partial<QuotaClaim> = {}): QuotaClaim =>
  ({ at: iso("2026-10-05T09:00:00Z"), after: iso("2026-10-05T08:00:00Z"), percent: 16, day: "2026-10-05", recorded: false, ...overrides });
const days = (entries: [string, number][]) => entries.map(([day, percent]) => ({ day, percent }));
/**
 * Read as 16 by Sunday, then a drop Monday morning to 0 and 5 since: the 16 was read against a smaller
 * plan's limit while the account switched plans, and the provider's 5 is the week's real share.
 */
const switched = row({
  percent: 5, claims: [inferred()], stretch_since: iso("2026-10-05T09:00:00Z"),
  days: days([["2026-10-02", 6], ["2026-10-03", 12], ["2026-10-04", 16], ["2026-10-05", 21]]),
});
const dismissal: ClaimDismissal = {
  provider: "claude", account: A, windowEndsAt: Date.parse(END), after: Date.parse("2026-10-05T08:00:00Z"), at: Date.parse("2026-10-05T09:00:00Z"),
};
const plan = { provider: "claude", covered: () => true };
const dismissed = { ...plan, dismissals: [dismissal] };

const span = (after: string, at: string): ClaimSpan => ({ after: Date.parse(after), at: Date.parse(at) });

/** The days only grow, and the last one is the window's use. */
function expectConsistentDays(window: { days: Map<string, number>; used: number }) {
  const values = [...window.days.entries()].sort(([a], [b]) => (a < b ? -1 : 1)).map(([, value]) => value);
  values.forEach((value, index) => expect(value).toBeGreaterThanOrEqual(values[index - 1] ?? 0));
  expect(Math.max(...values)).toBe(window.used);
}

describe("a claimed reset marked as not a reset", () => {
  it("discards the share read before it, adds no limit, and scales the earlier days to the provider's share", () => {
    const [window] = [...accountWindows([switched], dismissed, { weekly: true }).values()][0]!;
    expect(window).toMatchObject({ claims: [], segments: [5], used: 5, capacity: 100 });
    expect(window!.dismissed).toMatchObject([{ percent: 16, recorded: false }]);
    // Monday's reading loses the 16; the days before scale down so none passes Monday's 5.
    expect([...window!.days.entries()]).toEqual([["2026-10-02", 1.875], ["2026-10-03", 3.75], ["2026-10-04", 5], ["2026-10-05", 5]]);
  });

  it("reads the provider's 5 of 100 in the budget, with no restart and no reset mark", () => {
    const before = planBudget([switched], plan, "2026-10-05", NOW, WEEKDAYS)!;
    expect(before).toMatchObject({ todayPercent: 5, week: { usedPercent: 21, capacityPercent: 200, segments: [16, 5], resets: 1 } });
    const after = planBudget([switched], dismissed, "2026-10-05", NOW, WEEKDAYS)!;
    expect(after.week).toBeUndefined();
    // The provider says 5 in all, and the days before held it: nothing today, 95 left over Monday to Thursday.
    expect(after).toMatchObject({ todayPercent: 0, leftPercent: 95, affordablePercent: 23.8 });
    expect(after.perAccount[0]).toMatchObject({ percent: 5, todayPercent: 0 });
    expect(after.perAccount[0]!.usedPercent).toBeUndefined();
    expect(after.perAccount[0]!.claims).toEqual([{ at: "2026-10-05T09:00:00.000Z", percent: 16, recorded: false, dismissed: true }]);
    expect(after.days.find((day) => day.day === "2026-10-05")).toEqual({ day: "2026-10-05", percent: 0, working: true, estimated: false });
    expect(after.days.map((day) => day.percent).slice(0, 4)).toEqual([1.9, 1.9, 1.3, 0]);
  });

  it("follows the provider in a week that started today: the real case of a plan switch", () => {
    // The week started Monday 04:00. Read 16 at 05:00 (against the smaller plan), 0 at 06:00, 7 by noon.
    const today = row({
      ends_at: iso("2026-10-12T04:00:00Z"), percent: 7, stretch_since: iso("2026-10-05T06:00:00Z"),
      claims: [inferred({ after: iso("2026-10-05T05:00:00Z"), at: iso("2026-10-05T06:00:00Z") })], days: days([["2026-10-05", 23]]),
    });
    const off = { ...plan, dismissals: [{ ...dismissal, windowEndsAt: Date.parse("2026-10-12T04:00:00Z"), after: Date.parse("2026-10-05T05:00:00Z"), at: Date.parse("2026-10-05T06:00:00Z") }] };
    expect(planBudget([today], plan, "2026-10-05", NOW, WEEKDAYS)).toMatchObject({ todayPercent: 23, week: { usedPercent: 23, capacityPercent: 200 } });
    const budget = planBudget([today], off, "2026-10-05", NOW, WEEKDAYS)!;
    expect(budget).toMatchObject({ todayPercent: 7, leftPercent: 100 });
    expect(budget.week).toBeUndefined();
    expect(budget.perAccount[0]).toMatchObject({ percent: 7, todayPercent: 7 });
    // Live Pace: the reading before the drop counts as the share at the week's start, the ones after lose the 16.
    const reading = (at: string, percent: number): QuotaReading => ({
      user_id: "u1", device_id: "d1", provider: "claude", account_key: A, ends_at: today.ends_at, observed_at: iso(at), percent,
    });
    const context: PaceContext = {
      timeZone: "UTC", teamDays: WEEKDAYS, hours: new Map(),
      readings: [reading("2026-10-05T05:00:00Z", 16), reading("2026-10-05T06:00:00Z", 16), reading("2026-10-05T12:00:00Z", 23)],
    };
    const pace = planPace([today], off, "2026-10-05", NOW, context)!;
    expect(pace).toMatchObject({ usedPercent: 7, leftPercent: 100 });
    expect(pace.rebase).toBeUndefined();
    expect(pace.today.map((point) => point.percent)).toEqual([0, 0, 7]);
  });

  it("never lets a day before the drop pass the provider's share for the week", () => {
    // Monday read 30 (against the smaller limit); Tuesday 09:00 it dropped to 10, then 12.
    const tuesday = new Date("2026-10-06T12:00:00Z");
    const later = row({
      percent: 12, observed_at: iso("2026-10-06T12:00:00Z"), stretch_since: iso("2026-10-06T09:00:00Z"),
      claims: [inferred({ after: iso("2026-10-05T18:00:00Z"), at: iso("2026-10-06T09:00:00Z"), percent: 30, day: "2026-10-06" })],
      days: days([["2026-10-05", 30], ["2026-10-06", 42]]),
    });
    const off = { ...plan, dismissals: [{ ...dismissal, after: Date.parse("2026-10-05T18:00:00Z"), at: Date.parse("2026-10-06T09:00:00Z") }] };
    const [window] = [...accountWindows([later], off, { weekly: true }).values()][0]!;
    expect(window).toMatchObject({ used: 12, capacity: 100, segments: [12] });
    // Monday scales down to Tuesday's 12, so the days add up to the provider's share.
    expect([...window!.days.entries()]).toEqual([["2026-10-05", 12], ["2026-10-06", 12]]);
    expect(planBudget([later], off, "2026-10-06", tuesday, WEEKDAYS)!.perAccount[0]).toMatchObject({ percent: 12, todayPercent: 0 });
  });

  it("scales the previous claim's day too, when the discarded stretch reaches into it", () => {
    // A real reset Saturday 06:00 at 50; then use read against the smaller limit took Saturday to 90; the
    // dismissed drop Monday 09:00 (40 before it in that stretch) left 10.
    const merged = mergeRows([row({
      percent: 10, stretch_since: iso("2026-10-05T09:00:00Z"),
      claims: [
        inferred({ after: iso("2026-10-03T05:00:00Z"), at: iso("2026-10-03T06:00:00Z"), percent: 50, day: "2026-10-03", recorded: true }),
        inferred({ percent: 40 }),
      ],
      days: days([["2026-10-02", 50], ["2026-10-03", 90], ["2026-10-04", 90], ["2026-10-05", 100]]),
    })], [span("2026-10-05T08:00:00Z", "2026-10-05T09:00:00Z")]);
    expect(merged).toMatchObject({ used: 60, capacity: 200, segments: [50, 10] });
    expect([...merged.days.entries()]).toEqual([["2026-10-02", 50], ["2026-10-03", 60], ["2026-10-04", 60], ["2026-10-05", 60]]);
    expectConsistentDays(merged);
  });

  it("scales two dismissed stretches in a row to the provider's final share", () => {
    const merged = mergeRows([row({
      percent: 5, stretch_since: iso("2026-10-05T09:00:00Z"),
      claims: [inferred({ after: iso("2026-10-03T08:00:00Z"), at: iso("2026-10-03T09:00:00Z"), percent: 30, day: "2026-10-03" }), inferred({ percent: 40 })],
      days: days([["2026-10-02", 20], ["2026-10-03", 40], ["2026-10-04", 70], ["2026-10-05", 75]]),
    })], [span("2026-10-03T08:00:00Z", "2026-10-03T09:00:00Z"), span("2026-10-05T08:00:00Z", "2026-10-05T09:00:00Z")]);
    expect(merged).toMatchObject({ used: 5, capacity: 100, segments: [5], claims: [] });
    expect([...merged.days.entries()]).toEqual([["2026-10-02", 1.25], ["2026-10-03", 1.25], ["2026-10-04", 5], ["2026-10-05", 5]]);
    expectConsistentDays(merged);
  });

  it("counts the share of a Mac that never saw the dismissed drop and read after it", () => {
    const sawIt = row({ percent: 2, observed_at: iso("2026-10-05T09:30:00Z"), stretch_since: iso("2026-10-05T09:00:00Z"), claims: [inferred()] });
    const other = row({ device_id: "d2", percent: 20, stretch_since: iso("2026-10-02T09:00:00Z") });
    const merged = mergeRows([sawIt, other], [span("2026-10-05T08:00:00Z", "2026-10-05T09:00:00Z")]);
    expect(merged).toMatchObject({ used: 20, segments: [20] });
    expect(merged.correct("u1|d2", Date.parse("2026-10-05T12:00:00Z"), 20)).toBe(20);
  });

  it("keeps an older app's share read after the dismissed drop as the floor", () => {
    const aware = row({ percent: 5, observed_at: iso("2026-10-05T10:00:00Z"), stretch_since: iso("2026-10-05T09:00:00Z"), claims: [inferred()] });
    const legacy = row({ device_id: "old", percent: 30, claims: null });
    expect(mergeRows([aware, legacy], [span("2026-10-05T08:00:00Z", "2026-10-05T09:00:00Z")])).toMatchObject({ used: 30, segments: [5] });
    // Read before the drop, its share may be the wrong one: no floor.
    const early = row({ device_id: "old", percent: 30, claims: null, observed_at: iso("2026-10-05T08:30:00Z") });
    expect(mergeRows([aware, early], [span("2026-10-05T08:00:00Z", "2026-10-05T09:00:00Z")])).toMatchObject({ used: 5 });
  });

  it("counts the week at the provider's share in the history and the plan's quota", () => {
    const closed = row({
      ends_at: iso("2026-10-02T00:00:00Z"), observed_at: iso("2026-10-01T23:00:00Z"), percent: 5,
      claims: [inferred({ at: iso("2026-09-29T09:00:00Z"), after: iso("2026-09-28T18:00:00Z"), day: "2026-09-29" })],
    });
    const off = {
      ...plan,
      dismissals: [{ ...dismissal, windowEndsAt: Date.parse("2026-10-02T00:00:00Z"), after: Date.parse("2026-09-28T18:00:00Z"), at: Date.parse("2026-09-29T09:00:00Z") }],
    };
    const [counted] = planHistory([closed], plan, "2026-10-05", NOW, 1, WEEKDAYS);
    expect(counted).toMatchObject({ percent: 10.5, usedPercent: 21, capacityPercent: 200, resets: 1 });
    const [week] = planHistory([closed], off, "2026-10-05", NOW, 1, WEEKDAYS);
    expect(week).toMatchObject({ percent: 5 });
    expect(week!.resets).toBeUndefined();
    const quota = planQuota([closed], { ...off, cycleFrom: "2026-10-01", cycleCostUSD: 100 }, NOW, WEEKDAYS);
    expect(quota).toEqual({ usedPercent: 5, accounts: 1, windows: 1, estimatedWindows: 0, wastedUSD: 95 });
  });

  it("matches every Mac's copy of the claim within the slack, but never a recorded claim", () => {
    // A second Mac read the drop later and narrower; the claims merge, and the dismissal still matches.
    const other = row({ device_id: "d2", percent: 5, claims: [inferred({ at: iso("2026-10-05T09:20:00Z"), after: iso("2026-10-05T08:50:00Z") })] });
    const [window] = [...accountWindows([switched, other], dismissed, { weekly: true }).values()][0]!;
    expect(window).toMatchObject({ claims: [], capacity: 100, used: 5 });
    // A dismissal 2 hours off names another claim.
    const far = { ...plan, dismissals: [{ ...dismissal, after: Date.parse("2026-10-05T11:00:00Z"), at: Date.parse("2026-10-05T11:00:00Z") }] };
    expect([...accountWindows([switched], far, { weekly: true }).values()][0]![0]).toMatchObject({ capacity: 200 });
    // Another week's end doesn't match.
    const elsewhere = { ...plan, dismissals: [{ ...dismissal, windowEndsAt: Date.parse("2026-10-09T03:00:00Z") }] };
    expect([...accountWindows([switched], elsewhere, { weekly: true }).values()][0]![0]).toMatchObject({ capacity: 200 });
    const recorded = row({ percent: 5, claims: [inferred({ recorded: true, after: iso("2026-10-05T09:00:00Z") })] });
    expect([...accountWindows([recorded], dismissed, { weekly: true }).values()][0]![0]).toMatchObject({ capacity: 200, dismissed: [] });
  });

  it("keeps matching when another Mac's narrower copy moves the claim's time back by days", () => {
    // Mac A slept over the weekend: last reading Friday 18:00, first after the drop Monday 09:00.
    const macA = row({ claims: [inferred({ after: iso("2026-10-02T18:00:00Z"), at: iso("2026-10-05T09:00:00Z") })] });
    const wide = { ...plan, dismissals: [{ ...dismissal, after: Date.parse("2026-10-02T18:00:00Z"), at: Date.parse("2026-10-05T09:00:00Z") }] };
    expect([...accountWindows([macA], wide, { weekly: true }).values()][0]![0]).toMatchObject({ claims: [], capacity: 100 });
    // Mac B read it Saturday: the merged claim is now Friday 20:00 to Saturday 10:00, 47 hours earlier.
    const macB = row({ user_id: "u2", device_id: "d2", claims: [inferred({ after: iso("2026-10-02T20:00:00Z"), at: iso("2026-10-03T10:00:00Z"), day: "2026-10-03" })] });
    const [window] = [...accountWindows([macA, macB], wide, { weekly: true }).values()][0]!;
    expect(window).toMatchObject({ claims: [], capacity: 100 });
    expect(window!.dismissed.map((claim) => new Date(claim.at).toISOString())).toEqual(["2026-10-03T10:00:00.000Z"]);
  });

  it("never counts the share used before today as today's", () => {
    // The week started Sunday, so without a reading before today Monday would count from 0: the claim's
    // reading before the drop (Sunday 20:00, at 16) shows that share was used before today. Marked as not
    // a reset, that reading was wrong and tells nothing: the provider's 5 counts from the week's start.
    const sunday = row({
      ends_at: iso("2026-10-11T00:00:00Z"), percent: 5, days: days([["2026-10-05", 21]]),
      claims: [inferred({ after: iso("2026-10-04T20:00:00Z") })],
    });
    expect(planBudget([sunday], plan, "2026-10-05", NOW, WEEKDAYS)).toMatchObject({ todayPercent: 5 });
    const off = { ...plan, dismissals: [{ ...dismissal, windowEndsAt: Date.parse("2026-10-11T00:00:00Z"), after: Date.parse("2026-10-04T20:00:00Z") }] };
    expect(planBudget([sunday], off, "2026-10-05", NOW, WEEKDAYS)).toMatchObject({ todayPercent: 5, leftPercent: 100 });
  });
});

const claudeWeek = (claims: object[], extra: object = {}) => ({
  provider: "claude", account: A, endsAt: END, periodHours: 168, percent: 5, observedAt: NOW.toISOString(),
  days: days([["2026-10-02", 6], ["2026-10-03", 12], ["2026-10-04", 16], ["2026-10-05", 21]]), claims, since: "2026-10-05T09:00:00Z", ...extra,
});
const wireClaim = { at: "2026-10-05T09:00:00Z", after: "2026-10-05T08:00:00Z", percent: 16, day: "2026-10-05", recorded: false };

async function setUp(claims: object[] = [wireClaim]) {
  const { owner, team, members } = await teamWith(["Bea"]);
  const bea = members[0]!;
  await api("PUT", "/v1/devices/device-aaaa-0001/usage", { token: owner.token, body: { ...upload([]), quotaWindows: [claudeWeek(claims)] } });
  await api("PUT", `/v1/teams/${team.id}/plans?today=2026-10-05`, {
    token: owner.token, body: { plans: [{ provider: "claude", name: "Max", monthlyCostUSD: 100, renewalDay: 1 }] },
  });
  return { owner, team, bea };
}

const mark = (teamID: string, token: string, body: object) =>
  api("PUT", `/v1/teams/${teamID}/plans/claim-dismissals?today=2026-10-05`, {
    token, body: { provider: "claude", account: A, windowEndsAt: END, at: "2026-10-05T09:00:00.000Z", dismissed: true, ...body },
  });

describe("claim dismissals over the API", () => {
  it("takes the claim out of the budget, quota, and history for the team, and counts it again on undo", async () => {
    const { owner, team, bea } = await setUp();
    const plans = async (token: string) => (await api("GET", `/v1/teams/${team.id}/plans?today=2026-10-05`, { token })).body.plans[0];
    const history = async () => (await api("GET", `/v1/teams/${team.id}/plans/history?today=2026-10-05&weeks=1`, { token: owner.token })).body.plans[0].weeks[0];
    const usageWeek = async () => (await api("GET", `/v1/teams/${team.id}/plans/usage-report?today=2026-10-05&weeks=1`, { token: owner.token })).body.plans[0].weeks[0];
    // Cached before the dismissal: it must not be served after.
    const first = await plans(owner.token);
    expect(first.budget.week).toEqual({ usedPercent: 21, capacityPercent: 200, segments: [16, 5], resets: 1 });
    expect(first.budget.perAccount[0].claims).toEqual([{ at: "2026-10-05T09:00:00.000Z", percent: 16, recorded: false, dismissed: false }]);
    expect(await history()).toMatchObject({ usedPercent: 21, capacityPercent: 200, resets: 1 });
    expect(await usageWeek()).toMatchObject({ resets: 1 });
    expect((await plans(bea.token)).budget.week.resets).toBe(1);

    const response = await mark(team.id, owner.token, {});
    expect(response.status).toBe(200);
    const after = response.body.plans[0];
    expect(after.budget.week).toBeUndefined();
    expect(after.budget).toMatchObject({ todayPercent: 0, leftPercent: 95 });
    expect(after.budget.perAccount[0]).toMatchObject({ percent: 5, claims: [{ percent: 16, recorded: false, dismissed: true }] });
    // Members see it too: the dismissal is the team's, and the cached report went.
    const asBea = await plans(bea.token);
    expect(asBea.budget.week).toBeUndefined();
    expect(asBea.budget.perAccount[0]).toMatchObject({ percent: 5, claims: [{ dismissed: true }] });
    expect(asBea.budget.perAccount[0].account).toBeUndefined();
    const week = await history();
    expect(week).toMatchObject({ percent: 5 });
    expect(week.resets).toBeUndefined();
    expect((await usageWeek()).resets).toBeUndefined();

    // Marking it again changes nothing; another Mac's copy of the claim, a bit later, stays dismissed.
    expect((await mark(team.id, owner.token, {})).status).toBe(200);
    await api("PUT", "/v1/devices/device-bbbb-0002/usage", {
      token: bea.token,
      body: { ...upload([]), quotaWindows: [claudeWeek([{ ...wireClaim, at: "2026-10-05T09:25:00Z", after: "2026-10-05T08:40:00Z" }], { since: "2026-10-05T09:25:00Z" })] },
    });
    expect((await plans(owner.token)).budget.week).toBeUndefined();

    const restored = (await mark(team.id, owner.token, { at: "2026-10-05T09:05:00.000Z", dismissed: false })).body.plans[0];
    expect(restored.budget.week).toMatchObject({ usedPercent: 21, capacityPercent: 200, resets: 1 });
    expect(restored.budget.perAccount[0].claims).toMatchObject([{ dismissed: false }]);
    expect((await history()).resets).toBe(1);
  });

  it("keeps a claim dismissed when a narrower copy arrives later, and still undoes it", async () => {
    const weekend = { ...wireClaim, after: "2026-10-02T18:00:00Z", at: "2026-10-05T09:00:00Z" };
    const { owner, team, bea } = await setUp([weekend]);
    expect((await mark(team.id, owner.token, { at: "2026-10-05T09:00:00.000Z" })).status).toBe(200);
    // Bea's Mac read the drop on Saturday: the merged claim moves to Saturday 10:00.
    await api("PUT", "/v1/devices/device-bbbb-0002/usage", {
      token: bea.token,
      body: {
        ...upload([]),
        quotaWindows: [claudeWeek([{ ...wireClaim, after: "2026-10-02T20:00:00Z", at: "2026-10-03T10:00:00Z", day: "2026-10-03" }], { since: "2026-10-03T10:00:00Z" })],
      },
    });
    const plans = (await api("GET", `/v1/teams/${team.id}/plans?today=2026-10-05`, { token: owner.token })).body.plans[0];
    expect(plans.budget.week).toBeUndefined();
    expect(plans.budget.perAccount[0].claims).toEqual([{ at: "2026-10-03T10:00:00.000Z", percent: 16, recorded: false, dismissed: true }]);
    // Undo names the claim as the report shows it now.
    const restored = (await mark(team.id, owner.token, { at: "2026-10-03T10:00:00.000Z", dismissed: false })).body.plans[0];
    expect(restored.budget.week).toMatchObject({ capacityPercent: 200, resets: 1 });
    expect(restored.budget.perAccount[0].claims).toMatchObject([{ dismissed: false }]);
  });

  it("refuses a recorded claim, a claim that isn't there, and bad input", async () => {
    const { owner, team } = await setUp([{ ...wireClaim, after: wireClaim.at, recorded: true }]);
    const recorded = await mark(team.id, owner.token, {});
    expect(recorded.status).toBe(400);
    expect(recorded.body.error.message).toMatch(/GodUsage claimed/);
    expect((await mark(team.id, owner.token, { at: "2026-10-06T09:00:00Z" })).status).toBe(404);
    expect((await mark(team.id, owner.token, { at: "nope" })).status).toBe(400);
    expect((await mark(team.id, owner.token, { dismissed: "yes" })).status).toBe(400);
    expect((await mark(team.id, owner.token, { provider: "Claude!" })).status).toBe(400);
    expect((await mark(team.id, owner.token, { windowEndsAt: "2024-01-01T00:00:00Z" })).status).toBe(400);
  });

  it("lets only owners mark claims, and keeps a team's dismissals to that team", async () => {
    const { owner, team, bea } = await setUp();
    expect((await mark(team.id, bea.token, {})).status).toBe(403);
    const other = await teamWith([]);
    expect((await mark(team.id, other.owner.token, {})).status).toBe(404);
    // The owner's own other team sees the same windows with the claim still counted.
    const second = (await api("POST", "/v1/teams", { token: owner.token, body: { name: "Second" } })).body;
    await api("PUT", `/v1/teams/${second.team.id}/plans?today=2026-10-05`, {
      token: owner.token, body: { plans: [{ provider: "claude", name: "Max", monthlyCostUSD: 100, renewalDay: 1 }] },
    });
    expect((await mark(team.id, owner.token, {})).status).toBe(200);
    const elsewhere = (await api("GET", `/v1/teams/${second.team.id}/plans?today=2026-10-05`, { token: owner.token })).body.plans[0];
    expect(elsewhere.budget.week).toMatchObject({ resets: 1 });
  });
});
