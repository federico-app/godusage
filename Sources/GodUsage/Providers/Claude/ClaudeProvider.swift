import Foundation

@MainActor
final class ClaudeProvider: ProviderRuntime {
    /// The default card's identity. Extra account cards inject their own `Provider` with an
    /// `@`-suffixed id and an account-derived display name; everything else about the runtime is
    /// identical.
    static func makeProvider(id: String = "claude", displayName: String = "Claude") -> Provider {
        Provider(
            id: id,
            displayName: displayName,
            icon: .providerMark("claude"),
            links: [
                .init(label: "Status", url: "https://status.anthropic.com/"),
                .init(label: "Dashboard", url: "https://claude.ai/settings/usage")
            ]
        )
    }

    let provider: Provider

    let authStore: ClaudeAuthStore
    let usageClient: ClaudeUsageClient
    let logUsageScanner: ClaudeLogUsageScanner
    let tokenRenewal: ClaudeTokenRenewal
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing
    let accountVerifier: ClaudeAccountVerifier

    /// Per-store backoff after a failed renewal attempt (`invalid_grant`, network failure), so an
    /// unrecoverable chain doesn't get a token-endpoint call every 5-minute cycle.
    var tokenRenewalCooldownUntil: [String: Date] = [:]

    /// Last successful live-usage result and a rate-limit cooldown, carried across refreshes (the provider
    /// is a long-lived singleton). `/api/oauth/usage` rate-limits aggressively, so on a 429 we serve the
    /// last-good bars with a staleness note instead of blanking the dashboard, and skip the live call
    /// entirely until the cooldown expires so we don't keep hammering an endpoint that's already limiting
    /// us.
    /// All of it is also kept on disk per card (see `ClaudeUsagePacingStore`), so a relaunch paces the
    /// same way.
    var cachedCredentialFingerprint: Data?
    var lastGoodUsage: ClaudeMappedUsage?
    /// When `lastGoodUsage` was fetched, named in the rate-limit warning.
    var lastGoodUsageAt: Date?
    var rateLimitedUntil: Date?
    /// 429s in a row since the last successful usage call; stretches the cooldown (see
    /// `ClaudeUsagePacing`).
    var consecutiveRateLimits = 0
    /// Where the pacing state above survives relaunches; nil keeps it in memory only.
    let pacingStore: ClaudeUsagePacingStore?
    /// The pacing state last written to (or read from) `pacingStore`, so unchanged state isn't rewritten.
    var persistedPacingState = ClaudeUsagePacingState()
    /// The last hourly reset-grants check (see `ClaudeProvider+ResetGrants.swift`).
    var resetGrantsCheck: ClaudeResetGrantsCheck?
    /// Bumped by each claim that changed something, so a grants or usage read that started before it
    /// can't cache its pre-claim answer (see `ClaudeProvider+ResetClaim.swift`).
    var resetClaimEpoch = 0
    /// The last claim whose answer never settled, kept so a retry of that grant reuses its request id.
    var unsettledResetClaim: (grantID: String, requestID: String)?
    /// One claim at a time per card, so two popovers can't race to spend.
    var resetClaimInFlight = false
    /// The windows the last successful claim refilled (the answer's `cleared`, else the grant's
    /// `clears`), for the Teams quota log (see `RecordedResetClaim`). Nil until a claim succeeds.
    var lastResetClaimCleared: [String]?
    /// Shares readings with teammates on the same Claude account (see `ClaudeProvider+UsageSync.swift`);
    /// nil reads Anthropic directly (the CLI, tests).
    let usageSharing: ClaudeUsageSharing?
    /// A report the server never received, sent with the next sync.
    var pendingSyncReport: ClaudePendingSyncReport?
    /// This Mac's clock minus the server's, from the last sync answer, so a report is fitted to the
    /// server's idea of now.
    var syncClockOffset: TimeInterval?
    /// Why the last sync attempt couldn't be used, so the warning is logged once per reason.
    var syncUnavailableReason: String?
    /// The next sync follows a reset claim.
    var syncAfterClaim = false
    /// How long to wait before asking again when another Mac is reading and nothing can be shown yet.
    var syncLeaseRetryDelay: Duration = .seconds(8)

