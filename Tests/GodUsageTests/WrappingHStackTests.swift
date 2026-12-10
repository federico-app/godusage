import XCTest
@testable import GodUsage

final class WrappingHStackTests: XCTestCase {
    func testChipsThatFitStayOnOneLine() {
        XCTAssertEqual(WrappingHStack.lines(widths: [30, 80, 100], maxWidth: 230, spacing: 6), [[0, 1, 2]])
    }

    /// Regression: "Tu" + "Primo oggi" + "Campione di novembre" overflowed the expanded member row and
    /// widened the dashboard panel past its 320 pt.
    func testChipThatDoesNotFitMovesToNextLine() {
        XCTAssertEqual(WrappingHStack.lines(widths: [30, 90, 150], maxWidth: 250, spacing: 6), [[0, 1], [2]])
    }

    func testChipWiderThanLineGetsItsOwnLine() {
        XCTAssertEqual(WrappingHStack.lines(widths: [300, 30], maxWidth: 250, spacing: 6), [[0], [1]])
    }

    func testNoChipsMeansNoLines() {
        XCTAssertEqual(WrappingHStack.lines(widths: [], maxWidth: 250, spacing: 6), [])
    }
}
