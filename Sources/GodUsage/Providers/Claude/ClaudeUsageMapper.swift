import Foundation

struct ClaudeMappedUsage: Equatable, Sendable {
    var plan: String?
    var lines: [MetricLine]
    /// Provider header notice (amber triangle + tooltip) riding along with this usage, e.g. the
    /// rate-limited warning. `nil` for a clean fetch.
    var warning: String?
    /// What the user can do about `warning` — see `ProviderSnapshot.WarningAction`. The rate-limited
    /// notice is the one that must stay `.wait`: it tells the user manual refreshes make things worse,
    /// so the header triangle it drives must not offer one.
    var warningAction: ProviderSnapshot.WarningAction = .refresh
    /// The live usage was withheld until the user signs in again (the account mismatch).
    var requiresLogin = false
    /// When these meters were read live, for usage re-served from the last good read. Nil for a fresh read.
    var fetchedAt: Date?
}

enum ClaudeUsageMapper {
    static let sessionPeriodMs = MetricPeriod.sessionMs
    static let weeklyPeriodMs = MetricPeriod.weekMs

    static func mapUsageResponse(_ response: HTTPResponse, credentials: ClaudeOAuth, now: Date = Date()) throws -> ClaudeMappedUsage {
        try ProviderAuthRetry.requireSuccess(
            response,
            authExpired: ClaudeAuthError.loginRenewalRequired,
            requestFailed: { ClaudeUsageError.requestFailed($0) }
        )

        guard let body = ProviderParse.jsonObject(response.body) else {
            throw ClaudeUsageError.invalidResponse
        }

        var lines: [MetricLine] = []
        appendUsageWindow(body["five_hour"], label: "Session", periodDurationMs: sessionPeriodMs, to: &lines)
        appendUsageWindow(body["seven_day"], label: "Weekly", periodDurationMs: weeklyPeriodMs, to: &lines)
        appendUsageWindow(body["seven_day_sonnet"], label: "Sonnet", periodDurationMs: weeklyPeriodMs, to: &lines)
        appendScopedWeeklyLimit(body["limits"], modelName: "Fable", label: "Fable", to: &lines)
        appendExtraUsage(body["extra_usage"], to: &lines)

        return ClaudeMappedUsage(
            plan: formatPlan(subscriptionType: credentials.subscriptionType, rateLimitTier: credentials.rateLimitTier),
            lines: lines
        )
    }

    /// The Rate Limit Resets row from the reset-grants request; `nil` when the account is outside the
    /// program (no `cedar_ember` block).
    static func mapResetGrantsResponse(_ response: HTTPResponse, now: Date = Date()) throws -> MetricLine? {
        try mapResetGrantStatus(response)?.line(now: now)
    }

    /// The typed `cedar_ember` block the row and the claim share; `nil` when the account is outside the
    /// program or the block can't be fully read.
    static func mapResetGrantStatus(_ response: HTTPResponse) throws -> ClaudeResetGrantStatus? {
        try ProviderAuthRetry.requireSuccess(
            response,
            authExpired: ClaudeAuthError.loginRenewalRequired,
            requestFailed: { ClaudeUsageError.requestFailed($0) }
        )
        guard let body = ProviderParse.jsonObject(response.body) else {
            throw ClaudeUsageError.invalidResponse
        }
        return ClaudeResetGrantStatus.parse(body["cedar_ember"])
    }

    /// A Rate Limit Resets line held between hourly checks, minus every reset whose deadline has passed.
    /// Grants without a known deadline still count.
    static func droppingElapsedResetGrants(_ line: MetricLine, now: Date) -> MetricLine {
        guard case .values(let label, let values, let colorHex, let expiriesAt, let unknownModels, let breakdown) = line,
              expiriesAt.contains(where: { $0 <= now })
        else { return line }
        let elapsed = expiriesAt.filter { $0 <= now }.count
        let remaining = values.map { value in
            var value = value
            if value.kind == .count { value.number = max(0, value.number - Double(elapsed)) }
            return value
        }
        return .values(
            label: label, values: remaining, colorHex: colorHex,
            expiriesAt: expiriesAt.filter { $0 > now },
            unknownModels: unknownModels, modelBreakdown: breakdown
        )
    }

    /// Snapshot shown when the usage endpoint rate-limits us and there is no last-good usage to fall back
    /// on (e.g. the first fetch after launch): a status badge plus the staleness note, no live bars.
    static func rateLimitedUsage(credentials: ClaudeOAuth, retryAfterSeconds: Int?) -> ClaudeMappedUsage {
        let retryText = retryAfterSeconds.map(formatRateLimitMinutes)
        let waitText = retryText.map { "Rate limited, retry in ~\($0)" } ?? "Rate limited, try again later"
        return ClaudeMappedUsage(
            plan: formatPlan(subscriptionType: credentials.subscriptionType, rateLimitTier: credentials.rateLimitTier),
            lines: [
                .badge(label: "Status", text: waitText, colorHex: "#F59E0B"),
                rateLimitedNote(retryAfterSeconds: retryAfterSeconds)
            ],
            warning: rateLimitedWarning(retryAfterSeconds: retryAfterSeconds),
            warningAction: .wait
        )
    }

