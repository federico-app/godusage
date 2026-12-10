import SwiftUI

/// Lays chips out left to right and starts a new line when the next one doesn't fit, so a row of
/// fixed-size chips never asks for more width than it's offered (which would push the panel wider).
struct WrappingHStack: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let lines = Self.lines(widths: sizes.map(\.width), maxWidth: proposal.width ?? .infinity, spacing: spacing)
        let width = lines.map { Self.lineWidth($0, sizes: sizes, spacing: spacing) }.max() ?? 0
        let height = lines.map { Self.lineHeight($0, sizes: sizes) }.reduce(0, +)
            + CGFloat(max(lines.count - 1, 0)) * lineSpacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var y = bounds.minY
        for line in Self.lines(widths: sizes.map(\.width), maxWidth: bounds.width, spacing: spacing) {
            let height = Self.lineHeight(line, sizes: sizes)
            var x = bounds.minX
            for index in line {
                // Never wider than the line: a single chip wider than the bounds is clipped, not overflowing.
                let width = min(sizes[index].width, bounds.width)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (height - sizes[index].height) / 2),
                    proposal: ProposedViewSize(width: width, height: sizes[index].height)
                )
                x += width + spacing
            }
            y += height + lineSpacing
        }
    }

    /// The subview indexes on each line. A subview wider than `maxWidth` gets a line of its own.
    static func lines(widths: [CGFloat], maxWidth: CGFloat, spacing: CGFloat) -> [[Int]] {
        var lines: [[Int]] = []
        var current: [Int] = []
        var used: CGFloat = 0
        for (index, width) in widths.enumerated() {
            if !current.isEmpty, used + spacing + width > maxWidth {
                lines.append(current)
                current = []
                used = 0
            }
            used += (current.isEmpty ? 0 : spacing) + width
            current.append(index)
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    private static func lineWidth(_ line: [Int], sizes: [CGSize], spacing: CGFloat) -> CGFloat {
        line.map { sizes[$0].width }.reduce(0, +) + CGFloat(max(line.count - 1, 0)) * spacing
    }

    private static func lineHeight(_ line: [Int], sizes: [CGSize]) -> CGFloat {
        line.map { sizes[$0].height }.max() ?? 0
    }
}
