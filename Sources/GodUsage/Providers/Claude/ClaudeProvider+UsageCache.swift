import CryptoKit
import Foundation

/// The last-good usage, the 429 cooldown, and how they survive a relaunch (see `ClaudeUsagePacingStore`).
extension ClaudeProvider {
    /// Last-good usage with an appended staleness note when we have it; otherwise the plain rate-limited
    /// badge (no successful fetch yet for this login). `lastGoodUsage` only ever holds a clean
    /// `mapUsageResponse` result (never a rate-limited snapshot), so the note is never duplicated and no
    /// stale spend tiles ride along — `probe` appends those fresh after this returns.
    func rateLimitedSnapshot(credentials: ClaudeOAuth, retryAfterSeconds: Int?) -> ClaudeMappedUsage {
        guard var mapped = cachedUsage(credentials: credentials) else {
            return ClaudeUsageMapper.rateLimitedUsage(credentials: credentials, retryAfterSeconds: retryAfterSeconds)
        }
        mapped.lines.append(ClaudeUsageMapper.rateLimitedNote(retryAfterSeconds: retryAfterSeconds))
        mapped.warning = ClaudeUsageMapper.rateLimitedWarning(
            retryAfterSeconds: retryAfterSeconds, valuesFrom: lastGoodUsageAt, now: now()
        )
        // Last-good usage is a clean fetch, so its action is `.refresh`; the rate-limit notice replacing
        // its warning must carry `.wait` with it or the triangle stays clickable on stale bars.
        mapped.warningAction = .wait
        return mapped
    }

    /// The last-good usage brought up to date without a call, or nil before the first successful one.
    func cachedUsage(credentials: ClaudeOAuth) -> ClaudeMappedUsage? {
        guard var mapped = lastGoodUsage else { return nil }
        // The cached mapping's plan is from fetch time; the tier can change while the live call is
        // paused, so re-derive it from the credentials the caller just loaded.
        mapped.plan = ClaudeUsageMapper.formatPlan(
            subscriptionType: credentials.subscriptionType,
            rateLimitTier: credentials.rateLimitTier
        )
        // A held reset grant past its deadline is gone, even while the live call is paused.
        mapped.lines = mapped.lines.map { ClaudeUsageMapper.droppingElapsedResetGrants($0, now: now()) }
        mapped.fetchedAt = lastGoodUsageAt
        return mapped
    }

    /// A cached meter whose window has reset since the last read shows usage that no longer holds.
    func cachedUsagePassedAReset() -> Bool {
        lastGoodUsage?.lines.contains { line in
            guard case .progress(_, _, _, _, let resetsAt?, _, _) = line else { return false }
            return resetsAt <= now()
        } ?? false
    }

    /// A reset claim changed the limits, so the last-good meters and any 429 cooldown are stale: the
    /// post-claim refresh must fetch live usage instead of serving the pre-claim snapshot. That refresh
    /// tells the team usage sync it follows a claim, so it reads live and re-checks the grants.
    func forgetLiveUsageAfterResetClaim() {
        syncAfterClaim = true
        lastGoodUsage = nil
        lastGoodUsageAt = nil
        rateLimitedUntil = nil
        consecutiveRateLimits = 0
        persistPacingState()
    }

    /// Cache state belongs to the complete access + refresh credential pair. A login change therefore
    /// clears both last-good usage and cooldown, even when the two accounts share an access token.
    func activateLiveUsageCache(for credentials: ClaudeOAuth) {
        let fingerprint = Self.credentialFingerprint(credentials)
        guard cachedCredentialFingerprint != fingerprint else { return }
        cachedCredentialFingerprint = fingerprint
        lastGoodUsage = nil
        lastGoodUsageAt = nil
        rateLimitedUntil = nil
        consecutiveRateLimits = 0
        persistPacingState()
    }

    static func credentialFingerprint(_ credentials: ClaudeOAuth) -> Data {
        let access = Data((credentials.accessToken ?? "").utf8)
        let refresh = Data((credentials.refreshToken ?? "").utf8)
        var pair = Data(SHA256.hash(data: access))
        pair.append(contentsOf: SHA256.hash(data: refresh))
        return Data(SHA256.hash(data: pair))
    }

    // MARK: - Across launches

    /// What this card would carry into the next launch right now.
    private var pacingState: ClaudeUsagePacingState {
        var state = ClaudeUsagePacingState()
        if let fingerprint = cachedCredentialFingerprint,
           lastGoodUsage != nil || rateLimitedUntil != nil || consecutiveRateLimits > 0
        {
            state.usage = .init(
                credentialFingerprint: fingerprint,
                lines: lastGoodUsage?.lines,
                fetchedAt: lastGoodUsageAt,
                rateLimitedUntil: rateLimitedUntil,
                consecutiveRateLimits: consecutiveRateLimits
            )
        }
        if let check = resetGrantsCheck {
            state.resetGrants = .init(
                credentialFingerprint: check.credentialFingerprint, checkedAt: check.checkedAt, status: check.status
            )
        }
        return state
    }

    /// Picks up where the last launch left off, so the first refresh after a relaunch paces like the next
    /// refresh of a running app. The restored usage is keyed to its login: `activateLiveUsageCache`
    /// drops it as soon as a different login refreshes, and the grants check only answers its own login.
    func restorePacingState() {
        guard let pacingStore, let state = pacingStore.load(cardID: provider.id) else { return }
        if let usage = state.usage {
            cachedCredentialFingerprint = usage.credentialFingerprint
            lastGoodUsage = usage.lines.map { ClaudeMappedUsage(plan: nil, lines: $0) }
            lastGoodUsageAt = usage.fetchedAt
            rateLimitedUntil = usage.rateLimitedUntil
            consecutiveRateLimits = usage.consecutiveRateLimits
        }
        if let grants = state.resetGrants {
            resetGrantsCheck = ClaudeResetGrantsCheck(
                credentialFingerprint: grants.credentialFingerprint, checkedAt: grants.checkedAt, status: grants.status
            )
        }
        persistedPacingState = state
    }

    /// Writes the pacing state when it changed since the last write (or restore).
    func persistPacingState() {
        guard let pacingStore else { return }
        let state = pacingState
        guard state != persistedPacingState else { return }
        pacingStore.save(state, cardID: provider.id)
        persistedPacingState = state
    }
}
