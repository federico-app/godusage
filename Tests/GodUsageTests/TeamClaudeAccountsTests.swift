import XCTest
@testable import GodUsage

/// Each Claude account goes up on its own with its address, and the member detail shows which
/// accounts a member's Claude spend came from.
final class TeamClaudeAccountsTests: XCTestCase {
    private let day = "2026-12-10"

    private func source(_ cardID: String, cost: Double, label: String? = nil) -> TeamHistorySource {
        TeamHistorySource(
            cardID: cardID,
            scope: .machineLocal,
            history: ProviderUsageHistory(series: DailyUsageSeries(daily: [DailyUsageEntry(date: day, totalTokens: Int(cost), costUSD: cost)])),
            accountLabel: label
        )
    }

    // MARK: - Upload

    func testLabeledClaudeAccountsGoUpOnTheirOwnAndUnlabeledOnesFold() throws {
        let upload = TeamUsageUpload.make(
            sources: [
                source("claude", cost: 11, label: "dev@example.com (Sviluppo)"),
                source("claude@ab12cd34", cost: 30, label: "  me@example.com (Personal)  "),
                source("claude@ffff0000", cost: 2),
                source("codex", cost: 4, label: "codex@example.com"),
            ],
            deviceName: "MacBook",
            dayKeys: [day],
            accountKey: { "key-\($0.cardID)" }
        )

        XCTAssertEqual(upload.providers.map(\.entryKey), ["claude", "claude|key-claude", "claude|key-claude@ab12cd34", "codex"])
        let folded = try XCTUnwrap(upload.providers.first { $0.provider == "claude" && $0.split == nil })
        XCTAssertEqual(folded.days.first?.costUSD, 2)
        XCTAssertNil(folded.label)
        let work = try XCTUnwrap(upload.providers.first { $0.entryKey == "claude|key-claude" })
        XCTAssertEqual(work.split, true)
        XCTAssertEqual(work.label, "dev@example.com (Sviluppo)")
        XCTAssertEqual(work.days.first?.costUSD, 11)
        XCTAssertEqual(upload.providers.first { $0.entryKey == "claude|key-claude@ab12cd34" }?.label, "me@example.com (Personal)")
        // Other providers are unchanged: no split, no label.
        let codex = try XCTUnwrap(upload.providers.first { $0.provider == "codex" })
        XCTAssertNil(codex.split)
        XCTAssertNil(codex.label)
        XCTAssertTrue(upload.excludedAccounts.isEmpty)
    }

    func testAnExcludedLabeledAccountIsASplitThatIsAlsoListedInExclusions() throws {
        let upload = TeamUsageUpload.make(
            sources: [source("claude", cost: 11, label: "dev@example.com (Sviluppo)"), source("claude@ab12cd34", cost: 30, label: "me@example.com")],
            deviceName: "MacBook",
            dayKeys: [day],
            excludedCards: ["work": ["claude@ab12cd34"]],
            accountKey: { "key-\($0.cardID)" }
        )
        XCTAssertEqual(upload.providers.map(\.entryKey), ["claude|key-claude", "claude|key-claude@ab12cd34"])
        XCTAssertEqual(upload.providers.map(\.label), ["dev@example.com (Sviluppo)", "me@example.com"])
        XCTAssertEqual(upload.excludedAccounts, [.init(team: "work", provider: "claude", account: "key-claude@ab12cd34")])
    }

