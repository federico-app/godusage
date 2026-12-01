import AppKit
import SwiftUI

/// The pieces This Week's Limit draws for each plan, with or without Live Pace: the plan's title,
/// today's bar, and the week's boxes. What they show comes from `LivePaceDisplay`.
enum WeekLimitColors {
    /// Today's use past its budget: a darker orange than `Theme.noticeColor`, so white text reads on it.
    static let over = Color(nsColor: NSColor(srgbRed: 0.71, green: 0.28, blue: 0.06, alpha: 1))
    /// Orange and green text on their tint, dark enough to read in light mode.
    static let noticeText = adaptive(light: NSColor(srgbRed: 0.64, green: 0.32, blue: 0.04, alpha: 1), dark: .systemOrange)
    static let positiveText = adaptive(light: NSColor(srgbRed: 0.14, green: 0.44, blue: 0.23, alpha: 1), dark: .systemGreen)

    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

/// The dot, the plan's name (wrapping, never cut), its account count on a line of its own, and the
/// figure on the right.
struct TeamPlanTitle<Trailing: View>: View {
    @Environment(AppContainer.self) private var container
    let teamID: String
    let plan: TeamPlanReport
    let budget: TeamPlanBudget
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Circle().fill(TotalSpendPalette.color(for: plan.provider)).frame(width: 7, height: 7).padding(.top, 4)
            VStack(alignment: .leading, spacing: 1) {
                Text(plan.name).font(.caption.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                if TeamPlanAccountsButton.isShown(budget: budget, plan: plan, canEdit: container.teamPlans.report(teamID: teamID)?.canEdit ?? false) {
                    TeamPlanAccountsButton(teamID: teamID, plan: plan, budget: budget)
                }
                if let week = budget.week {
                    // A claimed reset gave the week another limit: its use against its capacity.
                    Text(ResetCapacityFormat.weekLine(week))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            trailing
        }
    }
}

/// Today's bar: the track is today's budget, the fill today's use, and a dark tick where today's use
/// should be now. Over the budget, the budget is the tick and the part past it is striped.
struct TeamTodayBar: View {
    let geometry: TodayBarGeometry
    let color: Color

    private static let height: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    Rectangle().fill(color).frame(width: width * geometry.fill)
                    if geometry.overflow > 0 {
                        Stripes().fill(WeekLimitColors.over)
                            .background(Theme.noticeColor.opacity(0.75))
                            .frame(width: width * geometry.overflow)
                            .clipped()
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
                .background(Color.secondary.opacity(0.2))
                .clipShape(Capsule())
                if let tick = geometry.budgetTick ?? geometry.nowTick {
                    Capsule().fill(.primary)
                        .frame(width: 2, height: Self.height + 6)
                        .offset(x: min(max(width * tick - 1, 0), width - 2))
                }
            }
            .frame(height: Self.height + 6)
        }
        .frame(height: Self.height + 6)
    }
}

/// The week as a row of small boxes: days gone by filled to their use, today filled against its
/// budget (spilling over the top past it), the working days left as dashed outlines at their budget,
/// and "off" for days without working hours.
struct TeamWeekBoxes: View {
    let boxes: [WeekBox]
    let color: Color

    private static let box: CGFloat = 26
    private var maxHeight: CGFloat { Self.box * WeekBox.maxHeight }
    private var hasLabels: Bool {
        boxes.contains { day in
            switch day.kind {
            case .past: true
            case let .future(_, _, label): label != nil
            default: false
            }
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(boxes, id: \.day) { day in
                VStack(spacing: 2) {
                    if hasLabels { label(day).frame(height: 11) }
                    content(day.kind).frame(maxWidth: .infinity).frame(height: maxHeight, alignment: .bottom)
                    Text(day.reset ? "\(day.label)\(ResetCapacityFormat.mark)" : day.label)
                        .font(.system(size: 9, weight: day.isToday ? .bold : .regular))
                        .foregroundStyle(day.isToday ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder
    private func label(_ day: WeekBox) -> some View {
        switch day.kind {
        case let .past(_, _, text):
            Text(text).font(.system(size: 8, weight: .semibold).monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
        case let .future(_, _, text?):
            Text(text).font(.system(size: 8, weight: .semibold).monospacedDigit()).foregroundStyle(WeekLimitColors.noticeText)
                .lineLimit(1).minimumScaleFactor(0.7)
        default:
            Color.clear
        }
    }

    @ViewBuilder
    private func content(_ kind: WeekBox.Kind) -> some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        switch kind {
        case let .past(fill, estimated, _):
            shape.fill(color.opacity(estimated ? 0.4 : 0.85)).frame(height: max(Self.box * fill, 2))
        case let .today(fill, overflow):
            VStack(spacing: 0) {
                if overflow > 0 {
                    Stripes().fill(WeekLimitColors.over)
                        .background(Theme.noticeColor.opacity(0.75))
                        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
                        .frame(height: max(Self.box * overflow, 3))
                }
                ZStack(alignment: .bottom) {
                    Rectangle().fill(color).frame(height: Self.box * fill)
                }
                .frame(height: Self.box, alignment: .bottom)
                .clipShape(overflow > 0 ? AnyShape(UnevenRoundedRectangle(bottomLeadingRadius: 4, bottomTrailingRadius: 4)) : AnyShape(shape))
                .overlay { if overflow == 0 { shape.strokeBorder(color, lineWidth: 1.5) } }
            }
        case let .future(height, lowered, _):
            shape.strokeBorder(lowered ? Theme.noticeColor.opacity(0.8) : Color.secondary.opacity(0.45), style: StrokeStyle(lineWidth: 1.2, dash: [3, 2]))
                .frame(height: Self.box * min(height, WeekBox.maxHeight))
        case .off:
            Text("off").font(.system(size: 9)).foregroundStyle(.tertiary).frame(height: Self.box)
        case .empty:
            Rectangle().fill(Color.secondary.opacity(0.3)).frame(height: 1)
        }
    }

    private var accessibilityText: String {
        let days = boxes.map { day -> String in
            let name = day.reset ? String(localized: "\(day.label), reset claimed", comment: "A day in the week's boxes on which a limit reset was claimed.") : day.label
            switch day.kind {
            case .off: return String(localized: "\(name) off", comment: "A day without working hours, in the week's boxes.")
            case .empty: return String(localized: "\(name) no data", comment: "A day in the week's boxes.")
            case let .past(_, _, label):
                return String(localized: "\(name) used \(label)", comment: "A day gone by in the week's boxes, with the share of the weekly limit it used.")
            case let .today(_, overflow):
                return overflow > 0
                    ? String(localized: "\(name) over budget", comment: "Today in the week's boxes.")
                    : String(localized: "\(name) in progress", comment: "Today in the week's boxes.")
            case let .future(_, lowered, label):
                guard lowered else { return String(localized: "\(name) planned", comment: "A working day left in the week's boxes.") }
                return label.map { String(localized: "\(name) lowered to \($0)", comment: "A working day left, its budget lowered to a share.") }
                    ?? String(localized: "\(name) lowered", comment: "A working day left, its budget lowered.")
            }
        }
        return String(localized: "This week: \(AppLocale.list(days))", comment: "The week's boxes, day by day.")
    }
}

/// Diagonal stripes for use past a budget.
struct Stripes: Shape {
    var stripe: CGFloat = 3
    var gap: CGFloat = 2.5

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            path.addLine(to: CGPoint(x: x + rect.height + stripe, y: rect.minY))
            path.addLine(to: CGPoint(x: x + stripe, y: rect.maxY))
            path.closeSubpath()
            x += stripe + gap
        }
        return path
    }
}
