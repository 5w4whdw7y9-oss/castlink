import CarLifeSink
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// CarLife 路径在各种故障下的表现。和亿连不同：CarLife 的画面是手机主动推的（不是车机来拉），
/// 七个通道端口整条会话期间一直监听着。
final class CarLifeFaultScenarioTests: XCTestCase {
    /// 握手时限给 3 秒，不压：这里的握手都是该成的，时间是真的，压到 0.3 秒的话机器一挤连不完就判失败。
    private func makeSink() -> CarLifeSink {
        CarLifeSink(handshakeTimeoutNanos: 3_000_000_000, random: { Data(repeating: 7, count: $0) })
    }

    private typealias Running = RunningCast<ScriptedCarLifeCar>

    private func startStreaming(seed: UInt64 = 1, prepare: (FaultWorld) -> Void = { _ in }) async throws
        -> Running
    {
        let world = FaultWorld(seed: seed)
        prepare(world)
        let car = ScriptedCarLifeCar(fabric: world.wire)
        try car.start()
        let sink = makeSink()
        return try await FaultScenarios.startStreaming(
            world: world, receiver: car, sink: sink,
            peer: DiscoveredPeer(id: "carlife-car:7999", name: "scripted", sinkID: sink.id))
    }

    // MARK: 没有故障时

    func testCleanSessionStreamsTouchesAndLeavesNothingBehind() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 40 帧") { (car.latestFrames?.count ?? 0) >= 40 }
        await car.sendTouch(action: 0, contacts: [(0, 400, 240)])
        await car.sendTouch(action: 2, contacts: [(0, 420, 250)])
        await car.sendTouch(action: 1, contacts: [(0, 420, 250)])
        let source = running.source
        try await waitUntil("触控回注到内容源") { source.touchPhases == ["began:0", "moved:0", "ended:0"] }

