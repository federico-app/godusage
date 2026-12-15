import SwiftUI

/// "N accounts" next to a plan in This Week's Limit. A click lists each account of the open week: who
/// reads it, how much of its week it used, and when it resets. Plain text from servers before the list.
/// Owners can hide an account from the plan (a member's own login beside the shared one) and show it
/// again; a hidden account stays out of the plan's quota figures, its usage still counts. Each account
/// lists its claimed resets this week, and owners can mark one the Macs inferred from a drop as not a
/// reset (say, after a plan switch no Mac saw), or undo that.
struct TeamPlanAccountsButton: View {
    let teamID: String
    let plan: TeamPlanReport
    let budget: TeamPlanBudget

    @State private var showsAccounts = false

    /// More than one account, one left beside accounts an owner hid (so they can be shown again), or,
    /// for an owner (`canEdit`), an account with a reset the Macs inferred this week (so they can mark it
    /// as not a reset).
    static func isShown(budget: TeamPlanBudget, plan: TeamPlanReport, canEdit: Bool) -> Bool {
        budget.accounts > 1 || !(plan.hiddenAccounts ?? []).isEmpty
            || (canEdit && (budget.perAccount ?? []).contains { ($0.claims ?? []).contains { !$0.recorded } })
    }

    var body: some View {
        let hidden = plan.hiddenAccounts?.count ?? 0
        let label = Text(Self.label(accounts: budget.accounts, hidden: hidden))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
        if let accounts = budget.perAccount, !accounts.isEmpty {
            Button { showsAccounts.toggle() } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Show the \(budget.accounts) accounts")
                .popover(isPresented: $showsAccounts, arrowEdge: .bottom) {
                    TeamPlanAccountsList(teamID: teamID, plan: plan, accounts: accounts)
                }
        } else {
            label.fixedSize()
        }
    }

    /// "2 accounts", "1 account · 1 hidden".
    static func label(accounts: Int, hidden: Int) -> String {
        let count = String(localized: "\(accounts) accounts")
        return hidden == 0 ? count : String(localized: "\(count) · \(hidden) hidden", comment: "Accounts of a plan, then how many an owner hid, e.g. 1 account · 1 hidden")
    }
}

private struct TeamPlanAccountsList: View {
    @Environment(AppContainer.self) private var container
    let teamID: String
    let plan: TeamPlanReport
    let accounts: [TeamPlanBudget.AccountWeek]

    @State private var busy: String?
    @State private var failed = false