    /// Provider header warning (the amber triangle + tooltip) for the rate-limited state. The badge/note
    /// lines above only render when their metrics are enabled in the layout, so without this the default
    /// dashboard showed bare "No data" rows with no hint of why. Also warns the
    /// user off manual refreshes, which extend Anthropic's rate limiting — which is why every snapshot
    /// carrying it marks itself `.wait`, leaving the header triangle inert instead of offering the
    /// refresh this very sentence warns against.
    ///
    /// `valuesFrom` is when the still-shown bars were fetched (nil when there are none), so a long block
    /// doesn't pass hour-old bars off as current.
    static func rateLimitedWarning(retryAfterSeconds: Int?, valuesFrom: Date? = nil, now: Date = Date()) -> String {
        let retryText = retryAfterSeconds.map(formatRateLimitMinutes)
        guard let valuesFrom else {
            guard let retryText else {
                return String(localized: "Updates blocked by Anthropic. Be patient — manual refreshes will make it worse.")
            }
            return String(localized: "Updates blocked by Anthropic. Be patient — manual refreshes will make it worse. Retrying in ~\(retryText).")
        }
        let fetchedText = formatValuesFrom(valuesFrom, now: now)
        guard let retryText else {
            return String(localized: "Updates blocked by Anthropic. Showing values from \(fetchedText). Be patient — manual refreshes will make it worse.")
        }
        return String(localized: "Updates blocked by Anthropic. Showing values from \(fetchedText). Be patient — manual refreshes will make it worse. Retrying in ~\(retryText).")
    }

