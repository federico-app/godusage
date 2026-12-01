import { randomBytes } from "node:crypto";
import { describe, expect, it } from "vitest";
import { env } from "./env";
import { api, NOW, signIn, teamWith } from "./support";

const at = (ms: number) => new Date(NOW.getTime() + ms);
const iso = (ms: number) => at(ms).toISOString();
const MIN = 60_000;
const HOUR = 60 * MIN;

/** A fresh account fingerprint per test, so tests sharing the file's schema never meet. */
const newAccount = () => randomBytes(32).toString("hex");

function reading(resetsInMs = 2 * HOUR) {
  return {
    schema: 1,
    windows: [
      { key: "five_hour", percent: 42, resetsAt: iso(resetsInMs) },
      { key: "seven_day", percent: 10.5, resetsAt: iso(3 * 24 * HOUR) },
      { key: "weekly_scoped:Opus", percent: 3, resetsAt: null },
    ],
    extraUsage: { usedCents: 1234, monthlyLimitCents: 5000 },
  };
}

const grantStatus = {
  eligible: true,
  grants: [{ id: "grant-1", resets_left: 1, ends_at: iso(30 * 24 * HOUR), clears: ["five_hour", "seven_day"] }],
  next_grant_id: "grant-1",
};

interface SyncOptions {
  deviceID?: string;
  intent?: "auto" | "manual" | "afterClaim";
  report?: unknown;
  now?: Date;
}

function sync(token: string, account: string, options: SyncOptions = {}) {
  return api("POST", "/v1/claude-usage/sync", {
    token,
    now: options.now ?? NOW,
    body: { deviceID: options.deviceID ?? "mac-00000001", account, intent: options.intent ?? "auto", report: options.report ?? null },
  });
}

const ok = (resetsInMs?: number, grants?: unknown) => ({ outcome: "ok", reading: reading(resetsInMs), grants: grants ?? null, retryAfterSeconds: null });

async function syncRows(userID: string) {
  return env.db.query<{ device_id: string }>("SELECT device_id FROM claude_usage_sync WHERE user_id = $1", [userID]);
}

