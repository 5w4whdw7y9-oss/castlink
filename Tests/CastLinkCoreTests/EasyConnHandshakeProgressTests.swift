import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 握手到时限时，现场记录里记着走到了哪一步（`easyconn.handshake.timeout`）。
///
/// 车机连回来了一部分就不往下走，报出去的只是一个超时；记录里要分得出卡在哪个口：四条连接各自到没到、
/// 视频配置到没到、按车机建连的先后头一样没到的是什么。车机是照脚本走到某一步就停下的假车机，
/// 连接都留着不关（关了就是「握手途中断线」，那是另一种结局）。
final class EasyConnHandshakeProgressTests: XCTestCase {
    /// 车机走到哪一步之后停下。
    private enum Stop {
        /// 业务口第一条连上、握完手，不建第二条。
        case afterC2P
        /// 业务口两条都好了，不连控制口。
        case afterP2C
        /// 控制口连上了，不发视频配置。
        case afterControl
        /// 视频配置发了、应答也收到了，不连画面口。
        case afterConfig
    }

    private struct Rig {
        let wire = InMemoryFabric()
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let env: RuntimeEnv
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
        }

        /// 起一台走到 `stop` 就停下的车机。返回的信号在它走完最后一步时发出。
        func startCar(stoppingAt stop: Stop) -> OneShotSignal {
            let (wire, held, stopped) = (self.wire, HeldConnections(), OneShotSignal())
            let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
            wire.serve(TransportEndpoint(peer.id)) { invite in
                Task {
                    _ = held  // 车机这一头的连接留到用例结束
                    _ = try? await ChannelReader(invite).nextBusiness()
                    try? await invite.send(
                        EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
                    await invite.close()

                    guard let c2p = try? await wire.connect(to: TransportEndpoint("phone:10922")) else {
                        return
                    }
                    held.add(c2p)
                    let c2pReader = ChannelReader(c2p)
                    try? await c2p.send(EasyConnFraming.business(0x10000))
                    _ = try? await c2pReader.nextBusiness()  // 0x10001
                    if stop == .afterC2P { return stopped.fire() }

                    try? await c2p.send(EasyConnFraming.business(0x10010, Data("{}".utf8)))
                    _ = try? await c2pReader.nextBusiness()  // 0x10011
                    guard let p2c = try? await wire.connect(to: TransportEndpoint("phone:10922")) else {
                        return
                    }
                    held.add(p2c)
                    try? await p2c.send(EasyConnFraming.business(0x20000))
                    _ = try? await ChannelReader(p2c).nextBusiness()  // 0x20001
                    if stop == .afterP2C { return stopped.fire() }

                    guard let ctrl = try? await wire.connect(to: TransportEndpoint("phone:10711")) else {
                        return
                    }
                    held.add(ctrl)
                    if stop == .afterControl { return stopped.fire() }

                    try? await ctrl.send(EasyConnFraming.control(0x10, config))
                    _ = try? await ChannelReader(ctrl).nextControl()  // 0x11
                    stopped.fire()
                }
            }
            return stopped
        }

        /// 握手时限 400 毫秒；不重发邀请、不判活，时钟上只有握手自己的定时器。
        func startConnecting() -> Task<any SinkSession, any Error> {
            let sink = EasyConnReverseSink(
                handshakeTimeoutNanos: 400_000_000, livenessTimeout: nil, inviteRetryInterval: nil)
            let (peer, env) = (self.peer, self.env)
            return Task { try await sink.connect(to: peer, env: env) }
        }
    }

    /// 车机走到 `stop` 停下，握手到时限：报超时，记录里是这些。
    /// - Parameter timers: 宿停在这一步时时钟上挂着的定时器（毫秒）。控制口连上之后多一个等视频配置的。
    private func assertTimeoutNote(
        stoppingAt stop: Stop, timers: [Int64], waitingFor: String, arrived: [String],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let rig = Rig()
        let stopped = rig.startCar(stoppingAt: stop)
        let connecting = rig.startConnecting()
        _ = try await withTimeout("车机走到该停的那一步", seconds: 10) { await stopped.wait() }
        let clock = rig.clock
        let expected = timers.map { TimeSpan.milliseconds($0) }
        try await waitUntil("宿停在等下一步", timeoutSeconds: 10) { clock.pendingDelays == expected }

        rig.clock.advance(by: .milliseconds(400))
        do {
            let session = try await withTimeout("握手到时限", seconds: 10) { try await connecting.value }
            await session.teardown()
            XCTFail("车机没走完，不该连上", file: file, line: line)
        } catch ProtocolError.timedOut {
            // 报出去的就是一个超时。
        }
        let noted = rig.notes.notes(about: "easyconn.handshake.timeout")
        XCTAssertEqual(noted.count, 1, file: file, line: line)
        guard let note = noted.first else { return }
        XCTAssertEqual(note["peer"], rig.peer.id, file: file, line: line)
        XCTAssertEqual(note["waitingFor"], waitingFor, file: file, line: line)
        let steps = ["c2p", "p2c", "control", "config", "video"]
        XCTAssertEqual(
            steps.filter { note[$0] == "true" }, arrived, "到了的", file: file, line: line)
        XCTAssertEqual(
            steps.filter { note[$0] == "false" }, steps.filter { !arrived.contains($0) }, "没到的",
            file: file, line: line)
        XCTAssertEqual(note["rejectedCallbacks"], "0", file: file, line: line)
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.callback.missing").count, 0,
            "车机连回来过，不是「答应了却没有反连」", file: file, line: line)
    }

    func testStoppedAfterTheFirstBusinessConnection() async throws {
        try await assertTimeoutNote(stoppingAt: .afterC2P, timers: [400], waitingFor: "p2c", arrived: ["c2p"])
    }

    func testStoppedAfterBothBusinessConnections() async throws {
        try await assertTimeoutNote(
            stoppingAt: .afterP2C, timers: [400], waitingFor: "control", arrived: ["c2p", "p2c"])
    }

    func testStoppedAfterTheControlConnectionWithoutAVideoConfig() async throws {
        try await assertTimeoutNote(
            stoppingAt: .afterControl, timers: [400, 400], waitingFor: "config",
            arrived: ["c2p", "p2c", "control"])
    }

    func testStoppedAfterTheVideoConfigWithoutAVideoConnection() async throws {
        try await assertTimeoutNote(
            stoppingAt: .afterConfig, timers: [400, 400], waitingFor: "video",
            arrived: ["c2p", "p2c", "control", "config"])
    }

    /// 走完了的握手不记这一笔。
    func testACompletedHandshakeLeavesNoTimeoutNote() async throws {
        let rig = Rig()
        VirtualEasyConnCar(pullCount: 1).start(
            env: RuntimeEnv(clock: rig.clock, random: DeterministicRandom(), fabric: rig.wire))
        let connecting = rig.startConnecting()
        let session = try await withTimeout("连上", seconds: 10) { try await connecting.value }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.handshake.timeout").count, 0)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.connected").count, 1)
        await session.teardown()
    }
}

/// 假车机这一头建起来的连接：留着引用，握手期间不让它们被收走。
private final class HeldConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [any Transport] = []

    func add(_ transport: any Transport) { lock.withLock { held.append(transport) } }
}
