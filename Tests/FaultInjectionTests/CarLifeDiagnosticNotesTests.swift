import CarLifeSink
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// CarLife 这一种投屏协议往诊断里记了什么。真车上投一遍没成，要从这些记录里看出停在哪一步：
/// 七个口开起来没有、车机连回了哪几条通道、协商到了哪里、最后发了多少。
/// 记的只有固定的词和数：车机的地址、车机发来的文字、握手里的随机数都不该出现。
final class CarLifeDiagnosticNotesTests: XCTestCase {
    /// 握手里用的「随机数」：固定成一串 7，好核对它没有被记下来。握手时限给 3 秒（时间是真的，不压）。
    private func makeSink() -> CarLifeSink {
        CarLifeSink(handshakeTimeoutNanos: 3_000_000_000, random: { Data(repeating: 7, count: $0) })
    }

    private func startStreaming() async throws -> RunningCast<ScriptedCarLifeCar> {
        let world = FaultWorld()
        let car = ScriptedCarLifeCar(fabric: world.wire)
        try car.start()
        let sink = makeSink()
        return try await FaultScenarios.startStreaming(
            world: world, receiver: car, sink: sink,
            peer: DiscoveredPeer(id: "carlife-car:7999", name: "scripted", sinkID: sink.id))
    }

    private func carLifeNotes(_ world: FaultWorld) -> [DiagnosticNote] {
        world.notes.notes.filter { $0.topic.hasPrefix("carlife.") }
    }

    /// 正常开停一次：每一步各有一笔，次序对，收场有一笔账。
    func testACleanSessionLeavesItsStepsInTheDiagnostics() async throws {
        let running = try await startStreaming()
        let (car, world) = (running.receiver, running.world)
        try await waitUntil("车机收到 20 帧") { (car.latestFrames?.count ?? 0) >= 20 }
        try await FaultScenarios.stop(running)
        await car.shutdown()

        let listening = world.notes.notes(about: "carlife.listening")
        XCTAssertEqual(listening.map(\.fields), [[DiagnosticNote.Field("ports", "7")]])
        XCTAssertEqual(world.notes.notes(about: "carlife.listen_failed"), [])
        let discovery = world.notes.notes(about: "carlife.discovery")
        XCTAssertEqual(discovery.count, 1)
        XCTAssertTrue(["udp", "poke"].contains(discovery.first?["mode"] ?? ""), "\(discovery)")

        // 车机连回来的每一条通道各记一次，编号在 1–7 里。
        let channels = world.notes.notes(about: "carlife.channel").compactMap { $0["channel"] }
            .compactMap(Int.init)
        XCTAssertFalse(channels.isEmpty)
        XCTAssertEqual(Set(channels).count, channels.count, "每条通道只记一次：\(channels)")
        XCTAssertTrue(channels.allSatisfy { (1...7).contains($0) }, "\(channels)")

        // 协商在前、开始投屏在后；协商那一笔带车机报的尺寸和帧率，都是数。
        let steps = world.notes.notes(about: "carlife.session")
        let names = steps.compactMap { $0["step"] }
        let negotiated = try XCTUnwrap(names.firstIndex(of: "negotiated"), "\(names)")
        let streaming = try XCTUnwrap(names.firstIndex(of: "streaming"), "\(names)")
        XCTAssertLessThan(negotiated, streaming)
        for name in ["width", "height", "fps"] {
            XCTAssertNotNil(steps[negotiated][name].flatMap(Int.init), "\(name)：\(steps[negotiated])")
        }

        XCTAssertEqual(world.notes.notes(about: "carlife.failed"), [], "是我们自己停的，不算会话出错")
        let summaries = world.notes.notes(about: "carlife.summary")
        XCTAssertEqual(summaries.count, 1, "收场只记一笔")
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertGreaterThanOrEqual(summary["frames"].flatMap(Int.init) ?? -1, 20)
        XCTAssertGreaterThan(summary["handled"].flatMap(Int.init) ?? -1, 0)

        // 记下的每一项都只是小写的词或者数：没有地址、没有车机发来的文字、没有那串随机数。
        if ProcessInfo.processInfo.environment["CASTLINK_PRINT_NOTES"] == "1" {
            for note in carLifeNotes(world) {
                print("NOTE", note.topic, note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " "))
            }
        }
        for note in carLifeNotes(world) {
            for field in note.fields {
                XCTAssertNotNil(
                    field.value.range(of: "^[a-z0-9]+$", options: .regularExpression),
                    "\(note.topic) \(field.name)=\(field.value)")
                XCTAssertFalse(field.value.contains("7777"), "\(note.topic) \(field.name)")
            }
        }
        await world.assertNothingLeftBehind("正常开停一次")
    }

    /// 七个口里有一个开不起来：记下是哪个口、什么错；没有「都开起来了」那一笔。
    func testAPortThatCannotOpenIsNoted() async throws {
        let world = FaultWorld()
        let taken = CarLifeSink.channelPorts[3]
        let squatter = try world.wire.listen(on: TransportEndpoint("phone:\(taken)"))
        let sink = makeSink()
        do {
            _ = try await sink.connect(
                to: DiscoveredPeer(id: "carlife-car:7999", name: "scripted", sinkID: sink.id), env: world.env)
            XCTFail("端口被占着，不该连得上")
        } catch {
            XCTAssertEqual(error as? TransportError, .addressInUse)
        }
        let failed = world.notes.notes(about: "carlife.listen_failed")
        let field = DiagnosticNote.Field.init
        XCTAssertEqual(
            failed.map(\.fields),
            [[field("port", "\(taken)"), field("error", "TransportError.addressInUse")]])
        XCTAssertEqual(world.notes.notes(about: "carlife.listening"), [])
        XCTAssertEqual(world.notes.notes(about: "carlife.summary"), [], "会话没开始，没有账可记")
        await squatter.close()
        await world.assertNothingLeftBehind("端口被占")
    }

    /// 投着的时候车机断电：那条会话记一笔「出错了」和它的账；重连上的那一条照样从头记。
    func testACarThatGoesAwayMidStreamIsNoted() async throws {
        let running = try await startStreaming()
        let (car, world) = (running.receiver, running.world)
        try await waitUntil("车机收到 20 帧") { (car.latestFrames?.count ?? 0) >= 20 }
        await car.powerOff()
        try await FaultScenarios.assertPictureRecovers(car, afterSessions: 1, "车机断电")
        try await FaultScenarios.stop(running)
        await car.shutdown()

        let failed = world.notes.notes(about: "carlife.failed")
        XCTAssertEqual(failed.count, 1, "断掉的那一条记一笔；后来我们自己停的那一条不记")
        XCTAssertEqual(failed.first?["error"], "TransportError.closed")
        XCTAssertEqual(world.notes.notes(about: "carlife.listening").count, 2, "两条会话各开一次口")
        XCTAssertEqual(world.notes.notes(about: "carlife.summary").count, 2, "两条会话各记一笔账")
        await world.assertNothingLeftBehind("车机断电后重连再停")
    }
}