    func testEncodesTheLabelOnlyWhenKnown() throws {
        let upload = TeamUsageUpload.make(
            sources: [source("claude", cost: 1, label: "dev@example.com (Sviluppo)"), source("codex", cost: 1)],
            deviceName: "MacBook", dayKeys: [day], accountKey: { _ in "abc" }
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(upload)) as? [String: Any])
        let providers = try XCTUnwrap(json["providers"] as? [[String: Any]])
        XCTAssertEqual(providers.first?["label"] as? String, "dev@example.com (Sviluppo)")
        XCTAssertEqual(providers.first?["split"] as? Bool, true)
        XCTAssertEqual(providers.first?["account"] as? String, "abc")
        XCTAssertNil(providers.last?["label"])
    }

    func testPartialUploadKeepsLabeledEntriesAndAChangedLabelNeedsAFullUpload() throws {
        let previous = TeamUsageUpload.make(
            sources: [source("claude", cost: 11, label: "a@example.com"), source("claude@ab12cd34", cost: 30, label: "b@example.com")],
            deviceName: "MacBook", dayKeys: [day], accountKey: { "key-\($0.cardID)" }
        )
        let current = TeamUsageUpload.make(
            sources: [source("claude", cost: 12, label: "a@example.com"), source("claude@ab12cd34", cost: 30, label: "b@example.com")],
            deviceName: "MacBook", dayKeys: [day], accountKey: { "key-\($0.cardID)" }
        )
        let partial = try XCTUnwrap(TeamUsageUpload.partial(from: previous, to: current))
        XCTAssertEqual(partial.providers.map(\.entryKey), ["claude|key-claude"])
        XCTAssertEqual(partial.providers.first?.label, "a@example.com")
        XCTAssertEqual(partial.providers.first?.days.first?.costUSD, 12)

        let relabeled = TeamUsageUpload.make(
            sources: [source("claude", cost: 11, label: "a@example.com (New Org)"), source("claude@ab12cd34", cost: 30, label: "b@example.com")],
            deviceName: "MacBook", dayKeys: [day], accountKey: { "key-\($0.cardID)" }
        )
        XCTAssertNil(TeamUsageUpload.partial(from: previous, to: relabeled))
        // A card that gains a label stops folding: the folded entry disappears, so a full upload.
        let unlabeled = TeamUsageUpload.make(sources: [source("claude", cost: 11)], deviceName: "MacBook", dayKeys: [day])
        let labeled = TeamUsageUpload.make(sources: [source("claude", cost: 11, label: "a@example.com")], deviceName: "MacBook", dayKeys: [day])
        XCTAssertNil(TeamUsageUpload.partial(from: unlabeled, to: labeled))
    }

    // MARK: - Stats

    func testMemberDecodesWithAndWithoutAccounts() throws {
        let old = #"{"userID":"u1","displayName":"Ada","rank":1,"tokens":10,"costUSD":2,"providers":[]}"#
        XCTAssertNil(try JSONDecoder().decode(TeamStats.Member.self, from: Data(old.utf8)).accounts)

        let new = #"""
        {"userID":"u1","displayName":"Ada","rank":1,"tokens":10,"costUSD":2,"providers":[],
         "accounts":[{"provider":"claude","account":"abc","label":"dev@example.com (Sviluppo)","tokens":7,"costUSD":1.5},
                     {"provider":"claude","account":"def","label":null,"tokens":3,"costUSD":0.5}]}
        """#
        let member = try JSONDecoder().decode(TeamStats.Member.self, from: Data(new.utf8))
        XCTAssertEqual(member.accounts, [
            .init(provider: "claude", account: "abc", label: "dev@example.com (Sviluppo)", tokens: 7, costUSD: 1.5),
            .init(provider: "claude", account: "def", label: nil, tokens: 3, costUSD: 0.5),
        ])
    }

    // MARK: - Member detail

    private func account(_ label: String?, _ cost: Double, provider: String = "claude", key: String = UUID().uuidString) -> TeamStats.AccountTotals {
        TeamStats.AccountTotals(provider: provider, account: key, label: label, tokens: Int(cost * 100), costUSD: cost)
    }

    func testNoLabeledClaudeAccountsShowsNothing() {
        XCTAssertEqual(MemberDetailFormat.claudeAccounts([], metric: .spend), .none)
        XCTAssertEqual(MemberDetailFormat.claudeAccounts([account(nil, 5), account("", 3), account("x@example.com", 4, provider: "codex")], metric: .spend), .none)
        XCTAssertEqual(MemberDetailFormat.claudeAccounts([account("a@example.com", 0)], metric: .spend), .none)
    }

    func testOneAccountIsACaption() {
        let result = MemberDetailFormat.claudeAccounts(
            // The same account from two Macs counts once; an account without usage is left out.
            [account("dev@example.com (Sviluppo)", 3), account("dev@example.com (Sviluppo)", 2), account("me@example.com", 0)],
            metric: .spend
        )
        XCTAssertEqual(result, .single(label: "dev@example.com (Sviluppo)"))
        XCTAssertEqual(MemberDetailFormat.singleClaudeAccountText("dev@example.com (Sviluppo)"), "Claude from dev@example.com (Sviluppo)")
    }

    func testTwoOrMoreAccountsAreAListLargestFirst() throws {
        let result = MemberDetailFormat.claudeAccounts(
            [account("me@example.com", 25), account("dev@example.com (Sviluppo)", 50), account("dev@example.com (Sviluppo)", 25)],
            metric: .spend
        )
        guard case let .list(shares) = result else { return XCTFail("expected a list, got \(result)") }
        XCTAssertEqual(shares.map(\.title), ["dev@example.com (Sviluppo)", "me@example.com"])
        XCTAssertEqual(shares.map(\.fraction), [0.75, 0.25])
        XCTAssertEqual(shares.first?.totals.costUSD, 75)
        XCTAssertEqual(Set(shares.map(\.id)).count, 2)
        XCTAssertEqual(MemberDetailFormat.listTitle("Claude Accounts", range: .today), "CLAUDE ACCOUNTS TODAY")
    }
}
