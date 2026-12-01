import Foundation

/// The last reset-grants answer for one login. A failed attempt keeps the previous status and still
/// counts as the hour's check, so an outage or 429 is retried an hour later rather than on every refresh.
/// The claim reads the same status, and only ever claims with the login named by `credentialFingerprint`.
struct ClaudeResetGrantsCheck {
    var credentialFingerprint: Data
    var checkedAt: Date
    var status: ClaudeResetGrantStatus?
}

extension ClaudeProvider {
    static let resetGrantsCheckInterval: TimeInterval = 60 * 60

    /// The Rate Limit Resets row and, when Anthropic was asked and answered, what it said (for the team
    /// usage sync report; `checked` false otherwise).
    struct ResetGrantsRead {
        var line: MetricLine?
        var checked = false
        var status: ClaudeResetGrantStatus?
    }

    /// The Rate Limit Resets row, asking Anthropic at most once an hour per login. Claude Code itself only
    /// asks occasionally, and sending the reset-grants variant on every refresh came with sustained 429s
    /// on the usage endpoint. Runs only after a successful usage fetch, so the token is known-good and a
    /// failure here costs the row, never the bars, the warning, or the usage cooldown.
    ///
    /// While the team usage sync works, `serverAsks` says whether any Mac of the account should ask now
    /// (false: show the held answer, a teammate's check is recent). The hourly gate still applies on top:
    /// a check that failed or couldn't be shared never moves the server's check time, so without it the
    /// server would ask on every fetch. A claim clears the held check, so the read after it still asks.
    func resetGrantsLine(credentials: ClaudeOAuth, usageURL: URL, serverAsks: Bool? = nil) async -> ResetGrantsRead {
        let fingerprint = Self.credentialFingerprint(credentials)
        let now = now()
        let previous = resetGrantsCheck?.credentialFingerprint == fingerprint ? resetGrantsCheck : nil
        let held = ResetGrantsRead(line: previous?.status?.line(now: now))
        let hourPassed = previous.map { now.timeIntervalSince($0.checkedAt) >= Self.resetGrantsCheckInterval } ?? true
        guard serverAsks ?? true, hourPassed else { return held }
        let epoch = resetClaimEpoch
        do {
            let response = try await usageClient.fetchResetGrants(
                accessToken: credentials.accessToken ?? "", usageURL: usageURL
            )
            let status = try ClaudeUsageMapper.mapResetGrantStatus(response)
            // A claim landed while this read was in flight: the answer predates it, so leave the cache
            // empty for the post-claim refresh to re-read.
            guard resetClaimEpoch == epoch else { return ResetGrantsRead(line: status?.line(now: now)) }
            resetGrantsCheck = ClaudeResetGrantsCheck(credentialFingerprint: fingerprint, checkedAt: now, status: status)
            return ResetGrantsRead(line: status?.line(now: now), checked: true, status: status)
        } catch {
            // A cancelled refresh is not a verdict on the endpoint; let the next refresh try again.
            guard !Task.isCancelled else { return held }
            // A claim during the request must not get the pre-claim status put back.
            guard resetClaimEpoch == epoch else { return held }
            AppLog.warn(LogTag.plugin("claude"), "reset grants lookup failed; retrying in an hour: \(error.localizedDescription)")
            resetGrantsCheck = ClaudeResetGrantsCheck(
                credentialFingerprint: fingerprint, checkedAt: now, status: previous?.status
            )
            return held
        }
    }

    /// A guarded token renewal keeps the same login, so the hourly check carries over to the rotated pair
    /// instead of costing an extra reset-grants request.
    func carryResetGrantsCheck(from previous: ClaudeOAuth, to renewed: ClaudeOAuth) {
        guard resetGrantsCheck?.credentialFingerprint == Self.credentialFingerprint(previous) else { return }
        resetGrantsCheck?.credentialFingerprint = Self.credentialFingerprint(renewed)
        persistPacingState()
    }
}
