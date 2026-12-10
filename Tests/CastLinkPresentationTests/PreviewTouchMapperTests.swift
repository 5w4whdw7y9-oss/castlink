import CastLinkCore
import CastLinkPresentation
import XCTest

final class PreviewTouchMapperTests: XCTestCase {
    private func assertPoint(
        _ event: TouchEvent?, phase: TouchEvent.Phase, slot: Int = 0, x: Double, y: Double,
        accuracy: Double = 1e-6, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let event else {
            return XCTFail("期望收到 TouchEvent，实际为 nil", file: file, line: line)
        }
        XCTAssertEqual(event.phase, phase, file: file, line: line)
        XCTAssertEqual(event.pointerID, slot, file: file, line: line)
        XCTAssertEqual(event.point.x, x, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(event.point.y, y, accuracy: accuracy, file: file, line: line)
    }

    func testContentRectFitsAspectRatioCenteredInUprightAndRotatedModes() throws {
        // 宽屏 2000×1000 放进竖屏容器 400×800：竖显占 400×200，上下各留 300 黑边。
        let upright = PreviewGeometry(
            containerWidth: 400, containerHeight: 800, videoWidth: 2000, videoHeight: 1000,
            rotation: .upright)
        let uprightRect = try XCTUnwrap(upright.contentRect)
        XCTAssertEqual(uprightRect.x, 0, accuracy: 1e-6)
        XCTAssertEqual(uprightRect.y, 300, accuracy: 1e-6)
        XCTAssertEqual(uprightRect.width, 400, accuracy: 1e-6)
        XCTAssertEqual(uprightRect.height, 200, accuracy: 1e-6)

        // 顺时针转 90° 后显示宽高比变为 1000×2000：在 400×800 里正好铺满整屏（无黑边）。
        let cw = PreviewGeometry(
            containerWidth: 400, containerHeight: 800, videoWidth: 2000, videoHeight: 1000,
            rotation: .clockwise90)
        let cwRect = try XCTUnwrap(cw.contentRect)
        XCTAssertEqual(cwRect.x, 0, accuracy: 1e-6)
        XCTAssertEqual(cwRect.y, 0, accuracy: 1e-6)
        XCTAssertEqual(cwRect.width, 400, accuracy: 1e-6)
        XCTAssertEqual(cwRect.height, 800, accuracy: 1e-6)

        // 更宽的车机屏 1904×672 顺时针转 90° 放进 400×800：按高 800 缩放，宽 ≈ 282.35，左右留黑边。
        let wide = PreviewGeometry(
            containerWidth: 400, containerHeight: 800, videoWidth: 1904, videoHeight: 672,
            rotation: .clockwise90)
        let wideRect = try XCTUnwrap(wide.contentRect)
        XCTAssertEqual(wideRect.height, 800, accuracy: 1e-6)
        XCTAssertEqual(wideRect.width, 672.0 / 1904.0 * 800.0, accuracy: 1e-6)
        XCTAssertEqual(wideRect.x, (400 - wideRect.width) / 2, accuracy: 1e-6)
        XCTAssertEqual(wideRect.y, 0, accuracy: 1e-6)

        // 非法尺寸返回 nil。
        XCTAssertNil(
            PreviewGeometry(containerWidth: 0, containerHeight: 800, videoWidth: 1920, videoHeight: 1080)
                .contentRect)
        XCTAssertNil(
            PreviewGeometry(containerWidth: 400, containerHeight: 800, videoWidth: -1, videoHeight: 1080)
                .contentRect)
    }

    func testLetterboxPressIsIgnoredAndInFrameDragClampsToEdges() {
        // 内容区：x ∈ [0, 400], y ∈ [300, 500]
        let geometry = PreviewGeometry(
            containerWidth: 400, containerHeight: 800, videoWidth: 2000, videoHeight: 1000,
            rotation: .upright)
        var mapper = PreviewTouchMapper()

        // 按下落在上/下黑边：整段忽略。
        XCTAssertNil(mapper.map(fingerID: 1, phase: .began, x: 200, y: 150, in: geometry))
        XCTAssertNil(mapper.map(fingerID: 1, phase: .moved, x: 200, y: 400, in: geometry))
        XCTAssertNil(mapper.map(fingerID: 1, phase: .ended, x: 200, y: 400, in: geometry))
        XCTAssertNil(mapper.map(fingerID: 2, phase: .began, x: 200, y: 600, in: geometry))
        XCTAssertEqual(mapper.activeContactCount, 0)

        // 画内按下后拖出到黑边：贴边夹紧到 0…1。
        let down = mapper.map(fingerID: 3, phase: .began, x: 100, y: 350, in: geometry)
        assertPoint(down, phase: .began, slot: 0, x: 0.25, y: 0.25)

        let draggedTop = mapper.map(fingerID: 3, phase: .moved, x: 500, y: 100, in: geometry)
        assertPoint(draggedTop, phase: .moved, slot: 0, x: 1.0, y: 0.0)

        let liftedBottom = mapper.map(fingerID: 3, phase: .ended, x: -50, y: 700, in: geometry)
        assertPoint(liftedBottom, phase: .ended, slot: 0, x: 0.0, y: 1.0)
        XCTAssertEqual(mapper.activeContactCount, 0)

        // 左右留黑（宽容器 800×400 放 400×400 方形画面：内容区 x ∈ [200, 600], y ∈ [0, 400]）。
        let pillarboxed = PreviewGeometry(
            containerWidth: 800, containerHeight: 400, videoWidth: 400, videoHeight: 400,
            rotation: .upright)
        XCTAssertNil(mapper.map(fingerID: -10, phase: .began, x: 100, y: 200, in: pillarboxed))
        XCTAssertNil(mapper.map(fingerID: -10, phase: .moved, x: 400, y: 200, in: pillarboxed))
        XCTAssertNil(mapper.map(fingerID: -10, phase: .cancelled, x: 400, y: 200, in: pillarboxed))
        XCTAssertNil(mapper.map(fingerID: -11, phase: .began, x: 700, y: 200, in: pillarboxed))

        // 四角与拖出左右黑边贴边（使用负数和较大 fingerID）。
        assertPoint(
            mapper.map(fingerID: -42, phase: .began, x: 200, y: 0, in: pillarboxed),
            phase: .began, slot: 0, x: 0.0, y: 0.0)
        assertPoint(
            mapper.map(fingerID: -42, phase: .moved, x: 600, y: 400, in: pillarboxed),
            phase: .moved, slot: 0, x: 1.0, y: 1.0)
        assertPoint(
            mapper.map(fingerID: -42, phase: .moved, x: 50, y: 200, in: pillarboxed),
            phase: .moved, slot: 0, x: 0.0, y: 0.5)
        assertPoint(
            mapper.map(fingerID: -42, phase: .ended, x: 790, y: 200, in: pillarboxed),
            phase: .ended, slot: 0, x: 1.0, y: 0.5)
    }

    func testClockwiseAndCounterclockwise90RotationsMapAllFourCorners() {
        // 容器 400×800，视频 2000×1000 → 旋转后内容区铺满 400×800。
        let cw = PreviewGeometry(
            containerWidth: 400, containerHeight: 800, videoWidth: 2000, videoHeight: 1000,
            rotation: .clockwise90)
        var mapper = PreviewTouchMapper()

        // 顺时针 90°：右上(400,0)→原左上(0,0)；右下(400,800)→原右上(1,0)；左上(0,0)→原左下(0,1)；左下(0,800)→原右下(1,1)
        assertPoint(mapper.map(fingerID: 1, phase: .began, x: 400, y: 0, in: cw), phase: .began, x: 0, y: 0)
        assertPoint(
            mapper.map(fingerID: 1, phase: .moved, x: 400, y: 800, in: cw), phase: .moved, x: 1, y: 0)
        assertPoint(mapper.map(fingerID: 1, phase: .moved, x: 0, y: 0, in: cw), phase: .moved, x: 0, y: 1)
        assertPoint(
            mapper.map(fingerID: 1, phase: .ended, x: 0, y: 800, in: cw), phase: .ended, x: 1, y: 1)

        // 逆时针 90°：左下(0,800)→原左上(0,0)；左上(0,0)→原右上(1,0)；右下(400,800)→原左下(0,1)；右上(400,0)→原右下(1,1)
        let ccw = PreviewGeometry(
            containerWidth: 400, containerHeight: 800, videoWidth: 2000, videoHeight: 1000,
            rotation: .counterclockwise90)
        assertPoint(
            mapper.map(fingerID: 2, phase: .began, x: 0, y: 800, in: ccw), phase: .began, x: 0, y: 0)
        assertPoint(mapper.map(fingerID: 2, phase: .moved, x: 0, y: 0, in: ccw), phase: .moved, x: 1, y: 0)
        assertPoint(
            mapper.map(fingerID: 2, phase: .moved, x: 400, y: 800, in: ccw), phase: .moved, x: 0, y: 1)
        assertPoint(
            mapper.map(fingerID: 2, phase: .ended, x: 400, y: 0, in: ccw), phase: .ended, x: 1, y: 1)
    }

    func testMultiTouchSlotAllocationLimitsToTwoFingersAndCancelAllClearsState() {
        let geometry = PreviewGeometry(
            containerWidth: 400, containerHeight: 400, videoWidth: 1000, videoHeight: 1000,
            rotation: .upright)
        var mapper = PreviewTouchMapper(maxContacts: 2)

        assertPoint(
            mapper.map(fingerID: 10, phase: .began, x: 100, y: 200, in: geometry),
            phase: .began, slot: 0, x: 0.25, y: 0.5)
        assertPoint(
            mapper.map(fingerID: 20, phase: .began, x: 300, y: 100, in: geometry),
            phase: .began, slot: 1, x: 0.75, y: 0.25)

        // 第 3 指超出上限：整段忽略。
        XCTAssertNil(mapper.map(fingerID: 30, phase: .began, x: 200, y: 200, in: geometry))
        XCTAssertNil(mapper.map(fingerID: 30, phase: .moved, x: 220, y: 220, in: geometry))
        XCTAssertNil(mapper.map(fingerID: 30, phase: .ended, x: 220, y: 220, in: geometry))

        // 抬起第 1 指（槽 0），第 4 指复用槽 0。
        assertPoint(
            mapper.map(fingerID: 10, phase: .ended, x: 100, y: 200, in: geometry),
            phase: .ended, slot: 0, x: 0.25, y: 0.5)
        assertPoint(
            mapper.map(fingerID: 40, phase: .began, x: 200, y: 300, in: geometry),
            phase: .began, slot: 0, x: 0.5, y: 0.75)

        // 退出操作/隐藏预览：cancelAll 按槽位升序输出所有仍在按着的指头并清零。
        let cancelled = mapper.cancelAll()
        XCTAssertEqual(
            cancelled,
            [
                TouchEvent(phase: .cancelled, point: NormalizedPoint(x: 0.5, y: 0.75), pointerID: 0),
                TouchEvent(phase: .cancelled, point: NormalizedPoint(x: 0.75, y: 0.25), pointerID: 1),
            ])
        XCTAssertEqual(mapper.activeContactCount, 0)
        XCTAssertEqual(mapper.cancelAll(), [], "无在册手指时返回空数组")
        XCTAssertNil(mapper.map(fingerID: 20, phase: .ended, x: 300, y: 100, in: geometry))
        XCTAssertNil(mapper.map(fingerID: 40, phase: .moved, x: 200, y: 300, in: geometry))
        XCTAssertNil(mapper.map(fingerID: 40, phase: .cancelled, x: 200, y: 300, in: geometry))
    }

    func testSystemCancelledDuplicateBeganNegativeIDsAndDegenerateGeometry() {
        let geometry = PreviewGeometry(
            containerWidth: 400, containerHeight: 400, videoWidth: 1000, videoHeight: 1000,
            rotation: .upright)
        var mapper = PreviewTouchMapper(maxContacts: 2)

        // 负数和大整数 fingerID；重复 .began 被忽略且保持原状态。
        assertPoint(
            mapper.map(fingerID: Int.min, phase: .began, x: 100, y: 100, in: geometry),
            phase: .began, slot: 0, x: 0.25, y: 0.25)
        XCTAssertNil(mapper.map(fingerID: Int.min, phase: .began, x: 300, y: 300, in: geometry))

        // 系统主动发 .cancelled：返回 .cancelled 并立刻腾出槽 0。
        assertPoint(
            mapper.map(fingerID: Int.min, phase: .cancelled, x: 200, y: 100, in: geometry),
            phase: .cancelled, slot: 0, x: 0.5, y: 0.25)
        XCTAssertNil(mapper.map(fingerID: Int.min, phase: .ended, x: 200, y: 100, in: geometry))

        // 槽 0 腾出后由新指头复用。
        assertPoint(
            mapper.map(fingerID: 999_999, phase: .began, x: 300, y: 200, in: geometry),
            phase: .began, slot: 0, x: 0.75, y: 0.5)

        // 宽高为 0 或非有限坐标返回 nil、不崩溃。
        let zeroBox = PreviewGeometry(
            containerWidth: 0, containerHeight: 400, videoWidth: 1000, videoHeight: 1000)
        XCTAssertNil(mapper.map(fingerID: 1, phase: .began, x: 10, y: 10, in: zeroBox))
        XCTAssertNil(mapper.map(fingerID: 999_999, phase: .moved, x: .nan, y: 200, in: geometry))
        XCTAssertNil(mapper.map(fingerID: 999_999, phase: .moved, x: .infinity, y: 200, in: geometry))

        // 按着时若视图退化（宽高变 0）或收到非有限坐标的 .ended/.cancelled，仍必须释放槽位并回最后坐标。
        assertPoint(
            mapper.map(fingerID: 999_999, phase: .ended, x: 0, y: 0, in: zeroBox),
            phase: .ended, slot: 0, x: 0.75, y: 0.5)
        XCTAssertEqual(mapper.activeContactCount, 0)

        assertPoint(
            mapper.map(fingerID: 77, phase: .began, x: 100, y: 300, in: geometry),
            phase: .began, slot: 0, x: 0.25, y: 0.75)
        assertPoint(
            mapper.map(fingerID: 77, phase: .cancelled, x: .nan, y: .infinity, in: geometry),
            phase: .cancelled, slot: 0, x: 0.25, y: 0.75)
        XCTAssertEqual(mapper.activeContactCount, 0)
    }
}
