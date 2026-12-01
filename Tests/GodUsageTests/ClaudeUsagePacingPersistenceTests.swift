import XCTest
@testable import GodUsage

/// Regression: the usage pacing lived only in memory, so every relaunch (Sparkle updates, dev builds)
/// read `/api/oauth/usage` straight away — inside an active `Retry-After: 3600` cooldown and inside the
/// 15-minute floor — drew another 429, and showed a bare badge instead of the last bars. A new provider
/// instance sharing the same pacing store stands in for a relaunch.
@MainActor
final class ClaudeUsagePacingPersistenceTests: XCTestCase {
    private let t0 = GodUsageISO8601.date(from: "2026-11-30T09:00:00.000Z")!
    nonisolated private static let usageBody = #"{"five_hour":{"utilization":25,"resets_at":"2099-01-01T00:00:00.000Z"}}"#
    nonisolated private static let grantsBody = """
    {"cedar_ember":{"eligible":true,"next_grant_id":"later","grants":[{"id":"later","resets_left":1,"ends_at":"2099-01-01T00:00:00Z"}]}}
    """
    private static let loginA = #"{"claudeAiOauth":{"accessToken":"token-a","refreshToken":"refresh-a","subscriptionType":"max","scopes":["user:profile"]}}"#
    private static let loginB = #"{"claudeAiOauth":{"accessToken":"token-b","refreshToken":"refresh-b","subscriptionType":"max","scopes":["user:profile"]}}"#

    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-pacing-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRelaunchDuringCooldownMakesNoCallAndServesLastBars() async {
        let clock = PersistenceClock(t0)
        let script = PersistenceScript([.ok, .limited])
        let (first, firstHTTP) = makeProvider(clock: clock) { script.next() }
        _ = await first.refresh()
        clock.set(t0.addingTimeInterval(15 * 60))
        let limited = await first.refresh()
        XCTAssertEqual(limited.warning?.hasPrefix("Updates blocked by Anthropic"), true)
        XCTAssertEqual(usageCalls(firstHTTP), 2)

        // Relaunch 10 minutes into the hour-long block.
        clock.set(t0.addingTimeInterval(25 * 60))
        let (relaunched, http) = makeProvider(clock: clock) { .ok }
        let snapshot = await relaunched.refresh()

        XCTAssertEqual(usageCalls(http), 0, "no usage call inside a cooldown carried over from the last launch")
        XCTAssertNotNil(snapshot.line(label: "Session"), "the last good bars, not the bare badge")
        XCTAssertEqual(snapshot.warning?.hasPrefix("Updates blocked by Anthropic. Showing values from"), true)
        XCTAssertEqual(snapshot.quotaReadAt, t0)

        // Past the cooldown it reads live again, and the next 429 stretches the wait (1.5×).
        clock.set(t0.addingTimeInterval(15 * 60 + 3600))
        let script2 = PersistenceScript([.limited])
        let (later, laterHTTP) = makeProvider(clock: clock) { script2.next() }
        _ = await later.refresh()
        XCTAssertEqual(usageCalls(laterHTTP), 1)
        clock.set(t0.addingTimeInterval(15 * 60 + 3600 + 5400 - 1))
        let (again, againHTTP) = makeProvider(clock: clock) { .ok }
        _ = await again.refresh()
        XCTAssertEqual(usageCalls(againHTTP), 0, "the second 429 in a row waited 1.5× across the relaunch")
    }

    func testRelaunchInsideTheFloorServesCachedUsage() async {
        let clock = PersistenceClock(t0)
        let (first, _) = makeProvider(clock: clock) { .ok }
        _ = await first.refresh()

        clock.set(t0.addingTimeInterval(5 * 60))
        let (relaunched, http) = makeProvider(clock: clock) { .ok }
        let snapshot = await relaunched.refresh()

        XCTAssertEqual(usageCalls(http), 0)
        XCTAssertNotNil(snapshot.line(label: "Session"))
        XCTAssertNil(snapshot.warning)
        XCTAssertEqual(snapshot.quotaReadAt, t0)

        // A click on refresh still reads live inside the floor.
        _ = await ProviderRefreshContext.$isManual.withValue(true) { await relaunched.refresh() }
        XCTAssertEqual(usageCalls(http), 1)
    }

    func testRelaunchKeepsTheHourlyResetGrantsSchedule() async {
        let clock = PersistenceClock(t0)
        let (first, firstHTTP) = makeProvider(clock: clock) { .ok }
        _ = await first.refresh()
        XCTAssertEqual(grantsCalls(firstHTTP), 1)

        clock.set(t0.addingTimeInterval(20 * 60))
        let (relaunched, http) = makeProvider(clock: clock) { .ok }
        let snapshot = await relaunched.refresh()

        XCTAssertEqual(usageCalls(http), 1, "past the floor the bars are read live")
        XCTAssertEqual(grantsCalls(http), 0, "the reset grants were checked within the hour")
        XCTAssertNotNil(snapshot.line(label: "Rate Limit Resets"), "the held answer is still shown")
        XCTAssertNotNil(relaunched.resetGrantsCheck?.status?.claimableGrantID, "and can still be claimed")
    }

