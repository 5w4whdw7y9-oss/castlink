#if canImport(SwiftUI)
import CastLinkPresentation
import SwiftUI
import XCTest

@testable import CastLinkAppUI

/// 「在找车机」那个标记的一道波纹画在哪：中心左右两侧各一段弧，各张开多少度照 `HomeTitleLayout.rippleArcSpan`，
/// 再往上、往下是空的。弧往哪一头走是界面框架说了算的（同一对起止角走另一头，就成了上下两大段、左右是空的），
/// 所以在编得到视图的平台上量画出来的路径。
@MainActor
final class SearchingMarkShapeTests: XCTestCase {
    func testAWaveReachesLeftAndRightAndOnlyAsHighAsItsSpanAllows() {
        let path = SearchingMark.Wave(radius: 0.25).path(in: CGRect(x: 0, y: 0, width: 24, height: 24))
        let bounds = path.boundingRect
        // 半径 6：左右到头是 12 ± 6；上下只到 6 × sin（张开的一半）
        let reach = 6 * sin(HomeTitleLayout.rippleArcSpan / 2 * Double.pi / 180)
        XCTAssertEqual(Double(bounds.minX), 6, accuracy: 0.05)
        XCTAssertEqual(Double(bounds.maxX), 18, accuracy: 0.05)
        XCTAssertEqual(Double(bounds.minY), 12 - reach, accuracy: 0.05)
        XCTAssertEqual(Double(bounds.maxY), 12 + reach, accuracy: 0.05)
    }
}
#endif
