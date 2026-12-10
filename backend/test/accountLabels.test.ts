import { describe, expect, it } from "vitest";
import { env } from "./env";
import { api, NOW, teamWith, upload } from "./support";

const DAY = "2026-10-05";
const WORK = "a".repeat(64);
const DEV = "b".repeat(64);
const MAC_A = "device-aaaa-0001";
const MAC_B = "device-bbbb-0002";
const at = (minutes: number) => new Date(NOW.getTime() + minutes * 60_000);

interface Split {
  account: string;
  cost: number;
  label?: unknown;
}

/** One Mac's upload: every Claude account sent on its own, each with its label. */
function splitUpload(accounts: Split[], extra: Record<string, unknown> = {}) {
  return {
    ...upload([]),
    providers: accounts.map((entry) => ({
      provider: "claude",
      scope: "device",
      account: entry.account,
      split: true,
      ...(entry.label === undefined ? {} : { label: entry.label }),
      days: [{ date: DAY, tokens: Math.round(entry.cost * 100), costUSD: entry.cost }],
    })),
    ...extra,
  };
}

async function put(token: string, device: string, body: unknown, now = NOW) {
  return api("PUT", `/v1/devices/${device}/usage`, { token, body, now });
}

async function memberStats(token: string, teamID: string, userID: string, now = NOW, sort = "cost") {
  const response = await api("GET", `/v1/teams/${teamID}/stats?range=today&today=${DAY}&sort=${sort}`, { token, now });
  expect(response.status).toBe(200);
  return response.body.stats.members.find((member: { userID: string }) => member.userID === userID);
}