    func testAnotherLoginDoesNotUseTheSavedState() async {
        let clock = PersistenceClock(t0)
        let script = PersistenceScript([.ok, .limited])
        let (first, _) = makeProvider(clock: clock) { script.next() }
        _ = await first.refresh()
        clock.set(t0.addingTimeInterval(15 * 60))
        _ = await first.refresh()

        clock.set(t0.addingTimeInterval(20 * 60))
        let (other, http) = makeProvider(clock: clock, login: Self.loginB) { .ok }
        let snapshot = await other.refresh()

        XCTAssertEqual(usageCalls(http), 1, "another login has its own cooldown")
        XCTAssertEqual(grantsCalls(http), 1, "and its own reset-grants check")
        XCTAssertNil(snapshot.warning)

        // Switching back to the first login does not bring its cleared state back.
        let (back, backHTTP) = makeProvider(clock: clock) { .ok }
        _ = await back.refresh()
        XCTAssertEqual(usageCalls(backHTTP), 1)
    }

    func testEachCardKeepsItsOwnState() async {
        let clock = PersistenceClock(t0)
        let (first, _) = makeProvider(clock: clock) { .ok }
        _ = await first.refresh()

        let (otherCard, http) = makeProvider(clock: clock, cardID: "claude@work") { .ok }
        _ = await otherCard.refresh()
        XCTAssertEqual(usageCalls(http), 1, "an extra account card never reads the default card's file")
    }

    func testResetClaimClearsTheSavedUsage() async {
        let clock = PersistenceClock(t0)
        let (first, _) = makeProvider(clock: clock) { .ok }
        _ = await first.refresh()
        first.forgetGrantsAfterResetClaim()
        first.forgetLiveUsageAfterResetClaim()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(cardID: "claude").path))

        let (relaunched, http) = makeProvider(clock: clock) { .ok }
        _ = await relaunched.refresh()
        XCTAssertEqual(usageCalls(http), 1, "the pre-claim bars were dropped on disk too")
        XCTAssertEqual(grantsCalls(http), 1)
    }

    func testCorruptFileStartsFresh() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: store.fileURL(cardID: "claude"))

        let clock = PersistenceClock(t0)
        let (provider, http) = makeProvider(clock: clock) { .ok }
        let snapshot = await provider.refresh()

        XCTAssertEqual(usageCalls(http), 1)
        XCTAssertNotNil(snapshot.line(label: "Session"))
        XCTAssertNotNil(store.load(cardID: "claude")?.usage?.lines, "the good read replaced the corrupt file")
    }

    // MARK: - Fixture

    private var store: ClaudeUsagePacingStore { ClaudeUsagePacingStore(directory: directory) }

    private func makeProvider(
        clock: PersistenceClock,
        login: String = loginA,
        cardID: String = "claude",
        usage: @escaping @Sendable () -> PersistenceReply
    ) -> (ClaudeProvider, RoutingHTTPClient) {
        let http = RoutingHTTPClient { request in
            if request.isClaudeResetGrantsCheck {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(Self.grantsBody.utf8))
            }
            guard request.isClaudeUsagePoll else { return HTTPResponse(statusCode: 404, headers: [:], body: Data()) }
            switch usage() {
            case .ok: return HTTPResponse(statusCode: 200, headers: [:], body: Data(Self.usageBody.utf8))
            case .limited: return HTTPResponse(statusCode: 429, headers: ["retry-after": "3600"], body: Data())
            }
        }
        let provider = ClaudeProvider(
            provider: ClaudeProvider.makeProvider(id: cardID),
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
                files: FakeFiles(["/tmp/claude/.credentials.json": login]),
                keychain: FakeKeychain(),
                now: { clock.now }
            ),
            usageClient: ClaudeUsageClient(httpClient: http),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { clock.now },
            pricing: { TestPricing.bundled },
            pacingStore: store
        )
        return (provider, http)
    }

    private func usageCalls(_ http: RoutingHTTPClient) -> Int {
        http.requests.filter(\.isClaudeUsagePoll).count
    }

    private func grantsCalls(_ http: RoutingHTTPClient) -> Int {
        http.requests.filter(\.isClaudeResetGrantsCheck).count
    }
}

private enum PersistenceReply: Sendable { case ok, limited }

/// Hands out scripted replies in order; the last one repeats.
private final class PersistenceScript: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [PersistenceReply]
    init(_ replies: [PersistenceReply]) { self.replies = replies }
    func next() -> PersistenceReply {
        lock.withLock { replies.count > 1 ? replies.removeFirst() : replies[0] }
    }
}

private final class PersistenceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func set(_ value: Date) { lock.withLock { self.value = value } }
}
