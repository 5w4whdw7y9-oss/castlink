import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 车机请手机停止投屏（C2P `0x106F0`，司机在车机上退出投屏、车机换别的连接时发）：亿连宿这一层怎么办。
///
/// 收到就该停投，这一台不再自动连回去。以前这条命令落进
/// 「不认得的都回不支持」，随后车机关了连接，我们当成掉线去重连——把它刚退出的投屏又拉回来。现在：回
/// `0x106F1`，这条会话到此为止，`terminalFailure` 是 `ReceiverAskedToStop`（不是失败），编排器据此不重连。
/// 编排器、控制器那两层各有各的用例；这里用真的亿连宿对虚拟车机。
final class EasyConnStopRequestTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        // 判了失败的会话「连接留着晚点关」照产品的默认开着：要看的正是这一种收场不走那条路。
        let sink = EasyConnReverseSink(
            prefetch: 0, pullHoldNanos: 0, audioCushion: nil,
            liveness: EasyConnLiveness(p2cHeartbeatInterval: nil), inviteCooldown: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: false,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                heartbeatInterval: nil)
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            car.start(
                env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric.host("car")))
        }

        func connect() async throws -> any SinkSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            return try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
        }
    }

    /// 车机发 `0x106F0`：我们回 `0x106F1`（不是「不支持」），会话报自己到此为止，原因是「接收端要求停的」。
    /// 真车问完自己不关连接，四条连接由我们这头收尾时当场关——不留着晚点关，那是给掉线预备的。
    func testTheRequestIsAnsweredAndTheSessionEndsSayingTheReceiverAskedToStop() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        XCTAssertNil(session.terminalFailure)

        let answer = try await withTimeout("车机等到手机的应答", seconds: 10) {
            await rig.car.requestStop()
        }
        XCTAssertEqual(answer, 0x106F1, "回的是「照办」，不是「不支持」（0x80000010）")
        try await withTimeout("会话报自己到此为止", seconds: 10) { await session.closed() }
        XCTAssertTrue(
            session.terminalFailure is ReceiverAskedToStop,
            "原因是：\(String(describing: session.terminalFailure))")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.stop.requested").map { $0["answered"] }, ["0x106f1"])
        let answers = await rig.car.mirror.stopRequestAnswers
        XCTAssertEqual(answers, [0x106F1])

        await session.teardown()
        try await waitUntil("我们这头把业务口关了，车机读到了头", timeoutSeconds: 10) {
            await rig.car.mirror.c2pEnded
        }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.held").count, 0, "连接当场关，不留着晚点关")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.car.notActivated").count, 0)
    }

    /// 车机上层等到应答就自己把四条连接关了的那一种：哪条口先读到头都还是「接收端要求停的」，不是掉线——
    /// `terminalFailure` 在应答之前就定了。
    func testTheCarClosingRightAfterTheAnswerStillCountsAsAskedToStop() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let answer = try await withTimeout("车机等到手机的应答", seconds: 10) {
            await rig.car.requestStop(closing: true)
        }
        XCTAssertEqual(answer, 0x106F1)
        try await withTimeout("会话报自己到此为止", seconds: 10) { await session.closed() }
        XCTAssertTrue(session.terminalFailure is ReceiverAskedToStop)
        await session.teardown()
        XCTAssertTrue(session.terminalFailure is ReceiverAskedToStop, "收尾之后读到的还是它")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.held").count, 0)
    }

    /// 对照：车机没发那一句、只是把连接断了（掉线）——没有这个原因，编排器照常重连。
    func testAPlainDropIsNotMistakenForAStopRequest() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        await rig.car.dropSession()
        try await withTimeout("会话报自己断了", seconds: 10) { await session.closed() }
        XCTAssertNil(session.terminalFailure)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.stop.requested").count, 0)
        await session.teardown()
    }
}
