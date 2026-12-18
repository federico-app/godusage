import Foundation
import Observation

/// Composition root: owns the (constant) registry and the (mutable) stores, injected
/// into the SwiftUI environment.
@MainActor
@Observable
final class AppContainer {
    let registry: WidgetRegistry
    let layout: LayoutStore
    let dataStore: WidgetDataStore
    /// This Mac's durable device id, which keys its Teams usage upload.
    let deviceIdentity: DeviceIdentityStore
    /// Opt-in teams: Sign in with Apple, invites, leaderboards, and this Mac's usage upload.
    let teams: TeamsStore
    /// Reactions, challenges, champions, and the end-of-month projection.
    let teamsSocial: TeamsSocialStore
    let teamPlans: TeamPlansStore
    /// Linking the iPhone app to the teams account by QR code.
    let devicePairing: DevicePairingStore
    /// Which provider to use right now: the dashboard's suggestion banner and its notification.
    let usageAdvice: UsageAdviceStore
    /// Single source of truth for which providers the user has turned off. Both stores consult it (via
    /// injected closures) and the Customize provider list drives it.
    let enablement: ProviderEnablementStore
    /// Providers that need a user-supplied API key (currently OpenRouter and Z.ai), conforming to
    /// `APIKeyManaging`. Each matching Customize provider detail shows an API Key section and writes
    /// changes through the capability. Empty when no installed provider needs a user key.
    let apiKeyProviders: [any APIKeyManaging]
    /// Preferences shared by the pace and reset-credit notification evaluators and Settings.
    let notificationSettings: NotificationSettingsStore
    /// Source of truth for the popover's transparency: the persisted Increase Transparency toggle, the
    /// ephemeral secret-code easter-egg state, and the system accessibility flags it yields to. Read by both
    /// the SwiftUI surface and the AppKit panel (`StatusItemController`).
    let transparency: PopoverTransparencyStore
    /// Shared wall clock for the popover's time-relative text (footer countdown, row reset dates).
    /// Started/stopped from the panel show/hide chokepoints; see `DashboardClock` for why this
    /// replaces per-view `TimelineView`s.
    let clock = DashboardClock()
    /// The menu bar's screen-share privacy mode: the persisted Hide From Screen Share toggle
    /// plus the live capture signal. Read by `StatusItemImageUpdater` to swap the strip for the
    /// wordmark while the screen is shared or recorded.
    let privacy: MenuBarPrivacyStore
    /// One-time onboarding state (the first-run Customize hint card). Only ever marked pending by
    /// `FirstRunSeeder` on a fresh install, so existing installs never see the card.
    let onboarding: OnboardingStore
    /// The Launch at Login switch, shared by Settings → General and the dashboard's setup card.
    let launchAtLogin = LaunchAtLoginSetting()
    /// Exact-card router for rate-limit reset claims (Codex reset credits and Claude reset grants,
    /// the app's only provider-API writes). Every service shares its own card runtime's credentials
    /// and HTTP client.
    let resetClaims: ResetClaimRouter
    /// The account registry the launch pass reconciled. The UI observes it live: a rename
    /// (`customLabel`) re-titles the card everywhere without a relaunch.
    let accounts: ProviderAccountsStore
    /// The provider runtimes, kept so on-demand credential detection (the Customize "Reset All" reseed)
    /// can re-probe `hasLocalCredentials()` the same way first-run seeding does.
    private let providers: [ProviderRuntime]
    /// Read-only usage API on 127.0.0.1:6736 for other local apps (silently off when the port is taken).
    private let localAPI: LocalUsageServer
    // A `let` of a `Sendable` `Task` is implicitly nonisolated, so the nonisolated `deinit` can cancel it.
    private let refreshTask: Task<Void, Never>
    private let resetNotificationTask: Task<Void, Never>
    /// The fresh-install credential-detection pass (see `FirstRunSeeder`); `nil` on every later launch.
    private let seedTask: Task<Void, Never>?
    /// The new-provider credential-detection pass (see `NewProviderSeeder`); `nil` unless this launch is
    /// the first with a provider the install has never seen.
    private let newProviderTask: Task<Void, Never>?
    /// Persists a fresh `ShellEnvironmentSnapshot` once the login-shell capture completes, so the next
    /// launch can read shell-exported facts (provider home overrides) even when its own capture is slow.
    private let shellEnvironmentSnapshotTask: Task<Void, Never>
    /// `shouldSeedFirstRun` includes a resumable marker captured before `SettingsMigrator.migrate()`.
    /// See `AppDelegate`.
    init(shouldSeedFirstRun: Bool = false) async {
        // Capture the user's login-shell environment off-main so provider keys exported in a shell
        // profile (e.g. OPENROUTER_API_KEY) resolve in a Finder/Dock-launched build, not only when
        // run from a terminal. Account assembly needs identity-relevant home overrides on a genuine
        // first launch, so suspend the main actor until the bounded capture finishes. Later launches
        // already have pinned identity facts and can keep warming the live environment in parallel.
        if ShellEnvironmentSnapshotStore.launchSnapshot == nil {
            _ = await LoginShellEnvironment.shared.ensureCapturedAsync()
        } else {
            LoginShellEnvironment.shared.prewarm()
        }
        // Once the capture lands, persist its identity-relevant facts so the NEXT launch has them
        // even if that launch's own capture is slow (see `ShellEnvironmentSnapshot`).
        self.shellEnvironmentSnapshotTask = ShellEnvironmentSnapshotStore(defaults: .standard).startRefreshTask()
        // The launch account pass: which account is signed in at each family's default home, plus
        // the config-dir scan for extra Claude logins. Feeds the snapshot cache's account stamp,
        // reconciles the account registry, and hands the catalog its extra-card build plan.
        let accounts = ProviderAccountsStore()
        let accountAssembly = await ProviderAccountAssembly.make(accountsStore: accounts, waitsForLoginShell: true)
        self.accounts = accounts
        // Claude cards share usage readings with teammates on the same account through the teams
        // backend; bound to the Teams session once `TeamsStore` exists below.
        let claudeUsageSync = ClaudeUsageSyncCoordinator()
        let providers = ProviderCatalog.make(
            claudeCards: accountAssembly.claudeCards,
            claudeDefaultDisplayName: accountAssembly.claudeDefaultDisplayName,
            defaultClaudeExtraLogRoots: accountAssembly.defaultClaudeExtraLogRoots,
            codexCards: accountAssembly.codexCards,
            codexIdentityCache: accountAssembly.codexIdentityCache,
            claudeUsageSharing: claudeUsageSync
        )
        let registry = WidgetRegistry.from(providers)
        let apiKeyProviders = providers.compactMap { $0 as? any APIKeyManaging }
        let enablement = ProviderEnablementStore()
        let notificationSettings = NotificationSettingsStore()
        let layout = LayoutStore(
            registry: registry,
            isProviderEnabled: { [enablement] in enablement.isEnabled($0) }
        )
        let dataStore = WidgetDataStore(
            registry: registry,
            providers: providers,
            isProviderEnabled: { [enablement] in enablement.isEnabled($0) },
            orderedDescriptors: { [layout] in layout.visiblePlaced.compactMap { layout.descriptor(for: $0) } },
            notificationSettings: { notificationSettings },
            providerIdentityKeys: accountAssembly.identityKeysByCard,
            providersRejectingAccountStampedCache: accountAssembly.cardsRejectingAccountStampedCache,
            resolveDisplayName: { [accounts] in accounts.resolvedDisplayName(cardID: $0) }
        )
        let codexProviderIDs = Set(providers.compactMap { ($0 as? CodexProvider)?.provider.id })
        dataStore.configureInteractiveRefreshPreparation(for: codexProviderIDs) {
            accountAssembly.startCodexIdentityBindingTask()
        }
        let deviceIdentity = DeviceIdentityStore()
        let teams = TeamsStore(
            // Each card carries its account's identity label from the account registry (the same one
            // Settings shows), so the upload can name each Claude account (`TeamUsageUpload.make`).
            historySources: { [weak dataStore, accounts] in
                (dataStore?.localTeamHistorySources() ?? []).map { source in
                    var source = source
                    source.accountLabel = accounts.record(backingCardID: source.cardID)?.label?.nilIfEmpty
                    return source
                }
            },
            deviceID: { [weak deviceIdentity] in deviceIdentity?.durableDeviceID },
            notificationSettings: { (notificationSettings.teamOvertakes, notificationSettings.teamWeeklyRecap) },
            postNotification: { id, title, subtitle, body in
                await AppNotifications.shared.post(idPrefix: id, title: title, subtitle: subtitle, body: body)
            }
        )
        claudeUsageSync.bind(
            token: { [weak teams] in teams?.sessionToken },
            deviceID: { [weak deviceIdentity] in deviceIdentity?.durableDeviceID }
        )
        dataStore.addLocalStateObserver { [weak teams] in teams?.scheduleUpload() }
        // The team's zone moved the app's days (`AppTimeZone`): recount them and share them whole, since
        // every day key shifted.
        let recountDays: @MainActor () -> Void = { [weak dataStore, weak teams] in
            Task { @MainActor in
                await dataStore?.refreshAll(force: true)
                teams?.scheduleUpload(force: true)
            }
        }
        teams.onTimeZoneChange = recountDays
        // Following the Mac's zone (no team) means re-reading it when the Mac's zone changes.
        NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                if AppTimeZone.apply() { recountDays() }
            }
        }
        let teamsSocial = TeamsSocialStore(
            teams: teams,
            challengeAlertsEnabled: { notificationSettings.teamChallenges },
            reactionAlertsEnabled: { notificationSettings.teamReactions },
            postNotification: { id, title, subtitle, body in
                await AppNotifications.shared.post(idPrefix: id, title: title, subtitle: subtitle, body: body)
            }
        )
        // Re-enabling a provider should fetch it promptly, so clear any leftover failure backoff before
        // the enablement wake refreshes. `weak` breaks the cycle (dataStore already captures enablement).
        enablement.onProviderEnabled = { [weak dataStore] id in dataStore?.clearFailureBackoff(for: id) }
        enablement.onChange = { [weak dataStore, weak teams] in
            dataStore?.providerEnablementDidChange()
            teams?.scheduleUpload(force: true)
        }
        // Fresh installs start minimal: seed the enabled-provider list (Claude/Codex/Cursor right away,
        // then the detected set once the local credential probe finishes). No-op on every later launch.
        let onboarding = OnboardingStore()
        self.seedTask = FirstRunSeeder.seedIfNeeded(
            isFreshInstall: shouldSeedFirstRun,
            providers: providers,
            enablement: enablement,
            onboarding: onboarding
        )
        if shouldSeedFirstRun {
            SettingsMigrator.completeFirstRunSeed()
        }
        // Providers added by an update get the same credential detection on their first launch — enabled
        // only when the user actually has the tool. Runs every launch; a no-op unless the registry has a
        // provider this install has never seen (fresh installs were just baselined by FirstRunSeeder).
        self.newProviderTask = NewProviderSeeder.reconcileIfNeeded(
            providers: providers,
            enablement: enablement
        )
        self.providers = providers
        self.onboarding = onboarding
        self.registry = registry
        self.enablement = enablement
        self.apiKeyProviders = apiKeyProviders
        self.notificationSettings = notificationSettings
        self.layout = layout
        self.dataStore = dataStore
        self.deviceIdentity = deviceIdentity
        self.teams = teams
        self.teamsSocial = teamsSocial
        let teamPlans = TeamPlansStore(
            teams: teams,
            changeAlertsEnabled: { notificationSettings.teamPlanChanges },
            paceAlertAllowed: { notificationSettings.allows($0) },
            postNotification: { id, title, subtitle, body in
                await AppNotifications.shared.post(idPrefix: id, title: title, subtitle: subtitle, body: body)
            }
        )
        self.teamPlans = teamPlans
        self.devicePairing = DevicePairingStore(teams: teams)
        let usageAdvice = UsageAdviceStore(
            registry: registry, dataStore: dataStore,
            isEnabled: { [enablement] in enablement.isEnabled($0) },
            // The banner names an account by its short label ("Claude (Appload)"), like the card header.
            displayName: { [accounts] id in
                accounts.resolvedDisplayParts(cardID: id)?.inline ?? registry.provider(id: id)?.displayName ?? id
            },
            teams: teams, plans: teamPlans, settings: notificationSettings
        )
        self.usageAdvice = usageAdvice

        // One claim service per Codex and Claude card. Each shares that card's credential loading and
        // HTTP client, and refreshes that exact card after a claim so the meters and reset count
        // reconcile before the popover shows its result (see `ResetClaimRefresh`).
        var resetClaimServices: [String: any ResetClaimService] = [:]
        for codex in providers.compactMap({ $0 as? CodexProvider }) {
            let providerID = codex.provider.id
            resetClaimServices[providerID] = CodexResetClaimService(
                authStore: codex.authStore,
                usageClient: codex.usageClient,
                refreshAfterClaim: { [weak dataStore] in
                    await ResetClaimRefresh.run(dataStore: dataStore, providerID: providerID, tag: "codex")
                }
            )
        }
        for claude in providers.compactMap({ $0 as? ClaudeProvider }) {
            let providerID = claude.provider.id
            resetClaimServices[providerID] = ClaudeResetClaimService(
                provider: claude,
                refreshAfterClaim: { [weak dataStore] in
                    await ResetClaimRefresh.run(dataStore: dataStore, providerID: providerID, tag: "claude")
                },
                recordClaim: { at, cleared in
                    ResetClaimLedger.record(RecordedResetClaim(cardID: providerID, at: at, cleared: cleared), defaults: .standard, now: at)
                }
            )
        }
        self.resetClaims = ResetClaimRouter(servicesByProviderID: resetClaimServices)

        self.transparency = PopoverTransparencyStore()
        self.privacy = MenuBarPrivacyStore()
        self.localAPI = LocalUsageServer(state: { [layout, enablement, dataStore, accounts, teams, teamPlans] in
            let now = Date()
            return LocalUsageAPI.State(
                enabledOrderedIDs: layout.orderedProviderIDs().filter { enablement.isEnabled($0) },
                knownIDs: Set(registry.providers.map(\.id)),
                snapshots: dataStore.snapshots,
                limitDescriptors: registry.limitDescriptorsByProvider,
                errors: dataStore.providerErrors,
                generatedAt: now,
                team: LocalTeamAPI.status(teams: teams, plans: teamPlans, now: now)
            )
            // API output is human-read too: resolve card titles at respond time so renames show,
            // exactly like every UI surface.
            .resolvingDisplayNames(accounts.resolvedDisplayNamesByCardID)
        }, teamRequested: { [teams, teamPlans] in
            // `GET /v1/team` works with the menu bar setting off: the first request in a while loads
            // today's board and the plans now; after that they reload after each upload.
            guard teams.noteLocalAPIStandingRequest() else { return }
            Task { @MainActor in
                await teams.loadTodayStanding()
                await teamPlans.reloadForLivePace()
            }
        })
        self.refreshTask = Self.startPeriodicRefresh(dataStore: dataStore, usageAdvice: usageAdvice)
        self.resetNotificationTask = ResetExpiryNotificationMonitor(
            settings: notificationSettings, dataStore: dataStore
        ).start()
        localAPI.start()
        Task { [teams] in await teams.refresh() }
        // Become the notification-center delegate so banners show while frontmost — a menu-bar accessory
        // effectively always is. Notification authorization is requested the first time a trigger is
        // turned on in Settings, not at launch — triggers default off. No-op under tests.
        AppNotifications.shared.registerAsDelegate()
    }

    deinit {
        refreshTask.cancel()
        resetNotificationTask.cancel()
        seedTask?.cancel()
        newProviderTask?.cancel()
        shellEnvironmentSnapshotTask.cancel()
    }

    /// The name a card renders under right now — the app-side face of the one resolver
    /// (`ProviderAccountsStore.resolvedDisplayName`). Live: a rename in the account registry
    /// re-titles the card everywhere without a relaunch. Non-account providers (no record) keep
    /// their static display name; `Provider.displayName` itself only ever carries the derived
    /// default, so the fallback can never be a stale rename.
    func displayName(for provider: Provider) -> String {
        accounts.resolvedDisplayName(cardID: provider.id) ?? provider.displayName
    }

    /// The dashboard's split card name: the provider, then the account's short label ("Claude" +
    /// "Appload"), with the full label for the tooltip. See `ProviderAccountsStore.resolvedDisplayParts`.
    func displayParts(for provider: Provider) -> AccountDisplayName {
        accounts.resolvedDisplayParts(cardID: provider.id) ?? AccountDisplayName(name: provider.displayName)
    }

    /// Whether the card has an account record a rename can attach to (accounts-model families only,
    /// and only once the account's identity has been observed at least once).
    func canRename(_ providerID: String) -> Bool {
        accounts.record(backingCardID: providerID) != nil
    }

    /// Re-runs first-launch credential detection on demand — the enablement half of the Customize
    /// "Reset All" action (`LayoutStore.resetToDefault` handles metrics, order, pins, and expansion).
    /// Delegates to `FirstRunSeeder.reseed`; returns its detection task so callers can await it.
    @discardableResult
    func reseedEnabledProviders() -> Task<Void, Never> {
        FirstRunSeeder.reseed(providers: providers, enablement: enablement)
    }

    /// Drives live updates: refresh on launch, then again every refresh interval. Each pass honors the
    /// cache, so it only hits the network once a snapshot has actually expired. `@Observable` propagates
    /// the resulting snapshot changes to the menu-bar label and any open widgets, so the UI refreshes on
    /// its own instead of only when the popover opens.
    ///
    /// Between passes the loop sleeps via `RefreshWakeSignal`, which wakes it early when the user
    /// enables/disables a provider so a newly-enabled provider is fetched promptly instead of waiting out
    /// the full interval. The signal subscribes BEFORE the first pass and buffers, so an enablement change
    /// landing while a pass is still running (first-run credential detection, `NewProviderSeeder`, the
    /// Customize "Reset All" reseed — all of which typically finish faster than the network fetches) is
    /// never lost. Each pass still honors the cache (and the per-provider failure backoff), so an early
    /// wake only hits the network for a provider whose snapshot has actually expired.
    ///
    /// The wake is deliberately scoped to `ProviderEnablementStore.didChangeNotification` — NOT the
    /// firehose `UserDefaults.didChangeNotification`, which fires for the app's own snapshot-cache writes,
    /// Sparkle's update bookkeeping, and unrelated global-domain changes from other processes. Waking on
    /// that, with no minimum interval before re-refreshing, collapsed the fixed 5-minute cadence into a
    /// refresh storm.
    private static func startPeriodicRefresh(dataStore: WidgetDataStore, usageAdvice: UsageAdviceStore) -> Task<Void, Never> {
        Task {
            let wakeSignal = RefreshWakeSignal()
            while !Task.isCancelled {
                await dataStore.refreshAll()
                // Re-evaluate quota pace milestones every tick — after the refresh so it sees fresh data,
                // and on every loop (not just on a fetch) so pace worsening from elapsed time alone still
                // alerts even with the popover closed.
                await dataStore.evaluateNotifications()
                await usageAdvice.evaluate()
                await wakeSignal.waitForWake(timeout: RefreshSetting.interval)
            }
        }
    }
}
