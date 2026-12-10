import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 浏览器接收端按来源地址收连接，带着编排器的整条路。
///
/// 手机上的接收页谁打开都能看、能点——同一个网络里的另一台设备什么都不用知道。给了判断（`viewerAdmission`）
/// 之后，不收的那一台一帧画面都拿不到、一下也点不了；该看的那一位不受打扰。最后一条是对照：不给判断时
/// 陌生人确实看得到、点得了（这就是要有这道判断的原因，也是没给判断的接法上还留着的口子）。
///
/// 只分得出「从哪儿来」。共用的 Wi‑Fi 上车机和旁人在同一个网段，按地址分不开——那一层（口令，或者在手机上
/// 逐个放行）还没有做。
final class BrowserViewerAdmissionScenarioTests: XCTestCase {
    /// 车机（该收的那一台）和同一个网络里的另一台。
    private static let car = "172.20.10.2"
    private static let stranger = "172.20.10.7"

    private struct Running {
        let world: FaultWorld
        let viewers: ScriptedBrowserViewers
        let strangers: ScriptedBrowserViewers
        let source: ScriptedSource
        let log: SessionLog
        let run: Outcome<Void>

        /// 接收端记过的「没收」：每条写成「名字=值」的一串。
        var rejections: [[String]] {
            world.notes.notes(about: "browser.viewer.rejected").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }
            }
        }
    }

    private func startStreaming(admission: PeerAdmission?) async throws -> Running {
        let world = FaultWorld(seed: 1)
        var configuration = BrowserHTTPListener.Configuration()
        configuration.additionalHosts = ["phone"]
        configuration.requestHeadTimeout = .milliseconds(300)
        configuration.viewerAdmission = admission
        let sink = BrowserReceiverSink.http(
            port: 8080, bind: "phone",
            preferred: NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true),
            configuration: configuration)
        let source = ScriptedSource(audio: true)
        let log = SessionLog()
        let env = world.env
        let peer = DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: sink.id)
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, maxReconnects: 2, backoff: .milliseconds(5),
                onEvent: { log.record($0) })
        }
        try await waitUntil("开始推流") { log.count("streaming") >= 1 || run.isDone }
        if let error = run.error { throw error }
        source.startTicking(audio: true)
        return Running(
            world: world, viewers: ScriptedBrowserViewers(fabric: world.wire, address: Self.car),
            strangers: ScriptedBrowserViewers(fabric: world.wire, address: Self.stranger), source: source,
            log: log, run: run)
    }

    private func stop(_ running: Running, file: StaticString = #filePath, line: UInt = #line) async throws {
        running.run.cancel()
        await running.source.stop()
        try await waitForWindDown(running.run, "喊停后编排器收尾", file: file, line: line)
    }

    /// 等这一群观众里的第 `viewer` 位收到至少 `count` 帧，并核对他看到的画面从关键帧开始、一帧不坏。
    private func assertCleanPicture(
        _ viewers: ScriptedBrowserViewers, viewer: Int, atLeast count: Int, _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil("\(what)：收到 \(count) 帧", file: file, line: line) {
            await viewers.frames(viewer).count >= count
        }
        let frames = await viewers.frames(viewer)
        XCTAssertTrue(
            frames.firstIsKeyframe && frames.isClean, "\(what)：看到的 \(frames.summary)", file: file, line: line)
    }

    /// 车机在看。陌生人一次次来连推流：握手都等不到应答，一帧也拿不到；车机的画面照常、点得了；
    /// 接收端把被拒的记了下来。收尾之后什么都不剩。
    func testAStrangerNeverGetsAFrameAndTheCarKeepsWatching() async throws {
        let running = try await startStreaming(admission: PeerAdmissions.only([Self.car]))
        let listening = try XCTUnwrap(running.world.notes.notes(about: "browser.receiver.listening").first)
        XCTAssertEqual(listening["viewerAdmission"], "1")
        let viewers = running.viewers
        let car = try await viewers.join()
        try await assertCleanPicture(viewers, viewer: car, atLeast: 20, "车机收看")

        for attempt in 1...5 {
            do {
                _ = try await running.strangers.join()
                XCTFail("第 \(attempt) 次：陌生人不该连得上推流")
            } catch {}
        }
        XCTAssertEqual(running.strangers.count, 0, "陌生人一位都没进来")
        XCTAssertEqual(
            running.rejections, (1...5).map { ["port=http", "from=\(Self.stranger)", "n=\($0)"] })

        let seen = await viewers.frames(car).count
        try await assertCleanPicture(viewers, viewer: car, atLeast: seen + 40, "陌生人来过之后车机照常收看")
        await viewers.browser(car).sendTouch(id: 5, x: 0.25, y: 0.5)
        await viewers.browser(car).sendTouchRelease()
        let source = running.source
        try await waitUntil("车机的触控回注到内容源") { source.touchPhases == ["began:0", "ended:0"] }
        XCTAssertFalse(running.run.isDone)

        try await stop(running)
        XCTAssertEqual(running.log.events, ["connecting(0)", "connected", "streaming"])
        await viewers.shutdown()
        await running.strangers.shutdown()
        await running.world.assertNothingLeftBehind("陌生人被挡在外面、车机照常收看之后")
    }

    /// 一个观众都还没有的时候陌生人先来：照样进不来；之后车机来，从关键帧看起。
    func testAStrangerArrivingFirstDoesNotGetIn() async throws {
        let running = try await startStreaming(admission: PeerAdmissions.only([Self.car]))
        do {
            _ = try await running.strangers.join()
            XCTFail("陌生人不该连得上推流")
        } catch {}
        let car = try await running.viewers.join()
        try await assertCleanPicture(running.viewers, viewer: car, atLeast: 20, "车机后到")
        XCTAssertEqual(running.rejections.count, 1)

        try await stop(running)
        await running.viewers.shutdown()
        await running.strangers.shutdown()
        await running.world.assertNothingLeftBehind("陌生人先到、车机后到之后")
    }

    /// 陌生人一条接一条来连的时候喊停：收得了尾，什么都不剩。
    func testStoppingWhileStrangersKeepKnocking() async throws {
        let running = try await startStreaming(admission: PeerAdmissions.only([Self.car]))
        let car = try await running.viewers.join()
        try await assertCleanPicture(running.viewers, viewer: car, atLeast: 10, "车机收看")

        let strangers = running.strangers
        let knocking = Outcome<Int> {
            var attempts = 0
            // 喊停之后监听口关了，这里连不上也照样抛错；数够了就收工。
            while attempts < 400, !Task.isCancelled {
                _ = try? await strangers.join()
                attempts += 1
            }
            return attempts
        }
        let world = running.world
        try await waitUntil("陌生人已经来了好一阵") {
            world.notes.notes(about: "browser.viewer.rejected").count >= 8
        }
        try await stop(running)
        knocking.cancel()
        try await waitUntil("陌生人收工") { knocking.isDone }
        await running.viewers.shutdown()
        await strangers.shutdown()
        await running.world.assertNothingLeftBehind("陌生人连着的时候喊停之后")
    }

    /// 对照：不给判断的时候，陌生人打开就能看、能点——他点的那一下一样回注给内容源。
    func testWithoutAnAdmissionAStrangerWatchesAndTouches() async throws {
        let running = try await startStreaming(admission: nil)
        let listening = try XCTUnwrap(running.world.notes.notes(about: "browser.receiver.listening").first)
        XCTAssertEqual(listening["viewerAdmission"], "0")
        let stranger = try await running.strangers.join()
        try await assertCleanPicture(running.strangers, viewer: stranger, atLeast: 20, "陌生人收看")
        await running.strangers.browser(stranger).sendTouch(id: 5, x: 0.25, y: 0.5)
        await running.strangers.browser(stranger).sendTouchRelease()
        let source = running.source
        try await waitUntil("陌生人的触控也回注到内容源") { source.touchPhases == ["began:0", "ended:0"] }
        XCTAssertEqual(running.rejections, [], "没有判断，也就没有「没收」")

        try await stop(running)
        await running.strangers.shutdown()
        await running.world.assertNothingLeftBehind("对照：陌生人看过、点过之后")
    }
}
