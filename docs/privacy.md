# Privacy

GodUsage collects no product analytics or usage statistics. It has no analytics or crash-reporting service, creates no analytics identifier, and sends no app-use events, refresh summaries, error categories, or crash reports.

On the first launch after upgrading from a version that included analytics, GodUsage deletes the retired analytics identifier and counters that version stored locally.

Provider usage stays on your Mac except for the network requests needed to read each provider's limits, and the optional Teams service described below, which you can turn off.

## Credentials stored on this Mac

GodUsage reads credentials that provider tools already keep on your Mac.

- **Codex, Cursor, Copilot, Muse:** read-only. GodUsage never refreshes these logins and never writes their Keychain items, databases, or credential files. Each tool owns its own login and token rotation.
- **Claude Code:** GodUsage never writes Claude Code's Keychain item or `.credentials.json` except in one guarded case. When a stored token has already been expired for a while, so no live Claude Code session can be mid-rotation, GodUsage renews it and writes the rotated credential back to the same store, keeping one token chain. See [Claude](providers/claude.md) for the rules and the switch that turns this off.
- **Claude Desktop:** read-only. GodUsage can ask macOS for permission to use the `Claude Safe Storage` Keychain item so it can decrypt Desktop's current access token. It never uses Desktop's refresh token and never modifies Desktop's config, cookies, or Keychain data.
- **Grok and Kimi:** GodUsage refreshes these tokens and saves them back to the same credential files their CLIs use, replacing each file atomically and restricting it to your macOS account (owner read and write only).
- **Antigravity:** the access token is refreshed through Google OAuth (Google refresh tokens do not rotate) and cached in GodUsage's own file, never written back to Antigravity's Keychain item. The cache is tied to the current Keychain login by a one-way fingerprint and is never used after logout, an account change, or while Keychain access is unavailable.
- **Muse Code:** GodUsage reads the Meta developer dashboard’s teams and subscription-quota JSON APIs with its existing browser session cookie from Chrome, Arc, Brave, Edge, or Firefox. Firefox cookie databases are read-only and require no Keychain access. Browser cookies stay in memory and are sent only to HTTPS `dev.meta.ai`; the Muse CLI login is not read, and no API keys are minted or model calls made.

## Other network requests

Besides the provider API calls, GodUsage fetches public [model price lists](pricing.md) about once an hour from `raw.githubusercontent.com`, `models.dev`, and this project's GitHub Pages. These are plain downloads of public data and carry no usage, log, or account information. Spend tiles are computed from local CLI logs on your Mac. No log data leaves it.

For Antigravity, the spend tiles read the conversation databases in `~/.gemini/antigravity/conversations/`, read-only. GodUsage reads only token counts, model names, and step times from them. Conversation text is never logged, stored, or sent anywhere. The parsed counts are kept in memory only, not in the usage cache below.

Release builds also check the signed update feed. See [Updates](updates.md).

## Local usage cache

To avoid re-reading unchanged Claude, Codex, Grok, Muse, and pi logs after every relaunch, GodUsage keeps parsed usage events in `~/Library/Application Support/GodUsage/log-scan-cache/`. These records hold the usage metadata needed for local totals, including any per-event cost a provider recorded, but not raw JSONL lines or conversation text.

The cache is private to your macOS account and is never sent to a provider. GodUsage drops old source-file records as the scan window advances and removes identity caches unused for 35 days. Pricing runs after the cache is read, so computed totals are not stored in it.

## Teams

Teams are off until you sign in with Apple. While you are signed in and in a team, each Mac uploads its own daily tokens and spend per provider and per model for the last 30 days to the GodUsage teams server (run on our own server, behind Cloudflare), and your teammates can see them with your display name. The server also keeps, for seven days, how much your spend grew in each five-minute window, so teammates can see who is spending fast right now (⚡). For Cursor, whose usage is per account, each Mac also sends a one-way hash of the Cursor account so a team can count an account several members share once. Each Mac also sends the plan GodUsage detects for each provider (the plan name a card shows, like "Max 20x"); the server keeps the latest one per Mac and since when, and only your teams' owners see it, to notice when a plan they pay for changed. For Claude, Codex, and Cursor, each Mac also sends how much of each account's weekly or monthly limit it saw used (for the weekly limit, also at the end of each day), and for Claude and Codex how much of each 5-hour session it saw used, with a one-way hash naming the account, so a team sees how much of its plans gets used. It is in **Export My Data** and goes with the Mac's usage on sign-out or account deletion. For Claude, a signed-in Mac also shares the usage readings it takes from Anthropic (limit percentages, reset times, extra-usage spend and cap, and the reset-grant status) under that account hash, so your other Macs and teammates on the same Claude account reuse them instead of each asking Anthropic; the server keeps the latest reading per Mac and deletes it after eight days without an update. For Live Pace, each Mac also sends its time zone, the server keeps your weekly-limit readings for 36 hours, and it keeps the working hours you (or a team owner) set; your teammates see your hours and time zone in Settings → Teams. For each Claude account whose address GodUsage knows, each Mac sends that account's usage on its own with its address (the email and organization name Settings → Teams → Accounts shows), and your teammates see it in your member detail. Account ids, credentials, logs, prompts, and project names are never uploaded, and the server never receives the email of your Apple ID. An iPhone or iPad linked by QR code gets its own session, and the server keeps that device's name so you can see and unlink it in Settings → Teams. The session token is kept in a private file in GodUsage's Application Support folder, readable only by your macOS account. The service's own [privacy policy](https://godusage-api.federico-c80.workers.dev/privacy) and [terms](https://godusage-api.federico-c80.workers.dev/terms) cover it in full; **Export My Data** in Settings → Teams downloads everything it keeps about you. The server keeps the history each Mac shares until that Mac signs out (which removes all of its days) or the account is deleted. See [Teams](teams.md).

## Local diagnostics

GodUsage writes a redacted diagnostic log on your Mac. It is never uploaded automatically. See [Logging](logging.md).