describe("account labels", () => {
  it("validates labels: split entries only, at most 200 characters, no control characters, trimmed", async () => {
    const { team, members } = await teamWith(["Fede"]);
    const fede = members[0]!;
    const folded = { ...upload([{ provider: "claude", days: [{ date: DAY, tokens: 1, costUSD: 1 }] }]) };
    const labeledFolded = { ...folded, providers: [{ ...folded.providers[0]!, label: "dev@example.com (Dev)" }] };
    expect((await put(fede.token, MAC_A, labeledFolded)).status).toBe(400);
    expect((await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 1, label: "x".repeat(201) }]))).status).toBe(400);
    expect((await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 1, label: "dev@example.com\n(Dev)" }]))).status).toBe(400);
    expect((await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 1, label: 42 }]))).status).toBe(400);
    // An empty label is no label, also on a folded entry.
    expect((await put(fede.token, MAC_A, { ...folded, providers: [{ ...folded.providers[0]!, label: "  " }] })).status).toBe(200);

    expect((await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 1, label: "x".repeat(200) }]))).status).toBe(200);
    expect((await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 1, label: "  dev@example.com (Dev)  " }]))).status).toBe(200);
    expect((await memberStats(fede.token, team.id, fede.userID, at(11))).accounts).toEqual([
      { provider: "claude", account: DEV, label: "dev@example.com (Dev)", tokens: 100, costUSD: 1 },
    ]);
  });

  it("lists each labeled account on one Mac, largest first, counted in the member's totals", async () => {
    const { owner, team, members } = await teamWith(["Fede"]);
    const fede = members[0]!;
    const body = splitUpload([
      { account: DEV, cost: 23.61, label: "dev@example.com (Dev)" },
      { account: WORK, cost: 50.2, label: "work@example.com (Work)" },
    ]);
    expect((await put(fede.token, MAC_A, body)).status).toBe(200);
    const stats = await memberStats(owner.token, team.id, fede.userID);
    expect(stats.costUSD).toBeCloseTo(73.81, 4);
    expect(stats.accounts).toEqual([
      { provider: "claude", account: WORK, label: "work@example.com (Work)", tokens: 5020, costUSD: 50.2 },
      { provider: "claude", account: DEV, label: "dev@example.com (Dev)", tokens: 2361, costUSD: 23.61 },
    ]);
    // Sorted by the requested metric.
    expect((await memberStats(owner.token, team.id, fede.userID, NOW, "tokens")).accounts.map((row: { account: string }) => row.account)).toEqual([WORK, DEV]);
    // Members without labeled accounts get an empty list.
    expect((await memberStats(owner.token, team.id, owner.userID)).accounts).toEqual([]);
  });

  it("sums one account across Macs and takes the label from the newest upload", async () => {
    const { team, members } = await teamWith(["Fede"]);
    const fede = members[0]!;
    await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 2, label: "Old Name" }]), at(0));
    await put(fede.token, MAC_B, splitUpload([{ account: DEV, cost: 3, label: "dev@example.com (Dev)" }]), at(1));
    expect((await memberStats(fede.token, team.id, fede.userID, at(2))).accounts).toEqual([
      { provider: "claude", account: DEV, label: "dev@example.com (Dev)", tokens: 500, costUSD: 5 },
    ]);
    // Mac A uploads again later: its label is now the newest.
    await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 2, label: "Old Name" }]), at(20));
    expect((await memberStats(fede.token, team.id, fede.userID, at(31))).accounts).toEqual([
      { provider: "claude", account: DEV, label: "Old Name", tokens: 500, costUSD: 5 },
    ]);
  });

  it("leaves out accounts excluded from the team, unlabeled accounts, and empty ones", async () => {
    const { team, members } = await teamWith(["Fede"]);
    const fede = members[0]!;
    const friends = (await api("POST", "/v1/teams", { token: fede.token, body: { name: "Friends" } })).body.team;
    const third = "c".repeat(64);
    const unlabeled = "d".repeat(64);
    const body = splitUpload(
      [
        { account: WORK, cost: 5, label: "work@example.com (Work)" },
        { account: DEV, cost: 7, label: "dev@example.com (Dev)" },
        { account: third, cost: 0, label: "idle@example.com" },
        { account: unlabeled, cost: 4 },
      ],
      { excludedAccounts: [{ team: team.id, provider: "claude", account: DEV }] },
    );
    expect((await put(fede.token, MAC_A, body)).status).toBe(200);
    const work = await memberStats(fede.token, team.id, fede.userID);
    expect(work.costUSD).toBe(9);
    expect(work.accounts.map((row: { account: string }) => row.account)).toEqual([WORK]);
    const other = await memberStats(fede.token, friends.id, fede.userID);
    expect(other.costUSD).toBe(16);
    expect(other.accounts.map((row: { account: string }) => row.account)).toEqual([DEV, WORK]);
  });

  it("keeps labels a partial upload doesn't carry, and a full upload replaces them", async () => {
    const { team, members } = await teamWith(["Fede"]);
    const fede = members[0]!;
    await put(fede.token, MAC_A, splitUpload([
      { account: WORK, cost: 5, label: "work@example.com (Work)" },
      { account: DEV, cost: 7, label: "dev@example.com (Dev)" },
    ]), at(0));
    // Only the work account moved: the partial upload carries it alone, with a new label.
    expect((await put(fede.token, MAC_A, splitUpload([{ account: WORK, cost: 6, label: "work@example.com (Work Org)" }], { partial: true }), at(1))).status).toBe(200);
    expect((await memberStats(fede.token, team.id, fede.userID, at(12))).accounts).toEqual([
      { provider: "claude", account: DEV, label: "dev@example.com (Dev)", tokens: 700, costUSD: 7 },
      { provider: "claude", account: WORK, label: "work@example.com (Work Org)", tokens: 600, costUSD: 6 },
    ]);
    // A partial upload that carries an account without its label keeps the stored one too.
    await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 8 }], { partial: true }), at(13));
    const labels = () => env.db.query<{ slot: string; label: string }>("SELECT slot, label FROM account_labels WHERE user_id = $1 ORDER BY slot", [fede.userID]);
    expect(await labels()).toEqual([
      { slot: WORK, label: "work@example.com (Work Org)" },
      { slot: DEV, label: "dev@example.com (Dev)" },
    ]);
    // A full upload without the dev account's label drops it.
    await put(fede.token, MAC_A, splitUpload([{ account: WORK, cost: 6, label: "work@example.com (Work Org)" }, { account: DEV, cost: 8 }]), at(14));
    expect(await labels()).toEqual([{ slot: WORK, label: "work@example.com (Work Org)" }]);
  });

  it("shows a new label on the board at once after the minimum age, and removes labels with the Mac", async () => {
    const { team, members } = await teamWith(["Fede"]);
    const fede = members[0]!;
    await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 1, label: "Before" }]), at(0));
    expect((await memberStats(fede.token, team.id, fede.userID, at(1))).accounts[0].label).toBe("Before");
    // Same usage, new label: the board counts as stale once its minimum age has passed.
    await put(fede.token, MAC_A, splitUpload([{ account: DEV, cost: 1, label: "After" }]), at(2));
    expect((await memberStats(fede.token, team.id, fede.userID, at(7))).accounts[0].label).toBe("After");

    expect((await api("DELETE", `/v1/devices/${MAC_A}`, { token: fede.token, now: at(8) })).status).toBe(204);
    expect(await env.db.query("SELECT 1 FROM account_labels WHERE user_id = $1", [fede.userID])).toEqual([]);
    expect((await memberStats(fede.token, team.id, fede.userID, at(9))).accounts).toEqual([]);
  });
});
