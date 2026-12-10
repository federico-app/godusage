import Foundation

/// Which Claude accounts a member's Claude spend came from, for the member detail.
extension MemberDetailFormat {
    /// What the member detail shows about the member's Claude accounts in the range.
    enum ClaudeAccounts: Equatable {
        /// No labeled account with usage (an older teammate app, or no label): nothing.
        case none
        /// One account: a caption under the tiles, "Claude from dev@example.com (Org)".
        case single(label: String)
        /// Two or more: a "CLAUDE ACCOUNTS" list, largest first.
        case list([Share])
    }

    /// The member's labeled Claude accounts with usage, by label (the same account on two Macs counts
    /// once), as one caption or a list of shares.
    static func claudeAccounts(_ accounts: [TeamStats.AccountTotals], metric: TeamMetric) -> ClaudeAccounts {
        var order: [String] = []
        var totals: [String: UsageTotals] = [:]
        for account in accounts where account.provider == "claude" {
            guard let label = account.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { continue }
            if totals[label] == nil { order.append(label) }
            let sum = totals[label] ?? UsageTotals(tokens: 0, costUSD: 0)
            totals[label] = UsageTotals(tokens: sum.tokens + account.tokens, costUSD: sum.costUSD + account.costUSD)
        }
        let items = order.map { label in
            Share(id: "claude-account/\(label)", title: label, provider: "claude", totals: totals[label]!, fraction: 0)
        }
        let shares = self.shares(items, metric: metric, limit: .max)
        switch shares.count {
        case 0: return .none
        case 1: return .single(label: shares[0].title)
        default: return .list(shares)
        }
    }

    /// "Claude from dev@example.com (Org)": the one account a member's Claude spend came from.
    static func singleClaudeAccountText(_ label: String) -> String {
        String(localized: "Claude from \(label)", comment: "Member detail: the one Claude account a teammate used; the value is an email with the organization in parentheses")
    }
}
