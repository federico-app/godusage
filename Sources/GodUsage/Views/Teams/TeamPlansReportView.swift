import SwiftUI

/// The Teams window's Plans tab: each subscription's cost against its covered members' usage of its
/// provider at API prices in the plan's current billing cycle, the end-of-cycle projection, the share
/// of its quota they use, and the plans on pace to leave most of it unused.
struct TeamPlansReportView: View {
    @Environment(AppContainer.self) private var container
    let teamID: String
    let providerName: (String) -> String

    private var report: TeamPlansReport? { container.teamPlans.report(teamID: teamID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let report {
                if report.plans.isEmpty {
                    emptyState(canEdit: report.canEdit)
                } else {
                    summary(report)
                    underused(report)
                    planList(report)
                    Text("Value is the usage of each provider by the members a plan covers, in the plan's current cycle, priced at API rates. Plans of one provider that cover the same usage split it by cost. Quota used is the average share of the weekly limit (Claude, Codex) or the cycle's included usage (Cursor) the plan's accounts use, per account, since one account can be shared. Per Day is the share of the weekly limit used each day, averaged per account; the dashed line is the pace that uses exactly the week in the team's working days. Forecasts count only working days (\(workingDaysText(report))), so weekends set no pace. Each square is one 5-hour session in the cycle, darker the more of it was used; outlined ones hit the limit.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                }
            } else if let error = container.teamPlans.errorMessage {
                Text(error).font(.callout).foregroundStyle(Theme.notice)
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }.padding(.vertical, 40)
            }
        }
        .task(id: teamID) {
            if container.teams.details[teamID] == nil { await container.teams.loadTeam(teamID) }
            await container.teamPlans.load(teamID: teamID)
        }
    }

    private func emptyState(canEdit: Bool) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "creditcard").font(.system(size: 28)).foregroundStyle(.secondary)
            Text("No Plans Yet").font(.headline)
            Text(canEdit
                ? "Add the subscriptions this team pays for to see what each one is worth at API prices."
                : "Team owners add the team's subscriptions in Settings → Teams.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if canEdit {
                Button("Add Plans…") { TeamsSettingsTab.open(.plans) }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private func summary(_ report: TeamPlansReport) -> some View {
        let totals = report.totals
        // A cycle with a price change costs each price for the days it applies.
        let cycleCost = totals.cycleCostUSD ?? totals.monthlyCostUSD
        let multiple = cycleCost > 0 ? totals.projectedValueUSD / cycleCost : 0
        return HStack(alignment: .firstTextBaseline, spacing: 28) {
            stat(Formatters.currency(totals.monthlyCostUSD), "paid per month")
            stat(Formatters.currency(totals.valueUSD), "API value so far")
            stat(Formatters.currency(totals.projectedValueUSD), "on pace this cycle")
            stat(Self.multiple(multiple), "value per dollar", emphasis: multiple >= 1 ? Theme.positive : Theme.notice)
            if let quota = totals.quota {
                stat(Self.percent(quota.usedPercent), "quota used", emphasis: Self.quotaStyle(quota.usedPercent))
                stat(Formatters.currency(quota.wastedUSD), "unused this cycle")
            }
            Spacer()
        }
        .padding(.horizontal, 8)
    }

    private func stat(_ value: String, _ label: LocalizedStringKey, emphasis: AnyShapeStyle = AnyShapeStyle(.primary)) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 22, weight: .semibold).monospacedDigit()).foregroundStyle(emphasis)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func underused(_ report: TeamPlansReport) -> some View {
        let plans = report.plans.filter(\.underused)
        if !plans.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.notice)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(plans.count) Plans Are Underused").font(.callout.weight(.semibold))
                    Text(Self.underusedText(plans))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(12)
            .cardSurface()
        }
    }

    private func planList(_ report: TeamPlansReport) -> some View {
        let scale = report.plans.map { max($0.projectedValueUSD, $0.cycleCost) }.max() ?? 1
        return VStack(spacing: 0) {
            ForEach(Array(report.plans.enumerated()), id: \.element.id) { index, plan in
                if index > 0 { Divider() }
                planRow(plan, scale: scale)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
        .cardSurface()
    }

    private func planRow(_ plan: TeamPlanReport, scale: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(TotalSpendPalette.color(for: plan.provider)).frame(width: 8, height: 8)
                Text(plan.name).fontWeight(.medium)
                Text(providerName(plan.provider)).font(.caption).foregroundStyle(.secondary)
                if plan.underused {
                    Text("Underused")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.notice)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }
                Spacer()
                Text(Self.multiple(plan.projectedMultiple))
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .foregroundStyle(plan.underused ? Theme.notice : Theme.positive)
            }
            PlanValueBar(plan: plan, scale: scale)
            HStack {
                Text("\(Formatters.currency(plan.valueUSD)) so far · on pace for \(Formatters.currency(plan.projectedValueUSD))")
                Spacer()
                Text("\(Formatters.currency(plan.monthlyCostUSD)) / mo · \(renewalText(plan.cycle))")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            if let quota = plan.quota {
                PlanQuotaBar(plan: plan, quota: quota)
                Text(Self.quotaText(quota, provider: plan.provider))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if plan.daily != nil || plan.sessions != nil {
                TeamPlanUsageDetails(plan: plan, today: container.teams.localToday())
                TeamPlanWeeklyHistory(teamID: teamID, plan: plan, today: container.teams.localToday())
            }
            if TeamPlanUsageReport.providers.contains(plan.provider) {
                TeamPlanUsageReportView(teamID: teamID, plan: plan, today: container.teams.localToday())
            }
            if let count = plan.perDeviceAccounts, count > 0, plan.quota != nil || plan.daily != nil || plan.sessions != nil {
                Label(Self.perDeviceText(count), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.notice)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let covered = coverageText(plan) {
                Text(covered).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            ForEach(plan.plan.visibleChanges(today: container.teams.localToday()), id: \.effectiveFrom) { change in
                Text(TeamPlanChanges.describe(change, renewalDay: plan.renewalDay, today: container.teams.localToday()))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if abs(plan.cycleCost - plan.monthlyCostUSD) >= 0.01 {
                Text("This cycle costs \(Formatters.currency(plan.cycleCost)), each price for the days it applies.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The team's working days, like "Mon–Fri" or "Mon, Tue, Sat".
    private func workingDaysText(_ report: TeamPlansReport) -> String {
        let days = report.workingDays ?? TeamPlansReport.defaultWorkingDays
        if days == [1, 2, 3, 4, 5] { return "\(TeamPlansSection.weekdaySymbol(1))–\(TeamPlansSection.weekdaySymbol(5))" }
        if days.count == 7 { return String(localized: "every day", comment: "The team works every day of the week") }
        return AppLocale.list(days.map(TeamPlansSection.weekdaySymbol))
    }

    /// "Max (30% of quota) and Pro (0.4×) — on pace to leave most of them unused this cycle."
    static func underusedText(_ plans: [TeamPlanReport]) -> String {
        let list = AppLocale.list(plans.map { "\($0.name) (\(underusedDetail($0)))" })
        return plans.count == 1
            ? String(localized: "\(list) — on pace to leave most of it unused this cycle.")
            : String(localized: "\(list) — on pace to leave most of them unused this cycle.")
    }

    /// Who a plan with a member list covers; nothing for plans that cover everyone.
    private func coverageText(_ plan: TeamPlanReport) -> String? {
        guard let ids = plan.memberIDs else { return nil }
        let members = container.teams.details[teamID]?.members ?? []
        let names = members.filter { ids.contains($0.id) }.map(\.displayName)
        guard !names.isEmpty else { return nil }
        let list = AppLocale.list(names)
        return plan.includesYou ? String(localized: "Covers \(list)") : String(localized: "Covers \(list) · not you")
    }

    private func renewalText(_ cycle: TeamPlanReport.Cycle) -> String {
        guard let end = TeamsFormat.date(cycle.to), let next = Calendar.current.date(byAdding: .day, value: 1, to: end) else {
            return String(localized: "renews after \(cycle.to)", comment: "A plan's billing cycle renews after <day>")
        }
        let left = cycle.daysLeft + 1
        let date = next.formatted(.dateTime.month(.abbreviated).day().locale(AppLocale.current).inAppTimeZone())
        let daysLeft = String(localized: "\(left) days left")
        return String(localized: "renews \(date) · \(daysLeft)", comment: "A plan's billing cycle renews on <date> · <N days left>")
    }

    static func multiple(_ value: Double) -> String {
        AppLocale.decimal(value, digits: value >= 10 ? 0 : 1) + "×"
    }

    static func percent(_ value: Double) -> String {
        "\(Int(value.rounded()))%"
    }

    static func quotaStyle(_ usedPercent: Double) -> AnyShapeStyle {
        usedPercent < TeamPlansReportView.underusedPercent ? Theme.notice : Theme.positive
    }

    /// The server's underused line for plans with quota data (`UNDERUSED_PERCENT`).
    static let underusedPercent = 50.0

    /// Why a plan counts as underused: its quota share when there is one, else its value per dollar.
    static func underusedDetail(_ plan: TeamPlanReport) -> String {
        plan.quota.map { String(localized: "\(percent($0.usedPercent)) of quota") } ?? multiple(plan.projectedMultiple)
    }

    /// Why some of a plan's quota figures may be off: accounts named per Mac count once per Mac.
    static func perDeviceText(_ count: Int) -> String {
        String(localized: "\(count) accounts couldn't be identified (an older GodUsage, or no Claude Code or Codex sign-in on that Mac). If one is used on several Macs, it counts once per Mac, so quota, Per Day, and Sessions may be off.")
    }

    static func quotaText(_ quota: TeamPlanQuota, provider: String) -> String {
        var parts = [
            String(localized: "\(percent(quota.usedPercent)) of quota used"),
            String(localized: "\(Formatters.currency(quota.wastedUSD)) unused"),
            String(localized: "\(quota.accounts) accounts"),
        ]
        if quota.estimatedWindows > 0 {
            // Cursor's window is its billing cycle; Claude's and Codex's a week.
            parts.append(provider == "cursor"
                ? String(localized: "\(quota.estimatedWindows) cycles estimated")
                : String(localized: "\(quota.estimatedWindows) weeks estimated"))
        }
        if let note = ResetCapacityFormat.quotaNote(resets: quota.resets) { parts.insert(note, at: 1) }
        return parts.joined(separator: " · ")
    }
}

/// The share of the plan's quota its accounts use, with a tick at the underused line.
private struct PlanQuotaBar: View {
    let plan: TeamPlanReport
    let quota: TeamPlanQuota

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let color = TotalSpendPalette.color(for: plan.provider)
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.12))
                Capsule().fill(color).frame(width: max(CGFloat(min(quota.usedPercent, 100) / 100) * width, 2))
                Rectangle()
                    .fill(Color.primary.opacity(0.7))
                    .frame(width: 2, height: 8)
                    .offset(x: CGFloat(TeamPlansReportView.underusedPercent / 100) * width - 1)
            }
        }
        .frame(height: 4)
        .accessibilityElement()
        .accessibilityLabel("\(TeamPlansReportView.percent(quota.usedPercent)) of the plan's quota used")
    }
}

/// Value so far (solid), the projection to the end of the cycle (light), and a tick at the plan's
/// cost, all on one scale shared by the list.
private struct PlanValueBar: View {
    let plan: TeamPlanReport
    let scale: Double

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let x = { (value: Double) in scale > 0 ? CGFloat(min(value / scale, 1)) * width : 0 }
            let color = TotalSpendPalette.color(for: plan.provider)
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.12))
                Capsule().fill(color.opacity(0.3)).frame(width: max(x(plan.projectedValueUSD), 2))
                Capsule().fill(color).frame(width: max(x(plan.valueUSD), 2))
                Rectangle()
                    .fill(Color.primary.opacity(0.7))
                    .frame(width: 2, height: 12)
                    .offset(x: x(plan.cycleCost) - 1)
            }
        }
        .frame(height: 8)
        .accessibilityElement()
        .accessibilityLabel("\(Formatters.currency(plan.valueUSD)) of API value so far, on pace for \(Formatters.currency(plan.projectedValueUSD)), against \(Formatters.currency(plan.cycleCost)) this cycle")
    }
}