describe("Claude usage sync", () => {
  it("needs a session from a Mac", async () => {
    expect((await api("POST", "/v1/claude-usage/sync", { body: { deviceID: "mac-00000001", account: newAccount(), intent: "auto" } })).status).toBe(401);
    const mac = await signIn();
    const code = await api("POST", "/v1/auth/pairing", { token: mac.token });
    const phone = await api("POST", "/v1/auth/pairing/exchange", { body: { code: code.body.code, deviceName: "iPhone" } });
    expect((await sync(phone.body.token, newAccount())).status).toBe(403);
  });

  it("refuses malformed requests without storing anything", async () => {
    const mac = await signIn();
    const account = newAccount();
    const bad = async (body: Record<string, unknown>) =>
      (await api("POST", "/v1/claude-usage/sync", { token: mac.token, body: { deviceID: "mac-00000001", account, intent: "auto", ...body } })).status;
    expect(await bad({ account: "ABC" })).toBe(400);
    expect(await bad({ deviceID: "x" })).toBe(400);
    expect(await bad({ intent: "now" })).toBe(400);
    expect(await bad({ report: { outcome: "ok", reading: null } })).toBe(400);
    const withWindow = (window: object) => ({ report: { outcome: "ok", reading: { ...reading(), windows: [window] } } });
    expect(await bad(withWindow({ key: "five_hour", percent: 1001, resetsAt: null }))).toBe(400);
    expect(await bad(withWindow({ key: "five_hour", percent: Number.NaN, resetsAt: null }))).toBe(400);
    expect(await bad(withWindow({ key: "five_hour", percent: 5, resetsAt: iso(9 * 24 * HOUR) }))).toBe(400);
    expect(await bad(withWindow({ key: "five_hour", percent: 5, resetsAt: iso(-2 * HOUR) }))).toBe(400);
    expect(await bad(withWindow({ key: "five_hour", percent: 5, resetsAt: "soon" }))).toBe(400);
    expect(await bad(withWindow({ key: "Five Hour", percent: 5, resetsAt: null }))).toBe(400);
    expect(await bad(withWindow({ key: `weekly_scoped:${"x".repeat(41)}`, percent: 5, resetsAt: null }))).toBe(400);
    const nine = Array.from({ length: 9 }, (_, index) => ({ key: `w${index}`, percent: 1, resetsAt: null }));
    expect(await bad({ report: { outcome: "ok", reading: { ...reading(), windows: nine } } })).toBe(400);
    expect(await bad({ report: { outcome: "ok", reading: { ...reading(), extraUsage: { usedCents: 1.5, monthlyLimitCents: null } } } })).toBe(400);
    expect(await bad({ report: { ...ok(), grants: { checked: true, status: { ...grantStatus, grants: [{ id: "g", resets_left: 1, ends_at: iso(401 * 24 * HOUR), clears: [] }] } } } })).toBe(400);
    expect(await bad({ report: { ...ok(), grants: { checked: true, status: { ...grantStatus, grants: [{ id: "g".repeat(129), resets_left: 1, ends_at: null, clears: [] }] } } } })).toBe(400);
    expect(await bad({ report: { ...ok(), grants: { checked: true, status: { ...grantStatus, grants: [{ id: "g", resets_left: 1, clears: Array(9).fill("x") }] } } } })).toBe(400);
    expect(await bad({ report: { outcome: "rateLimited", retryAfterSeconds: 86_401 } })).toBe(400);
    expect(await bad({ report: { ...ok(), ageSeconds: 601 } })).toBe(400);
    expect(await bad({ report: { ...ok(), ageSeconds: -1 } })).toBe(400);
    expect(await bad({ padding: "x".repeat(17 * 1024) })).toBe(413);
    expect(await syncRows(mac.userID)).toEqual([]);
  });

  it("tells the first Mac to fetch and the next one to wait for it", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    const first = await sync(owner.token, account);
    expect(first.status).toBe(200);
    expect(first.body).toEqual({
      serverNow: NOW.toISOString(),
      action: "fetch",
      reading: null,
      observedAt: null,
      grants: null,
      grantsCheckedAt: null,
      blockedUntil: null,
      retryAt: null,
      checkGrants: true,
    });
    const second = await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(10_000) });
    expect(second.body).toMatchObject({ action: "wait", retryAt: iso(2 * MIN) });
    // The same user's other Mac waits too; the fetching Mac itself is told to fetch again.
    expect((await sync(owner.token, account, { deviceID: "mac-00000003" })).body.action).toBe("wait");
    expect((await sync(owner.token, account)).body.action).toBe("fetch");
  });

  it("lets exactly one of many simultaneous callers fetch", async () => {
    const { owner, members } = await teamWith(["B", "C", "D", "E", "F"]);
    const account = newAccount();
    const responses = await Promise.all([owner, ...members].map((user, index) => sync(user.token, account, { deviceID: `mac-0000000${index}` })));
    expect(responses.map((response) => response.status)).toEqual(Array(6).fill(200));
    expect(responses.filter((response) => response.body.action === "fetch")).toHaveLength(1);
    expect(responses.filter((response) => response.body.action === "wait")).toHaveLength(5);
  });

  it("shares a reported reading until it is stale or a window resets", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    await sync(owner.token, account);
    const reported = await sync(owner.token, account, { report: ok(20 * MIN), now: at(5_000) });
    expect(reported.body).toMatchObject({ action: "use", reading: reading(20 * MIN), observedAt: iso(5_000) });

    const peer = await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(MIN) });
    expect(peer.body).toMatchObject({ action: "use", reading: reading(20 * MIN), observedAt: iso(5_000), retryAt: null });
    // Manual refreshes fetch even with a fresh reading, and still get it to show meanwhile.
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", intent: "manual", now: at(2 * MIN) })).body).toMatchObject({
      action: "fetch",
      reading: reading(20 * MIN),
    });
    // Stale after 15 minutes (less 30 seconds).
    const stale = await sync(owner.token, account, { now: at(5_000 + 15 * MIN - 30_000) });
    expect(stale.body).toMatchObject({ action: "fetch", reading: reading(20 * MIN) });
  });

  it("fetches again once a window of the reading has reset", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    await sync(owner.token, account, { report: ok(5 * MIN) });
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(4 * MIN) })).body.action).toBe("use");
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(5 * MIN) })).body.action).toBe("fetch");
  });

  it("keeps a reading fresh when a window was already past its reset when read", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    // Anthropic still reports a window that reset 30 minutes ago: that doesn't make every Mac fetch.
    await sync(owner.token, account, { report: ok(-30 * MIN) });
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(MIN) })).body.action).toBe("use");
  });

  it("blocks at least a minute and counts one report's Retry-After up to an hour", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    const zero = await sync(owner.token, account, { report: { outcome: "rateLimited", reading: null, grants: null, retryAfterSeconds: 0 } });
    expect(zero.body).toMatchObject({ action: "wait", blockedUntil: iso(MIN) });
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(30_000) })).body).toMatchObject({ action: "wait", retryAt: iso(MIN) });

    const other = newAccount();
    const day = await sync(owner.token, other, { report: { outcome: "rateLimited", reading: null, grants: null, retryAfterSeconds: 86_400 } });
    expect(day.body.blockedUntil).toBe(iso(HOUR));
  });

  it("doesn't let a late ok report clear a newer block", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    const limited = { outcome: "rateLimited", reading: null, grants: null, retryAfterSeconds: 3600 };
    await sync(members[0]!.token, account, { deviceID: "mac-00000002", report: limited, now: at(5 * MIN) });
    // The owner's reading was taken 10 minutes ago, before Bea's 429: the block stays.
    const late = await sync(owner.token, account, { report: { ...ok(), ageSeconds: 600 }, now: at(6 * MIN) });
    expect(late.body).toMatchObject({ action: "wait", blockedUntil: iso(65 * MIN), observedAt: iso(-4 * MIN), reading: reading() });
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(7 * MIN) })).body.action).toBe("wait");
    // A reading taken after the 429 clears it.
    const after = await sync(owner.token, account, { report: { ...ok(), ageSeconds: 60 }, now: at(8 * MIN) });
    expect(after.body).toMatchObject({ action: "use", blockedUntil: null, observedAt: iso(7 * MIN) });
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(9 * MIN) })).body.action).toBe("use");
  });

  it("lets another Mac fetch once the lease runs out", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    await sync(owner.token, account);
    const bea = (ms: number) => sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(ms) });
    expect((await bea(119_000)).body).toMatchObject({ action: "wait", retryAt: iso(120_000) });
    expect((await bea(120_000)).body.action).toBe("fetch");
  });

  it("blocks every intent after a 429, stretches repeated ones, and clears on success", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    const limited = (seconds: number | null) => ({ outcome: "rateLimited", reading: null, grants: null, retryAfterSeconds: seconds });
    await sync(owner.token, account);
    const first = await sync(owner.token, account, { report: limited(3600) });
    expect(first.body).toMatchObject({ action: "wait", blockedUntil: iso(HOUR), retryAt: iso(HOUR) });
    for (const intent of ["auto", "manual", "afterClaim"] as const) {
      expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", intent, now: at(MIN) })).body).toMatchObject({
        action: "wait",
        blockedUntil: iso(HOUR),
      });
    }
    // The second 429 in a row waits 1.5×, the third and later 2×, at most 6 hours.
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(HOUR) })).body.action).toBe("fetch");
    const second = await sync(members[0]!.token, account, { deviceID: "mac-00000002", report: limited(3600), now: at(HOUR) });
    expect(second.body.blockedUntil).toBe(iso(HOUR + 1.5 * HOUR));
    const third = await sync(owner.token, account, { report: limited(3600), now: at(2.5 * HOUR) });
    expect(third.body.blockedUntil).toBe(iso(2.5 * HOUR + 2 * HOUR));
    // A report's Retry-After counts up to an hour, so the longest block is 2 hours.
    const capped = await sync(owner.token, account, { report: limited(86_400), now: at(4.5 * HOUR) });
    expect(capped.body.blockedUntil).toBe(iso(4.5 * HOUR + 2 * HOUR));
    // Without Retry-After: 5 minutes, stretched.
    const defaulted = await sync(owner.token, account, { report: limited(null), now: at(11 * HOUR) });
    expect(defaulted.body.blockedUntil).toBe(iso(11 * HOUR + 2 * 300_000));

    const success = await sync(owner.token, account, { report: ok(12 * HOUR), now: at(11.5 * HOUR) });
    expect(success.body).toMatchObject({ action: "use", blockedUntil: null });
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(11.5 * HOUR + MIN) })).body.action).toBe("use");
    // The count starts over: the next 429 waits plain Retry-After.
    const again = await sync(owner.token, account, { report: limited(600), now: at(12 * HOUR) });
    expect(again.body.blockedUntil).toBe(iso(12 * HOUR + 600_000));
  });

  it("backs everyone off for a minute after a failed fetch", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    await sync(owner.token, account);
    const failed = await sync(owner.token, account, { report: { outcome: "failed", reading: null, grants: null, retryAfterSeconds: null }, now: at(5_000) });
    expect(failed.body).toMatchObject({ action: "wait", retryAt: iso(65_000), blockedUntil: null });
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(10_000) })).body).toMatchObject({ action: "wait", retryAt: iso(65_000) });
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(65_000) })).body.action).toBe("fetch");
  });

  it("shares only with teammates, and stops when one leaves the team", async () => {
    const { owner, team, members } = await teamWith(["Bea"]);
    const stranger = await signIn("Stranger");
    const account = newAccount();
    await sync(owner.token, account, { report: ok(undefined, { checked: true, status: grantStatus }) });

    const theirs = await sync(stranger.token, account, { deviceID: "mac-00000009", now: at(MIN) });
    expect(theirs.body).toMatchObject({ action: "fetch", reading: null, grants: null, checkGrants: true });

    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(MIN) })).body.action).toBe("use");
    const left = await api("DELETE", `/v1/teams/${team.id}/members/${members[0]!.userID}`, { token: members[0]!.token });
    expect(left.status).toBe(204);
    expect((await sync(members[0]!.token, account, { deviceID: "mac-00000002", now: at(2 * MIN) })).body).toMatchObject({ action: "fetch", reading: null });
  });

  it("asks for the reset grants hourly and after a claim", async () => {
    const { owner, members } = await teamWith(["Bea"]);
    const account = newAccount();
    expect((await sync(owner.token, account)).body.checkGrants).toBe(true);
    const reported = await sync(owner.token, account, { report: ok(undefined, { checked: true, status: grantStatus }), now: at(5_000) });
    expect(reported.body).toMatchObject({ grants: grantStatus, grantsCheckedAt: iso(5_000) });

    const bea = (ms: number, intent: SyncOptions["intent"] = "auto") => sync(members[0]!.token, account, { deviceID: "mac-00000002", intent, now: at(ms) });
    expect((await bea(20 * MIN)).body).toMatchObject({ action: "fetch", checkGrants: false, grants: grantStatus });
    expect((await bea(25 * MIN, "afterClaim")).body).toMatchObject({ action: "fetch", checkGrants: true });
    const hourLater = await sync(owner.token, account, { now: at(5_000 + HOUR) });
    expect(hourLater.body).toMatchObject({ action: "fetch", checkGrants: true });

    // "Checked, not in the program" is a check too: JSON null with its time.
    const none = await sync(owner.token, account, { report: ok(undefined, { checked: true, status: null }), now: at(5_000 + HOUR) });
    expect(none.body).toMatchObject({ grants: null, grantsCheckedAt: iso(5_000 + HOUR) });
    expect((await bea(HOUR + 20 * MIN)).body).toMatchObject({ action: "fetch", checkGrants: false });
  });

  it("is in the export and goes with the Mac or the account", async () => {
    const mac = await signIn();
    const account = newAccount();
    await sync(mac.token, account, { report: ok() });
    await sync(mac.token, account, { deviceID: "mac-00000002" });

    const exported = await api("GET", "/v1/me/export", { token: mac.token });
    expect(exported.status).toBe(200);
    const rows = exported.body.claudeUsageSync;
    expect(rows).toHaveLength(2);
    expect(rows[0]).toMatchObject({ device_id: "mac-00000001", account_key: account, reading: reading(), observed_at: NOW.toISOString() });

    // Signing out of a Mac that never uploaded usage still removes its sync rows.
    expect((await api("DELETE", "/v1/devices/mac-00000002", { token: mac.token })).status).toBe(204);
    expect((await syncRows(mac.userID)).map((row) => row.device_id)).toEqual(["mac-00000001"]);
    expect((await api("DELETE", "/v1/me", { token: mac.token })).status).toBe(204);
    expect(await syncRows(mac.userID)).toEqual([]);
  });

  it("deletes rows no Mac touched for 8 days", async () => {
    const idle = await signIn();
    const active = await signIn();
    await sync(idle.token, newAccount(), { report: ok() });
    await sync(active.token, newAccount(), { now: at(8 * 24 * HOUR - MIN) });
    expect(await syncRows(idle.userID)).toHaveLength(1);
    await sync(active.token, newAccount(), { now: at(8 * 24 * HOUR + MIN) });
    expect(await syncRows(idle.userID)).toEqual([]);
    expect(await syncRows(active.userID)).toHaveLength(2);
  });
});
