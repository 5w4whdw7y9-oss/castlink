import XCTest

@testable import CastLinkPorts

/// 手机定画布的算法（`PhoneCanvasModel`）。写着「真机」的数都是真手机的系统日志里读到的；
/// 别的是照算法算的。
final class PhoneCanvasModelTests: XCTestCase {
    private func optimal(_ millimeters: Double, _ width: Int, _ height: Int, _ scale: Int) -> [Int]? {
        PhoneCanvasModel.optimalCanvas(
            physicalWidthMM: millimeters, width: width, height: height, pointScale: scale
        ).map { [$0.width, $0.height] }
    }

    private func original(_ width: Int, _ height: Int, _ scale: Int) -> [Int]? {
        PhoneCanvasModel.originalCanvas(width: width, height: height, pointScale: scale).map {
            [$0.width, $0.height]
        }
    }

    /// 真机：像素 1920×1080，每个毫米值 2 倍图、3 倍图各一块。
    func testTheOptimalCanvasesReadFromTheDeviceLogsComeOutExactly() {
        XCTAssertEqual(optimal(241, 1920, 1080, 3), [1920, 1080])
        XCTAssertEqual(optimal(241, 1920, 1080, 2), [1280, 720])
        XCTAssertEqual(optimal(250, 1920, 1080, 3), [1992, 1120])
        XCTAssertEqual(optimal(250, 1920, 1080, 2), [1328, 746])
        XCTAssertEqual(optimal(300, 1920, 1080, 3), [2390, 1344])
        XCTAssertEqual(optimal(361, 1920, 1080, 3), [2876, 1618])
        XCTAssertEqual(optimal(361, 1920, 1080, 2), [1916, 1078])
        XCTAssertEqual(optimal(200, 1920, 1080, 2), [1062, 598])
        // 亿连那一种：1904×672 报 200 毫米，高只够 188 点，顶到 240 点。
        XCTAssertEqual(optimal(200, 1904, 672, 3), [2040, 720])
        XCTAssertEqual(optimal(200, 1904, 672, 2), [1360, 480])
    }

    /// 真机：200 毫米 3 倍图是 1593，正好在两个偶数中间——像素 1920×1080 时手机取 1592，像素 1592×896 时取
    /// 1594。300 毫米 2 倍图也是 1593。这种值不给确定的答案。
    func testAValueRightBetweenTwoEvenNumbersGetsNoAnswer() {
        XCTAssertNil(optimal(200, 1920, 1080, 3))
        XCTAssertNil(optimal(200, 1592, 896, 3))
        XCTAssertNil(optimal(300, 1920, 1080, 2))
        // 照算法算的：夹在中间的是高也一样——宽 1296（偶数）、高 729。
        XCTAssertNil(optimal(1296 / (3 * PhoneCanvasModel.pointsPerMM), 1920, 1080, 3))
        // 抬到 240 点时算出来的宽夹在中间（720 × 1605 ÷ 400 = 2889）也一样。
        XCTAssertNil(original(1605, 400, 3))
        XCTAssertTrue(PhoneCanvasModel.nearestEven(1593).tied)
        XCTAssertEqual(PhoneCanvasModel.nearestEven(1593).value, 1592)
        XCTAssertTrue(PhoneCanvasModel.nearestEven(200 * 2.655 * 3).tied, "浮点算出来多一丁点少一丁点都算正好在中间")
        XCTAssertEqual(PhoneCanvasModel.nearestEven(1593.2).value, 1594)
        XCTAssertFalse(PhoneCanvasModel.nearestEven(1593.2).tied)
        XCTAssertEqual(PhoneCanvasModel.nearestEven(1592.9).value, 1592)
        XCTAssertEqual(PhoneCanvasModel.nearestEven(597.375).value, 598)
        XCTAssertEqual(PhoneCanvasModel.nearestEven(2).value, 2)
        XCTAssertEqual(PhoneCanvasModel.nearestEven(0.9).value, 0)
    }

    func testTheOptimalHeightFollowsThePixelAspectAndIsHeldAt240Points() {
        // 高按像素的宽高比折：同样 250 毫米宽，像素换成 5:3 的，高跟着变。
        XCTAssertEqual(optimal(250, 2000, 1200, 2), [1328, 796])
        // 顶在 240 点上的时候，毫米再小画布也不变；过了那一点才跟着毫米长。
        XCTAssertEqual(optimal(100, 1904, 672, 3), [2040, 720])
        XCTAssertEqual(optimal(256, 1904, 672, 3), [2040, 720])
        XCTAssertEqual(optimal(300, 1904, 672, 3), [2390, 844])
        XCTAssertNil(optimal(0, 1920, 1080, 3))
        XCTAssertNil(optimal(.nan, 1920, 1080, 3))
        XCTAssertNil(optimal(241, 0, 1080, 3))
        XCTAssertNil(optimal(241, 1920, 0, 3))
        XCTAssertNil(optimal(241, 1920, 1080, 0))
    }