    private var store: TeamPlansStore { container.teamPlans }
    private var canEdit: Bool { store.report(teamID: teamID)?.canEdit ?? false }
    private var hiddenKeys: [String] { plan.hiddenAccounts ?? [] }
    private var hiddenWeeks: [TeamPlanBudget.AccountWeek] { plan.hiddenPerAccount ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Accounts This Week").font(.caption.weight(.semibold))
            ForEach(Array(accounts.enumerated()), id: \.offset) { index, account in
                // The last account left can't be hidden: the plan would have no week.
                row(account, action: canEdit && accounts.count > 1 ? (LocalizedStringKey("Hide"), true) : nil)
                ForEach(account.claims ?? [], id: \.at) { claim in claimRow(claim, of: account) }
                if index == 0, accounts.count > 1 {
                    Text("Resets first, so it sets the week.").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            if canEdit, !hiddenKeys.isEmpty {
                Divider()
                Text("Hidden From This Plan").font(.caption.weight(.semibold))
                ForEach(Array(hiddenWeeks.enumerated()), id: \.offset) { _, account in
                    row(account, action: (LocalizedStringKey("Show"), false))
                }
                let withoutWeek = hiddenKeys.filter { key in !hiddenWeeks.contains { $0.account == key } }
                if !withoutWeek.isEmpty {
                    HStack(spacing: 8) {
                        Text("\(withoutWeek.count) more with no open week")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("Show All") { show(withoutWeek) }
                            .controlSize(.small)
                            .disabled(busy != nil)
                    }
                }
                Text("Hidden accounts stay out of this plan's quota figures. Their usage still counts.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if canEdit, accounts.count > 1 {
                Text("Hide an account that isn't this plan's, like someone's own login.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if canEdit, accounts.contains(where: { ($0.claims ?? []).contains { !$0.recorded } }) {
                Text("A reset GodUsage didn't claim was read from a drop in the share used. If the drop came from something else, like a plan switch, mark it as not a reset.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if failed {
                Text(store.errorMessage ?? String(localized: "Couldn't change the plan's accounts. Try again.")).font(.caption2).foregroundStyle(Theme.notice)
            }
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ account: TeamPlanBudget.AccountWeek, action: (title: LocalizedStringKey, hidden: Bool)?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(TeamPlanAccountsButton.readBy(account.people)).font(.caption.weight(.semibold))
                Text(TeamPlanAccountsButton.usage(account)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                if account.perDevice {
                    Text("Named per Mac: may be the same login as another account")
                        .font(.caption2)
                        .foregroundStyle(Theme.notice)
                }
            }
            Spacer(minLength: 8)
            if let action, let key = account.account {
                if busy == key {
                    ProgressView().controlSize(.small)
                } else {
                    Button(action.title) { set([key], hidden: action.hidden) }
                        .controlSize(.small)
                        .disabled(busy != nil)
                }
            }
        }
    }

    /// "↻ Reset Claimed Mon 1 Dec at 10:20 · 16% before", with Not a Reset (or Undo) for owners when
    /// the Macs inferred it.
    private func claimRow(_ claim: TeamPlanBudget.ClaimedReset, of account: TeamPlanBudget.AccountWeek) -> some View {
        let ref = TeamPlanClaimRef(provider: plan.provider, account: account, claim: claim)
        let busyKey = "claim|\(account.account ?? "")|\(claim.at)"
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(TeamPlanAccountsButton.claimLine(claim))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(claim.dismissed ? .tertiary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if canEdit, !claim.recorded, let ref {
                if busy == busyKey {
                    ProgressView().controlSize(.small)
                } else {
                    Button(claim.dismissed ? LocalizedStringKey("Undo") : LocalizedStringKey("Not a Reset")) {
                        setDismissed(ref, dismissed: !claim.dismissed, busyKey: busyKey)
                    }
                    .controlSize(.small)
                    .disabled(busy != nil)
                }
            }
        }
        .padding(.leading, 8)
    }

    private func setDismissed(_ ref: TeamPlanClaimRef, dismissed: Bool, busyKey: String) {
        busy = busyKey
        failed = false
        Task {
            failed = !(await store.setClaimDismissed(teamID: teamID, claim: ref, dismissed: dismissed))
            busy = nil
        }
    }

    private func show(_ keys: [String]) { set(keys, hidden: false) }

    private func set(_ keys: [String], hidden: Bool) {
        busy = keys.first
        failed = false
        Task {
            for key in keys {
                let saved = await store.setAccountHidden(teamID: teamID, planID: plan.id, account: key, hidden: hidden)
                if !saved {
                    failed = true
                    break
                }
            }
            busy = nil
        }
    }
}

extension TeamPlanAccountsButton {
    /// "You and Matteo Scoccia", or "Matteo Scoccia, Anna, and Luca".
    static func readBy(_ people: [String]) -> String {
        people.isEmpty ? String(localized: "Nobody") : AppLocale.list(people)
    }

    /// "↻ Reset Claimed Mon 1 Dec at 10:20 · 16% before", or "Not a reset · Mon 1 Dec at 10:20 · 16%
    /// before" once an owner marked it.
    static func claimLine(_ claim: TeamPlanBudget.ClaimedReset, locale: Locale = AppLocale.current) -> String {
        let when = GodUsageISO8601.date(from: claim.at).map { date in
            let day = date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).locale(locale).inAppTimeZone())
            return String(localized: "\(day) at \(LivePaceFormat.time(date))", comment: "A day and a time, e.g. Mon 1 Dec at 10:20")
        } ?? claim.at
        let before = ResetCapacityFormat.short(claim.percent, locale)
        if claim.dismissed {
            return String(localized: "Not a reset · \(when) · \(before) before", comment: "A drop in the share used that an owner marked as not a claimed reset: when, and the share used before it, e.g. Not a reset · Mon 1 Dec at 10:20 · 16% before")
        }
        return String(localized: "\(ResetCapacityFormat.mark) Reset Claimed \(when) · \(before) before", comment: "A claimed limit reset: when, and the share used before it, e.g. ↻ Reset Claimed Mon 1 Dec at 10:20 · 16% before")
    }

    /// "42.0% of the week · 6.0% today · resets Thu 09:00".
    static func usage(_ account: TeamPlanBudget.AccountWeek) -> String {
        let reset = GodUsageISO8601.date(from: account.resetsAt).map { LivePaceFormat.weekdayTime($0) } ?? account.resetsAt
        if let capacity = ResetCapacityFormat.usedOfCapacity(used: account.usedPercent, capacity: account.capacityPercent) {
            // A claimed reset gave the week another limit: its use against all of them.
            return String(localized: "\(ResetCapacityFormat.mark) \(capacity) this week · \(TeamWeekStrip.percent(account.todayPercent)) today · resets \(reset)", comment: "An account's week after a claimed limit reset, e.g. ↻ 135% of 200% this week · 6.0% today · resets Thu 09:00")
        }
        return String(localized: "\(TeamWeekStrip.percent(account.percent)) of the week · \(TeamWeekStrip.percent(account.todayPercent)) today · resets \(reset)")
    }
}