    init(
        provider: Provider = ClaudeProvider.makeProvider(),
        authStore: ClaudeAuthStore = ClaudeAuthStore(),
        usageClient: ClaudeUsageClient = ClaudeUsageClient(),
        logUsageScanner: ClaudeLogUsageScanner = ClaudeLogUsageScanner(),
        tokenRenewal: ClaudeTokenRenewal = ClaudeTokenRenewal(),
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = ModelPricingStore.livePricing,
        pacingStore: ClaudeUsagePacingStore? = nil,
        usageSharing: ClaudeUsageSharing? = nil
    ) {
        self.provider = provider
        self.authStore = authStore
        self.usageClient = usageClient
        self.logUsageScanner = logUsageScanner
        self.tokenRenewal = tokenRenewal
        self.now = now
        self.pricing = pricing
        self.accountVerifier = ClaudeAccountVerifier(usageClient: usageClient, now: now)
        self.pacingStore = pacingStore
        self.usageSharing = usageSharing
        restorePacingState()
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "\(provider.id).session", provider: provider, title: "Session", isSessionWindow: true)
                .exportingLimit("session", unit: "percent"),
            .percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly")
                .exportingLimit("weekly", unit: "percent"),
            .percent(id: "\(provider.id).sonnet", provider: provider, title: "Sonnet")
                .exportingLimit("sonnet", unit: "percent"),
            .percent(id: "\(provider.id).fable", provider: provider, title: "Fable")
                .exportingLimit("fable", unit: "percent"),
            .boundedDollars(id: "\(provider.id).extra", provider: provider, title: "Extra Usage", metricLabel: "Extra usage spent", limit: 100, valueWord: "spent")
                .exportingLimit("extraUsage", unit: "usd", source: .progressOrValue(kind: .dollars)),
            // Anthropic's one-off usage-limit reset grants (`cedar_ember`), shown and claimable in the same
            // resets popover as Codex. Seeded On Demand and unpinned in `DefaultLayout`, like Codex's.
            .values(id: "\(provider.id).rateLimitResets", provider: provider, title: "Rate Limit Resets", metricLabel: "Rate Limit Resets", traySuffix: "resets", showsResetExpiries: true)
                .exportingLimit("rateLimitResets", kind: .balance, unit: "resets", source: .value(kind: .count, label: "available")),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .machineLocal,
                    estimatedCost: true,
                    sourceNote: String(localized: "From your Claude usage history (estimated)")
                )
        ] + WidgetDescriptor.spendTiles(provider: provider)
    }

    func hasLocalCredentials() async -> Bool {
        // Detection validates local files, environment, Keychain attributes, and Desktop material with
        // Keychain interaction forbidden. It can never raise a launch-time password dialog.
        await loadOffMainActor { [authStore] in authStore.hasCredentialFootprint() }
    }

    func refresh() async -> ProviderSnapshot {
        await refresh(forceDesktopFallback: false, previousFallbackError: nil)
    }

    private func refresh(
        forceDesktopFallback: Bool,
        previousFallbackError: ClaudeAuthError?
    ) async -> ProviderSnapshot {
        let allowInteraction = ProviderRefreshContext.isManual
        let credentialLoad = await loadOffMainActor { [authStore] in
            authStore.loadCredentialSet(
                allowKeychainInteraction: allowInteraction,
                allowDesktopInteraction: allowInteraction,
                forceDesktopFallback: forceDesktopFallback
            )
        }
        let storedCandidates = credentialLoad.candidates
        let candidates = storedCandidates.filter {
            $0.hasUsableAccessToken && (!forceDesktopFallback || $0.source == .desktop)
        }
        // Keychain is Claude Code's source of truth on macOS. If its item cannot be read — or its
        // existence cannot be determined — never publish a lower-priority file/Desktop/environment
        // login that may be stale or belong to another account. Automatic refresh remains
        // non-interactive; a manual refresh performs the explicit in-process approval read.
        switch credentialLoad.keychainAccessStatus {
        case .connectRequired:
            // The login exists but hasn't been loaded this process. Nothing is wrong — offer the
            // neutral Connect affordance instead of a warning.
            return ProviderSnapshot.connectPrompt(provider: provider, error: ClaudeAuthError.codeConnectRequired)
        case .permissionDenied:
            return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.codePermissionDenied)
        case .unavailable:
            return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.codeCredentialsUnavailable)
        case .resolved:
            break
        }
        if forceDesktopFallback {
            switch credentialLoad.desktopStatus {
            case .connectRequired:
                return ProviderSnapshot.connectPrompt(provider: provider, error: ClaudeAuthError.desktopConnectRequired)
            case .permissionRequired:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopPermissionDenied)
            case .stale, .invalid, .notFound:
                if let previousFallbackError {
                    return await failureSnapshot(
                        previousFallbackError,
                        renewalState: storedCandidates.first(where: \.hasUsableAccessToken)
                    )
                }
            case .notChecked, .available:
                break
            }
        }
        let hasLiveUsageCandidate = candidates.contains {
            authStore.liveUsageAvailability($0) == .available
        }
        let desktopFallbackWarning: (message: String, isConnectPrompt: Bool)? = if !hasLiveUsageCandidate {
            switch credentialLoad.desktopStatus {
            case .connectRequired:
                (ClaudeAuthError.desktopConnectRequired.localizedDescription, true)
            case .permissionRequired:
                (ClaudeAuthError.desktopPermissionDenied.localizedDescription, false)
            case .stale:
                (ClaudeAuthError.desktopTokenExpired.localizedDescription, false)
            case .invalid:
                (ClaudeAuthError.desktopCredentialsUnavailable.localizedDescription, false)
            case .notChecked, .notFound, .available:
                nil
            }
        } else {
            nil
        }
        guard !candidates.isEmpty else {
            switch credentialLoad.desktopStatus {
            case .connectRequired:
                return ProviderSnapshot.connectPrompt(provider: provider, error: ClaudeAuthError.desktopConnectRequired)
            case .permissionRequired:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopPermissionDenied)
            case .stale:
                // A Desktop-only login whose cached token lapsed: same renewal treatment as a lapsed
                // CLI login (Desktop's loader returns no credential state for a stale entry).
                return await failureSnapshot(.desktopTokenExpired, renewalState: nil)
            case .invalid:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopCredentialsUnavailable)
            case .notChecked, .notFound, .available:
                break
            }
            AppLog.info(LogTag.auth("claude"), "no access token, not logged in")
            return await unauthenticatedLocalUsageSnapshot()
        }

        // Per-source diagnostics at info level (token-free: source kind + expired boolean) so a
        // "token expired" report is diagnosable from a default log without a debug build.
        let sources = candidates.map { $0.diagnosticsLabel(now: now()) }.joined(separator: ", ")
        AppLog.info(LogTag.plugin("claude"), "refresh start (\(candidates.count) source\(candidates.count == 1 ? "" : "s"): \(sources))")
        let start = Date()
        // Probe each credential source in keychain-before-file order. An auth-expiry failure on one source (a
        // stale/locked-out token that an external `claude` re-login replaced in another source) falls
        // through to the next rather than failing the whole refresh; any non-auth error (rate limit,
        // request/transport failure) surfaces immediately so a real outage is never masked as a retry.
        var lastFallbackError: ClaudeAuthError?
        for state in candidates {
            // The environment token cannot read subscription usage. If a CLI login was rejected, try
            // Desktop before this spend-only fallback can turn the refresh into a false success.
            if !forceDesktopFallback,
               lastFallbackError != nil,
               credentialLoad.desktopStatus == .notChecked,
               authStore.liveUsageAvailability(state) == .inferenceOnlyToken
            {
                return await refresh(forceDesktopFallback: true, previousFallbackError: lastFallbackError)
            }
            do {
                let snapshot = try await probe(state: state, fallbackWarning: desktopFallbackWarning)
                AppLog.info(LogTag.plugin("claude"), "refresh end (\(Int(Date().timeIntervalSince(start) * 1000))ms)")
                return snapshot
            } catch let error as ClaudeAuthError where error.allowsAuthFallback {
                AppLog.warn(LogTag.auth("claude"), "\(state.source.label) failed (\(error)); falling back to next source if any")
                lastFallbackError = error
                continue
            } catch {
                return ProviderSnapshot.error(provider: provider, error: error)
            }
        }
        if !forceDesktopFallback,
           lastFallbackError != nil,
           credentialLoad.desktopStatus == .notChecked
        {
            AppLog.info(LogTag.auth("claude"), "stored Claude login failed; trying Claude Desktop")
            return await refresh(forceDesktopFallback: true, previousFallbackError: lastFallbackError)
        }
        return await failureSnapshot(
            lastFallbackError ?? ClaudeAuthError.notLoggedIn,
            renewalState: candidates.first
        )
    }

    private func probe(
        state: ClaudeCredentialState,
        fallbackWarning: (message: String, isConnectPrompt: Bool)?
    ) async throws -> ProviderSnapshot {
        var mapped = ClaudeMappedUsage(
            plan: ClaudeUsageMapper.formatPlan(
                subscriptionType: state.displayOAuth.subscriptionType,
                rateLimitTier: state.displayOAuth.rateLimitTier
            ),
            lines: []
        )

        var warning: String?
        var loginRequired: Bool?
        // Everything below is a "fix this, then refresh" notice; only the rate-limited fetch overrides it.
        var warningAction = ProviderSnapshot.WarningAction.refresh
        switch authStore.liveUsageAvailability(state) {
        case .available:
            mapped = try await fetchLiveUsage(state: state)
            // A rate-limited fetch rides its "Updates blocked by Anthropic" notice on the mapped usage so
            // it reaches the header triangle even when the badge/note lines aren't in the user's layout.
            warning = mapped.warning
            warningAction = mapped.warningAction
            loginRequired = mapped.requiresLogin ? true : (warningAction == .wait ? nil : false)
        case .missingProfileScope:
            // The login authenticates for inference but lacks the `user:profile` scope the usage endpoint
            // needs (typically a `claude setup-token` token). Don't leave the session/weekly bars silently
            // blank — log it for diagnosis and surface a provider header warning (the amber triangle, like
            // Z.ai's "no coding plan" notice) telling the user a re-login restores them. The local-log
            // spend tiles below are unaffected and still load.
            AppLog.warn(LogTag.plugin("claude"), "live usage unavailable: credential lacks the user:profile scope (inference-only token); re-login with `claude` to restore session/weekly limits")
            warning = ClaudeUsageMapper.missingProfileScopeWarning
            loginRequired = true
        case .inferenceOnlyToken:
            // An explicit CLAUDE_CODE_OAUTH_TOKEN is inference-only by design; nothing to fetch and nothing
            // to nag about — the spend tiles still load below.
            break
        }
        var warningIsConnectPrompt = false
        if let fallbackWarning {
            // The Desktop-login notice: the user renews (or connects) it, then refreshes —
            // actionable. A deferred Desktop read stays the neutral connect prompt here too.
            warning = fallbackWarning.message
            warningAction = .refresh
            warningIsConnectPrompt = fallbackWarning.isConnectPrompt
            if mapped.lines.isEmpty { loginRequired = true }
        }
        var snapshot = await localUsageSnapshot(
            mapped: mapped,
            warning: warning,
            warningAction: warningAction,
            warningIsConnectPrompt: warningIsConnectPrompt,
            loginRequired: loginRequired
        )
        // The state file's account, which a live fetch has checked the token against.
        snapshot.quotaAccountKey = TeamQuotaAccount.claude(state.expectedAccount)
        return snapshot
    }

    /// Fetch live usage with the token exactly as Claude stored it. An expired token gets ONE
    /// guarded renewal attempt (see `ClaudeTokenRenewal`: reactive-only, write-back-verified,
    /// single-chain) — the discipline that keeps a second rotator from tripping the server's reuse
    /// detection. When renewal declines or fails, GodUsage reports that a `claude` login is needed,
    /// exactly as before.
    private func fetchLiveUsage(
        state: ClaudeCredentialState,
        allowRenewal: Bool = true,
        liveRead decided: ClaudeLiveRead? = nil
    ) async throws -> ClaudeMappedUsage {
        activateLiveUsageCache(for: state.oauth)

        // A token already known to belong to another account never serves cached bars either.
        if let expected = state.expectedAccount,
           case .mismatch(let tokenAccount)? = accountVerifier.cachedOutcome(
               fingerprint: Self.credentialFingerprint(state.oauth), expected: expected
           )
        {
            return ClaudeUsageMapper.accountMismatchUsage(tokenAccount: tokenAccount)
        }

        // The local cooldown and 15-minute floor, then the team usage sync, decide whether to read live
        // (see `ClaudeProvider+UsageSync.swift`). A renewed token's second pass keeps the first decision.
        let liveRead: ClaudeLiveRead
        if let decided {
            liveRead = decided
        } else {
            switch await decideLiveRead(state: state) {
            case .serve(let usage): return usage
            case .read(let read): liveRead = read
            }
        }
        do {
            let usage = try await readLiveUsage(state: state, allowRenewal: allowRenewal, liveRead: liveRead)
            await settleUnfinishedSync(liveRead)
            return usage
        } catch {
            await settleUnfinishedSync(liveRead)
            throw error
        }
    }

    private func readLiveUsage(
        state: ClaudeCredentialState,
        allowRenewal: Bool,
        liveRead: ClaudeLiveRead
    ) async throws -> ClaudeMappedUsage {
        // An expired stamp means the call below is doomed. Renew it first when the guards allow;
        // otherwise surface the renewal notice as before.
        if authStore.isExpired(state.oauth) {
            guard allowRenewal, let renewed = await renewToken(for: state) else {
                AppLog.info(LogTag.auth("claude"), "\(state.source.label) token expired; renewal deferred to Claude")
                throw renewalError(for: state)
            }
            var renewedState = state
            renewedState.oauth = renewed
            carryResetGrantsCheck(from: state.oauth, to: renewed)
            return try await fetchLiveUsage(state: renewedState, allowRenewal: false, liveRead: liveRead)
        }

        // The token must belong to the account this card is named after (the state file's), or its
        // usage would be published under the wrong name. See `ClaudeAccountVerifier`.
        if let expected = state.expectedAccount {
            let outcome = await accountVerifier.verify(
                accessToken: state.oauth.accessToken ?? "",
                fingerprint: Self.credentialFingerprint(state.oauth),
                expected: expected,
                profileURL: try authStore.profileEndpoint()
            )
            if case .mismatch(let tokenAccount) = outcome {
                return ClaudeUsageMapper.accountMismatchUsage(tokenAccount: tokenAccount)
            }
        }

        let usageURL = try authStore.usageEndpoint()
        let claimEpoch = resetClaimEpoch
        let response: HTTPResponse
        do {
            response = try await usageClient.fetchUsage(
                accessToken: state.oauth.accessToken ?? "",
                usageURL: usageURL
            )
        } catch {
            throw ClaudeUsageError.connectionFailed
        }

        if ProviderAuthRetry.isAuthFailure(response) {
            AppLog.warn(LogTag.auth("claude"), "\(state.source.label) unauthorized (\(response.statusCode)); renewal belongs to Claude")
            throw renewalError(for: state)
        }

        // On a 429, start a cooldown (respecting Retry-After; the account-wide block when synced) and
        // serve the last-good usage rather than a bare badge.
        if response.statusCode == 429 {
            let retryAfterSeconds = ClaudeUsageMapper.parseRetryAfterSeconds(response, now: now())
            consecutiveRateLimits += 1
            let sharedBlock = await reportRateLimited(liveRead, retryAfterSeconds: retryAfterSeconds)
            let until = sharedBlock ?? now().addingTimeInterval(
                ClaudeUsagePacing.cooldown(retryAfterSeconds: retryAfterSeconds, consecutive: consecutiveRateLimits)
            )
            rateLimitedUntil = until
            persistPacingState()
            let wait = until.timeIntervalSince(now())
            AppLog.warn(
                LogTag.plugin("claude"),
                "usage 429 #\(consecutiveRateLimits) in a row, waiting \(Int(wait))s\(sharedBlock == nil ? "" : " (team-wide block)") "
                    + "(serving \(lastGoodUsage == nil ? "badge" : "last-good usage")); "
                    + ClaudeUsageMapper.rateLimitDiagnostics(response, retryAfterSeconds: retryAfterSeconds)
            )
            return rateLimitedSnapshot(credentials: state.displayOAuth, retryAfterSeconds: Int(wait.rounded(.up)))
        }

        let reading = try ClaudeUsageMapper.usageReading(response)
        var mapped = ClaudeUsageMapper.mappedUsage(reading, credentials: state.displayOAuth)
        let grants = await resetGrantsLine(
            credentials: state.oauth, usageURL: usageURL, serverAsks: liveRead.ticket?.checkGrants
        )
        if let line = grants.line {
            mapped.lines.append(line)
        }
        // A claim that landed during this fetch makes these pre-claim meters; don't cache (or share) them
        // over the post-claim refresh's.
        if resetClaimEpoch == claimEpoch {
            lastGoodUsage = mapped
            lastGoodUsageAt = now()
            rateLimitedUntil = nil
            consecutiveRateLimits = 0
            await reportReading(liveRead, reading: reading, grants: grants)
        }
        // Also saves a reset-grants check made above.
        persistPacingState()
        return mapped
    }
}
