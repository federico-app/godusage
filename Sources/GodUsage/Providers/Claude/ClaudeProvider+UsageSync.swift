import Foundation

/// A Mac told by the team usage sync to read Anthropic, until it reported how that went.
@MainActor
final class ClaudeUsageSyncTicket {
    let account: String
    let intent: ClaudeUsageSyncIntent
    /// The server asks this read to check the reset grants too.
    let checkGrants: Bool
    /// The outcome was reported (or queued as pending).
    var settled = false

    init(account: String, intent: ClaudeUsageSyncIntent, checkGrants: Bool) {
        self.account = account
        self.intent = intent
        self.checkGrants = checkGrants
    }
}

/// How a live read goes: on its own (sync unavailable), or under a sync ticket it must report on.
enum ClaudeLiveRead {
    case direct
    case synced(ClaudeUsageSyncTicket)

    @MainActor var ticket: ClaudeUsageSyncTicket? {
        if case .synced(let ticket) = self { return ticket }
        return nil
    }
}

/// A report that didn't reach the server, kept for the next sync of the same account. A reset claim
/// since (`claimEpoch` no longer current) makes it pre-claim data, so it is dropped.
struct ClaudePendingSyncReport {
    var account: String
    var report: ClaudeUsageSyncReport
    var claimEpoch: Int
}

enum ClaudeLiveReadDecision {
    /// Show this without reading Anthropic.
    case serve(ClaudeMappedUsage)
    case read(ClaudeLiveRead)
}

/// Team usage sync (see `ClaudeUsageSync`): teammates on the same Claude account share readings, so only
/// one Mac per account reads Anthropic about every 15 minutes. When sync can't be used (signed out of
/// Teams, the server unreachable, a login that names no account) the card reads Anthropic directly, as
/// before, and says so in the log.
extension ClaudeProvider {
    /// A report older than this is dropped instead of sent: the server would date it now.
    static let pendingSyncReportMaxAge: TimeInterval = 10 * 60

    /// Decides whether to read Anthropic now. The local cooldown and 15-minute floor come first; a report
    /// still owed to the server goes past them so the server hears it.
    func decideLiveRead(state: ClaudeCredentialState) async -> ClaudeLiveReadDecision {
        let account = TeamQuotaAccount.claude(state.expectedAccount)
        dropStalePendingReport(account: account)
        let local = locallyServedUsage(state: state)
        if let local, pendingSyncReport == nil { return .serve(local) }
        let direct: ClaudeLiveReadDecision = local.map { .serve($0) } ?? .read(.direct)
        guard let sharing = usageSharing else { return direct }
        guard let account else {
            noteSyncUnavailable("the Claude login names no account")
            return direct
        }
        let intent: ClaudeUsageSyncIntent = syncAfterClaim ? .afterClaim : (ProviderRefreshContext.isManual ? .manual : .auto)
        let sentPending = pendingSyncReport
        let epoch = resetClaimEpoch
        let answer: ClaudeSyncAnswer
        do {
            answer = try await sharing.sync(account: account, intent: intent, report: agedPendingReport())
        } catch {
            // A refused request most likely carried a report the server can't take: don't resend it.
            if (error as? TeamsAPIError)?.kind == .invalidRequest { clearPendingReport(ifStill: sentPending) }
            noteSyncUnavailable(Self.syncFailureReason(error))
            return direct
        }
        // Only the report sent: a concurrent refresh may have queued a newer one meanwhile.
        clearPendingReport(ifStill: sentPending)
        if intent == .afterClaim { syncAfterClaim = false }
        if syncUnavailableReason != nil {
            AppLog.info(LogTag.plugin("claude"), "team usage sync available again")
            syncUnavailableReason = nil
        }
        return await follow(answer, state: state, account: account, intent: intent, sharing: sharing, epoch: epoch, retried: false)
    }

