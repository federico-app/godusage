import { describe, expect, it } from "vitest";
import { api, teamWith } from "./support";

describe("team time zone", () => {
  it("starts in Europe/Rome and only owners change it", async () => {
    const { owner, team, members } = await teamWith(["Bea"]);
    expect(team.timeZone).toBe("Europe/Rome");

    expect((await api("PATCH", `/v1/teams/${team.id}`, { token: members[0]!.token, body: { timeZone: "Asia/Shanghai" } })).status).toBe(403);
    const changed = await api("PATCH", `/v1/teams/${team.id}`, { token: owner.token, body: { timeZone: "Asia/Shanghai" } });
    expect(changed.status).toBe(200);
    expect(changed.body.team.timeZone).toBe("Asia/Shanghai");
    expect((await api("GET", `/v1/teams/${team.id}`, { token: members[0]!.token })).body.team.timeZone).toBe("Asia/Shanghai");
    expect((await api("GET", "/v1/teams", { token: members[0]!.token })).body.teams[0].timeZone).toBe("Asia/Shanghai");
  });

  it.each([["an unknown zone", "Mars/Olympus"], ["an empty one", ""], ["a number", 2]])("rejects %s", async (_label, timeZone) => {
    const { owner, team } = await teamWith([]);
    const response = await api("PATCH", `/v1/teams/${team.id}`, { token: owner.token, body: { timeZone } });
    expect(response.status).toBe(400);
    expect((await api("GET", `/v1/teams/${team.id}`, { token: owner.token })).body.team.timeZone).toBe("Europe/Rome");
  });

  it("dates Today in the team's zone when the request names no day", async () => {
    const { owner, team } = await teamWith([]);
    // 23:30 UTC on Oct 5 is already Oct 6 in Rome (UTC+2 in summer time), still Oct 5 in New York.
    const now = new Date("2026-10-05T23:30:00Z");
    const today = async () => (await api("GET", `/v1/teams/${team.id}/stats?range=today`, { token: owner.token, now })).body.stats.range.to;
    expect(await today()).toBe("2026-10-06");

    await api("PATCH", `/v1/teams/${team.id}`, { token: owner.token, body: { timeZone: "America/New_York" } });
    expect(await today()).toBe("2026-10-05");
  });

  it("follows Italian standard time in winter", async () => {
    const { owner, team } = await teamWith([]);
    // 23:30 UTC on Dec 15 is 00:30 on Dec 16 in Rome (UTC+1 in winter).
    const now = new Date("2026-12-15T23:30:00Z");
    const response = await api("GET", `/v1/teams/${team.id}/stats?range=today`, { token: owner.token, now });
    expect(response.body.stats.range.to).toBe("2026-12-16");
    // At 22:30 UTC it is 23:30 in Rome: still Dec 15.
    const earlier = await api("GET", `/v1/teams/${team.id}/stats?range=today`, { token: owner.token, now: new Date("2026-12-15T22:30:00Z") });
    expect(earlier.body.stats.range.to).toBe("2026-12-15");
  });

  it("keeps the day the app asks for", async () => {
    const { owner, team } = await teamWith([]);
    const response = await api("GET", `/v1/teams/${team.id}/stats?range=today&today=2026-10-04`, { token: owner.token, now: new Date("2026-10-05T12:00:00Z") });
    expect(response.body.stats.range.to).toBe("2026-10-04");
  });
});