        try await FaultScenarios.stop(running)
        let frames = try XCTUnwrap(car.latestFrames)
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "车机收到的画面：\(frames.summary)")
        XCTAssertEqual(running.log.events, ["connecting(0)", "connected", "streaming"])
        XCTAssertEqual(source.heldSlots, [])
        await car.shutdown()
        await running.world.assertNothingLeftBehind("正常开停一次")
    }

    // MARK: 喊停

    private func startCar(_ world: FaultWorld) throws -> ScriptedCarLifeCar {
        let car = ScriptedCarLifeCar(fabric: world.wire)
        try car.start()
        return car
    }

    /// 画面在送、车机的触控在回的时候喊停，60 次。做法见 `FaultScenarios.stopRepeatedlyWhileStreaming`。
    func testStopWhileFramesAndTouchesFlowManyTimes() async throws {
        try await FaultScenarios.stopRepeatedlyWhileStreaming(
            rounds: 60, makeSink: { self.makeSink() },
            peerOf: { DiscoveredPeer(id: "carlife-car:7999", name: "scripted", sinkID: $0.id) },
            makeReceiver: { try self.startCar($0) },
            touch: { car, count in
                await car.sendTouch(action: count % 2 == 0 ? 0 : 1, contacts: [(0, 400, 240)])
            })
    }

    /// 握手每一步各卡住一次（连接变黑洞），卡住之后喊停。握手时限给 30 秒：喊停要在 3 秒内收尾，
    /// 只能靠真的打断那一步等待。做法见 `FaultScenarios.stopAtEveryHandshakeStep`。
    func testStopAtEveryHandshakeStepReturnsPromptly() async throws {
        let points = try await FaultScenarios.stopAtEveryHandshakeStep(
            expectedLinks: Self.handshakeLinks,
            makeSink: {
                CarLifeSink(handshakeTimeoutNanos: 30_000_000_000, random: { Data(repeating: 7, count: $0) })
            },
            peerOf: { DiscoveredPeer(id: "carlife-car:7999", name: "scripted", sinkID: $0.id) },
            makeReceiver: { try self.startCar($0) })
        XCTAssertGreaterThanOrEqual(points, 10, "握手里至少有 10 个可以卡住的位置")
    }

    // MARK: 握手每一步各断一次

    /// 一次握手里建立的连接：手机去敲车机的发现口，车机反连命令、视频、触控三条通道。
    private static let handshakeLinks = [
        "→carlife-car:7999#0", "←phone:7240#0", "←phone:8240#0", "←phone:9340#0",
    ]

    /// 连上车机的发现口、那一字节没发连接就没了：假车机不当它是敲门——不起会话，不来反连。之后真敲一次门，只有
    /// 这一次起了会话。当成敲门的话，那条多出来的会话的反连会落到手机下一趟的监听口上、和下一趟的通道混在一起
    /// （长压里在下面那条用例上撞到的偶发红就是这个）。
    func testAConnectionThatDiesBeforeTheKnockByteIsNotAKnock() async throws {
        let world = FaultWorld()
        let car = try startCar(world)
        let discovery = TransportEndpoint("carlife-car:7999")
        let dead = try await world.wire.connect(to: discovery)
        await dead.close()
        let knock = try await world.wire.connect(to: discovery)
        try await knock.send(Data([1]))
        // 车机按先后一条一条看：看完两条的时候，两条各算不算敲门都已经定了。
        try await waitUntil("车机把两条连接都看完了") { car.connectionsLookedAt == 2 }
        XCTAssertEqual(car.sessionCount, 1, "没发那一字节的那一条不算敲门")
        await knock.close()
        await car.shutdown()
        await world.assertNothingLeftBehind("一条没敲成的、一条敲成的")
    }

    func testConnectSurvivesACutAtEveryHandshakeStep() async throws {
        let outcomes = try await FaultScenarios.cutEveryHandshakeStep(
            expectedLinks: Self.handshakeLinks,
            makeSink: { self.makeSink() },
            peerOf: { DiscoveredPeer(id: "carlife-car:7999", name: "scripted", sinkID: $0.id) },
            makeReceiver: { world in
                let car = ScriptedCarLifeCar(fabric: world.wire)
                try car.start()
                return car
            })
        XCTAssertGreaterThanOrEqual(outcomes.count, 21, "握手里至少有 10 个可以断的位置、各两种断法")
        print(outcomes.joined(separator: "\n  "))
    }

    // MARK: 推流中掉线

    func testCarPowerOffMidStreamReconnectsFromAKeyframe() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 30 帧") { (car.latestFrames?.count ?? 0) >= 30 }
        await car.powerOff()
        try await FaultScenarios.assertPictureRecovers(car, afterSessions: 1, "车机断电")
        XCTAssertEqual(
            Array(running.log.events.prefix(7)),
            [
                "connecting(0)", "connected", "streaming", "interrupted", "connecting(1)", "connected",
                "streaming",
            ])
        XCTAssertGreaterThanOrEqual(running.source.keyframeRequests, 1, "重连后要向内容源要一个关键帧")
        try await FaultScenarios.stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("车机断电后重连再停")
    }

    /// 推流中单独把某一条通道复位（命令、视频、触控各试一次）。
    func testResetOfAnySingleChannelMidStreamReconnects() async throws {
        for endpoint in ["phone:7240#0", "phone:8240#0", "phone:9340#0"] {
            let running = try await startStreaming()
            let car = running.receiver
            try await waitUntil("车机收到 20 帧") { (car.latestFrames?.count ?? 0) >= 20 }
            let link = try XCTUnwrap(
                running.world.faults.links().first { $0.id.description == "←\(endpoint)" }, "找不到 \(endpoint)")
            await link.cut(.reset)
            try await FaultScenarios.assertPictureRecovers(car, afterSessions: 1, "复位 \(endpoint)")
            try await FaultScenarios.stop(running)
            await car.shutdown()
            await running.world.assertNothingLeftBehind("复位 \(endpoint) 后重连再停")
        }
    }

    /// 黑洞：画面是主动推的，发出去的被缓冲吃掉、吃满后 send 停滞，停滞满时限连接作废——
    /// 手机这头靠这个发现连接已死。
    func testBlackholeMidStreamIsNoticedAndReconnects() async throws {
        var faults = LinkFaults()
        faults.blackholeBufferBytes = 2048
        faults.sendStallLimit = .milliseconds(300)
        let running = try await startStreaming { $0.faults.inject(faults) }
        let car = running.receiver
        try await waitUntil("车机收到 20 帧") { (car.latestFrames?.count ?? 0) >= 20 }
        await running.world.faults.cutAll(.blackhole)
        let log = running.log
        try await waitUntil("黑洞之后手机应当自己发现连接已死", timeoutSeconds: 8) { log.count("interrupted") >= 1 }
        await car.powerOff()
        for link in running.world.faults.links() { await link.releasePeer() }
        try await FaultScenarios.assertPictureRecovers(car, afterSessions: 1, "黑洞")
        try await FaultScenarios.stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("黑洞后重连再停")
    }

    /// 车机一阵子不读视频通道再恢复：画面是推的，中间的帧排着队等，恢复后一帧不少、照样解得出来。
    func testCarThatStopsReadingForAWhileStillGetsACleanPicture() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 20 帧") { (car.latestFrames?.count ?? 0) >= 20 }
        let video = try XCTUnwrap(running.world.faults.links().first { $0.id.endpoint == "phone:8240" })
        video.stallSends()
        let (source, faults) = (running.source, running.world.faults)
        // 卡住生效的标志：这条通道上压着一次发不出去的发送。发送是一个接一个的，所以从这一刻起内容源出的帧
        // 一帧都过不去；这之前已经发出去、还在路上的那一两帧照样会到车机。所以不比帧数，比帧号：
        // 「卡住生效之后才出的帧」车机一帧都不该有。
        // （早先是卡住之后马上读车机的帧数，再比它变没变；限核加压的全量里撞到过一次 20 → 21，
        // 就是读数那一刻路上还有一帧。）
        try await waitUntil("视频通道上有一次发送卡住") { faults.census.parkedSends == 1 }
        let heldFrom = source.emittedFrames
        try await waitUntil("卡住期间内容源继续出了 60 帧") { source.emittedFrames >= heldFrom + 60 }
        let newest = car.latestFrames?.sequences.max() ?? -1
        XCTAssertLessThan(
            newest, heldFrom, "卡住生效时内容源出到第 \(heldFrom) 帧，之后出的车机一帧都不该收到；它收到的最新一帧是第 \(newest) 帧")
        XCTAssertEqual(faults.census.parkedSends, 1, "那次发送应当还卡着")
        let before = car.latestFrames?.count ?? 0
        video.resumeSends()
        try await waitUntil("恢复后车机又收到 80 帧") { (car.latestFrames?.count ?? 0) >= before + 80 }
        let frames = try XCTUnwrap(car.latestFrames)
        XCTAssertTrue(frames.isClean, "卡住再恢复之后：\(frames.summary)")
        XCTAssertEqual(car.sessionCount, 1, "只是卡了一下，不该重连")
        try await FaultScenarios.stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("卡住再恢复之后")
    }

    func testSlowJitteryFragmentedLinkStillDeliversACleanPicture() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(3)
        faults.jitter = .milliseconds(4)
        faults.inboundChunking = .random(1...7)
        faults.outboundChunking = .random(1...19)
        let running = try await startStreaming(seed: 20_240_602) { $0.faults.inject(faults) }
        let car = running.receiver
        try await waitUntil("车机收到 60 帧", timeoutSeconds: 60) { (car.latestFrames?.count ?? 0) >= 60 }
        await car.sendTouch(action: 0, contacts: [(0, 100, 240)])
        for step in 1..<10 { await car.sendTouch(action: 2, contacts: [(0, 100 + step * 10, 240)]) }
        await car.sendTouch(action: 1, contacts: [(0, 190, 240)])
        let source = running.source
        try await waitUntil("11 条触控全部回注", timeoutSeconds: 60) { source.touchPhases.count == 11 }
        XCTAssertEqual(source.touchPhases, ["began:0"] + Array(repeating: "moved:0", count: 9) + ["ended:0"])
        let frames = try XCTUnwrap(car.latestFrames)
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "慢而碎的链路上：\(frames.summary)")
        try await FaultScenarios.stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("慢而碎的链路")
    }

    // MARK: 触控回传中掉线

    func testFingersHeldWhenTheSessionDiesAreReleased() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 20 帧") { (car.latestFrames?.count ?? 0) >= 20 }
        await car.sendTouch(action: 0, contacts: [(0, 200, 240)])
        await car.sendTouch(action: 5 | (1 << 8), contacts: [(0, 200, 240), (1, 600, 240)])
        let source = running.source
        try await waitUntil("两根手指的按下回注到内容源") { source.heldSlots == [0, 1] }
        await car.powerOff()
        try await waitUntil("会话断开后两根手指都应被放开", timeoutSeconds: 8) { source.heldSlots.isEmpty }
        try await FaultScenarios.assertPictureRecovers(car, afterSessions: 1, "按着手指时断线")
        try await FaultScenarios.stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("按着手指时断线")
    }
}