    /// The local gates: an active cooldown serves the rate-limited snapshot, and a read under 15 minutes
    /// old (automatic refreshes only, with no window past its reset) serves the cached usage.
    private func locallyServedUsage(state: ClaudeCredentialState) -> ClaudeMappedUsage? {
        if let until = rateLimitedUntil, now() < until {
            AppLog.info(LogTag.plugin("claude"), "rate-limited (cooldown active, serving \(lastGoodUsage == nil ? "badge" : "last-good usage"))")
            return rateLimitedSnapshot(credentials: state.displayOAuth, retryAfterSeconds: Int(until.timeIntervalSince(now()).rounded(.up)))
        }
        if !ProviderRefreshContext.isManual, let fetchedAt = lastGoodUsageAt,
           now().timeIntervalSince(fetchedAt) < ClaudeUsagePacing.minimumInterval,
           !cachedUsagePassedAReset()
        {
            return cachedUsage(credentials: state.displayOAuth)
        }
        return nil
    }

    private func follow(
        _ answer: ClaudeSyncAnswer,
        state: ClaudeCredentialState,
        account: String,
        intent: ClaudeUsageSyncIntent,
        sharing: ClaudeUsageSharing,
        epoch: Int,
        retried: Bool
    ) async -> ClaudeLiveReadDecision {
        let clock = ClaudeSyncClock(serverNow: answer.serverNow, localNow: now())
        syncClockOffset = clock.offset
        let tag = LogTag.plugin("claude")
        let nothingYet = ClaudeMappedUsage(
            plan: ClaudeUsageMapper.formatPlan(
                subscriptionType: state.displayOAuth.subscriptionType, rateLimitTier: state.displayOAuth.rateLimitTier
            ),
            lines: []
        )
        // A claim landed while the answer was in flight: it describes the account before the claim, so
        // none of it (meters, grants, a block) may replace what the claim reset. The post-claim refresh asks again.
        guard resetClaimEpoch == epoch else {
            AppLog.info(tag, "a reset claim landed during the team usage sync; ignoring its pre-claim answer")
            return .serve(cachedUsage(credentials: state.displayOAuth) ?? nothingYet)
        }
        adoptShared(answer, clock: clock, adoptReading: true)
        switch answer.action {
        case .use:
            rateLimitedUntil = nil
            consecutiveRateLimits = 0
            persistPacingState()
            AppLog.info(tag, "using a teammate's Claude usage reading")
            return .serve(cachedUsage(credentials: state.displayOAuth) ?? nothingYet)
        case .fetch:
            rateLimitedUntil = nil
            persistPacingState()
            return .read(.synced(ClaudeUsageSyncTicket(account: account, intent: intent, checkGrants: answer.checkGrants)))
        case .wait:
            if let until = clock.local(answer.blockedUntil), until > now() {
                rateLimitedUntil = until
                persistPacingState()
                AppLog.info(tag, "Anthropic is rate-limiting this account for the whole team; waiting \(Int(until.timeIntervalSince(now())))s")
                return .serve(rateLimitedSnapshot(
                    credentials: state.displayOAuth, retryAfterSeconds: Int(until.timeIntervalSince(now()).rounded(.up))
                ))
            }
            persistPacingState()
            if let cached = cachedUsage(credentials: state.displayOAuth) { return .serve(cached) }
            guard !retried else {
                AppLog.info(tag, "another Mac is still reading Claude usage; showing it on the next refresh")
                return .serve(nothingYet)
            }
            // Nothing to show yet (a first launch): the Mac reading now reports within seconds.
            AppLog.info(tag, "another Mac is reading Claude usage; asking again shortly")
            try? await Task.sleep(for: syncLeaseRetryDelay)
            guard !Task.isCancelled else { return .serve(nothingYet) }
            do {
                let again = try await sharing.sync(account: account, intent: intent, report: nil)
                return await follow(again, state: state, account: account, intent: intent, sharing: sharing, epoch: epoch, retried: true)
            } catch {
                noteSyncUnavailable(Self.syncFailureReason(error))
                return .serve(nothingYet)
            }
        }
    }

