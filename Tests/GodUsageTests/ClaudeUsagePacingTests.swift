import XCTest
@testable import GodUsage

/// Regression for accounts shared by several people: each GodUsage polled `/api/oauth/usage` every 5
/// minutes, and the hourly retries after `Retry-After: 3600` kept the account blocked for hours.
@MainActor
final class ClaudeUsagePacingTests: XCTestCase {
    private let t0 = GodUsageISO8601.date(from: "2026-11-30T09:00:00.000Z")!
    private let usageBody = Data(#"{"five_hour":{"utilization":25,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)

    func testCooldownHonorsRetryAfterFirstThenStretchesToTwice() {
        XCTAssertEqual(ClaudeUsagePacing.cooldown(retryAfterSeconds: 3600, consecutive: 1), 3600)
        XCTAssertEqual(ClaudeUsagePacing.cooldown(retryAfterSeconds: 3600, consecutive: 2), 5400)
        XCTAssertEqual(ClaudeUsagePacing.cooldown(retryAfterSeconds: 3600, consecutive: 3), 7200)
        XCTAssertEqual(ClaudeUsagePacing.cooldown(retryAfterSeconds: 3600, consecutive: 9), 7200)
        XCTAssertEqual(ClaudeUsagePacing.cooldown(retryAfterSeconds: nil, consecutive: 1), 5 * 60)
    }

    func testAutomaticRefreshReadsUsageAtMostEveryFifteenMinutes() async {
        let clock = PacingClock(t0)
        let (provider, http) = makeProvider(clock: clock) { _ in .ok }

        _ = await provider.refresh()
        clock.set(t0.addingTimeInterval(5 * 60))
        let held = await provider.refresh()
        clock.set(t0.addingTimeInterval(10 * 60))
        _ = await provider.refresh()

        XCTAssertEqual(usageCalls(http), 1, "the 5- and 10-minute ticks serve the last bars")
        XCTAssertNotNil(held.line(label: "Session"))
        XCTAssertNil(held.warning, "fresh cached bars carry no notice")

        clock.set(t0.addingTimeInterval(15 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(usageCalls(http), 2, "the third tick reads live again")
    }

    func testCachedBarsKeepTheTimeTheyWereRead() async {
        let clock = PacingClock(t0)
        let (provider, http) = makeProvider(clock: clock) { _ in .ok }

        let live = await provider.refresh()
        XCTAssertEqual(live.quotaReadAt, t0)
        clock.set(t0.addingTimeInterval(10 * 60))
        let held = await provider.refresh()

        XCTAssertEqual(usageCalls(http), 1)
        XCTAssertEqual(held.refreshedAt, t0.addingTimeInterval(10 * 60), "the local tiles are fresh")
        XCTAssertEqual(held.quotaReadAt, t0, "the re-served meters keep the time of the live read")
    }

    func testAPassAfterACachedWindowResetReadsLive() async {
        let clock = PacingClock(t0)
        // The session window resets 3 minutes after the first read.
        let body = Data(#"{"five_hour":{"utilization":100,"resets_at":"2026-11-30T09:03:00.000Z"}}"#.utf8)
        let (provider, http) = makeProvider(clock: clock, body: body) { _ in .ok }

        _ = await provider.refresh()
        clock.set(t0.addingTimeInterval(5 * 60))
        _ = await provider.refresh()

        XCTAssertEqual(usageCalls(http), 2, "the cached session reset, so its 100% no longer holds")
    }

    func testRefreshClickReadsLiveInsideTheFloor() async {
        let clock = PacingClock(t0)
        let (provider, http) = makeProvider(clock: clock) { _ in .ok }

        _ = await provider.refresh()
        clock.set(t0.addingTimeInterval(60))
        _ = await ProviderRefreshContext.$isManual.withValue(true) { await provider.refresh() }

        XCTAssertEqual(usageCalls(http), 2)
    }

    func testRepeated429sStretchTheCooldownAndASuccessResetsIt() async {
        let clock = PacingClock(t0)
        let script = PacingScript([.ok, .limited, .limited, .limited, .limited, .ok, .limited])
        let (provider, http) = makeProvider(clock: clock) { _ in script.next() }

        _ = await provider.refresh()
        var at = t0.addingTimeInterval(15 * 60)

        // Each 429 waits Retry-After (600s) times 1, 1.5, 2, then stays at 2.
        for expected in [600.0, 900, 1200, 1200] {
            clock.set(at)
            let limited = await provider.refresh()
            XCTAssertEqual(limited.warning?.hasPrefix("Updates blocked by Anthropic"), true)
            let calls = usageCalls(http)

            clock.set(at.addingTimeInterval(expected - 1))
            _ = await provider.refresh()
            XCTAssertEqual(usageCalls(http), calls, "no call before the \(Int(expected))s cooldown ends")
            at = at.addingTimeInterval(expected)
        }

        clock.set(at)
        let recovered = await provider.refresh()
        XCTAssertNil(recovered.warning)

        clock.set(at.addingTimeInterval(15 * 60))
        _ = await provider.refresh()
        let calls = usageCalls(http)
        clock.set(at.addingTimeInterval(15 * 60 + 600))
        _ = await provider.refresh()
        XCTAssertEqual(usageCalls(http), calls + 1, "after a success the next 429 waits plain Retry-After")
    }

    // MARK: - Fixture

    private func makeProvider(
        clock: PacingClock,
        body: Data? = nil,
        usage: @escaping @Sendable (HTTPRequest) -> PacingReply
    ) -> (ClaudeProvider, RoutingHTTPClient) {
        let body = body ?? usageBody
        let http = RoutingHTTPClient { request in
            guard request.isClaudeUsagePoll else {
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
            switch usage(request) {
            case .ok: return HTTPResponse(statusCode: 200, headers: [:], body: body)
            case .limited: return HTTPResponse(statusCode: 429, headers: ["retry-after": "600"], body: Data())
            }
        }
        let provider = ClaudeProvider(
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
                files: FakeFiles([
                    "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"pro","scopes":["user:profile"]}}"#
                ]),
                keychain: FakeKeychain(),
                now: { clock.now }
            ),
            usageClient: ClaudeUsageClient(httpClient: http),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { clock.now },
            pricing: { TestPricing.bundled }
        )
        return (provider, http)
    }

    private func usageCalls(_ http: RoutingHTTPClient) -> Int {
        http.requests.filter(\.isClaudeUsagePoll).count
    }
}

private enum PacingReply: Sendable { case ok, limited }

/// Hands out scripted replies in order; the last one repeats.
private final class PacingScript: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [PacingReply]
    init(_ replies: [PacingReply]) { self.replies = replies }
    func next() -> PacingReply {
        lock.withLock { replies.count > 1 ? replies.removeFirst() : replies[0] }
    }
}

private final class PacingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func set(_ value: Date) { lock.withLock { self.value = value } }
}
