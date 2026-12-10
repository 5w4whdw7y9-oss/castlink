import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 车机要多大的画面由车机定。这里核对几种屏区下宿的应答、车机据此摆出的视图、首帧尺寸校验和触控换算，
/// 重点是比常见的半屏（1908×672）大得多的整屏。
///
/// 宿声明的能力上限（默认 2016×756）在亿连这条路上不参与协商：车机要多大，就应答对齐到 16 的那个尺寸，
/// 只有一道保底的上限（一条边 3840，与内容源上限一致，超过就应答等比缩小的尺寸）。
/// 这是现状，不是结论——真正的上限该是多少，要看车机整屏时到底要多大、编码器编不编得动。
final class EasyConnScreenSizesTests: XCTestCase {
    private struct Expectation {
        let requested: (width: Int, height: Int)
        let stream: (width: Int, height: Int)
        let view: (width: Int, height: Int)
        let offset: (x: Int, y: Int)
    }

    /// 一条触控报文的体（18 字节）：按下，坐标是车机线上发的值（视图内像素减去留边偏移）。
    private func touchBody(x: Int, y: Int) -> Data {
        var body = Data()
        body += EasyConnFraming.le(2, 2)
        body += EasyConnFraming.le(UInt32(UInt16(bitPattern: Int16(x))), 2)
        body += EasyConnFraming.le(UInt32(UInt16(bitPattern: Int16(y))), 2)
        body += EasyConnFraming.le(0, 2) + EasyConnFraming.le(0, 2)
        body += EasyConnFraming.le(0) + EasyConnFraming.le(0)
        return body
    }

    private func check(_ expected: Expectation, file: StaticString = #filePath, line: UInt = #line)
        async throws
    {
        let name = "\(expected.requested.width)×\(expected.requested.height)"
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        // 车机收到一帧之后回传四次触控：手指依次在视图的左上、右上、左下、右下角。
        // 线上发的是减去偏移之后的值。
        let (view, offset) = (expected.view, expected.offset)
        let corners = [(0, 0), (view.width - 1, 0), (0, view.height - 1), (view.width - 1, view.height - 1)]
        let car = VirtualEasyConnCar(
            width: expected.requested.width, height: expected.requested.height, pullCount: 1,
            enforceFirstFrameCheck: true,
            scriptedTouches: corners.map { touchBody(x: $0.0 - offset.x, y: $0.1 - offset.y) })
        car.start(env: env)
        let sink = EasyConnReverseSink()
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: sink.id)
        let session = try await withTimeout("\(name)：握手", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }

        let format = session.negotiated
        XCTAssertEqual(format.width, expected.stream.width, "\(name)：要源出的宽", file: file, line: line)
        XCTAssertEqual(format.height, expected.stream.height, "\(name)：要源出的高", file: file, line: line)

        let keyframe = SyntheticH264.keyframe(displayWidth: format.width, displayHeight: format.height)
        try await session.send(
            .video(VideoFrame(codec: .h264, annexB: keyframe, ptsNanos: 0, keyframe: true)))
        try await waitUntil("\(name)：车机上屏一帧", timeoutSeconds: 10, file: file, line: line) {
            await car.recorder.videoCount() == 1
        }
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "\(name)：按应答尺寸出的首帧过得了车机的尺寸校验", file: file, line: line)

        let (repliedSize, viewSize, viewOffset) = await (
            car.mirror.repliedSize, car.mirror.viewSize, car.mirror.viewOffset
        )
        let replied = try XCTUnwrap(repliedSize)
        let carView = try XCTUnwrap(viewSize)
        let carOffset = try XCTUnwrap(viewOffset)
        XCTAssertTrue(replied == expected.stream, "\(name)：应答 \(replied)", file: file, line: line)
        XCTAssertTrue(carView == expected.view, "\(name)：车机视图 \(carView)", file: file, line: line)
        XCTAssertTrue(carOffset == expected.offset, "\(name)：留边偏移 \(carOffset)", file: file, line: line)