    /// Takes a reading newer than this card's own and a grants check newer than its own. Shared grants are
    /// keyed to this Mac's login, so the claim spends them only with it (and the card's account check).
    private func adoptShared(_ answer: ClaudeSyncAnswer, clock: ClaudeSyncClock, adoptReading: Bool) {
        var grantsChanged = false
        if let fingerprint = cachedCredentialFingerprint, let checkedAt = clock.local(answer.grantsCheckedAt) {
            let own = resetGrantsCheck?.credentialFingerprint == fingerprint ? resetGrantsCheck : nil
            if own.map({ checkedAt > $0.checkedAt }) ?? true {
                resetGrantsCheck = ClaudeResetGrantsCheck(
                    credentialFingerprint: fingerprint, checkedAt: checkedAt, status: answer.grants?.status
                )
                grantsChanged = true
            }
        }
        let grantsLine = cachedCredentialFingerprint.flatMap { fingerprint in
            resetGrantsCheck?.credentialFingerprint == fingerprint ? resetGrantsCheck?.status?.line(now: now()) : nil
        }
        if adoptReading, let reading = answer.reading, let observedAt = clock.local(answer.observedAt),
           lastGoodUsageAt.map({ observedAt > $0 }) ?? true
        {
            lastGoodUsage = ClaudeMappedUsage(plan: nil, lines: reading.lines() + (grantsLine.map { [$0] } ?? []))
            lastGoodUsageAt = observedAt
        } else if grantsChanged, var usage = lastGoodUsage {
            usage.lines = usage.lines.filter { $0.label != "Rate Limit Resets" } + (grantsLine.map { [$0] } ?? [])
            lastGoodUsage = usage
        }
    }

    // MARK: - Reports

    /// Reports a 429 and returns the account-wide block the server set, or nil (local cooldown) when the
    /// read wasn't synced or the report didn't reach the server.
    func reportRateLimited(_ liveRead: ClaudeLiveRead, retryAfterSeconds: Int?) async -> Date? {
        guard let ticket = liveRead.ticket else { return nil }
        let report = ClaudeUsageSyncReport(
            outcome: .rateLimited, reading: nil, grants: nil,
            retryAfterSeconds: retryAfterSeconds.map { min(max($0, 0), 86_400) }, madeAt: now()
        )
        let epoch = resetClaimEpoch
        guard let answer = await send(report, ticket: ticket) else { return nil }
        let clock = ClaudeSyncClock(serverNow: answer.serverNow, localNow: now())
        syncClockOffset = clock.offset
        // A claim during the report reset the limits; its block (and grants) predate that.
        guard resetClaimEpoch == epoch else { return nil }
        adoptShared(answer, clock: clock, adoptReading: false)
        return clock.local(answer.blockedUntil).flatMap { $0 > now() ? $0 : nil }
    }

    /// Shares a good read (and the reset grants, when the server asked this read to check them).
    func reportReading(_ liveRead: ClaudeLiveRead, reading: ClaudeUsageReading, grants: ResetGrantsRead) async {
        guard let ticket = liveRead.ticket else { return }
        let report = ClaudeUsageSyncReport(
            outcome: .ok,
            reading: ClaudeUsageSyncReport.shareable(reading, now: serverNow()),
            grants: grants.checked ? ClaudeUsageSyncReport.shareable(grants.status, now: serverNow()) : nil,
            retryAfterSeconds: nil,
            madeAt: now()
        )
        let epoch = resetClaimEpoch
        guard let answer = await send(report, ticket: ticket) else { return }
        let clock = ClaudeSyncClock(serverNow: answer.serverNow, localNow: now())
        syncClockOffset = clock.offset
        guard resetClaimEpoch == epoch else { return }
        adoptShared(answer, clock: clock, adoptReading: false)
    }

