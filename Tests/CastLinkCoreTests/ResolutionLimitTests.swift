import BrowserReceiver
import CarLifeSink
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 画面尺寸的等比收紧，以及两种「自己定尺寸」的接收端按上限缩小之后的实际行为。
final class ResolutionLimitTests: XCTestCase {
    private func fit(_ width: Int, _ height: Int, into maxWidth: Int, _ maxHeight: Int) -> [Int] {
        let size = VideoGeometry.fit(width: width, height: height, maxWidth: maxWidth, maxHeight: maxHeight)
        return [size.width, size.height]
    }

    func testSizesInsideTheBoxAreLeftAlone() {
        XCTAssertEqual(fit(1280, 720, into: 1920, 1080), [1280, 720])
        XCTAssertEqual(fit(1920, 1080, into: 1920, 1080), [1920, 1080], "正好贴边也不动")
        XCTAssertEqual(fit(801, 481, into: 1920, 1080), [801, 481], "在框内的奇数尺寸原样返回，不擅自取偶")
    }

    func testLargerSizesShrinkKeepingTheAspectRatio() {
        XCTAssertEqual(fit(1920, 1080, into: 1280, 720), [1280, 720])
        XCTAssertEqual(fit(3840, 2160, into: 1920, 1080), [1920, 1080])
        XCTAssertEqual(fit(2400, 1080, into: 1280, 720), [1280, 576], "超宽屏：宽度先顶到框")
        XCTAssertEqual(fit(1080, 1920, into: 1280, 720), [404, 720], "竖屏：高度先顶到框，405 取偶为 404")
        XCTAssertEqual(fit(1904, 672, into: 1280, 720), [1280, 450], "451.76 向下取整再取偶")
    }

    /// 扫一遍各种尺寸：在框内的原样返回；超出的缩进框里、宽高为偶数、宽高比基本不变、至少有一边顶到框。
    func testEverySizeEndsUpInsideTheBoxWithItsAspectRatio() {
        let (maxWidth, maxHeight) = (1280, 720)
        for width in stride(from: 16, through: 4000, by: 97) {
            for height in stride(from: 16, through: 3000, by: 89) {
                let size = VideoGeometry.fit(
                    width: width, height: height, maxWidth: maxWidth, maxHeight: maxHeight)
                let label = "\(width)x\(height) → \(size.width)x\(size.height)"
                guard width > maxWidth || height > maxHeight else {
                    XCTAssertEqual([size.width, size.height], [width, height], label)
                    continue
                }
                XCTAssertLessThanOrEqual(size.width, maxWidth, label)
                XCTAssertLessThanOrEqual(size.height, maxHeight, label)
                XCTAssertEqual(size.width % 2, 0, label)
                XCTAssertEqual(size.height % 2, 0, label)
                XCTAssertTrue(size.width == maxWidth || size.height == maxHeight, "至少一边顶到框：\(label)")
                // 取整最多让每一边差 2 个像素：交叉相乘的差不超过两边各差 2 像素造成的量。
                XCTAssertLessThanOrEqual(
                    abs(size.width * height - size.height * width), 2 * (width + height), "宽高比：\(label)")
            }
        }
    }

    func testDegenerateInputsAreLeftAlone() {
        XCTAssertEqual(fit(0, 1080, into: 1280, 720), [0, 1080])
        XCTAssertEqual(fit(1920, -1, into: 1280, 720), [1920, -1])
        XCTAssertEqual(fit(1920, 1080, into: 0, 720), [1920, 1080], "框不合法就不收紧")
        XCTAssertEqual(fit(100_000, 2, into: 1280, 720), [1280, 2], "极扁的画面：高度至少 2")
    }

