# Teams Backend

The teams backend lets people create a team, invite friends with a link, and compare their AI usage on a leaderboard. It lives in `backend/`: a Node server on Postgres and Redis, run by Coolify on our own server from `backend/docker-compose.yml`. The apps call it on its own domain (`api.godusage.com`, `api-dev.godusage.com`); a small Cloudflare Worker keeps the `workers.dev` hosts that apps before 1.1.0 call. The Mac app is its only writer. A shared team can also be viewed as a read-only web page.

## Architecture

```
app 1.1.0+ ──────────────────────────────────────────────────▶ api[-dev].godusage.com (Coolify)
app before 1.1.0 ──▶ godusage-api[-dev].…workers.dev ──────────▶        │
                     (proxy Worker, backend/proxy/:                     ▼
                      adds the public host and client IP)     api (backend/server/, Node) ──▶ postgres (data)
                                                                                         └──▶ redis (cache, rate limits)
```

- **api** (`backend/Dockerfile`): the routes in `backend/src/` behind a Node HTTP server (`server/main.ts`). It applies pending Postgres migrations at startup.
- **postgres**: all data (accounts, sessions, teams, usage). The schema is in `backend/migrations/`.
- **redis**: computed boards and rate-limit counters only. Losing it loses nothing: the next requests recompute.
- **proxy Worker** (`backend/proxy/`): apps before 1.1.0 call the `workers.dev` hosts, which cannot point at another server, so the Workers that used to run the backend now forward to Coolify. See [Proxy Worker](#proxy-worker).

The backend used to run as a Cloudflare Worker on D1. D1's free plan (5M rows read a day) cut production off, so it moved; the D1 schema history stays in `backend/d1-migrations/` for reading D1 exports.

## What it stores

- **Accounts:** the Sign in with Apple user id (`sub`) and a display name the user chooses. No email, no Apple name.
- **Sessions:** only the SHA-256 hash of each session token. A session expires after 180 days without use. A session made by [QR pairing](#qr-pairing) also keeps the name of the phone or iPad it belongs to, the model, OS version and app version it reports, and when it was last used (to the hour).
- **Pairing codes:** only the SHA-256 hash of each code, until it is used or replaced (three minutes at most).
- **Teams:** name, the account whose deletion deletes the team (`owner_id`, always one of its owners), one invite code, an optional public-board token, and the IANA time zone its days run in (`time_zone`, migration `0019`, `Europe/Rome` by default). Roles (`owner` or `member`) live on each membership; a team can have several owners.
- **Usage:** for each of the user's Macs, daily tokens and spend per provider and per model.
- **Account exclusions:** for each Mac, which account fingerprints it leaves out of which of the user's teams (see [Accounts left out of a team](#accounts-left-out-of-a-team)).
- **Account labels:** for each Mac, the address it shows for each account it sends apart, as the app's Settings shows it (e.g. `dev@example.com (Dev)`: the account's email and organization), per account fingerprint (`account_labels`). Teammates see it in the member's detail (see [Spend per account](#spend-per-account)). This is the only place the server keeps an email address.
- **Working hours and time zone:** each member's working days and hours in each team if they set them (`team_work_schedules`, one per member per team, removed when they leave the team), and the IANA time zone their Mac sent with its latest upload (`users.time_zone`), for Live Pace.
- **Claim dismissals:** the inferred claimed resets a team's owners marked as not a reset (`quota_claim_dismissals`: provider, account fingerprint, the window's reset, the claim's span (the last reading before the drop and the first after it), who marked it), per team, removed with the team and once the window is older than the 13 months of quota history (see **Not a reset** under [API](#api)).
- **Quota readings:** each Mac's readings of its accounts' open weekly windows (`quota_readings`: account fingerprint, the window's reset, when it was read, the share used so far with every claimed reset's share included), kept 36 hours, for Live Pace's pace of the last working hour.
- **Claude usage sync:** for each Mac and Claude account fingerprint, its latest Claude usage reading (each limit window's share and reset time, extra-usage spend and cap), its latest reset-grant status, and the lease and rate-limit block of [Claude usage sync](#claude-usage-sync) (`claude_usage_sync`). Teammates whose app reports the same Claude account fingerprint see it (the server can't verify that they use the account, so teammates are trusted). Rows no Mac touched for 8 days are deleted; signing out of the Mac removes its rows.
- **Spend pulses:** for each Mac, how much its spend grew in each five-minute window of the last seven days (growth between two uploads spread over the time between them), for [momentum](#momentum). The full history is kept: each upload replaces only the days in its window. No credentials, logs, prompts, project names, or account ids (accounts are named only by anonymous fingerprints, plus the account labels above).

Deleting an account deletes its sessions, Macs, usage, account labels, Claude usage sync rows, memberships, and the teams it owns.

## How usage is combined

Each Mac uploads its own last 30 days. A full upload replaces that Mac's days from its `windowStart` on (all of them, so a provider turned off disappears from those days) and keeps older days, so history builds up beyond the app's window. The server writes only what changed: rows the upload no longer has are deleted, changed rows are updated, and identical rows are left alone. Most uploads repeat the last one except for today. After its first upload, the app sends **partial** uploads (see [API](#api)) with only the provider-days that changed, so the server reads and rewrites a day or two instead of the whole window. Signing out of a Mac removes all of that Mac's days. Every provider entry has a scope:

- **device:** usage read from this Mac's own logs (Claude, Codex, Grok, and so on). A user's Macs are summed.
- **account:** usage that is already account-wide (Cursor). Only the Mac that uploaded most recently counts, so it is never double counted.

An account entry may carry `account`, an anonymous fingerprint of the provider account (a SHA-256 hex hash made on the Mac). A fingerprint that two or more of a team's members uploaded is a **shared account**: one seat several people log into. Its usage counts once (the newest upload from any member wins) in the team's totals, providers, days, and models, and in no member's totals, ranks, challenges, or Hall of Fame. Stats list it in `shared`: `{ provider, tokens, costUSD, members: [userID] }`. A fingerprint only one member uploaded stays theirs.

### Accounts left out of a team

A member can leave one of their accounts out of a team (a personal Claude plan beside the work one). The Mac sends that account as its own provider entry, with `split: true` and the account's fingerprint in `account`, and lists it in `excludedAccounts` with each team it is left out of. Usage rows keep the entry's `slot`: the fingerprint for a split entry, `''` for the provider's folded accounts. In a team the account is left out of, `src/teamUsage.ts` drops the member's rows with that slot and the fingerprint from shared-account detection, the ⚡ skips its pulses (kept per slot), and the Plans report skips its quota windows. Other teams count it as usual. A member's exclusion counts from any of their Macs. Changing exclusions drops the uploader's teams' cached results, so boards follow at once.

### Spend per account

The Mac sends each Claude account as its own `split: true` entry with a `label`: the account's address as the app's Settings shows it (email and organization). A split entry no team excludes counts in the member's totals like any other usage. Stats give each member `accounts`: `[{ provider, account, label, tokens, costUSD }]`, one entry per labeled split account (fingerprint) with usage in the range, summed across the member's Macs (account-scope rows from the newest Mac, as usual), sorted by the requested metric, and empty when there is none. When the member's Macs label one fingerprint differently, the label of the Mac that uploaded most recently wins. Accounts left out of the team, shared accounts, and viewers' usage are not listed, as in the rest of the member's totals. A label change counts as a usage change for [caching](#caching). The public board does not show labels.

The server keeps a small list of which fingerprints each user has uploaded, so finding shared accounts doesn't read anyone's usage history.

## Claude Usage Sync

Anthropic rate-limits its usage endpoint per Claude account, and up to six teammates may share one. So before calling it, a Mac asks `POST /v1/claude-usage/sync` (`src/claudeUsageSync.ts`), and reports what its last call returned. Only one Mac per account then calls Anthropic about every 15 minutes; the others reuse its reading.

- **Who shares:** the caller's own Macs and the Macs of anyone sharing a team with them whose app reports the same account fingerprint. The server can't verify that a Mac really uses the account, so teammates are trusted. Membership alone counts, even for an account left out of the team. Leaving the team stops the sharing at once.
- **Reports:** `ok` stores the reading, taken `ageSeconds` ago (0–600, default 0, for a report the app retried late), and clears the peers' rate-limit blocks set before that time. A newer block stays. `rateLimited` blocks the account for `retryAfterSeconds`, counted up to an hour (5 minutes without it), × 1.5 for the second 429 in a row and × 2 from the third. A block lasts at least a minute and at most 2 hours. `failed` makes peers wait a minute.
- **Decision**, per account under one Postgres advisory lock, so of many simultaneous callers exactly one fetches:
  1. A block in force → `wait` until it ends, whatever the intent.
  2. A reading just reported → `use`.
  3. A fresh reading (under 15 minutes less 30 seconds old, with no window that reset between the reading and now) and intent `auto` → `use`. `manual` and `afterClaim` skip it.
  4. After a `failed` report → `wait` a minute.
  5. Another Mac holds a lease and intent `auto` → `wait` until it ends.
  6. Otherwise `fetch`: this Mac holds a 2-minute lease. `checkGrants` asks it to read the reset grants too when the newest status is missing or an hour old, or after a claim.

Every answer carries the newest reading and grant status the caller may see, so a waiting Mac can show something.

## Caching

The app fetches stats on every popover open, every two minutes while it stays open, and after uploads, so computed results are kept in Redis per team (`src/teamCache.ts`): stats, challenges, plan reports, and champions.

- A result is reused for a minimum time even when the team's usage changed meanwhile: 5 minutes for Today and challenges, 10 for everything else.
- After that, it is reused while the team's usage has not changed. Every upload that changes stored usage bumps the uploader's teams' stats version.
- No result is ever served once it is 10 minutes old.
- Changes to members, names, plans, challenges, and removed Macs drop the team's cached results, so they show at once.

`computedAt` in the stats response says when the stats were computed. Leaderboard queries read only the days in their period (from covering indexes), and the year board never reads a second year. Combining Macs, accounts, and shared accounts happens in `src/teamUsage.ts`.

There is no daily read budget any more: it guarded D1's free-plan limit, and our own server has no per-row bill. Responses no longer carry `paused` (the apps treat a missing `paused` as false).

Day keys are each Mac's local calendar days. A stats request can pass the viewer's local `today` as the period's last day; the server accepts up to one day ahead of the UTC date and up to 400 days back (for last week's recap or a past month or year), and uses the UTC date otherwise. Ranges are Today, 7 Days, 30 Days, Year (365 days), and Month to Date (`mtd`: from the 1st to today, compared with the same days of the month before). Members are ranked by spend or by tokens; tied members share a rank. Each member carries `lastSyncAt`, the newest upload time across their Macs (ISO 8601, or null if none has uploaded); the apps and web boards show it as "updated 5m ago", then "not synced for N days" once it is more than 24 hours old. Each member also carries `appVersion`, the GodUsage version of that newest upload (null from apps before 1.0.8), shown after it as "· v1.0.8". Each member also carries `accounts`, their spend per labeled account (see [Spend per account](#spend-per-account)). Each member also carries `previous`, their rank and totals in the period just before (or null if they had no usage then), for the movement arrows.

## Reactions, champions, and challenges

- **Reactions:** a member can give each teammate 🔥 (`fire`), 👏 (`clap`), and 🤡 (`clown`), one of each per day. Reactions belong to the UTC day they were given in, so every day starts clean at midnight UTC. Nobody can react to themselves.
- **Champions:** the stats response lists the top spender of each of the last 12 complete calendar months among current members (the current month never counts until it is over). The server reuses a team's champions for up to 10 minutes, and recomputes them when its members change.
- **Challenges:** any member starts one for 7, 14, or 30 days, from today. Kinds: `lowest_spend` (least spend among members who spent anything), `most_models` (most different models), `most_tokens`, and `best_efficiency` (lowest cost per million tokens, with at least 100K tokens). Standings update live from usage in the window; once it has ended, the leaders are the winners. A team runs at most five at once. The creator or an owner can cancel one.

## Momentum

The ⚡ on boards (`src/momentum.ts`). Each upload adds how much the member's today grew since the previous upload to `spend_pulses`, in five-minute buckets kept seven days. Today is the upload's `localDay` (the Mac's calendar day, the day its Today board counts; the UTC day from apps that don't send it); growth on any other day, such as yesterday's row still filling in after midnight, never counts. Device-scope rows grow from that Mac's stored row; account-scope rows from the largest any of the user's Macs stored, so two Macs reporting one Cursor account count once; shared accounts count for no one. A row with nothing stored to grow from records nothing, since its whole day would look just spent: a device's first upload, a provider's first row of the day, a row a full upload dropped and later brings back, an account moved to its own slot.

The growth is spread evenly over the buckets between the baseline's upload (this Mac's previous upload; for an account row, the last upload of the Mac that stored the largest cost) and now, so a Mac that slept, went offline, or failed uploads for hours puts only its share of the gap in the last hour. A gap inside the current bucket stays in it, so a Mac uploading every few minutes counts as before. A gap longer than the seven days kept loses the older part. An upward re-pricing of today's row still counts as growth.

`momentum` in the stats response maps each member with spend in the last 60 minutes to `{ lastHourUSD, level, reasons, typicalHourUSD }`. `level` (0–3) counts the `reasons` met once the last hour reaches $1: `fast` ($5 or more), `self` (at least twice `typicalHourUSD`, the average of the member's hours with spend in the previous seven days, the last hour left out), and `top` (nobody in the team spent more). It is cached per team like the other results, recomputed at most once a minute.

## Invites and roles

- Every member can see the invite link: `https://<host>/join/<code>`, on the host the app called. The page shows the team name and member count, an **Open in GodUsage** button (`godusage://join/<code>`, or `godusage-dev://` on the dev server: `APP_SCHEME`), and a download link.
- Only owners can rotate the link (the old one stops working), rename the team, change roles, remove members, share or unshare the public board, edit plans, and delete the team.
- Anyone can leave. A team always keeps at least one owner: the last owner can neither leave nor be made a member (409). When the account behind `owner_id` leaves or is made a member, `owner_id` moves to the earliest-joined remaining owner.
- Deleting an account deletes the teams where it is the only owner. Teams with another owner stay.
- **Not counted:** an owner can leave themself out of the team (`countsUsage: false` on their membership), to run a team they don't use. Their usage, momentum, and detected plans are then left out of everything computed for the team: stats, the web boards, challenges, champions, and plan reports. They keep every owner power and still see the boards. Their Macs keep uploading, so counting again brings their history back at once. Turning it off also takes them off every plan that lists them; if a plan covers only them, it is refused (409) until the owner changes that plan. Saved plans cannot cover a member who isn't counted (400), and `includesYou` is false for them. Only owners can be left out, and only by themselves; being made a member makes them count again. The team's member count still includes them.
- Limits: 50 members per team, 20 teams per user.

## Rate limits

Sign-in routes (`/v1/auth/*`, `/teams/<id>/sign-in`) allow 20 requests a minute per IP. Every other `/v1` route allows 120 a minute per session, or per IP without one. The board and invite pages (`/t/<token>`, `/teams/<id>`, `/join/<code>`) allow 30 a minute per IP, since each board view computes stats; other pages are not limited. Over the limit the server answers 429 with `Retry-After: 60` (pages as an HTML page). The limits are fixed one-minute windows counted in Redis (`src/rateLimit.ts`), so every replica shares them. The client's IP is the one the proxy Worker sends, or for direct requests the last `X-Forwarded-For` entry (the one Coolify's reverse proxy added).

## Privacy policy and terms

The server serves `/privacy` and `/terms`, linked from every page and from the app's sign-in. Keep them in step with what the service stores (this page) and with [Privacy](privacy.md).

## Members-only board

Every member can open `https://<host>/teams/<team id>` in a browser (the app's **Web Leaderboard** link). Visitors who are not signed in see **Sign In with Apple**, which runs the same web sign-in as the app (`/teams/<id>/sign-in`) and comes back to the board. The browser then keeps a 30-day session in a `HttpOnly`, `Secure`, `SameSite=Lax` cookie. Only members see the board; anyone else sees "Not a Member". **Sign Out** on the page ends that browser session. Sign-in only ever returns to a `/teams/<id>` path on the same site.

Both boards show the same extras as the app: 👑 for today's top spender, 🏆 for last month's champion, today's reactions, the team's month-end projection, challenges, and the Hall of Fame.

It sits beside the public board below: the public link needs no sign-in, the members-only one needs a member's Apple ID.

## Public board

While an owner shares it, `https://<host>/t/<token>` shows the leaderboard without sign-in: ranks, display names, spend or tokens split by provider, and the top models. Turning sharing off makes the link return 404. Turning it on again keeps the same link until it is turned off.

## API

All routes are JSON under `/v1`. Authenticated routes take `Authorization: Bearer <session token>`. Errors are `{ "error": { "code", "message" } }`; messages are safe to show to the user.

| Route | What it does |
| --- | --- |
| `GET /v1/auth/apple/start` | `?state=…&code_challenge=…&scheme=godusage\|godusage-dev` (PKCE S256; `scheme` defaults to `godusage`). Redirects to Apple's web sign-in. See [Sign in with Apple](#sign-in-with-apple). |
| `POST /v1/auth/apple/callback` | Apple's form post. Redirects to `<scheme>://auth?state=…&code=…` (or `&error=cancelled\|invalid_token\|apple`). |
| `POST /v1/auth/apple/exchange` | `{ code, codeVerifier }` → `{ token, user, created }`. The code works once, for five minutes. |
| `POST /v1/auth/apple` | Native sign-in (for the iOS app): `{ identityToken, displayName? }` → `{ token, user, created }`. `displayName` is used only for a new account. |
| `POST /v1/auth/pairing` | Signed-in Mac only (a paired session gets 403): `→ { code, expiresAt }`. The code works once, for three minutes, and replaces the account's previous code. See [QR pairing](#qr-pairing). |
| `POST /v1/auth/pairing/exchange` | `{ code, deviceName }` → `{ token, user }`: a session of the code's account. `deviceName` is at most 60 characters. The session records the [client header](#device-details) at once. |
| `POST /v1/auth/logout` | Ends this session. |
| `GET /v1/me/export` | Everything the server keeps about you, as one JSON document (the app's **Export My Data**). Session tokens are never included. |
| `GET /v1/me/usage` | `?today=YYYY-MM-DD` → `{ from, to, days: [{ day, tokens, costUSD, providers }], providers: [{ provider, tokens, costUSD }], lastSyncAt }`: your own last 30 days across your Macs (Macs summed, account-wide providers from the newest Mac), for the iPhone app. `days` lists every day of the window, each with its spend per provider. |
| `GET /v1/me/linked-devices` | `{ devices: [{ id, name, linkedAt, model, osVersion, appVersion, lastSeenAt }] }`: the sessions made by QR pairing, newest first. `id` is the session's token hash. The last four are null until the device reports them ([device details](#device-details)). |
| `DELETE /v1/me/linked-devices/:id` | Signs that device out (404 if it isn't a linked device of this account). |
| `GET`, `PATCH`, `DELETE /v1/me` | Read, rename (`{ displayName }`, at most 40 characters), or delete the account. |
| `GET`, `POST /v1/teams` | List my teams, or create one (`{ name }`, at most 60 characters). Each listed team carries its `timeZone` and the caller's `joinedAt`: the app counts its days in the zone of the team joined first. |
| `GET`, `PATCH`, `DELETE /v1/teams/:id` | Team with members and its `timeZone`; owner can change `{ name?, publicBoard?, timeZone? }` (an IANA zone, 400 otherwise; a change drops the team's cached results) or delete it. |
| `POST /v1/teams/:id/invite` | Owner rotates the invite link. |
| `PATCH /v1/teams/:id/members/:userID` | Owner sets `{ role?: "owner" \| "member", countsUsage?: boolean }`. `countsUsage` only for their own membership. Team members carry `countsUsage`. |
| `DELETE /v1/teams/:id/members/:userID` | Leave (yourself) or remove a member (owner). |
| `GET /v1/teams/:id/stats` | `?range=today\|7d\|30d\|365d\|mtd&sort=cost\|tokens&today=YYYY-MM-DD&include=today,mtd`. Without `today`, the period ends on the day it is in the team's time zone (the web boards rely on this). Leaderboard (with each member's previous-period rank, except for Year, and spend per labeled account in `accounts`), provider totals, top 20 models, per-day totals by member, by provider, and by model (each day's `models` covers the period's 8 largest; `otherModels` sums the rest), today's `reactions` per member (counts, the viewer's own in `mine`, and who gave each in `from`; `day` is the UTC day; `week` repeats it for older apps), the last 12 months' `champions`, and `momentum` (see [Momentum](#momentum)). `include` adds the Today and Month to Date spend boards in `extra`, so the app needs one request instead of three. `computedAt` says when the stats were computed (see [Caching](#caching)). |
| `PUT`, `DELETE /v1/teams/:id/members/:userID/reactions/:emoji` | Give or take back `fire`, `clap`, or `clown` for today (UTC). |
| `GET`, `POST /v1/teams/:id/challenges` | List active challenges and the last five finished (with standings and winners), or start one (`{ kind, days, today? }`). |
| `DELETE /v1/teams/:id/challenges/:challengeID` | Cancel a challenge (creator or owner). |
| `GET /v1/invites/:code` | Invite preview: team name, member count, `alreadyMember`. |
| `POST /v1/invites/:code/accept` | Join the team. Joining again is a no-op. |
| `GET /v1/devices` | My Macs that have uploaded usage. |
| `PUT /v1/devices/:id/usage` | Replace this Mac's usage (see below). The response carries `partialUploads: true`; the app sends partial uploads only to a server that says so. |
| `DELETE /v1/devices/:id` | Remove a Mac, its usage, and its Claude usage sync rows. |
| `POST /v1/claude-usage/sync` | Macs only (a paired session gets 403); body at most 16 KB (413). `{ deviceID, account, intent: "auto" \| "manual" \| "afterClaim", report }` → `{ serverNow, action: "use" \| "wait" \| "fetch", reading, observedAt, grants, grantsCheckedAt, blockedUntil, retryAt, checkGrants }`. See [Claude usage sync](#claude-usage-sync) and below. |

Claude usage sync body: `account` is the Claude account fingerprint (64 lowercase hex). `report` is null or `{ outcome: "ok" | "rateLimited" | "failed", reading, grants, retryAfterSeconds }`; `ok` needs `reading`. `reading` is `{ schema: 1, windows: [{ key, percent, resetsAt }], extraUsage: { usedCents, monthlyLimitCents } | null }`: at most 8 windows, `key` a plain window name (`five_hour`, `seven_day`, …, lowercase, at most 40 characters) or `weekly_scoped:<Model>`, `percent` 0–1000, `resetsAt` null or from an hour ago to 8 days ahead, cents whole and at most 10⁹. `grants` is null (not checked) or `{ checked: true, status }`, where `status` is Anthropic's reset-grant block as the Mac read it, `{ eligible, grants: [{ id, resets_left, ends_at, clears }], next_grant_id }` (at most 20 grants, ids at most 128 characters, `clears` at most 8 names of at most 40, `ends_at` at most 400 days ahead), or null when the account isn't in the program. Grants are stored with any outcome. `retryAfterSeconds` is 0–86400 or null. `ageSeconds` (optional) is 0–600. Anything malformed is refused with 400 and nothing is stored. **Export My Data** includes the rows.

Upload body (`PUT /v1/devices/:id/usage`, at most 512 KB):

```json
{
  "schema": "godusage.team-usage.v1",
  "deviceName": "MacBook Pro",
  "appVersion": "1.0.8",
  "windowStart": "2026-09-05",
  "localDay": "2026-10-05",
  "detectedPlans": [{ "provider": "claude", "plan": "Max 20x" }],
  "quotaWindows": [
    { "provider": "claude", "account": "3f9a…", "endsAt": "2026-10-09T14:00:00Z", "periodHours": 168, "percent": 42.5, "observedAt": "2026-10-05T11:00:00Z" }
  ],
  "providers": [
    {
      "provider": "claude",
      "scope": "device",
      "days": [
        {
          "date": "2026-10-05",
          "tokens": 120000,
          "costUSD": 3.2,
          "models": [{ "model": "claude-opus-4-1", "tokens": 120000, "costUSD": 3.2 }]
        }
      ]
    },
    {
      "provider": "claude",
      "scope": "device",
      "split": true,
      "account": "9c4e…",
      "label": "dev@example.com (Dev)",
      "days": [{ "date": "2026-10-05", "tokens": 40000, "costUSD": 1.1 }]
    }
  ]
}
```

`detectedPlans` (optional, at most 40, one per provider, each plan name at most 60 characters) is the plan GodUsage detected per provider on this Mac. The server keeps it per Mac (`detected_plans`), stamped with the time and `localDay` (the Mac's calendar day, within a day of UTC; the UTC day when missing) only when the name changes, and drops providers the upload no longer lists. An upload without `detectedPlans` (apps before plan detection) leaves them alone. A change drops the uploader's teams' cached plan reports. Removing the Mac removes them.

`timeZone` (optional) is the Mac's IANA time zone; one the server doesn't know is ignored. It is stored on the user (`users.time_zone`) for Live Pace, and a change drops the uploader's teams' cached plan reports. Each upload also adds its readings of open weekly limit windows (`periodHours` 168) read in the last 36 hours to `quota_readings` and drops that Mac's older ones.

`quotaWindows` (optional, at most 600) is how much of each account's quota windows this Mac saw used. `kind` (optional, default `limit`) is `limit` for the window the plan is limited by (Claude's and Codex's weekly window, Cursor's billing cycle) or `session` for Claude's and Codex's 5-hour session; the Mac sends a session only once it is in use, and keeps sessions 32 days. A weekly limit window carries `days` (optional, at most 10, one per day): `{ day, percent }`, the share seen at the end of each of the Mac's local days it read the window. `account` is a one-way hash naming the account, the same on every Mac: Cursor's user, Claude's account and organization, Codex's ChatGPT user and account. A Mac that can't read Claude's or Codex's account id hashes the Mac and its card instead and sends `perDevice: true` (the server assumes it for apps that send no `kind`, which all did); `endsAt` is when the window resets, which the server rounds to the hour; `periodHours` its length; `percent` the highest share seen used (0–100, more when over the limit); `observedAt` the Mac's last reading of it. Windows that reset more than 45 days ago or more than 40 days ahead are dropped. The server replaces the Mac's recent stored windows (`quota_windows`) with the upload's: a limit window that ended in the last 39 days, or a session in the last 31, that the upload leaves out is deleted (the Mac still keeps those, so it was renamed or reset early), and an empty list clears them. Older windows the Mac has aged out of its log stay as history for 13 months (395 days), then go. An upload without the key (older apps) leaves them alone. A change drops the uploader's teams' cached plan reports. Removing the Mac removes them, and **Export My Data** includes them.

**Claimed resets** (`src/quotaClaims.ts`, migration `0014`). Claude keeps a weekly window's reset time when a reset is claimed: the share drops to 0 and the same week holds another full limit. A Claude limit window from apps 1.10.0 and later carries `claims` (`[]` when none; more than 20 keep the latest 20 and are logged, never refused; stored in `quota_windows.claims`, NULL for older apps and other windows) and `since` (when that Mac's stretch since its last claim began, its first reading of it; `quota_windows.stretch_since`): `{ at, after, percent, day, recorded }`, one per reset the Mac saw. `recorded` claims are ones GodUsage made itself (`at` and `after` are the claim time); the others were inferred from a sharp drop (`after` is the last reading before it, `at` the first after). `percent` is the share used before the claim, `day` the Mac's local day of `at`. With `claims` present, the window's `percent` is the share used since the last claim and its `days` count every claim's share too, so they only grow. The server merges each window across Macs: claims whose times overlap (30 minutes of slack, for clocks off by minutes; the most precise first, never two from one Mac) are one claim; each stretch between claims counts at the highest share any Mac saw in it (a Mac's share since its last claim goes into the stretch its last reading falls in, unless its stretch began before a claim it never saw: its share may then be from before that claim, so it counts in the stretch before it); the window's capacity is 100 plus 100 per claim, and its use the sum of the stretches. A Mac that missed a claim while it wasn't reading (its stretch began after the claim) gets the claim's share added to its later days and readings; one whose stretch spans the claim gets nothing added. Rows from older apps know no claims: their share is the highest of the whole window, so once a claim is known they only set a floor. Codex starts a new week when a reset is claimed instead: windows of one account whose ends come within an hour are one window, and a window no Mac read after a later one started inside it ends where that one starts, so a Mac that never saw the new week can't keep the old one open.

**Not a reset** (`src/claimDismissals.ts`, migration `0016`). A claim inferred from a drop can be wrong: a plan switched down and back up between two readings (Max → Pro → Max, with no reading seeing Pro) drops the share with the same reset time. Each Mac keeps its inferred claims and uploads them again, so the fix lives on the server, per team: `PUT /v1/teams/:id/plans/claim-dismissals?today=&tz=` with `{ provider, account, windowEndsAt, at, dismissed }` (owner only, 403 otherwise; 400 for bad input, a window older than the quota history, or a claim GodUsage made itself (`recorded`), which is a real reset; 404 when no such inferred claim is in the team's windows) marks the claim as not a reset (`dismissed: true`) or counts it again (`false`, which removes every stored dismissal naming that claim). The request names the claim as `budget.perAccount[].claims` shows it: the account, its window's end (within an hour), and the claim's time, which must fall in the claim's span (from the last reading before the drop to the first after it) with 30 minutes to spare. The server stores the claim's whole span and matches it against the merged claim the way Macs' copies of a claim merge: the spans overlap with 30 minutes to spare, the closest wins. A merged span only narrows as more Macs report the claim, so a dismissal keeps matching even when another Mac's copy moves the claim's time back by days; counting it again finds the stored dismissal the same way. A claim marked as not a reset was a rescale or a glitch: the share read before the drop was wrong (during a plan switch the provider reported it against the smaller plan's limit), and the provider's share after the drop is the truth. The server applies this wherever it merges a window (`mergeRows`, through `accountWindows`), so every figure follows: the stretch before the claim is discarded and the claim adds no limit (16 then 5 reads 5 of 100, not 16 + 5 of 200). Readings after the drop lose the discarded share (each Mac its own share before it), and Live Pace readings inside the discarded stretch count as the share at its start. Day readings in that stretch before the drop's day (from the previous claim's day, which can hold readings from the stretch too) are scaled down so none exceeds the share on the drop's day, from the stretch's start (Monday read 30, Tuesday dropped to 10 then 12: Monday counts 12 and Tuesday nothing more); several dismissed stretches scale newest first, each to a day already corrected, and no day then passes the window's use or a later day, so the week's days only grow and add up to the provider's share. A Mac that never saw the drop and read after it counts in the stretch after it (its share is the provider's), and an older app's share sets a floor only when read after every dismissed drop; `quota`, `resets`, the `↻` day marks, `budget` (no restart of today's budget at it), Live Pace, `daily`, the weekly history, and the usage report all read it this way. It applies to that team only; other teams the account counts in keep the claim. The response is the fresh plan report, and the team's cached plan results are dropped.

Plans (`GET /v1/teams/:id/plans?today=` for members, `PUT` with `{ plans: [{ provider, name, monthlyCostUSD, renewalDay, memberIDs, changes, detectedPlan, ignoredPlans }], workingDays? }` for the owner, replacing the list, at most 30): `workingDays` (optional; missing keeps the stored ones) lists the team's working days as ISO weekdays (1 = Monday … 7 = Sunday), at least one, stored on `teams.working_days`, Monday to Friday by default. `memberIDs` lists the team members the plan covers, and a missing or null value covers everyone. `name` and `monthlyCostUSD` are the terms in effect `today`. `changes` (optional, at most 100, strictly by date) is the price history: `{ effectiveFrom, name, monthlyCostUSD, previousName, previousMonthlyCostUSD }`, from `effectiveFrom` on the plan has `name` and `monthlyCostUSD`. The server stores the terms before the first change (the first change's `previous…`) and each change's new terms (`team_plan_changes`); later changes' `previous…` are derived, and the plan's own `name`/`monthlyCostUSD` overwrite the change in effect today (or the starting terms before any applies), so editing them edits the current terms. A saved list replaces every change; leaving one out cancels it. A plan without the `changes`, `detectedPlan`, or `ignoredPlans` key (a save from an app before plan changes) keeps the stored value of each missing one; only a sent value, even `null` or `[]`, replaces it. Plan ids change on every save, so such a plan matches the stored plan of its provider whose current name equals its `name`, else the stored plan at its position if that one has the same provider; each stored plan matches once, and an unmatched plan starts with none. Its `name` and `monthlyCostUSD` are then today's terms, written into the change in effect today (never into the terms before it). `detectedPlan` (optional) links the plan to a detected plan name; `ignoredPlans` (optional, at most 20) lists detected names the owner ignores for it. `hiddenAccounts` (optional, at most 50) lists the account keys hidden from the plan; the app never sends it, so a save keeps the stored list (matched like the fields above), and only the endpoint below changes it.

Hidden accounts (`PUT /v1/teams/:id/plans/:planID/hidden-accounts?today=&tz=` with `{ account, hidden }`, owner only, 403 otherwise; 404 for a plan outside the team or an id a save replaced; 400 when hiding would leave the plan no covered account with an open weekly window) hide one account key from a plan, or show it again, stored on `team_plans.hidden_accounts`. Unlike a save, the plan keeps its id; a save locks the team's plans, so a hide never lands between its read and its rewrite. A hidden account's quota windows (and so its readings) stay out of the plan's `quota`, `daily`, `sessions`, `budget` (Live Pace included: its readers' hours count only through the accounts left), `perDeviceAccounts`, and weekly history. Usage (`valueUSD`) still counts it. The response is the fresh plan report, and the cached reports are dropped.

The response carries each plan with its `memberIDs`, `includesYou` (whether it covers the caller), `name`/`monthlyCostUSD` in effect today, `changes` (with `previous…` filled in), `detectedPlan`, `ignoredPlans`, `hiddenAccounts` and `hiddenPerAccount` (the hidden accounts with an open week, listed like `budget.perAccount`; both owners only, empty for members), its `cycle` (`from`, `to`, `daysElapsed`, `daysTotal`, `daysLeft`, `workingDaysElapsed` from `from` to today, `workingDaysLeft` after today), `cycleCostUSD` (each price in the cycle times the days it applies, over `daysTotal`), `periods` (`{ from, to, name, monthlyCostUSD, costUSD, valueUSD }` per stretch of the cycle at one price), `valueUSD` (the covered members' effective spend on the provider from `cycle.from` to today, shared accounts once and counted when any member who shares them is covered, split across the plans of one provider that cover the same usage by each one's price that day), `projectedValueUSD` (`valueUSD` plus `workingDaysLeft` × the value spent on working days ÷ `workingDaysElapsed`; just `valueUSD` before the first working day), `projectedMultiple` (projected value ÷ `cycleCostUSD`), `quota`, `daily`, `sessions`, `budget`, `underused` (a `quota` under 50% used, of the paid limit when there are claims; with no `quota`, projected value under 1×), and `mismatches`, plus `workingDays`, `totals` (with `cycleCostUSD`, and `quota`: `{ usedPercent, cycleCostUSD, wastedUSD }` over the plans that have one, the share weighted by each one's `cycleCostUSD`, or null), `detectedPlans`, and `canEdit`. `mismatches` lists `{ userID, displayName, detectedPlan, detectedAt, detectedOn }` for covered members whose latest detected plan for the provider (of their Macs, the one that changed last) differs, ignoring case, from `detectedPlan`, an ignored name, and the names of changes from `cycle.from` on. `quota` is `{ usedPercent, accounts, windows, estimatedWindows, wastedUSD, resets?, paidPercent? }`, or null when no covered account reported a window. It takes the counted members' quota windows of the plan's provider that reset on or after `cycle.from`; an account counts when any member who reported it is covered, and a window reported by several Macs counts once (see Claimed resets). A window's share is its use over its capacity, so a week with one claimed reset that used 135 counts 67.5%; `resets` (omitted when none) counts the claims in the counted windows. A claimed limit is free, so with claims `paidPercent` is the share of the paid limit used (each window at most 100: 135 used is 100), and `wastedUSD` and `underused` read it instead of `usedPercent`. A window that has reset counts at its final share; the open one at its pace to the reset (share ÷ the part of the window's working time, by UTC day, passed at the last reading; plain time when the window has none), once a fifth of it has passed. Shares count at most 100. `usedPercent` is the mean, over the accounts, of each account's mean window share; `wastedUSD` is `cycleCostUSD` × the unused share of the paid limit. `estimatedWindows` counts reset windows last read more than 6 hours before the reset, whose share is a lower bound. Plans of one provider covering the same account each count its full share. `detectedPlans` lists every member's latest detected plan per provider. Both are for owners: members get empty lists.

`daily` (`src/quotaDaily.ts`) is `{ days: [{ day, percent, working, estimated }], averagePercent, pacePercent, accounts }`, or null when no covered account reported a weekly limit window with `days`. It merges each window across Macs (the highest share per day, claims included, see Claimed resets); a day's use is the growth since the window's previous reading, spread evenly (and `estimated`) over days without one. A window first read on the day it started (UTC), the day after, or the day before (the Mac's days are local) counts from 0; any other first reading only sets the baseline. A day that spans a reset adds both windows. `days` are the seven days to `today`, each the mean over the accounts with a share that day (null without one); `averagePercent` is the mean over the working days among them before today; `pacePercent` is 100 ÷ the number of working days. `sessions` is `{ sessions, limitHits, averagePeakPercent, peaks, accounts }`, or null when no covered account reported one: the covered accounts' session windows that end on or after `cycle.from`, each at its highest share (at most 100). A session reported by several Macs counts once, at its highest share. `limitHits` counts peaks of 100; `peaks` lists the latest 120, oldest first. Sessions never count toward `quota`. `perDeviceAccounts` counts the covered accounts with `perDevice` windows ending on or after the earlier of `cycle.from` and a week before `today`: one of them used on several Macs counts once per Mac, so the app warns that the plan's figures may be off.

`budget.pace` (`src/livePace.ts`) is Live Pace, present when the request names the viewer's IANA time zone (`tz=`; apps before Live Pace send none and get `null`): `{ budgetPercent, usedPercent, leftPercent, ratePerHour, hours: [{ from, to }], futureDays: [{ day, hours }], today: [{ at, percent }], sharedWith, resetsAt }`, or null without an open weekly window. The working hours are the union, in absolute time, of the hours of every covered member who reported one of the plan's open weekly windows, each in their own time zone (`users.time_zone`, which current apps set to their team's zone, else the team's), from their `team_work_schedules` row in the plan's team or, without one, the team's working days from 9:00 to 18:00. "Today" is the viewer's day; the day's bounds and members without a zone of their own use the team's zone (`teams.time_zone`), whatever zone `tz` names, which now only tells an app with Live Pace from an older one. For each account, `budgetPercent` is `leftPercent` × today's working hours ÷ the working hours from the start of today to its reset, and `ratePerHour` the growth of its share over the last hour of working time (from its latest reading back to the last `quota_readings` reading at or before that point), null in the first working hour of today or without such a reading; the plan takes the mean over its accounts (`ratePerHour` over the accounts that have one). `hours` are today's working spans until the soonest reset; `futureDays` the viewer's days after today until it that have working hours, with how many; `today` today's use over time from the readings (at most 96 points); `sharedWith` the display names of the other members whose hours count (computed per viewer). A reset claimed today (the viewer's day, by the claim's time, up to now; `budget` uses the same rule) restarts the budget at the claim: the use before it counts as spent and the capacity left after it (capacity minus the use at the claim) is spread over the working hours from the claim to the reset; with one account, `rebase: { at, usedPercent }` says when and how much today had used then, so the app restarts the even pace there. The response also carries `yourHours`, the caller's own working spans today. The plan report is cached per `today` and `tz`.

`budget` (`src/quotaHistory.ts`) is `{ todayPercent, affordablePercent, leftPercent, workingDaysLeft, resetsAt, accounts, perAccount: [{ people, percent, usedPercent?, capacityPercent?, segments?, todayPercent, resetsAt, perDevice, account, claims? }], days: [{ day, percent, working, estimated, resets? }], week? }`, or null when no covered account has an open weekly window. For each covered account's open week (the one that resets first, merged across Macs): `leftPercent` is the week's capacity (100, plus 100 per claimed reset) minus the last reading before today (without one, a week that started today or yesterday counts from 0, an older one from its current share; a claim whose last reading before it came before today shows its share was used before today, so that share never counts as today's; a claim marked as not a reset tells nothing, since the share read before it was wrong); `todayPercent` is today's growth over it; `affordablePercent` is `leftPercent` ÷ `workingDaysLeft`, which counts today plus the working days after it until the window's last day (as in the weekly history below); after a reset claimed today, the use before the claim plus the capacity left after it ÷ `workingDaysLeft`. A claimed reset adds to the budget: `percent` is the share of the capacity used (what older apps show), and with a claim `usedPercent`, `capacityPercent`, and `segments` (the share before each claim, then since the last) say more; `days[].resets` counts the claims made that day, and `week` (`{ usedPercent, capacityPercent, segments?, resets }`, means over the open weeks, `segments` with one account) is set only when an open week has one. The plan takes the mean over its accounts; `workingDaysLeft`, `resetsAt`, and `days` (from that week's start to its last usable day, `percent` null after today) come from the week that resets first. `perAccount` lists each account's open week, soonest reset first; `account` (the key an owner hides it by) goes to owners only. `claims` (omitted when none) lists the open week's claimed resets, oldest first, as `{ at, percent, recorded, dismissed }` (`percent` the share used before it), the ones marked as not a reset included with `dismissed: true` so an owner can count them again.

Working hours (`GET /v1/teams/:id/schedules` for members) returns `{ defaultSchedule, canEditOthers, members: [{ userID, displayName, schedule, isDefault, timeZone }] }`, listing only the members whose usage counts (viewers are left out); a schedule is `{ days, start, end, breakStart, breakEnd }` with ISO weekdays and minutes after midnight, and `defaultSchedule` the team's working days from 9:00 to 18:00. `PUT /v1/teams/:id/members/:userID/schedule` with `{ schedule }` sets a member's hours in that team (`null` deletes them, back to the default): members set their own, owners anyone's in the team (403 otherwise). At least one day, the end after the start, and a break (both ends or neither) strictly inside the hours (400 otherwise). Hours are per team, so the change drops only that team's cached plan reports. Migration `0013` copied each person's earlier hours to every team they were in. **Export My Data** lists `workingHours` per team.

Weekly history (`GET /v1/teams/:id/plans/history?today=&weeks=` for members; `weeks` 1–56, 12 by default) returns `{ plans: [{ id, provider, name, weeks }], workingDays }`. Plan ids change on every save, so each plan carries its provider and the name in effect today. `weeks` lists the plan's last weekly windows, reset to reset, oldest first: `{ from, to, startsAt, endsAt, open, percent, estimated, accounts, days, sessions }`. Each covered account's windows are merged across Macs (the highest share), and a window a claimed reset cut short starts where the previous one ended. With several accounts, the windows of the one whose open week resets first (else the latest) frame the weeks, and each other account counts with its window that holds the frame's middle. `from`/`to` are the window's first and last calendar days (the first counts when it starts before noon UTC, the last when it ends at noon UTC or later), `percent` the mean of its accounts' shares of their capacity (each capped at 100), with `usedPercent`, `capacityPercent`, and `resets` added for a week with claimed resets (and `resets` on the days they were claimed), `estimated` whether one of them was last read more than 6 hours before its reset or a day was spread, `days` one `{ day, percent, working, estimated, accounts }` per day computed like `daily` (`percent` null without data or after today), and `sessions` `{ sessions, limitHits, averagePeakPercent }` for the sessions that ended in the window, or null. It is cached with the plan report and dropped with it.

Usage report (`GET /v1/teams/:id/plans/usage-report?today=&days=&weeks=&cycles=` for members, `src/usageReport.ts`; `days` 1–60, 14 by default; `weeks` 1–56, 8 by default; `cycles` 1–12, 4 by default; 400 otherwise) compares each weekly-limit plan's share of its weekly limit with the API value of the members it covers. It returns `{ plans: [{ id, provider, name, days, weeks, cycles }], workingDays }`, listing only Claude and Codex plans (the providers with a weekly limit), with the name in effect today. Quota figures leave out the plan's hidden accounts; value counts them. Value is the plan's `valueUSD` per day, attributed as in the plan report (shared accounts once, a day split between plans of one provider by that day's prices; `planDayValues` in `src/plans.ts` serves both). `days` lists the last `days` days, today last: `{ day, percent, estimated, working, accounts, valueUSD }`, the share like `daily` (null without data). `weeks` is the weekly history above without `days`, plus `valueUSD`, the value of the window's calendar days `from`…`to` (windows start mid-day, so this is a calendar-day approximation). `cycles` lists the last `cycles` billing cycles, the current one last: `{ from, to, current, daysElapsed, daysTotal, limitsUsed, limitsAvailable, projectedLimitsUsed, valueUSD, projectedValueUSD, costUSD, changes }`. `limitsUsed` is the sum of the cycle's daily shares up to today ÷ 100 (weekly limits used, three decimals, since the app divides value by it), `limitsAvailable` its days ÷ 7. For the current cycle only (null for past ones), `projectedLimitsUsed` adds the working days after today at the mean share of the cycle's finished working days with data (none yet adds nothing), and `projectedValueUSD` is the plan report's projection. `costUSD` prorates each price by its days, as `cycleCostUSD`; `changes` lists the prices that start inside the cycle after its first day, `{ name, monthlyCostUSD, from }`. Windows are kept 13 months, so older cycles may have no quota data. It is cached per `today`, `days`, `weeks`, and `cycles` for 10 minutes, and dropped with the plan report.

Account-scope entries may add `"account": "<64 hex characters>"`. On device scope it is allowed only with `"split": true`.

An entry with `"split": true` is one account sent apart from the provider's other accounts; it needs `account`. A provider can appear once without `split` and once per split account; a repeated provider or account is rejected. A split entry may carry `label` (optional, a string): the account's address to show teammates. It is trimmed; an empty one counts as none; it is rejected with 400 on an entry without `split`, past 200 characters, or with control characters. A full upload replaces the Mac's stored labels (`account_labels`), so an account sent without a label loses it; a partial upload only adds or changes the labels it carries and keeps every other. Removing the Mac removes them, and **Export My Data** includes them (`accountLabels`). `excludedAccounts` (optional, at most 400) is `[{ team, provider, account }]`: the split accounts this Mac leaves out of each team. When the account's quota windows are named by its account id (a different key from its usage), the Mac lists that key too, so its windows leave the team's plans as well. The server replaces the Mac's stored exclusions (`account_exclusions`) with the list, skipping teams the user isn't in; an upload without the key (older apps) leaves them alone. Removing the Mac or the team removes them, and **Export My Data** includes them.

`appVersion` is optional (letters, digits, `.`, `+`, `-`, at most 32 characters); the Mac it came from keeps it until its next upload.

`windowStart` is the first day of the app's window; the Mac's stored days from there on are replaced. It must be within the last 40 days. Without it, the earliest day sent is used.

`"partial": true` (without `windowStart`) marks a partial upload: it carries only the provider-days that changed since the Mac's last upload. Each provider-day it carries is replaced whole, models included, and every other stored day is kept. The app sends a full upload instead after launch, when you sign in or join a team, and whenever a provider-day in the window disappeared (a provider turned off) or a provider changed scope or account.

`costUSD` may be `null` when a model has no price. Days more than 40 days old or more than one day in the future are dropped. Anything else malformed is rejected with 400.

## Sign in with Apple

The Mac app signs in through the web, because Developer ID provisioning profiles never grant the native Sign in with Apple entitlement:

1. The app opens `/v1/auth/apple/start` in Safari with its own random `state`, a PKCE `code_challenge`, and its URL `scheme` (`godusage` for the release app, `godusage-dev` for GodUsage DEV, so each gets back its own sign-in when both are installed). The server stores a sign-in request (10 minutes) and redirects to Apple with its own state and a nonce.
2. Apple posts the identity token to `/v1/auth/apple/callback`. The server checks that the request exists and has not expired (each is used once), and verifies the token: Apple's signature, issuer, expiry, audience = the Services ID (`APPLE_WEB_CLIENT_ID`), and the request's nonce. It finds or creates the account (with the name Apple shares on the first sign-in) and redirects to `<scheme>://auth` with a one-time code, which Safari hands to the app.
3. The app checks the returned `state` and posts the code with its PKCE verifier to `/v1/auth/apple/exchange`. Only the app that started the sign-in can redeem the code.

Apple setup, once: one **Services ID** per environment (Identifiers → Services IDs), each with Sign in with Apple enabled and both of its hosts as domains and return URLs. The server builds the `redirect_uri` on the host the app called: the Coolify domain for apps from 1.1.0, the `workers.dev` host (through the proxy Worker, which tells the server the public host) for older apps:

| Environment | Services ID (`APPLE_WEB_CLIENT_ID`) | Primary App ID | Domain → return URL |
| --- | --- | --- | --- |
| Production | `com.montinovo.godusage.web` | `com.montinovo.godusage` | `api.godusage.com` → `https://api.godusage.com/v1/auth/apple/callback`; `godusage-api.federico-c80.workers.dev` → `https://godusage-api.federico-c80.workers.dev/v1/auth/apple/callback` |
| Development | `com.montinovo.godusage.web.dev` | `com.montinovo.godusage.dev` | `api-dev.godusage.com` → `https://api-dev.godusage.com/v1/auth/apple/callback`; `godusage-api-dev.federico-c80.workers.dev` → `https://godusage-api-dev.federico-c80.workers.dev/v1/auth/apple/callback` |

Apple gives a person the same user id for every app and Services ID grouped under the same primary App ID, so web and native sign-ins reach the same account.

## QR pairing

The iPhone app signs in to an existing account without Sign in with Apple:

1. A Mac signed in with Apple calls `POST /v1/auth/pairing` and shows the code as a QR code: `godusage://pair?code=…&server=<the API base URL>`. The phone refuses codes for another server than its own, so a DEV code never reaches the production app.
2. The phone posts the code and its name to `/v1/auth/pairing/exchange`. The server spends the code (it works once) and creates an app session (180 days, sliding) tagged with the device's name.
3. The Mac lists and unlinks devices through `/v1/me/linked-devices`. Signing out of the Mac ends only the Mac's session.

Paired sessions cannot make codes, so every linked device traces back to a Mac signed in with Apple. The exchange counts against the sign-in rate limit (20 a minute per IP), and a code has 256 random bits.

### Device details

iOS 16 and later give every phone the name "iPhone", so the phone also describes itself in a header on every request, the exchange included (`src/clientHeader.ts`):

```
X-GodUsage-Client: ios; app=1.10.1; model=iPhone 13; os=26.1
```

The first part is the platform, then `key=value` pairs separated by `;`, in any order; unknown keys are skipped. `model` is the marketing name (or the raw identifier, like `iPhone19,1`, for a model the app doesn't know yet; `Simulator` in the simulator), at most 60 characters; `os` the OS version and `app` the GodUsage app version, at most 32 each. A header over 256 characters is ignored whole, and an empty, too long, or non-ASCII value is dropped; a bad header never fails the request.

The exchange stores the details and the time on the new session (migration `0015`: `sessions.device_model`, `os_version`, `app_version`, `last_seen_at`). After that, each request on a paired session writes `last_seen_at` (and the details) only when the stored time is an hour old or missing, or a reported detail changed, so most reads stay reads. A request without the header still counts as use and keeps the stored details. Apps from before the header leave the details null; their `last_seen_at` starts with their first request after the deploy. The Mac's own sessions never record any of it. **Export My Data** lists the details under `linkedDevices`.

## Development

```bash
cd backend
npm ci
npm run test:services   # Postgres and Redis in Docker (docker-compose.test.yml), on ports 55432 and 56379
npm test
npm run typecheck
```

The suite runs against real Postgres and Redis. Each test file gets its own Postgres schema with the migrations applied and its own Redis key prefix, so files run in parallel. `TEST_DATABASE_URL` and `TEST_REDIS_URL` point it elsewhere; CI uses service containers. Apple is never called: tests sign identity tokens with a generated key. `npm run test:services:down` removes the containers.

To run the whole stack as Coolify does, copy `.env.local.example` to `.env.local` and run `docker compose --env-file .env.local -f docker-compose.yml -f docker-compose.local.yml up --build`. The api answers on `http://127.0.0.1:8787`.

Schema changes go in a new numbered file in `backend/migrations/` (Postgres SQL). The server applies pending files at startup, each in its own transaction, recorded in `schema_migrations`; an advisory lock keeps replicas from applying one twice. Never edit a file that has shipped. `backend/d1-migrations/` is frozen.

The routes run SQL through a small interface (`src/db.ts`: `query`, `first`, `run`, and `transaction`), implemented on the `pg` driver in `server/postgres.ts`. Several writes that belong together run in one `transaction`. BIGINT and NUMERIC values come back as JS numbers. Timestamps and days are ISO 8601 text, as on D1.

## Environments

There are two deployments, each with its own Coolify resource, database, and Redis, so test data never reaches real leaderboards:

| | Production | Development |
| --- | --- | --- |
| App host (1.1.0+) | `api.godusage.com` | `api-dev.godusage.com` |
| Older apps (proxy Worker) | `godusage-api.federico-c80.workers.dev` | `godusage-api-dev.federico-c80.workers.dev` |
| Coolify resource | follows `main` | follows `develop` |
| Accepted app | `com.montinovo.godusage` | `com.montinovo.godusage.dev` |

Each environment accepts Sign in with Apple tokens only from its own bundle id (`APPLE_AUDIENCES`), so a dev build cannot sign in to production. Sign in with Apple must be enabled on both App IDs.

## Coolify setup

Do this once per environment (production, then development the same way):

1. **New resource:** Projects → your project → the environment → **+ New** → **Public Repository** (or a GitHub App source for the private repo) → this repository.
2. **Build pack:** **Docker Compose**. Branch: `main` for production, `develop` for development. **Base Directory:** `/backend`. **Docker Compose Location:** `/docker-compose.yml`.
3. **Domain:** under the `api` service, set the domain with the container port, e.g. `https://api.godusage.com:8787` (production) or `https://api-dev.godusage.com:8787` (development). Coolify routes it to port 8787 and gets the certificate. Point the DNS record at the server first. `postgres` and `redis` get no domain and publish no port.
4. **Environment variables** (Configuration → Environment Variables):

   | Variable | Production | Development | Notes |
   | --- | --- | --- | --- |
   | `APPLE_AUDIENCES` | `com.montinovo.godusage` | `com.montinovo.godusage.dev` | Required |
   | `APPLE_WEB_CLIENT_ID` | `com.montinovo.godusage.web` | `com.montinovo.godusage.web.dev` | Required |
   | `DOWNLOAD_URL` | optional | optional | Defaults to the latest GitHub release |
   | `APP_SCHEME` | leave unset (`godusage`) | `godusage-dev` | The invite page's **Open in GodUsage** link |
   | `SERVICE_USER_POSTGRES`, `SERVICE_PASSWORD_POSTGRES`, `SERVICE_PASSWORD_REDIS` | generated | generated | Coolify creates them on the first deploy; leave them |
   | `SERVICE_PASSWORD_64_PROXY` | generated | generated | The api's `PROXY_SECRET`. Copy it into the GitHub secret for the proxy (below) |
   | `SERVICE_URL_API_8787` | set by the domain | set by the domain | |

5. **Deploy.** Coolify builds the image, starts Postgres and Redis, waits for their health checks, then starts the api (its own health check is `GET /v1/health`, which answers only while Postgres and Redis do). The api logs `migration_applied` and `listening`.
6. **Auto deploy:** keep **Auto Deploy** on (Coolify's GitHub webhook or app), so pushes to the branch redeploy the api. Migrations run at startup.
7. **Backups:** turn on scheduled backups for the `postgres` service (Coolify → the service → Backups). Redis needs none.
8. **Check:** `curl https://<domain>/v1/health` answers `{"ok":true}`.

The api's environment, for reference: `DATABASE_URL` and `REDIS_URL` are built from the generated credentials in `docker-compose.yml`; `PROXY_SECRET` makes it trust the proxy Worker's headers; `PORT` is 8787.

## Proxy Worker

`backend/proxy/` is a Worker with the old Workers' names (`godusage-api`, and `godusage-api-dev` with `--env dev`), so deploying it replaces the D1 Worker on the same hosts and apps before 1.1.0 keep working unchanged. It forwards every request (method, path, query, headers, body) to `ORIGIN_URL`, the environment's Coolify domain, and returns the response as it is (redirects and cookies too). It has no bindings.

The server builds public links from the request host: Sign in with Apple's `redirect_uri` (which Apple only accepts on the hosts registered on the Services ID), invite links, and board links. The Worker sends the host the client called and the client's IP in `x-godusage-public-host` and `x-godusage-client-ip`, with `x-godusage-proxy-secret` set to the api's `PROXY_SECRET`. Coolify's reverse proxy rewrites the standard `X-Forwarded-*` headers, so these have their own names. The server uses them only when the secret matches, and refuses a request whose secret doesn't (403, logged as `proxy_rejected`). Requests straight to the Coolify domain use its own host.

**Deploy** with **Deploy Backend Proxy** (`.github/workflows/backend-deploy.yml`). It needs, in the repository settings, the variable `BACKEND_ORIGIN_URL` (production) or `BACKEND_DEV_ORIGIN_URL` (development) set to the Coolify domain (`https://api.godusage.com`, without the port), the secret `BACKEND_PROXY_SECRET` or `BACKEND_DEV_PROXY_SECRET` set to that environment's `SERVICE_PASSWORD_64_PROXY`, and `CLOUDFLARE_API_TOKEN`. It checks the Coolify server answers, sets the Worker's `PROXY_SECRET` secret, deploys with `ORIGIN_URL`, and checks the `workers.dev` host answers. A push to `develop` that changes `backend/proxy/` deploys the dev proxy; a stable release tag deploys production; either can be run by hand. Without the variable or secret it fails and deploys nothing.

`npm run dev` in `backend/proxy/` runs the Worker locally in front of a server on `127.0.0.1:8787`.

**Limits:** the Workers free plan allows 100,000 requests a day per account, shared by both proxies. Only apps before 1.1.0 use them, so traffic falls as people update. Retire the proxies once those versions are gone; invite and board links shared from old apps point at the `workers.dev` hosts and stop working then.

## Moving from D1 to Coolify

Do one environment at a time, development first. Sessions, teams, and invite codes move with the data, so nobody signs in again.

1. **Deploy the Coolify stack** for the environment ([Coolify setup](#coolify-setup)) and check `https://<domain>/v1/health`. Don't sign in to it yet: the import wants an empty database.
2. **Export D1:** run **Export Backend Database** (`.github/workflows/backend-export.yml`) for the environment and download the SQL artifact. From here until step 5, uploads and new sign-ins still land on D1; do the next steps without a long pause (anything written to D1 after the export is not moved).
3. **Import:** copy the file to the server and load it into the api container, which applies migrations and copies every table in one transaction:

   ```bash
   scp godusage-prod.sql root@<server>:/tmp/
   ssh root@<server>
   docker exec -i $(docker ps -qf name=api- | head -1) node server.mjs import-d1 - < /tmp/godusage-prod.sql
   ```

   With several Coolify resources on the server, pick the api container by its resource name (`docker ps --format '{{.Names}}' | grep api`). Coolify's terminal on the api container works too, with a path instead of `-`. It logs each table's row count and refuses a database that already has data (pending sign-ins excepted). The D1 caches (`stats_cache`, `team_champions`, `read_budget`) and `teams.stats_version` are left behind.
4. **Verify against the Coolify domain:** `curl -H "Authorization: Bearer <a session token>" https://<domain>/v1/teams` (a token from the Mac app's session file, or a fresh sign-in on the dev build pointed at the domain), compare a board with what the app showed, and open `https://<domain>/join/<an invite code>`.
5. **Deploy the proxy Worker:** set the repository variable and secret ([Proxy Worker](#proxy-worker)), then run **Deploy Backend Proxy** for the environment. From now on the `workers.dev` host serves Coolify.
6. **Verify the app:** open the app (the dev build for development): the leaderboard loads, an upload succeeds (Settings → Teams shows the last upload), Sign in with Apple completes in Safari, and an invite link opens. `https://<workers.dev host>/v1/health` answers through the proxy, for older apps.
7. **Keep D1 as a backup** for a few weeks: the deploy removed the Worker's D1 binding, but the database and its Time Travel history stay. Delete it (`wrangler d1 delete`) only once the Coolify backups are proven.

To roll back before step 5, nothing changed for the apps. After step 5, redeploy the old D1 Worker from the last commit before this change (`git checkout <commit> -- backend` and `wrangler deploy`): it still has its database, without the writes made on Coolify since.