    /// A synced read that ended without a reading or a 429 (a network or server error, an expired or
    /// mismatched login) reports `failed`, so teammates back off a minute instead of waiting out the lease.
    func settleUnfinishedSync(_ liveRead: ClaudeLiveRead) async {
        guard let ticket = liveRead.ticket, !ticket.settled else { return }
        let report = ClaudeUsageSyncReport(outcome: .failed, reading: nil, grants: nil, retryAfterSeconds: nil, madeAt: now())
        _ = await send(report, ticket: ticket)
    }

    private func send(_ report: ClaudeUsageSyncReport, ticket: ClaudeUsageSyncTicket) async -> ClaudeSyncAnswer? {
        ticket.settled = true
        guard let usageSharing else { return nil }
        do {
            return try await usageSharing.sync(account: ticket.account, intent: ticket.intent, report: report)
        } catch {
            let refused = (error as? TeamsAPIError)?.kind == .invalidRequest
            if refused {
                AppLog.error(LogTag.plugin("claude"), "team usage sync refused the \(report.outcome.rawValue) report; dropping it: \(Self.syncFailureReason(error))")
            } else {
                AppLog.warn(LogTag.plugin("claude"), "team usage sync report (\(report.outcome.rawValue)) not sent; sending it with the next sync: \(Self.syncFailureReason(error))")
                pendingSyncReport = ClaudePendingSyncReport(account: ticket.account, report: report, claimEpoch: resetClaimEpoch)
            }
            return nil
        }
    }

    /// Drops a pending report that can't be sent any more: another account's (the login changed), one
    /// from before a reset claim (pre-claim meters must not be shared as fresh), or one too old.
    private func dropStalePendingReport(account: String?) {
        guard let pending = pendingSyncReport else { return }
        let age = now().timeIntervalSince(pending.report.madeAt)
        let reason: String? = if pending.account != account {
            "for another account"
        } else if pending.claimEpoch != resetClaimEpoch {
            "from before a reset claim"
        } else if age > Self.pendingSyncReportMaxAge || age < 0 {
            "from \(Int(age))s ago"
        } else {
            nil
        }
        guard let reason else { return }
        AppLog.info(LogTag.plugin("claude"), "dropping a pending team usage sync report \(reason)")
        pendingSyncReport = nil
    }

    /// The pending report as sent now: `ageSeconds` says how long ago Anthropic answered, so the server
    /// dates the reading (and starts a block) then, and the reading is fitted again to the server's now.
    private func agedPendingReport() -> ClaudeUsageSyncReport? {
        guard var report = pendingSyncReport?.report else { return nil }
        let age = now().timeIntervalSince(report.madeAt)
        report.ageSeconds = min(Int(Self.pendingSyncReportMaxAge), max(0, Int(age.rounded())))
        report.reading = report.reading.map { ClaudeUsageSyncReport.shareable($0, now: serverNow()) }
        return report
    }

    private func clearPendingReport(ifStill sent: ClaudePendingSyncReport?) {
        guard let sent, let current = pendingSyncReport,
              current.account == sent.account, current.report == sent.report
        else { return }
        pendingSyncReport = nil
    }

    /// The server's clock as last seen (this Mac's clock before any answer), for the server's limits.
    private func serverNow() -> Date {
        now().addingTimeInterval(-(syncClockOffset ?? 0))
    }

    /// Logs once per reason, so a Mac signed out of Teams doesn't repeat it every refresh.
    private func noteSyncUnavailable(_ reason: String) {
        guard reason != syncUnavailableReason else { return }
        syncUnavailableReason = reason
        AppLog.warn(LogTag.plugin("claude"), "team usage sync unavailable (\(reason)); reading Anthropic directly")
    }

    private static func syncFailureReason(_ error: Error) -> String {
        switch error {
        case let error as ClaudeUsageSyncError:
            return error.errorDescription ?? "unavailable"
        case let error as TeamsAPIError:
            return error.kind == .invalidRequest ? "the server refused the request: \(error.message)" : "\(error.kind): \(error.message)"
        default:
            return error.localizedDescription
        }
    }
}