    func testCapabilitiesAndFormatsShrinkOnlyTheirSize() {
        let capabilities = SinkCapabilities(
            codecs: [.h264, .h265], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, wantsAudio: true,
            sendsInput: true)
        XCTAssertEqual(
            capabilities.limitingResolution(maxWidth: 1280, maxHeight: 720),
            SinkCapabilities(
                codecs: [.h264, .h265], maxWidth: 1280, maxHeight: 720, maxFPS: 60, wantsAudio: true,
                sendsInput: true))
        let format = NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h265, hasAudio: true)
        XCTAssertEqual(
            format.limitingResolution(maxWidth: 1280, maxHeight: 720),
            NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h265, hasAudio: true))
        XCTAssertEqual(format.limitingResolution(maxWidth: 4000, maxHeight: 4000), format)
    }

    // MARK: CarLife

    /// CarLife 的画面尺寸是手机告诉车机的：收紧之后，车机被告知的、会话报给内容源的、触控换算用的，都是新尺寸。
    func testCarLifeTellsTheCarTheShrunkSize() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualCarLifeCar(screenWidth: 800, screenHeight: 480, frameTarget: 1)
        car.start(env: env)

        let original = CarLifeSink()
        let limited = try XCTUnwrap(
            original.limitingResolution(maxWidth: 1280, maxHeight: 720) as? CarLifeSink)
        XCTAssertEqual(limited.capabilities.maxWidth, 1280)
        XCTAssertEqual(limited.capabilities.maxHeight, 720)
        XCTAssertEqual(original.capabilities.maxWidth, 1920, "原来的那个不变")
        XCTAssertEqual(limited.capabilities.maxFPS, original.capabilities.maxFPS)

        var peers: [DiscoveredPeer] = []
        for await peer in limited.discover(env: env) { peers.append(peer) }
        let session = try await limited.connect(to: try XCTUnwrap(peers.first), env: env)
        XCTAssertEqual(session.negotiated.width, 1280)
        XCTAssertEqual(session.negotiated.height, 720)

        // 车机拿手机回的尺寸当触控坐标系，按下的是那个坐标系的中心；手机这边仍然换算成正中间。
        let inputs = StreamLog(session.inputEvents)
        try await waitUntil("车机开始投屏") { inputs.elements.contains(.keyframeRequest) }
        let startCode = Data([0, 0, 0, 1])
        let keyframe =
            startCode + Data([0x67, 0x42, 0x00, 0x1F]) + startCode + Data([0x68, 0xCE, 0x3C]) + startCode
            + Data([0x65, 0x88, 0x01])
        try await session.send(
            .video(VideoFrame(codec: .h264, annexB: keyframe, ptsNanos: 0, keyframe: true)))
        try await waitUntil("车机回传按下") {
            inputs.elements.contains { if case .touch = $0 { return true } else { return false } }
        }
        let touch = inputs.elements.compactMap { event -> TouchEvent? in
            if case .touch(let touch) = event { return touch }
            return nil
        }.first
        XCTAssertEqual(try XCTUnwrap(touch).point.x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(touch).point.y, 0.5, accuracy: 1e-9)
        await session.teardown()
    }

    func testCarLifeLimitLargerThanItsOwnSizeChangesNothing() {
        let limited = CarLifeSink().limitingResolution(maxWidth: 3840, maxHeight: 2160)
        XCTAssertEqual(limited.capabilities, CarLifeSink().capabilities)
    }

    // MARK: 浏览器接收页

    func testBrowserReceiverSessionReportsTheShrunkFormat() async throws {
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        let listener = InMemoryBrowserListener()
        let original = BrowserReceiverSink(
            preferred: NegotiatedFormat(
                width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: true),
            nowMicros: { 1_000 }, makeListener: { _ in listener })
        let limited = original.limitingResolution(maxWidth: 1280, maxHeight: 720)
        XCTAssertEqual(limited.id, original.id)
        XCTAssertEqual(limited.capabilities.maxWidth, 1280)
        XCTAssertEqual(limited.capabilities.codecs, original.capabilities.codecs)

        var peers: [DiscoveredPeer] = []
        for await peer in limited.discover(env: env) { peers.append(peer) }
        let session = try await limited.connect(to: try XCTUnwrap(peers.first), env: env)
        XCTAssertEqual(
            session.negotiated,
            NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true),
            "内容源按这个尺寸出画面；帧率、编码、声音不变")
        await session.teardown()

        let untouched = try await original.connect(to: try XCTUnwrap(peers.first), env: env)
        XCTAssertEqual(untouched.negotiated.width, 1920, "原来的那个不受影响")
        await untouched.teardown()
    }
}