    /// The fetch time of the bars shown during a block: the time alone today, date and time otherwise.
    static func formatValuesFrom(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// One log line describing a 429 from the usage endpoint: the Retry-After the provider will honor, the
    /// response's rate-limit headers, and a redacted preview of the body. Only allowlisted headers are
    /// included, so nothing credential-like can reach the log.
    static func rateLimitDiagnostics(_ response: HTTPResponse, retryAfterSeconds: Int?) -> String {
        let headerPrefixes = ["retry-after", "anthropic-ratelimit", "x-ratelimit", "ratelimit", "request-id", "x-should-retry", "cf-ray"]
        let headers = response.headers
            .filter { name, _ in headerPrefixes.contains { name.lowercased().hasPrefix($0) } }
            .sorted { $0.key < $1.key }
            .map { "\($0.key.lowercased())=\($0.value)" }
        let retry = retryAfterSeconds.map { "\($0)s" } ?? "none (default cooldown)"
        var parts = ["retry-after \(retry)", "headers: \(headers.isEmpty ? "none" : headers.joined(separator: ", "))"]
        let body = String(decoding: response.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty {
            parts.append("body: \(LogRedaction.bodyPreview(body, limit: 300))")
        }
        return parts.joined(separator: "; ")
    }

    /// Provider warning shown on the Claude header (the amber triangle + tooltip, like Z.ai's "no coding
    /// plan" notice) when the stored login can't read live usage because it lacks the `user:profile` scope
    /// (an inference-only token, e.g. from `claude setup-token`). Without it the Session / Weekly bars just
    /// read "No data" with no hint that a re-login restores them. The scanned spend tiles are unaffected
    /// and still load.
    /// The card's token belongs to a different account than the one the card is named after. Its
    /// usage is withheld (it is another account's), so the notice names the fix.
    static func accountMismatchWarning(tokenAccount: ClaudeAccountIdentity) -> String {
        guard let email = tokenAccount.email else {
            return String(localized: "This login belongs to another account. Run `claude /login` again.")
        }
        return String(localized: "This login belongs to another account (\(email)). Run `claude /login` again.")
    }

    /// No live bars and no plan badge: both would describe the token's account, not the card's.
    static func accountMismatchUsage(tokenAccount: ClaudeAccountIdentity) -> ClaudeMappedUsage {
        ClaudeMappedUsage(
            plan: nil,
            lines: [],
            warning: accountMismatchWarning(tokenAccount: tokenAccount),
            warningAction: .refresh,
            requiresLogin: true
        )
    }

    static var missingProfileScopeWarning: String {
        String(localized: "Re-login for live usage. Run `claude` and sign in again to restore session and weekly limits.")
    }

    /// The "live usage is rate limited" note appended to a last-good snapshot so the still-shown bars are
    /// flagged as possibly stale. Shared with `rateLimitedUsage` so the wording stays in one place.
    static func rateLimitedNote(retryAfterSeconds: Int?) -> MetricLine {
        let retryText = retryAfterSeconds.map(formatRateLimitMinutes)
        let noteText = retryText.map { "Live usage rate limited - retry in ~\($0)" } ?? "Live usage rate limited - data may be stale"
        return .text(label: "Note", value: noteText)
    }

    static func parseRetryAfterSeconds(_ response: HTTPResponse, now: Date = Date()) -> Int? {
        guard let raw = response.header("retry-after")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        if let seconds = Int(raw), seconds >= 0 {
            return seconds
        }
        if let date = HTTPDateFormatter.date(from: raw) {
            return max(0, Int(ceil(date.timeIntervalSince(now))))
        }
        return nil
    }

    static func formatPlan(subscriptionType: String?, rateLimitTier: String?) -> String? {
        guard let raw = subscriptionType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        // The base is NEVER inferred from the tier string: rate-limit buckets don't have to track the
        // subscription family (a Team seat can ride a `claude_max_*` bucket). Family freshness comes
        // from the state file's explicit `organizationType` instead, via `displayOAuth`.
        let base = raw.titleCased(separator: { $0 == " " }, lowercasingTail: true)

        guard let tier = rateLimitTier,
              let match = tier.range(of: #"\d+x"#, options: .regularExpression)
        else {
            return base
        }
        return "\(base) \(tier[match])"
    }

    private static func appendUsageWindow(_ value: Any?, label: String, periodDurationMs: Int, to lines: inout [MetricLine]) {
        guard let object = value as? [String: Any],
              let used = ProviderParse.number(object["utilization"])
        else {
            return
        }
        lines.append(.progress(
            label: label,
            used: used,
            limit: 100,
            format: .percent,
            resetsAt: resetDate(object["resets_at"]),
            periodDurationMs: periodDurationMs
        ))
    }

    /// A model-scoped weekly limit from the `limits` array — `kind: "weekly_scoped"` with
    /// `scope.model.display_name` naming the model (e.g. "Fable"). Anthropic moved the per-model
    /// weekly windows off the legacy top-level `seven_day_<model>` keys (which now come back null)
    /// and into this array, so each scoped row is read by display name. `percent` is 0–100.
    private static func appendScopedWeeklyLimit(_ limits: Any?, modelName: String, label: String, to lines: inout [MetricLine]) {
        guard let array = limits as? [Any] else { return }
        for entry in array {
            guard let object = entry as? [String: Any],
                  object["kind"] as? String == "weekly_scoped",
                  let scope = object["scope"] as? [String: Any],
                  let model = scope["model"] as? [String: Any],
                  model["display_name"] as? String == modelName,
                  let used = ProviderParse.number(object["percent"])
            else { continue }
            lines.append(.progress(
                label: label,
                used: used,
                limit: 100,
                format: .percent,
                resetsAt: resetDate(object["resets_at"]),
                periodDurationMs: weeklyPeriodMs
            ))
            return
        }
    }

    private static func appendExtraUsage(_ value: Any?, to lines: inout [MetricLine]) {
        guard let object = value as? [String: Any],
              object["is_enabled"] as? Bool == true,
              let usedCents = ProviderParse.number(object["used_credits"])
        else {
            return
        }

        let used = ProviderParse.centsToDollars(usedCents)
        if let limitCents = ProviderParse.number(object["monthly_limit"]), limitCents > 0 {
            lines.append(.progress(
                label: "Extra usage spent",
                used: used,
                limit: ProviderParse.centsToDollars(limitCents),
                format: .dollars
            ))
        } else if used > 0 {
            // No monthly cap: an unbounded spend, carried raw so it formats through `MetricFormatter`
            // (compact like the spend tiles, e.g. "$1.2K spent") instead of a baked full-currency string.
            lines.append(.values(label: "Extra usage spent", values: [MetricValue(number: used, kind: .dollars)]))
        }
    }

    static func resetDate(_ value: Any?) -> Date? {
        if let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty,
           let date = GodUsageISO8601.date(from: text) {
            return date
        }
        guard let number = ProviderParse.number(value), number.isFinite else {
            return nil
        }
        let milliseconds = abs(number) < 1e10 ? number * 1000 : number
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private static func formatRateLimitMinutes(_ seconds: Int) -> String {
        guard seconds > 0 else { return "now" }
        return "\(Int(ceil(Double(seconds) / 60)))m"
    }

}

private enum HTTPDateFormatter {
    static func date(from value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
        return formatter.date(from: value)
    }
}

