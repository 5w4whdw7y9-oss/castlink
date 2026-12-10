import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 车机对 iPhone 首帧的 SPS 尺寸校验，端到端：协商出的码流尺寸必须让真码流过得了这道校验。
/// 虚拟车机照真车的屏区（1908×672）开启校验。
final class EasyConnFirstFrameTests: XCTestCase {
    private func waitUntil(
        _ what: String, _ condition: @Sendable () async -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        for _ in 0..<2000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("等待超时：\(what)", file: file, line: line)
    }

    private func connect(
        pullCount: Int, notes: RecordingNotes? = nil
    ) async throws -> (VirtualEasyConnCar, any SinkSession) {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
        let car = VirtualEasyConnCar(
            width: 1908, height: 672, pullCount: pullCount, enforceFirstFrameCheck: true)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        return (car, session)
    }

    private func video(_ annexB: Data, keyframe: Bool) -> MediaFrame {
        .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: keyframe))
    }

    /// 源按协商尺寸（1904×672）出图 → SPS 的宏块尺寸 = 应答尺寸 → 车机放行并上屏；
    /// 触控落在 1904×672 的视图里，点正中回传的就是正中。
    func testStreamAtNegotiatedSizePassesTheCarCheck() async throws {
        let (car, session) = try await connect(pullCount: 2)
        XCTAssertEqual(session.negotiated.width, 1904, "1908 向下取到 16 的倍数")
        XCTAssertEqual(session.negotiated.height, 672)

        let format = session.negotiated
        try await session.send(
            video(
                SyntheticH264.keyframe(displayWidth: format.width, displayHeight: format.height),
                keyframe: true))
        try await session.send(video(Data([0, 0, 0, 1, 0x41, 0x9A, 0x01]), keyframe: false))

        await waitUntil("车机上屏 2 帧") { await car.recorder.videoCount() == 2 }
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "首帧校验不应丢帧")
        let replied = await car.mirror.repliedSize
        XCTAssertTrue(try XCTUnwrap(replied) == (1904, 672), "应答的是宏块对齐的码流尺寸")
        let view = await car.mirror.viewSize
        XCTAssertTrue(try XCTUnwrap(view) == (1904, 672), "高已对齐 → 视图不缩放，逐像素上屏")

        var touch: TouchEvent?
        for await event in session.inputEvents {
            if case .touch(let value) = event {
                touch = value
                break
            }
        }
        let point = try XCTUnwrap(touch).point
        XCTAssertEqual(point.x, 0.5, accuracy: 0.001)
        XCTAssertEqual(point.y, 0.5, accuracy: 0.001)
        await session.teardown()
    }

    /// 反例：源若按车机请求的原始尺寸（1908×672）出图，编码宽被向上取到 1920——与应答的 1904 对不上，
    /// 车机一帧都解不了。以前这些帧照发，车机一帧一帧地丢，一直黑屏；现在宿自己不发，并记一笔
    /// 「源出的是多大、车机要的是多大」（同一个尺寸只记一次）。源改按协商尺寸出，画面就来。
    func testStreamAtUnalignedRequestedSizeIsHeldBackUntilTheSourceMatches() async throws {
        let notes = RecordingNotes()
        let (car, session) = try await connect(pullCount: 1, notes: notes)
        for _ in 0..<3 {
            try await session.send(
                video(SyntheticH264.keyframe(displayWidth: 1908, displayHeight: 672), keyframe: true))
        }
        try await session.send(
            video(SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672), keyframe: true))

        await waitUntil("尺寸对的那一帧上屏") { await car.recorder.videoCount() == 1 }
        let timeline = await car.mirror.videoTimeline
        XCTAssertEqual(timeline, ["应答 1904×672", "关键帧 1904×672"], "对不上的三帧没有发给车机")
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        let mismatches = notes.notes(about: "easyconn.video.size.mismatch")
        XCTAssertEqual(mismatches.count, 1, "同一个对不上的尺寸只记一笔")
        XCTAssertEqual(mismatches.first?["coded"], "1920x672")
        XCTAssertEqual(mismatches.first?["negotiated"], "1904x672")
        XCTAssertEqual(notes.notes(about: "easyconn.video.size.matched").first?["dropped"], "3")
        await session.teardown()
    }

    /// 车机自己的首帧校验还在：没有参数集的帧宿判断不了、照发，车机把它当首帧校验，不放行。
    func testAFirstFrameWithoutParameterSetsIsStillRejectedByTheCar() async throws {
        let (car, session) = try await connect(pullCount: 1)
        try await session.send(video(Data([0, 0, 0, 1, 0x65, 0x88, 0x01]), keyframe: true))
        await waitUntil("车机拒掉这一帧") { await car.mirror.rejectedFrames == 1 }
        let shown = await car.recorder.videoCount()
        XCTAssertEqual(shown, 0)
        await session.teardown()
    }

    /// 合成 SPS 的字节与参考实现逐字节一致（参考值的显示尺寸已用 ffprobe 读回确认）。
    func testSyntheticParameterSetsMatchVerifiedReference() {
        let vectors: [(width: Int, height: Int, hex: String)] = [
            (1908, 672, "6742c028da01e01579f4"),
            (2016, 756, "6742c028da01f8187e74"),
            (1904, 672, "6742c028da01dc1564"),
            (800, 480, "6742c028da0320f640"),
            (1280, 720, "6742c028da014016e4"),
            (854, 480, "6742c028da0360f79b40"),
        ]
        for vector in vectors {
            let sps = SyntheticH264.sps(displayWidth: vector.width, displayHeight: vector.height)
            XCTAssertEqual(
                sps.map { String(format: "%02x", $0) }.joined(), vector.hex,
                "\(vector.width)x\(vector.height)")
        }
    }
}