        let events = session.inputEvents
        let cornerCount = corners.count
        let points = try await withTimeout("\(name)：四次触控回传", seconds: 10, file: file, line: line) {
            var collected: [(x: Double, y: Double)] = []
            for await event in events {
                if case .touch(let touch) = event { collected.append((touch.point.x, touch.point.y)) }
                if collected.count == cornerCount { break }
            }
            return collected
        }
        XCTAssertEqual(points.count, corners.count, file: file, line: line)
        guard points.count == corners.count else { return }
        // 落点按视图归一化：最左（上）一列是 0，最右（下）一列是「视图宽（高）− 1」除以视图宽（高）。
        for (corner, (point, label)) in zip(corners, zip(points, ["左上", "右上", "左下", "右下"])) {
            XCTAssertEqual(
                point.x, Double(corner.0) / Double(view.width), accuracy: 1e-9,
                "\(name)：\(label)角 x", file: file, line: line)
            XCTAssertEqual(
                point.y, Double(corner.1) / Double(view.height), accuracy: 1e-9,
                "\(name)：\(label)角 y", file: file, line: line)
        }
        await session.teardown()
    }

    /// 整屏 4032×756（宽是半屏的两倍多）比应答尺寸的上限（一条边 3840，内容源出得了的最宽）还宽：应答
    /// 等比缩小的 3840×720，车机把它放大 5% 铺回屏区——照车机那头的算法视图是 4031×756（宽差一个像素，
    /// 留边不到一个像素，算 0）。首帧校验和四角的触控都对。
    /// 上限还是 4096 的时候这里应答 4032×752、逐像素上屏——可内容源出不了那么宽，实际是黑屏。
    func testFullWidthScreenFarBeyondTheDeclaredCapability() async throws {
        try await check(
            Expectation(requested: (4032, 756), stream: (3840, 720), view: (4031, 756), offset: (0, 0)))
    }

    /// 宿声明的能力上限那个尺寸本身：宽已对齐，逐像素上屏，上下各留 2 像素。
    func testAtTheDeclaredCapability() async throws {
        try await check(
            Expectation(requested: (2016, 756), stream: (2016, 752), view: (2016, 752), offset: (0, 2)))
    }

    /// 比上限宽、而且宽高都不是 16 的倍数（2348×756）：应答 2336×752，车机把它放大约 0.5% 铺满宽度
    /// （视图 2348×755，不再是逐像素），没有留边偏移。触控按这个视图换算，四角仍然对。
    func testAboveTheDeclaredCapabilityWithNeitherSideAligned() async throws {
        try await check(
            Expectation(requested: (2348, 756), stream: (2336, 752), view: (2348, 755), offset: (0, 0)))
    }

    /// 宽高都已经是 16 的倍数的大屏：原样应答，没有留边。
    func testAnAlignedWideScreenIsAnsweredAsIs() async throws {
        try await check(
            Expectation(requested: (3840, 720), stream: (3840, 720), view: (3840, 720), offset: (0, 0)))
    }

    /// 一组 11 个屏幕尺寸。我们不靠写死预设表：车机在视频配置里要多大，就应答向下取到 16 的
    /// 倍数的尺寸。这里把这 11 个尺寸逐个当成车机的请求走一遍：应答、车机视图、首帧尺寸校验、四角触控。
    ///
    /// 其中 8 个宽高本来就是 16 的倍数，原样应答、逐像素上屏、没有留边。另外 3 个只有宽不是 16 的倍数：
    /// 1908×672、1848×672、2348×816，应答的宽各少 4、8、12 像素，
    /// 画面逐像素上屏，左右各留 2、4、6 像素。头尾两个在真接收端上验过，其余只有这里的仿真。
    func testEveryTestedScreenSize() async throws {
        let presets: [Expectation] = [
            Expectation(requested: (1908, 672), stream: (1904, 672), view: (1904, 672), offset: (2, 0)),
            Expectation(requested: (2348, 816), stream: (2336, 816), view: (2336, 816), offset: (6, 0)),
            Expectation(requested: (1904, 672), stream: (1904, 672), view: (1904, 672), offset: (0, 0)),
            Expectation(requested: (1848, 672), stream: (1840, 672), view: (1840, 672), offset: (4, 0)),
            Expectation(requested: (1824, 592), stream: (1824, 592), view: (1824, 592), offset: (0, 0)),
            Expectation(requested: (1840, 608), stream: (1840, 608), view: (1840, 608), offset: (0, 0)),
            Expectation(requested: (1888, 656), stream: (1888, 656), view: (1888, 656), offset: (0, 0)),
            Expectation(requested: (1840, 640), stream: (1840, 640), view: (1840, 640), offset: (0, 0)),
            Expectation(requested: (800, 448), stream: (800, 448), view: (800, 448), offset: (0, 0)),
            Expectation(requested: (1280, 720), stream: (1280, 720), view: (1280, 720), offset: (0, 0)),
            Expectation(requested: (1280, 480), stream: (1280, 480), view: (1280, 480), offset: (0, 0)),
        ]
        for preset in presets { try await check(preset) }
    }

    /// 车机要的比上限（一条边 3840）大得多——这里是 7680×1440：应答等比缩小一半的 3840×720，车机把它放大
    /// 两倍铺回屏区（视图 7680×1440，没有留边）。首帧校验和四角的触控照样对。
    func testARequestBeyondTheSafetyBoundIsAnsweredWithAScaledDownStream() async throws {
        try await check(
            Expectation(requested: (7680, 1440), stream: (3840, 720), view: (7680, 1440), offset: (0, 0)))
    }
}
