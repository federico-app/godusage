import SwiftUI

/// Under a Claude or Codex plan in the Plans tab, collapsed until opened: the share of the weekly
/// limit its accounts use against the covered members' usage at API prices, per day, per weekly
/// window or per billing cycle, and what a full weekly limit is worth.
struct TeamPlanUsageReportView: View {
    @Environment(AppContainer.self) private var container
    let teamID: String
    let plan: TeamPlanReport
    let today: String
    @State private var isExpanded = false

    private var store: TeamPlansStore { container.teamPlans }
    private var color: Color { TotalSpendPalette.color(for: plan.provider) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        Text("Usage Report").font(.caption.weight(.semibold))
                        Text("weekly limit used vs API value").font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                if isExpanded {
                    Picker("Report Period", selection: Binding(get: { store.usageReportPeriod }, set: { store.usageReportPeriod = $0 })) {
                        Text("Day").tag(TeamPlanUsageReport.Period.day)
                        Text("Week").tag(TeamPlanUsageReport.Period.week)
                        Text("Billing Cycle").tag(TeamPlanUsageReport.Period.cycle)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
            }
            if isExpanded { content }
        }
        .task(id: isExpanded) {
            guard isExpanded, store.usageReport(teamID: teamID) == nil else { return }
            await store.loadUsageReport(teamID: teamID)
        }
    }

    @ViewBuilder
    private var content: some View {
        if let report = store.usageReport(teamID: teamID) {
            if let entry = report.plan(for: plan), !(entry.days.isEmpty && entry.weeks.isEmpty && entry.cycles.isEmpty) {
                let tables = TeamPlanUsageReportTables(plan: entry, planChanges: plan.changes ?? [], today: today, color: color, pace: TeamPlanUsageReport.pacePercent(workingDays: report.workingDays))
                VStack(alignment: .leading, spacing: 10) {
                    switch store.usageReportPeriod {
                    case .day: tables.dayView
                    case .week: tables.weekView
                    case .cycle: tables.cycleView
                    }
                }
            } else {
                Text("No usage report yet. Each Mac records the share it sees of the weekly limit.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let error = store.usageReportError(teamID: teamID) {
            Text(error).font(.caption).foregroundStyle(Theme.notice)
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

/// One of the Usage Report's summary tiles.
struct UsageReportTile: View {
    let value: String
    let label: String
    var emphasis: AnyShapeStyle = AnyShapeStyle(.primary)

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 16, weight: .semibold).monospacedDigit()).foregroundStyle(emphasis)
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// A Usage Report table row: a title, a bar with its share, then the value, an extra column, and
/// what a full weekly limit is worth.
struct UsageReportRow: Identifiable {
    var id: String
    var title: String
    var subtitles: [String] = []
    /// The bar's fill, 0…1.
    var fill: Double
    var share: String
    /// Estimated, open, or current: the bar is lighter.
    var light = false
    var reached = false
    var value: String
    var extra: String
    var worth: String
    /// Today, the open week, the current cycle, or no worth: greyed.
    var worthMuted: Bool
    /// A day off.
    var muted = false
}

/// The Usage Report's table, scrolling sideways when the window is narrow.
struct UsageReportTable: View {
    let headers: [LocalizedStringKey]
    let rows: [UsageReportRow]
    let color: Color

    private static let minWidth: CGFloat = 600

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid.frame(minWidth: Self.minWidth)
            ScrollView(.horizontal) { grid.frame(width: Self.minWidth).padding(.bottom, 4) }
        }
    }

    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                ForEach(Array(headers.enumerated()), id: \.offset) { index, header in
                    Text(header).gridColumnAlignment(index >= 2 ? .trailing : .leading)
                }
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            ForEach(rows) { row in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(row.title).font(.caption.weight(.semibold))
                        ForEach(row.subtitles, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
                    }
                    .frame(minWidth: 120, alignment: .leading)
                    shareCell(row)
                    Text(row.value)
                    Text(row.extra).foregroundStyle(.secondary)
                    Text(row.worth)
                        .fontWeight(row.worthMuted ? .regular : .semibold)
                        .foregroundStyle(row.worthMuted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(row.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            }
        }
    }

    private func shareCell(_ row: UsageReportRow) -> some View {
        HStack(spacing: 8) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.secondary.opacity(0.12))
                    if row.fill > 0 {
                        Capsule()
                            .fill(row.reached ? Theme.noticeColor : color)
                            .opacity(row.light ? 0.45 : 1)
                            .frame(width: max(CGFloat(min(row.fill, 1)) * proxy.size.width, 2))
                    }
                }
            }
            .frame(minWidth: 60)
            .frame(height: 6)
            Text(row.share)
                .fontWeight(.semibold)
                .foregroundStyle(row.reached ? Theme.notice : row.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .frame(minWidth: 96, alignment: .trailing)
        }
        .frame(minWidth: 180)
    }
}