    /// 真机：三种像素的 `original`。它不看毫米；3 倍图下不到 720 高的抬到 720。
    func testTheOriginalCanvasIsThePixelsUnlessTheyAreTooShort() {
        XCTAssertEqual(original(1920, 1080, 3), [1920, 1080])
        XCTAssertEqual(original(1592, 896, 3), [1592, 896])
        XCTAssertEqual(original(1904, 672, 3), [2040, 720])
        XCTAssertEqual(original(1920, 720, 3), [1920, 720], "正好 240 点高：不动")
        XCTAssertEqual(original(1921, 720, 3), [1921, 720], "不动就是原样，不重新取偶数")
        XCTAssertNil(original(0, 1080, 3))
        XCTAssertNil(original(1920, 1080, 0))
    }

    /// 「自动」指望的倍图只看高：不少于 720 像素（3 倍图下的 240 点）的 3 倍图，不到的 2 倍图。真机上量过的是
    /// 1920×1080（3）和 1904×672 报 358 毫米（2）；别的都是照这条线推的。
    func testTheAutomaticPointScaleIsThreeFromSevenHundredTwentyPixelsHighAndTwoBelow() {
        XCTAssertEqual(InterfaceSizing.automaticPointScale(height: 1080), 3)
        XCTAssertEqual(InterfaceSizing.automaticPointScale(height: 2160), 3)
        XCTAssertEqual(InterfaceSizing.automaticPointScale(height: 720), 3, "正好 240 点高：还是 3 倍图")
        XCTAssertEqual(InterfaceSizing.automaticPointScale(height: 719), 2)
        XCTAssertEqual(InterfaceSizing.automaticPointScale(height: 672), 2)
        XCTAssertEqual(InterfaceSizing.automaticPointScale(height: 480), 2)
    }

    func testTheWholeMillimetresThatMakeTheCanvasExactlyThePixels() {
        func exact(_ width: Int, _ height: Int, scale: Int = 3) -> Double? {
            PhoneCanvasModel.pixelExactPhysicalWidthMM(width: width, height: height, pointScale: scale)
        }
        // 真机：1920×1080 报 241，两块画布都是 1920×1080。
        XCTAssertEqual(exact(1920, 1080), 241)
        // 照算法算的，正好 240 点高的像素：毫米小到被抬回 240 点的都行，取最近的整数（1920 ÷ 7.965 = 241.05，
        // 241 在线里面）。
        XCTAssertEqual(exact(1920, 720), 241)
        // 1592×720：往上取的 200 越过了 240 点那条线（而且正好夹在中间），往下取的 199 在线里面。
        XCTAssertEqual(exact(1592, 720), 199)
        // 2054×720：往上取的 258（不靠抬到 240 点也正好是 2054×720）和往下取的 257 都行，取离正中近的 258。
        XCTAssertEqual(exact(2054, 720), 258)
        // 照算法算的：3840×2160 是 482；2054×1156 是 258（258 毫米是 2054.97 像素，往下取到 2054——最近的
        // 整数是四舍五入出来的，不是截出来的）；3990×2244 是 501（手机认不认是 `InterfaceSizing` 的事）。
        XCTAssertEqual(exact(3840, 2160), 482)
        XCTAssertEqual(exact(2054, 1156), 258)
        XCTAssertEqual(exact(3990, 2244), 501)
        // 没有的：2560×1440（321 是 2556，322 是 2564）；1592×896（只有正好在中间的 200）。
        XCTAssertNil(exact(2560, 1440))
        XCTAssertNil(exact(1592, 896))
        XCTAssertNil(exact(1921, 1080), "画布总是偶数，像素有一边是奇数就做不到：这里宽对不上、高对得上")
        XCTAssertNil(exact(1076, 1920), "宽对得上（135 毫米是 1076）、高对不上（1918）也不算")
        // 3 倍图下 1904×672 报多少两块画布都不是像素本身（都不会比 240 点矮，是 2040×720）。
        XCTAssertNil(exact(1904, 672))
        XCTAssertNil(exact(0, 1080))
        XCTAssertNil(exact(1920, 1080, scale: 0))
        // 给出来的值代回去，按毫米的那一块和按像素的那一块确实都是像素本身。
        for (width, height) in [(1920, 1080), (3840, 2160), (2054, 1156), (1920, 720), (1592, 720)] {
            let millimeters = exact(width, height)!
            XCTAssertEqual(optimal(millimeters, width, height, 3), [width, height])
            XCTAssertEqual(original(width, height, 3), [width, height])
        }
    }

    /// 配着宽报的高也是整数（手机不认小数）；取整之后手机不认、或者像素不再是正方形的，不给。
    func testTheHeightReportedWithAWidthIsAWholeNumberThatKeepsThePixelsSquare() {
        XCTAssertEqual(InterfaceSizing.wholeHeightMM(forWidthMM: 241, width: 1920, height: 1080), 136)
        XCTAssertEqual(InterfaceSizing.wholeHeightMM(forWidthMM: 482, width: 3840, height: 2160), 271)
        // 很扁的屏：100 毫米宽、2.5 毫米高，取成 3 就差了两成。
        XCTAssertNil(InterfaceSizing.wholeHeightMM(forWidthMM: 100, width: 4000, height: 100))
        // 高正好 1 毫米：像素还是正方形的，可手机要大于 1 的数。
        XCTAssertNil(InterfaceSizing.wholeHeightMM(forWidthMM: 100, width: 10000, height: 100))
        XCTAssertNil(InterfaceSizing.wholeHeightMM(forWidthMM: 100, width: 10000, height: 10))
    }
}
