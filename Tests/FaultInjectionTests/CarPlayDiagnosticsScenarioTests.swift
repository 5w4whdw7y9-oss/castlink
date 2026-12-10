import BinaryPlist
import CarPlayLoopback
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import XCTest

@testable import Simulation

/// CarPlay 接收端往现场诊断里记的东西：运行一次、导出一份，要能说出手机走到哪一步、
/// 我们在那一步怎么答的、为什么挂断——而且里面不能有任何不该离开手机的字节。
///
/// 两件事都在这里钉住：
/// - **看得出卡在哪**：每条控制请求的方法、路径、状态码（含答不了的 501）、长度、配对走到第几步；
///   手机要了哪几路流；画面口来的第一个单元、第一帧；每条连接怎么收的场。
/// - **不带敏感内容**：把两头的长期密钥、会话的共享密钥、配件认证的正文都放进一通电话里走一遍，再把记下的
///   每一个字翻一遍——十六进制、Base64、字节列表哪种写法都不能出现；对面发来的路径里的主机、会话号、
///   查询串，错误的描述，也都不能出现。
///
/// 这里的「手机」是脚本仿真，覆盖接收端在用例所列请求序列下的诊断记录与脱敏行为。
final class CarPlayDiagnosticsScenarioTests: XCTestCase {
    private static let control = TransportEndpoint("carplay-receiver:7000")
    private static let pin = "3939"
    /// 握手每一步等应答的时限：配对里有大数运算，调试构建下一步就要一秒上下，给得很宽。
    private static let stepNanos: UInt64 = 30_000_000_000

    /// 描述里带着不该出现的字的错误：处理器抛它，诊断里只该留下它是哪一类。
    private struct Leaky: Error {
        let secret = "ERROR-DESCRIPTION-SECRET"
    }

    private struct Rig {
        let world = FaultWorld(seed: 1)
        let identities = CarPlayIdentities()
        let source: CarPlayLoopbackSource
        let sink = StagedSink()
        let log = SessionLog()
        let run: Outcome<Void>

        /// 别人占着的那几个口（接收端起来之前就占上了）。
        let squatters: [any TransportListener]

        /// - Parameters:
        ///   - authSetup: 接收端的配件认证回调（nil 是没有这一步的接收端，手机来问就答 501）。
        ///   - knowsThePhone: 接收端构造时认不认得这部手机；不认得的话手机要先配对。
        ///   - occupying: 接收端起来之前先被别人听上的端点（手机上另一个用同样端口的应用还开着）。
        init(
            authSetup: (@Sendable (Data) throws -> Data)? = nil, knowsThePhone: Bool = true,
            occupying: [String] = []
        ) throws {
            let wire = world.wire
            squatters = try occupying.map { try wire.listen(on: TransportEndpoint($0)) }
            let identities = self.identities
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: knowsThePhone ? [identities.controllerID: identities.controllerLTPK] : [:],
                authSetup: authSetup)
            let (sink, log, env) = (self.sink, self.log, world.env)
            let peer = sink.peer
            self.source = source
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 0,
                    onEvent: { log.record($0) })
            }
        }

        func ready() async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("内容源启动、接收端开始监听") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        }

        var session: StagedSession { sink.sessions[0] }

        func phone(
            stepNanos: UInt64 = CarPlayDiagnosticsScenarioTests.stepNanos, controlPort: Int = 7000,
            _ change: (inout ScriptedCarPlayPhone.Manners) -> Void = { _ in }
        ) -> ScriptedCarPlayPhone {
            var manners = ScriptedCarPlayPhone.Manners()
            change(&manners)
            return ScriptedCarPlayPhone(
                fabric: world.wire, identities: identities, controlPort: controlPort, stepNanos: stepNanos,
                manners: manners)
        }

        /// 一条不走脚本手机的控制连接：用例自己往上发字节。
        func rawControl() async throws -> any Transport {
            try await world.wire.connect(to: CarPlayDiagnosticsScenarioTests.control)
        }

        /// 某个主题下记的每一笔，写成「名字=值」用空格连起来；`without` 里的那几项不写。
        func trail(_ topic: String, without dropped: Set<String> = []) -> [String] {
            world.notes.notes(about: topic).map { note in
                note.fields.filter { !dropped.contains($0.name) }.map { "\($0.name)=\($0.value)" }
                    .joined(separator: " ")
            }
        }

        /// 控制连接收场时各记的那一句「为什么」，按先后。
        var endings: [String] {
            world.notes.notes(about: "carplay.receiver.control").filter { $0["event"] == "ended" }.map {
                $0["why"] ?? "?"
            }
        }

        /// 记过的所有东西连成一大段文字：主题，每一项的名字和值。
        var everything: String {
            world.notes.notes.map { note in
                note.topic + " " + note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }.joined(separator: "\n")
        }

        func stop(file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let census = world.faults.census
            XCTAssertEqual(census.listeners, 0, "喊停返回时还有监听口开着", file: file, line: line)
            XCTAssertEqual(
                census.unclosedLinks, 0, "喊停返回时还有连接没关：\(world.faults.leftovers())", file: file, line: line)
            let run = self.run
            try await waitForWindDown(run, file: file, line: line)
        }
    }

    /// 等到控制连接收场记够 `count` 句，返回最后一句。
    private func ending(
        _ rig: Rig, count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> String {
        try await waitUntil("\(what)：控制连接收场记了一笔", file: file, line: line) { rig.endings.count >= count }
        return rig.endings[count - 1]
    }

    /// 等到控制连接收场记够 `count` 句，核对最后一句。
    private func assertEnding(
        _ rig: Rig, count: Int, _ what: String, _ expected: String, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let why = try await ending(rig, count: count, what, file: file, line: line)
        XCTAssertEqual(why, expected, what, file: file, line: line)
    }

    /// `secret` 的任何一段（连着 6 个字节）有没有以十六进制、字节列表的写法出现在 `text` 里；整个的 Base64 也算。
    private func leak(of secret: Data, in text: String) -> String? {
        let bytes = [UInt8](secret)
        guard bytes.count >= 6 else { return nil }
        if text.contains(secret.base64EncodedString()) { return "Base64" }
        let lowered = text.lowercased()
        for start in 0...(bytes.count - 6) {
            let window = bytes[start..<(start + 6)]
            if lowered.contains(window.map { String(format: "%02x", $0) }.joined()) {
                return "十六进制 @\(start)"
            }
            if text.contains(window.map { "\($0)" }.joined(separator: ", ")) { return "字节列表 @\(start)" }
        }
        return nil
    }

    // MARK: 看得出走到哪一步

    /// 头一次来的手机从头走到尾，走一遍含可选 `OPTIONS`（我们的真机记录里未出现过 `OPTIONS`，但接收端兼容处理）的完整序列：先问能做什么、配对、验证、做配件认证（这台接收端没有这一步，
    /// 答 501）、第一段 SETUP、问屏幕多大、RECORD、三条命令、要画面的 SETUP、出画面，之后问一次 `/feedback`、
    /// 发一个我们不认得的请求，挂断。诊断里每一步都有、次序对、看得出哪一步答了什么。
    func testAFirstTimeCallLeavesAReadableTrailOfEveryStep() async throws {
        let rig = try Rig(knowsThePhone: false)
        try await rig.ready()
        XCTAssertEqual(
            rig.trail("carplay.receiver.listening"),
            [
                "control=7000 event=7200 media=7100 audio=7300 bind=one moved=none authSetup=0 outsideAudio=0 "
                    + "outsideTiming=0 pairedPhones=0 peerAdmission=0"
            ], "起监听时记一笔：四个口、开在一个地址上还是全部、有没有哪个口挪了、带不带配件认证、声音归谁收、认得几部手机、挑不挑来源")
        let ports = try XCTUnwrap(rig.source.listeningPorts)
        XCTAssertEqual([ports.control, ports.media, ports.event, ports.audio], [7000, 7100, 7200, 7300])
        XCTAssertEqual(ports.movedOffConfigured, [], "没有哪个口被占着：都在配的端口上")

        let phone = rig.phone { manners in
            manners.opensWithOptions = true
            manners.authSetup = Data("auth-request".utf8)
            manners.pairsWithPIN = Self.pin
        }
        let call = try await phone.callAtTheAnnouncedSize()
        XCTAssertEqual(call.authSetupReply?.status, 501)
        for _ in 0..<3 { try await call.sendFrame() }
        let session = rig.session
        try await waitUntil("画面到车机那头") { session.frames.count == 3 }
        _ = try await phone.feedback(call)
        let unknown = try await phone.ask(call, "POST", uri: "/fp-setup")
        XCTAssertEqual(unknown, 501)
        await call.hangUp()
        try await assertEnding(rig, count: 1, "挂断之后", "disconnected")
        // 三条连接各有各的任务、各记各的收场，谁先记到不一定：上面等到的只是控制连接那一句，
        // 画面口和事件通道的两句也等到了再往下读。
        let notes = rig.world.notes
        try await waitUntil("画面连接收场记了一笔") {
            notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "ended" }
        }
        try await waitUntil("事件通道收场记了一笔") { !notes.notes(about: "carplay.receiver.eventChannel").isEmpty }

        // 每条请求一笔：方法、路径、状态，配对和验证的请求还有「接下来等哪一步」。
        let requests = rig.world.notes.notes(about: "carplay.receiver.request")
        let steps = requests.map { note in
            [note["method"], note["path"], note["status"], note["next"].map { "next=\($0)" }].compactMap {
                $0
            }
            .joined(separator: " ")
        }
        XCTAssertEqual(
            steps,
            [
                "OPTIONS * 200",
                "POST /pair-setup 200 next=expectM3",
                "POST /pair-setup 200 next=expectM5",
                "POST /pair-setup 200 next=completed",
                "POST /pair-verify 200 next=expectM3",
                "POST /pair-verify 200 next=completed",
                "POST /auth-setup 501",
                "SETUP rtsp: 200",
                "GET /info 200",
                "RECORD rtsp: 200",
                "POST /command 200",
                "POST /command 200",
                "POST /command 200",
                "SETUP rtsp: 200",
                "POST /feedback 200",
                "POST /fp-setup 501",
            ])
        XCTAssertEqual(requests.map { $0["n"] }, (1...16).map { "\($0)" }, "第几条请求")
        XCTAssertEqual(
            requests.map { $0["enc"] }, Array(repeating: "0", count: 6) + Array(repeating: "1", count: 10),
            "验证通过之后的请求都是从加密通道里来的（配件认证在验证之后，也在里面）")
        XCTAssertEqual(Set(requests.map { $0["conn"] }).count, 1, "都在同一条连接上")
        XCTAssertEqual(requests[6]["in"], "12", "正文只记长度")
        XCTAssertEqual(requests[6]["out"], "0")
        XCTAssertTrue(requests.allSatisfy { Int($0["in"] ?? "") != nil && Int($0["out"] ?? "") != nil })
        // 每条都记了我们这头处理它用了多少毫秒。配对那三步里有大数运算，不会都是 0。
        let took = requests.map { Int($0["ms"] ?? "") }
        XCTAssertTrue(took.allSatisfy { ($0 ?? -1) >= 0 }, "每条请求都有 ms：\(took)")
        XCTAssertGreaterThan(took[1...3].compactMap { $0 }.reduce(0, +), 0, "配对三步的 ms：\(took[1...3])")

        // 两段 SETUP：手机要了什么、我们答了什么。
        XCTAssertEqual(
            rig.trail("carplay.receiver.setup", without: ["conn"]),
            [
                "call=1 keys=15 asks=ports peerTimingPort=0 eventPort=7200 timingPort=0 features=viewAreas",
                "call=1 keys=1 asks=110 stream110=keys=2 id=wide granted=110:7100",
            ])

        // 画面口：第一个单元是开流时的参数集（里面写的档次 / 级别 / 尺寸另记一条），第一帧是关键帧；收场时给总数。
        let video = rig.world.notes.notes(about: "carplay.receiver.video")
        XCTAssertEqual(
            video.map { "\($0["event"] ?? "?") \($0["kind"] ?? "-")" },
            ["firstUnit parameterSets", "parameterSets -", "firstPicture parameterSets+keyframe", "ended -"])
        // 下面按位置读这四条。条数不对上面已经报了，到此为止：越界会把整个测试进程带走，同一趟里
        // 排在后面的用例就都没有结果了。
        guard video.count == 4 else {
            await phone.shutdown()
            return try await rig.stop()
        }
        XCTAssertEqual(video[0]["codec"], "h264")
        // 手机实际出的尺寸（参数集里写的）和我们在 `/info` 里要的尺寸放在同一条里：对不对得上一眼看得出。
        // 这部手机的关键帧自带同一份参数集——不重复记。
        let size = "\(call.width)x\(call.height)"
        XCTAssertEqual(
            rig.trail("carplay.receiver.video", without: ["bytes", "level"])[1],
            "event=parameterSets call=1 unit=1 codec=h264 sets=2 profile=66 constraints=192 size=\(size) "
                + "refs=1 pocType=2 asked=\(size)")
        XCTAssertEqual(video[2]["unit"], "2")
        // 字节数是线上那个单元的大小（补参数集之前）：第一帧就是手机发的那个关键帧，总数是四个单元加起来。
        let keyframeBytes = ScriptedFrames.keyframe(0, width: call.width, height: call.height).count
        XCTAssertEqual(video[2]["bytes"], "\(keyframeBytes)")
        let parameterSetBytes = try XCTUnwrap(Int(video[0]["bytes"] ?? ""))
        XCTAssertGreaterThan(parameterSetBytes, 0)
        XCTAssertEqual(video[1]["bytes"], "\(parameterSetBytes)", "参数集那一条的字节数就是那个单元的大小")
        XCTAssertEqual(
            video[3]["bytes"],
            "\(parameterSetBytes + keyframeBytes + ScriptedFrames.delta(1).count + ScriptedFrames.delta(2).count)"
        )
        // 收场那一条还带着这条流的样子：最大的单元多大、各种单元各几个（7 / 8 是参数集，开流时一份、关键帧
        // 自带一份；5 是关键帧片，1 是普通片）、一个单元里最多几个片。
        XCTAssertEqual(
            rig.trail("carplay.receiver.video", without: ["bytes", "spanMs"]).last,
            "event=ended call=1 units=4 pictures=3 keyframes=1 dropped=0 largest=\(keyframeBytes) "
                + "nalTypes=1:2,5:1,7:2,8:2 slices=1 why=disconnected")

        // 控制连接：一来就记（不等验证），收场时给总数和原因。
        let connection = rig.trail("carplay.receiver.control", without: ["conn"])
        XCTAssertEqual(
            connection,
            ["event=accepted", "event=ended call=1 requests=16 feedback=1 notImplemented=2 why=disconnected"])
        XCTAssertEqual(rig.trail("carplay.receiver.pairing"), ["step=paired"])
        // 想看一眼记下来是什么样子：带上 CASTLINK_SHOW_NOTES=1 跑这一条。
        if ProcessInfo.processInfo.environment["CASTLINK_SHOW_NOTES"] != nil { print(rig.everything) }
        let eventChannel = try XCTUnwrap(rig.world.notes.notes(about: "carplay.receiver.eventChannel").first)
        XCTAssertEqual(eventChannel["why"], "disconnected")
        XCTAssertEqual(eventChannel["call"], "1")

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("头一次来的手机走完一通")
    }

    /// 手机要声音：SETUP 那一笔里有每一路的类型、用途、格式位，和我们给的口。不认得的用途名不照抄。
    func testAudioStreamsAskedForAreNotedByTypePurposeAndFormat() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone()
        let call = try await phone.call(width: 1280, height: 720)
        let before = rig.trail("carplay.receiver.setup").count

        _ = try await phone.startAudio(
            call, type: 101, audioType: "alert", streamID: 7, formatBits: 0x40_0000)
        _ = try await phone.startAudio(
            call, type: 102, audioType: "NOT-A-KNOWN-PURPOSE", streamID: 8, formatBits: 0x100_0000)
        XCTAssertEqual(
            Array(rig.trail("carplay.receiver.setup", without: ["conn"]).dropFirst(before)),
            [
                "call=1 keys=1 asks=101 stream101=keys=4 audioType=alert audioFormat=4194304 id=plain granted=101:7300",
                "call=1 keys=1 asks=102 stream102=keys=4 audioType=other audioFormat=16777216 id=plain granted=102:7300",
            ])

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("手机要了两路声音")
    }

    /// 手机走了没有：控制连接走一条叫上层一声；是不是一条都不剩了，上层读 `hasControlConnection`。
    /// 同机那条路靠它知道「手机来了、没等到出画面又走了」，好再请一次（真机上出过：配对到一半连接断了，
    /// 之后再没有人请手机回来，白等到超时）。
    func testEveryControlConnectionThatLeavesIsAnnouncedAndPresenceTellsWhetherAnyIsLeft() async throws {
        let rig = try Rig(knowsThePhone: false)
        try await rig.ready()
        let departures = Locked(0)
        let presenceWhenLeft = Locked([Bool]())
        let source = rig.source
        source.observeControlDepartures {
            presenceWhenLeft.update { $0.append(source.hasControlConnection) }
            departures.update { $0 += 1 }
        }
        XCTAssertFalse(source.hasControlConnection, "还没有连接进来")

        // 两条什么都没发的连接：都在。
        let first = try await rig.rawControl()
        let second = try await rig.rawControl()
        try await waitUntil("两条都接进来了") {
            rig.trail("carplay.receiver.control").filter { $0.hasPrefix("event=accepted") }.count == 2
        }
        XCTAssertTrue(source.hasControlConnection)
        XCTAssertEqual(departures.value, 0)

        // 走一条：叫一声，还有一条在。
        await first.close()
        try await waitUntil("走了一条") { departures.value == 1 }
        XCTAssertEqual(presenceWhenLeft.value, [true], "还有一条在：读到的是「有」")
        XCTAssertTrue(source.hasControlConnection)

        // 再走一条：叫一声，一条都不剩了。
        await second.close()
        try await waitUntil("又走了一条") { departures.value == 2 }
        XCTAssertEqual(presenceWhenLeft.value, [true, false], "最后一条走的时候读到的是「没有」")
        XCTAssertFalse(source.hasControlConnection)

        // 一通打完挂掉的也算走了一条；叫的时候「这一通结束了」已经报过。
        let phone = rig.phone { $0.pairsWithPIN = Self.pin }
        let call = try await phone.call(width: 1280, height: 720)
        XCTAssertTrue(source.hasControlConnection)
        let endedBeforeDeparture = Locked<Bool?>(nil)
        source.observeControlDepartures {
            endedBeforeDeparture.update {
                $0 = rig.world.notes.notes(about: "carplay.receiver").contains { $0["event"] == "callEnded" }
            }
            departures.update { $0 += 1 }
        }
        await call.hangUp()
        try await waitUntil("通话的那一条也走了") { departures.value == 3 }
        XCTAssertEqual(endedBeforeDeparture.value, true, "先报通话结束，再报连接走了")
        XCTAssertFalse(source.hasControlConnection)

        // 不要了之后不再叫；数照样对。
        source.observeControlDepartures(nil)
        let late = try await rig.rawControl()
        try await waitUntil("又来一条") { source.hasControlConnection }
        await late.close()
        try await waitUntil("它也走了") { !source.hasControlConnection }
        XCTAssertEqual(departures.value, 3)

        await phone.shutdown()
        try await rig.stop()
        XCTAssertFalse(source.hasControlConnection, "喊停之后一条都不剩")
        await rig.world.assertNothingLeftBehind("控制连接来来去去")
    }

    /// 我们这头把手机挂断（调试用：真机上摆「投着的时候手机走了」）。在的控制连接都关掉——正在通话的、
    /// 还没验证的都算；先记一笔是我们挂的，之后和手机自己走了一个样：这一通结束、连接走了照常报，画面
    /// 那一路跟着收，帧流不断，手机再来一通画面接着出。
    func testHangingUpOnThePhoneLooksLikeThePhoneLeavingAndItCanCallAgain() async throws {
        let rig = try Rig()
        try await rig.ready()
        let source = rig.source
        let notes = rig.world.notes
        let departures = Locked(0)
        source.observeControlDepartures { departures.update { $0 += 1 } }
        @Sendable func controlTrail() -> [String] { rig.trail("carplay.receiver.control", without: ["conn"]) }

        // 没有连接在的时候挂：只记一笔，没有什么可关。
        await source.hangUpOnPhone()
        XCTAssertEqual(controlTrail(), ["event=hungUp connections=0"])

        // 一通正在出画面，旁边还有一条什么都没发的连接。
        let phone = rig.phone()
        let call = try await phone.call(width: 1280, height: 720)
        try await call.sendFrame()
        let session = rig.session
        try await waitUntil("第一通的画面到了") { session.frames.count == 1 }
        let idle = try await rig.rawControl()
        try await waitUntil("旁边那条也接进来了") {
            controlTrail().filter { $0 == "event=accepted" }.count == 2
        }

        await source.hangUpOnPhone()
        try await waitUntil("两条都走了") { departures.value == 2 }
        XCTAssertFalse(source.hasControlConnection)
        // 先是我们挂的那一笔（说了几条），两条连接各自的收场都在它后面，写的和手机自己走了一样。
        let trail = controlTrail()
        XCTAssertEqual(
            trail.map { $0.components(separatedBy: " ")[0] },
            [
                "event=hungUp", "event=accepted", "event=accepted", "event=hungUp", "event=ended",
                "event=ended",
            ])
        XCTAssertEqual(trail[3], "event=hungUp connections=2")
        XCTAssertEqual(rig.endings, ["disconnected", "disconnected"])
        // 这一通结束报过了；它名下画面那一路也跟着收了。
        XCTAssertTrue(notes.notes(about: "carplay.receiver").contains { $0["event"] == "callEnded" })
        try await waitUntil("画面连接收场记了一笔") {
            notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "ended" }
        }
        XCTAssertFalse(rig.run.isDone, "帧流没断：内容源还在跑")

        // 手机再来一通：画面接着出。
        let again = try await phone.call(width: 1280, height: 720)
        try await again.sendFrame()
        try await waitUntil("第二通的画面到了") { session.frames.count == 2 }
        XCTAssertTrue(source.hasControlConnection)

        await again.hangUp()
        await idle.close()
        await phone.shutdown()
        try await rig.stop()
        // 喊停之后再挂：什么都不做，也不记。
        let noted = controlTrail().count
        await source.hangUpOnPhone()
        XCTAssertEqual(controlTrail().count, noted)
        await rig.world.assertNothingLeftBehind("我们这头把手机挂断")
    }

    /// 手机到了没有：控制连接一连进来就叫上层一声，不等配对、验证——每条控制连接一次，握到一半就走的也算。
    func testEveryControlConnectionIsAnnouncedAsSoonAsItArrives() async throws {
        let rig = try Rig(knowsThePhone: false)
        try await rig.ready()
        let arrivals = Locked(0)
        rig.source.observeControlConnections { arrivals.update { $0 += 1 } }

        // 一条什么都还没发的连接：已经算到了。
        let silent = try await rig.rawControl()
        try await waitUntil("一连进来就报") { arrivals.value == 1 }
        XCTAssertTrue(rig.trail("carplay.receiver.request").isEmpty, "这时一条请求都还没有")
        XCTAssertTrue(
            rig.world.notes.notes(about: "carplay.receiver").isEmpty, "还没有哪一通开始：报的不是「通话开始」")

        // 头一次来的手机：配对要好几步，连进来那一下就报了，不等它走完。
        let phone = rig.phone { $0.pairsWithPIN = Self.pin }
        let call = try await phone.call(width: 1280, height: 720)
        XCTAssertEqual(arrivals.value, 2)

        // 不要了之后不再叫。
        rig.source.observeControlConnections(nil)
        let late = try await rig.rawControl()
        try await waitUntil("第三条连接也接进来了") {
            rig.trail("carplay.receiver.control").filter { $0.hasPrefix("event=accepted") }.count == 3
        }
        XCTAssertEqual(arrivals.value, 2)

        await silent.close()
        await late.close()
        await call.hangUp()
        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("三条控制连接")
    }

    // MARK: 端口被别人占着

    /// 配的端口被别人占着（手机上另一个用同样端口的应用还开着）：接收端不是起不来，而是和参考实现一样退到
    /// 系统分配的端口上。实际端口读得到（请手机来连的报文、广播用它）；起监听那一笔写明哪几个口挪了；
    /// 手机照实际的控制口来连，整通电话照常——SETUP 应答里给的画面口就是挪过之后的那个；占着原来端口的
    /// 那一位一条连接也没收到。停了之后不再报端口。
    func testPortsTakenBySomeoneElseFallBackToSystemAssignedOnes() async throws {
        let rig = try Rig(occupying: ["carplay-receiver:7000", "carplay-receiver:7100"])
        let strays = Locked(0)
        let watching = rig.squatters.map { squatter in
            Task { for await _ in squatter.connections { strays.update { $0 += 1 } } }
        }
        try await rig.ready()

        let ports = try XCTUnwrap(rig.source.listeningPorts)
        XCTAssertEqual(ports.movedOffConfigured, ["control", "media"])
        XCTAssertEqual([ports.event, ports.audio], [7200, 7300], "没被占的两个口还在配的端口上")
        XCTAssertFalse([7000, 7100, 7200, 7300].contains(ports.control), "控制口挪了：\(ports.control)")
        XCTAssertFalse([7000, 7100, 7200, 7300].contains(ports.media), "画面口挪了：\(ports.media)")
        XCTAssertNotEqual(ports.control, ports.media)
        XCTAssertEqual(
            rig.trail("carplay.receiver.listening"),
            [
                "control=\(ports.control) event=7200 media=\(ports.media) audio=7300 bind=one "
                    + "moved=control,media authSetup=0 outsideAudio=0 outsideTiming=0 pairedPhones=1 "
                    + "peerAdmission=0"
            ])

        let phone = rig.phone(controlPort: Int(ports.control))
        let call = try await phone.call(width: 1280, height: 720)
        XCTAssertEqual(
            rig.trail("carplay.receiver.setup", without: ["conn"]).last,
            "call=1 keys=1 asks=110 stream110=keys=2 id=wide granted=110:\(ports.media)",
            "SETUP 应答里给的画面口是挪过之后的那个")
        try await call.sendFrame()
        let session = rig.session
        try await waitUntil("画面经挪过的画面口到了") { session.frames.count == 1 }
        XCTAssertEqual(strays.value, 0, "占着原来端口的那一位没收到过连接")

        await call.hangUp()
        await phone.shutdown()
        for squatter in rig.squatters { await squatter.close() }
        watching.forEach { $0.cancel() }
        try await rig.stop()
        XCTAssertNil(rig.source.listeningPorts, "停了之后没有在听的口")
        await rig.world.assertNothingLeftBehind("端口被占、挪到别的口上的一通")
    }

    /// 四个口都被占着也起得来，各在各的端口上。
    func testEveryPortCanMove() async throws {
        let rig = try Rig(
            occupying: [
                "carplay-receiver:7000", "carplay-receiver:7100", "carplay-receiver:7200",
                "carplay-receiver:7300",
            ])
        try await rig.ready()
        let ports = try XCTUnwrap(rig.source.listeningPorts)
        XCTAssertEqual(ports.movedOffConfigured, ["control", "media", "event", "audio"])
        XCTAssertEqual(Set([ports.control, ports.media, ports.event, ports.audio]).count, 4, "四个口各在各的端口上")
        for squatter in rig.squatters { await squatter.close() }
        try await rig.stop()
    }

    // MARK: 为什么挂断

    /// 手机在不该发的时候发了某个请求：接收端不应答、挂断，诊断里说得出是哪条请求、为什么。
    /// 原因用的是协议内核自己写死的那几句话——每一句都要认得出来（内核改了说法，这条会红）。
    func testARequestThatComesTooEarlyOrTooLateIsHungUpOnAndTheReasonIsNoted() async throws {
        let plist = try BinaryPlist.serialize(.dict([:]))

        // 没验证就来 SETUP / RECORD。
        do {
            let rig = try Rig()
            try await rig.ready()
            let early = try await rig.rawControl()
            try await early.send(
                VirtualCarPlayPhone.request(
                    "SETUP", "rtsp://10.11.12.13/777", cseq: 1, body: plist,
                    type: CarPlayReceiverControl.plistType))
            try await assertEnding(
                rig, count: 1, "没验证就 SETUP", "refused SETUP rtsp:: authenticationFailed（验证前收到 SETUP）")
            XCTAssertEqual(
                rig.trail("carplay.receiver.request", without: ["conn", "ms"]),
                ["n=1 method=SETUP path=rtsp: status=refused in=\(plist.count) out=0 enc=0"],
                "被拒的那条请求也记一笔：没有状态码")

            let alsoEarly = try await rig.rawControl()
            try await alsoEarly.send(VirtualCarPlayPhone.request("RECORD", "rtsp://10.11.12.13/777", cseq: 1))
            try await assertEnding(
                rig, count: 2, "没验证就 RECORD", "refused RECORD rtsp:: authenticationFailed（验证前收到 RECORD）")
            XCTAssertFalse(rig.run.isDone, "被挂断的连接不让投屏结束")
            await early.close()
            await alsoEarly.close()
            try await rig.stop()
        }

        // 验证之后（已经在加密通道里了）又来配对 / 验证。
        for path in ["/pair-setup", "/pair-verify"] {
            let rig = try Rig()
            try await rig.ready()
            let phone = rig.phone()
            let call = try await phone.call(width: 1280, height: 720)
            try await phone.tell(call, "POST", uri: path)
            try await assertEnding(
                rig, count: 1, "加密通道里来 \(path)",
                "refused POST \(path): malformed（加密通道内收到 \(path.dropFirst())）")
            await phone.shutdown()
            try await rig.stop()
        }

        // 带配件认证的接收端：手机跳过认证直接 SETUP 会被挂断；验证之后在加密通道里来认证则照样应答。
        do {
            let rig = try Rig(authSetup: { _ in Data("ok".utf8) })
            try await rig.ready()
            XCTAssertEqual(
                rig.world.notes.notes(about: "carplay.receiver.listening").first?["authSetup"], "1")
            let skips = rig.phone(stepNanos: 300_000_000)
            do {
                _ = try await skips.call(width: 1280, height: 720)
                XCTFail("跳过配件认证的手机不该打得通")
            } catch {}
            try await assertEnding(
                rig, count: 1, "跳过配件认证",
                "refused SETUP rtsp:: authenticationFailed（配件认证(/auth-setup)前收到 SETUP）")
            await skips.shutdown()

            let proper = rig.phone { $0.authSetup = Data("hello".utf8) }
            let call = try await proper.call(width: 1280, height: 720)
            // 我们自己的真机记录里 `/auth-setup` 均排在 `/pair-verify` 之后（加密通道内），参考实现两种都收：
            // 加密通道里来的认证得到应答，这条连接不因此挂断。
            try await proper.tell(call, "POST", uri: "/auth-setup", body: Data("again".utf8))
            let notes = rig.world.notes
            try await waitUntil("加密通道里的 /auth-setup 得到应答") {
                notes.notes(about: "carplay.receiver.request").contains {
                    $0["path"] == "/auth-setup" && $0["enc"] == "1" && $0["status"] == "200"
                }
            }
            XCTAssertEqual(
                notes.notes(about: "carplay.receiver.control").filter { $0["event"] == "ended" }.count, 1,
                "应答之后这条连接还在：收场的只有前面跳过认证的那一条")
            await proper.shutdown()
            try await rig.stop()
        }
    }

    /// 读不出请求的几种：请求头一直不结束、正文迟迟不来完（各有上限）；请求行不成样子；验证之后来的东西解密不了。
    /// 记的是哪一类，不带对面发来的字。
    func testBytesThatCannotBeReadAreNotedByKindOnly() async throws {
        let rig = try Rig()
        try await rig.ready()

        // 一直等不到请求头的结尾，攒过了头部的上限。
        let flood = try await rig.rawControl()
        let megabyte = Data(repeating: UInt8(ascii: "A"), count: 1 << 20)
        try? await flood.send(megabyte)
        try await assertEnding(rig, count: 1, "头部过长", "unreadable: limitExceeded（RTSP 头部）")

        // 头是完整的，说好的正文有 5 MB、迟迟不来完：攒过了这条连接的上限（4 MB）。
        let slow = try await rig.rawControl()
        try await slow.send(Data("POST /command RTSP/1.0\r\nCSeq: 1\r\nContent-Length: 5000000\r\n\r\n".utf8))
        for _ in 0..<5 { try? await slow.send(megabyte) }
        try await assertEnding(rig, count: 2, "正文攒过上限", "unreadable: limitExceeded（控制缓冲）")

        // 请求行不成样子：协议层的错误描述里带着这一行，诊断里不能有。
        let garbled = try await rig.rawControl()
        try await garbled.send(Data("REQUEST-LINE-SECRET\r\n\r\n".utf8))
        try await assertEnding(rig, count: 3, "请求行不成样子", "unreadable: malformed")

        // 验证之后发一段长度对、校验不对的密文。
        let phone = rig.phone()
        let call = try await phone.call(width: 1280, height: 720)
        try await call.sendControlBytes(Data([4, 0]) + Data(repeating: 0xEE, count: 4 + 16))
        let undecryptable = try await ending(rig, count: 4, "解密不了")
        XCTAssertTrue(undecryptable.hasPrefix("unreadable: "), undecryptable)

        XCTAssertFalse(rig.everything.contains("REQUEST-LINE-SECRET"), rig.everything)
        XCTAssertEqual(
            rig.trail("carplay.receiver.request").count, 9,
            "只有脚本手机握手的那 9 条请求是读得出来的（验证两条、第一段 SETUP、/info、RECORD、三条命令、流的 SETUP）")
        XCTAssertFalse(rig.run.isDone)
        await flood.close()
        await slow.close()
        await garbled.close()
        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("三种读不出来的连接")
    }

    /// 画面口来的记录解不开（密钥或流号对不上时就是这样）：记一笔「解不开」，说得出之前来过多少。
    func testAVideoRecordThatCannotBeDecryptedIsNoted() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone()
        let call = try await phone.call(width: 1280, height: 720)
        try await call.sendFrame()
        let session = rig.session
        try await waitUntil("第一帧到了") { session.frames.count == 1 }

        try await call.sendMediaBytes(
            try VirtualCarPlayPhone.sealedRecord(
                ScriptedFrames.delta(1), counter: 99, key: Data(repeating: 7, count: 32)))
        try await waitUntil("画面连接收场记了一笔") {
            rig.world.notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "ended" }
        }
        let ended = try XCTUnwrap(
            rig.world.notes.notes(about: "carplay.receiver.video").first { $0["event"] == "ended" })
        XCTAssertEqual(ended["units"], "2", "解不开之前来过参数集和一帧")
        XCTAssertEqual(ended["pictures"], "1")
        XCTAssertTrue(ended["why"]?.hasPrefix("undecodable: ") == true, "\(ended)")
        XCTAssertTrue(rig.endings.isEmpty, "只是画面那一路断了，控制连接还在")

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("画面口来了解不开的记录")
    }

    /// 应答发不出去（连接在那一下断了）：记成「发不出去」。
    func testAReplyThatCannotBeSentIsNoted() async throws {
        let rig = try Rig()
        rig.world.faults.inject(
            .cut(.reset, .beforeSend(0)), on: .accepted("carplay-receiver:7000", ordinal: 0))
        try await rig.ready()
        let phone = rig.phone(stepNanos: 300_000_000)
        do {
            _ = try await phone.call(width: 1280, height: 720)
            XCTFail("第一步的应答就发不出去，这一通打不通")
        } catch {}
        try await assertEnding(rig, count: 1, "应答发不出去", "sendFailed")
        XCTAssertEqual(
            rig.trail("carplay.receiver.control", without: ["conn"]).last,
            "event=ended call=- requests=1 feedback=0 notImplemented=0 why=sendFailed")

        await phone.shutdown()
        try await rig.stop()
    }

    /// 手机拒收我们在事件通道上发的命令（应答不是 200）：逐笔记下状态、被拒的是哪一类命令、是我们发的第几条；
    /// 只逐笔记头几条，一共拒了几条在收场那一笔里（一条没拒也写 0）。只是记录：通道照常用，被拒的不重发。
    /// 车上「点了没反应」时，凭这几笔分得出是手机拒了我们的报告，还是报告根本没到。
    func testCommandsThePhoneRejectsAreNotedWithWhatWasRejected() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone()
        let call = try await phone.call(width: 1280, height: 720)
        let notes = rig.world.notes
        func rejections(_ count: Int, _ what: String) async throws -> [String] {
            try await waitUntil("\(what)：被拒的记了 \(count) 笔") {
                notes.notes(about: "carplay.receiver.eventChannel").filter { $0["event"] == "rejected" }.count
                    >= count
            }
            return rig.trail("carplay.receiver.eventChannel")
        }
        func answer(_ status: Int, cseq: Int?) async {
            let number = cseq.map { "CSeq: \($0)\r\n" } ?? ""
            await call.sendEventBytes(
                Data("RTSP/1.0 \(status) Whatever\r\n\(number)Content-Length: 0\r\n\r\n".utf8))
        }
        // 开场的那一条昼夜是我们发的第 1 条命令，手机照常答了 200。从这里起手机不再自己答，由用例一条条答。
        call.stopAnsweringCommands()

        // 第 2 条：按下一根手指。手机答 400。
        await rig.source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5))))
        try await waitUntil("触控的报告到了手机") { call.touchReports.count == 1 }
        await answer(400, cseq: 2)
        var noted = try await rejections(1, "触控")
        XCTAssertEqual(noted, ["event=rejected call=1 status=400 command=hid.touch cseq=2"])

        // 第 3、4 条：旋钮的 Home（按下、回中）；第 5、6 条：多媒体键（按下、松开）；第 7 条：昼夜。
        // 各拒头一条，回中、松开的那一条答 200——答 200 的不记。
        await rig.source.inject(.key(KeyEvent(.home)))
        await rig.source.inject(.key(KeyEvent(.play)))
        await rig.source.inject(.nightMode(true))
        try await waitUntil("后面五条命令都到了手机") {
            call.touchReports.count == 5 && call.nightModes.count == 2
        }
        await answer(501, cseq: 3)
        await answer(200, cseq: 4)
        await answer(404, cseq: 5)
        await answer(200, cseq: 6)
        await answer(500, cseq: 7)
        // 对不上号的：没带 CSeq 的；我们没发过的号；同一个号答第二遍（头一遍已经对掉了）。
        await answer(503, cseq: nil)
        await answer(400, cseq: 999)
        await answer(400, cseq: 2)
        noted = try await rejections(7, "七条")
        XCTAssertEqual(
            noted,
            [
                "event=rejected call=1 status=400 command=hid.touch cseq=2",
                "event=rejected call=1 status=501 command=hid.knob cseq=3",
                "event=rejected call=1 status=404 command=hid.media cseq=5",
                "event=rejected call=1 status=500 command=nightMode cseq=7",
                "event=rejected call=1 status=503 command=unknown cseq=none",
                "event=rejected call=1 status=400 command=unknown cseq=999",
                "event=rejected call=1 status=400 command=unknown cseq=2",
            ])

        // 再拒五条：逐笔只记到第 8 条为止，其余的只算进总数。
        for number in 1000..<1005 { await answer(400, cseq: number) }
        // 跟一条手机自己的请求：它答了，说明前面那些应答都读掉了、通道还在用。
        await call.sendEventRequest("POST", "/notify", cseq: 1)
        try await waitUntil("跟在后面的请求答了") { call.repliesToEventRequests.count == 1 }
        noted = try await rejections(8, "到上限")
        XCTAssertEqual(noted.count, 8, "逐笔只记头 8 条：后面那 4 条只算进总数")
        XCTAssertEqual(call.touchReports.count, 5, "被拒的命令没有重发")

        await call.hangUp()
        try await waitUntil("事件通道收场记了一笔") {
            notes.notes(about: "carplay.receiver.eventChannel").contains { $0["event"] == "ended" }
        }
        // 我们发了 7 条：开场的昼夜、按下、旋钮两条、多媒体键两条、昼夜。
        // 手机一共答了 15 条：开场那一条 200，加上面手工答的 14 条；其中 12 条不是 200。答的比发的多，是这条
        // 用例里手工多答的那几条（没带号的、对不上号的、答第二遍的）——真手机不会，记录照实数。
        XCTAssertEqual(
            rig.trail("carplay.receiver.eventChannel").last,
            "event=ended call=1 requests=1 sent=7 replies=15 rejected=12 why=disconnected")
        XCTAssertFalse(rig.everything.contains("Whatever"), "手机应答里的字不进诊断")

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("手机拒收事件通道上的命令")
    }

    /// 事件通道收场那一笔：手机发来过几条请求、答过我们几条命令；为什么断——正常断开、来的东西不成报文、
    /// 一条报文攒得太多。不成报文的那段字不进诊断。
    func testTheEventChannelNoteCountsBothDirectionsAndSaysWhyItEnded() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone()
        let notes = rig.world.notes
        func eventChannelNotes(_ count: Int, _ what: String) async throws -> [String] {
            try await waitUntil("\(what)：事件通道收场记了一笔") {
                notes.notes(about: "carplay.receiver.eventChannel").count >= count
            }
            return rig.trail("carplay.receiver.eventChannel")
        }

        // 每一通里手机都答过一条：事件口的开场（接收端先说的那一条昼夜），打通之前就答了。
        // 有来有往：手机再答三条（这里手工发三个应答，数得准），自己发两条请求，然后挂断。
        let first = try await phone.call(width: 1280, height: 720)
        first.stopAnsweringCommands()
        let answer = Data("RTSP/1.0 200 OK\r\nCSeq: 9\r\nContent-Length: 0\r\n\r\n".utf8)
        for _ in 0..<3 { await first.sendEventBytes(answer) }
        await first.sendEventRequest("POST", "/notify", cseq: 1)
        await first.sendEventRequest("POST", "/notify", cseq: 2)
        try await waitUntil("手机的两条请求都答了") { first.repliesToEventRequests.count == 2 }
        await first.hangUp()
        var noted = try await eventChannelNotes(1, "挂断")
        // 每一通里我们只发了开场的那一条（`sent=1`）；这一通里答的比发的多，是上面手工多答的三条。
        XCTAssertEqual(
            noted[0], "event=ended call=1 requests=2 sent=1 replies=4 rejected=0 why=disconnected")

        // 来的东西不成报文。
        let second = try await phone.call(width: 1280, height: 720)
        await second.sendEventBytes(Data("NOT-A-MESSAGE-SECRET\r\n\r\n".utf8))
        noted = try await eventChannelNotes(2, "不成报文")
        XCTAssertEqual(
            noted[1], "event=ended call=2 requests=0 sent=1 replies=1 rejected=0 why=malformed: malformed")
        await second.hangUp()

        // 头是完整的，说好的正文有 2 MB、迟迟不来完：攒过了事件通道的上限（1 MB）。
        let third = try await phone.call(width: 1280, height: 720)
        await third.sendEventRequest("POST", "/notify", cseq: 1)
        await third.sendEventBytes(
            Data("POST /big RTSP/1.0\r\nCSeq: 2\r\nContent-Length: 2000000\r\n\r\n".utf8))
        let piece = Data(repeating: UInt8(ascii: "A"), count: 16_000)
        for _ in 0..<70 { await third.sendEventBytes(piece) }
        noted = try await eventChannelNotes(3, "攒得太多")
        XCTAssertEqual(noted[2], "event=ended call=3 requests=1 sent=1 replies=1 rejected=0 why=backlog")
        XCTAssertFalse(rig.everything.contains("NOT-A-MESSAGE-SECRET"))
        XCTAssertFalse(rig.run.isDone)

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("事件通道的三种收场")
    }

    /// 收场那一笔的 `sent=`：这条通道上我们发了几条命令。手机收了不答的，`sent` 比 `replies` 多——「发了没答」
    /// 和「答了、拒收」（`rejected=`）在记录里分得开。
    func testTheEventChannelNoteSaysHowManyCommandsWeSent() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone()
        let call = try await phone.call(width: 1280, height: 720)
        // 开场的昼夜手机答了；从这里起它收了不答。
        call.stopAnsweringCommands()
        await rig.source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5))))
        await rig.source.inject(.touch(TouchEvent(phase: .ended, point: NormalizedPoint(x: 0.5, y: 0.5))))
        try await waitUntil("按下、抬起两份报告都到了手机") { call.touchReports.count == 2 }
        // 「手机答了开场」不等于「接收端读到了那条应答」：应答可能还在路上，这时挂断，接收端随即关掉自己
        // 这一头，没读到的就不算了（记成 `replies=0`；八路挤着跑撞到过）。跟一条手机自己的请求、等它答了再
        // 挂：这条通道是按序读的，答到这一条，排在它前面的那条应答已经数进去了。它算进 `requests=1`。
        await call.sendEventRequest("POST", "/notify", cseq: 1)
        try await waitUntil("跟在后面的请求答了") { call.repliesToEventRequests.count == 1 }
        await call.hangUp()
        let notes = rig.world.notes
        try await waitUntil("事件通道收场记了一笔") { !notes.notes(about: "carplay.receiver.eventChannel").isEmpty }
        XCTAssertEqual(
            rig.trail("carplay.receiver.eventChannel"),
            ["event=ended call=1 requests=1 sent=3 replies=1 rejected=0 why=disconnected"])

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("事件通道上发了没答")
    }

    /// 不守规矩的手机：画面那条连接上，参数集记录还没来就先来了一个关键帧（不带参数集的）。这一帧下游解不了，
    /// 而且下游要是拿自己记着的上一通的参数集去补，出来的画面是花的——所以不交出去，记一笔；参数集一到就向
    /// 手机要关键帧，之后的画面照常、从关键帧起。
    func testAPictureBeforeTheParameterSetsIsHeldBackAndAKeyframeIsAskedFor() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone { manners in
            manners.sendsAPictureBeforeTheParameterSets = true
            manners.bareKeyframes = true
        }
        let call = try await phone.call(width: 1280, height: 720)
        try await waitUntil("参数集到了之后，接收端向手机要了关键帧") { call.keyframeRequests >= 1 }
        let session = rig.session
        XCTAssertEqual(session.frames.count, 0, "抢在参数集前面的那一帧没有交出去")

        for _ in 0..<3 { try await call.sendFrame() }
        try await waitUntil("之后的画面照常") { session.frames.count == 3 }
        let frames = session.frames
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, frames.summary)
        XCTAssertEqual(session.parameterSetOnlyUnits, 0, "参数集自己不单独成帧：记着，补在关键帧前面")

        await call.hangUp()
        try await waitUntil("画面连接收场记了一笔") {
            rig.world.notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "ended" }
        }
        XCTAssertEqual(
            rig.trail("carplay.receiver.video", without: ["bytes", "codec", "spanMs"]),
            [
                "event=pictureBeforeParameterSets call=1 unit=1 kind=keyframe",
                "event=firstUnit call=1 unit=2 kind=parameterSets",
                "event=parameterSets call=1 unit=2 sets=2 profile=66 constraints=192 level=40 size=1280x720 "
                    + "refs=1 pocType=2 asked=1280x720",
                "event=firstPicture call=1 unit=3 kind=keyframe",
                // 抢在前面被扣下的那个关键帧也数在里面（5 有两个）：记的是手机发来了什么，不是交出去了什么。
                "event=ended call=1 units=5 pictures=4 keyframes=2 dropped=1 largest=21 nalTypes=1:2,5:2,7:1,8:1 "
                    + "slices=1 why=disconnected",
            ])

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("画面抢在参数集前面的手机")
    }

    /// 手机没按我们要的尺寸出画面（它自己定了一个）：参数集那一条里，它实际出的尺寸和我们要的尺寸并排记着，
    /// 便于在诊断中直接核对实际出图尺寸是否与 `/info` 声明一致。
    func testAPhoneRenderingAtItsOwnSizeShowsBothSizesSideBySide() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone()
        let call = try await phone.call(width: 960, height: 540)
        try await call.sendFrame()
        let notes = rig.world.notes
        try await waitUntil("参数集那一条记下了") {
            notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "parameterSets" }
        }
        XCTAssertEqual(
            rig.trail("carplay.receiver.video", without: ["bytes", "level"]).filter {
                $0.hasPrefix("event=parameterSets")
            },
            [
                "event=parameterSets call=1 unit=1 codec=h264 sets=2 profile=66 constraints=192 size=960x540 "
                    + "refs=1 pocType=2 asked=1280x720"
            ])

        await call.hangUp()
        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("按自己的尺寸出画面的手机")
    }

    /// 这条流开头那一段长什么样（各种单元各几个、最大的多大、一个单元几个片），数满就记一条，不等连接结束：
    /// App 要是没来得及收尾（被系统收走、崩了），结束那一条就没有了，这一条还在。之后的单元不再数种类。
    func testTheOpeningStretchOfTheStreamIsSummarisedWithoutWaitingForTheEnd() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone { $0.bareKeyframes = true }
        let call = try await phone.call(width: 1280, height: 720)
        // 开流时的参数集是第 1 个单元；再发 129 帧（头一帧是关键帧），一共 130 个单元。
        for _ in 0..<129 { try await call.sendFrame() }
        let notes = rig.world.notes
        try await waitUntil("开头那一段数满，记了一条") {
            notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "sample" }
        }
        XCTAssertFalse(
            notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "ended" }, "连接还没结束")
        let session = rig.session
        try await waitUntil("129 帧都到了下游") { session.frames.count == 129 }
        XCTAssertEqual(
            rig.trail("carplay.receiver.video", without: ["bytes", "largest", "spanMs"]).filter {
                $0.hasPrefix("event=sample")
            },
            ["event=sample call=1 units=120 pictures=119 keyframes=1 nalTypes=1:118,5:1,7:1,8:1 slices=1"])

        await call.hangUp()
        try await waitUntil("画面连接收场记了一笔") {
            notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "ended" }
        }
        XCTAssertEqual(
            rig.trail("carplay.receiver.video", without: ["bytes", "largest", "spanMs"]).last,
            "event=ended call=1 units=130 pictures=129 keyframes=1 dropped=0 nalTypes=1:118,5:1,7:1,8:1 "
                + "slices=1 why=disconnected", "总数是全部 130 个；种类只数了开头 120 个")
        // 两条都带着「从第一个单元到这里隔了多少毫秒」（这里的钟是真的，只看有、而且收尾那一条不比开头那一段短；
        // 数算得对不对在 `PictureStreamTallyTests` 里用给定的时刻验）。
        let video = notes.notes(about: "carplay.receiver.video")
        let sampleSpan = try XCTUnwrap(video.first { $0["event"] == "sample" }?["spanMs"].flatMap { Int($0) })
        let endedSpan = try XCTUnwrap(video.last { $0["event"] == "ended" }?["spanMs"].flatMap { Int($0) })
        XCTAssertGreaterThanOrEqual(sampleSpan, 0)
        XCTAssertGreaterThanOrEqual(endedSpan, sampleSpan)

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("开头那一段的样子")
    }

    /// 事件通道上两种协议名都认：手机用 `HTTP/1.1` 发来的请求照它的协议名回；手机用 `HTTP/1.1` 答我们的命令，
    /// 照样读得掉、算一条应答，通道不断。
    func testTheEventChannelSpeaksEitherProtocolName() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone()
        let call = try await phone.call(width: 1280, height: 720)
        call.stopAnsweringCommands()

        await call.sendEventRequest("POST", "/notify", cseq: 7, version: "HTTP/1.1")
        await call.sendEventRequest("POST", "/notify", cseq: 8)
        try await waitUntil("两条请求都答了") { call.repliesToEventRequests.count == 2 }
        XCTAssertEqual(call.repliesToEventRequests.map(\.version), ["HTTP/1.1", "RTSP/1.0"], "照请求的协议名回")
        XCTAssertEqual(call.repliesToEventRequests.map { $0.headers["CSeq"] }, ["7", "8"])
        XCTAssertEqual(call.repliesToEventRequests.map(\.statusCode), [200, 200])
        // 应答和控制通道上的空应答是同一种：同样的那几项头部、同样的次序（参考实现两条通道用的是同一个写法）。
        XCTAssertEqual(
            call.repliesToEventRequests.map { reply in
                String(decoding: RTSPMessage.encode(reply), as: UTF8.self)
            },
            [
                "HTTP/1.1 200 OK\r\nServer: CastLink/1.0\r\nContent-Length: 0\r\n"
                    + "Content-Type: application/octet-stream\r\nCSeq: 7\r\n\r\n",
                "RTSP/1.0 200 OK\r\nServer: CastLink/1.0\r\nContent-Length: 0\r\n"
                    + "Content-Type: application/octet-stream\r\nCSeq: 8\r\n\r\n",
            ])

        // 手机用 HTTP/1.1 的样子答一条命令，后面再跟一条请求：请求被答了，说明前面那条应答读掉了、通道还在。
        await call.sendEventBytes(Data("HTTP/1.1 200 OK\r\nCSeq: 1\r\nContent-Length: 0\r\n\r\n".utf8))
        await call.sendEventRequest("POST", "/notify", cseq: 9, version: "HTTP/1.1")
        try await waitUntil("跟在后面的请求也答了") { call.repliesToEventRequests.count == 3 }
        XCTAssertEqual(call.repliesToEventRequests.last?.version, "HTTP/1.1")

        await call.hangUp()
        let notes = rig.world.notes
        try await waitUntil("事件通道收场记了一笔") { !notes.notes(about: "carplay.receiver.eventChannel").isEmpty }
        // 答过两条：开场的那一条昼夜（打通之前照常答的），加上面用 HTTP/1.1 的样子答的那一条。
        XCTAssertEqual(
            rig.trail("carplay.receiver.eventChannel"),
            ["event=ended call=1 requests=3 sent=1 replies=2 rejected=0 why=disconnected"])

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("事件通道上两种协议名")
    }

    /// 控制通道上，头部里单独带着回车或换行的请求不答、挂断：`CSeq` 的值是原样带回应答的，答了就等于让对面往
    /// 我们的应答里写一行它自己的头。诊断里说得出原因，不带对面发来的字。
    func testAControlRequestSmugglingALineBreakIsHungUpOnUnanswered() async throws {
        let rig = try Rig()
        try await rig.ready()
        let raw = try await rig.rawControl()
        try await raw.send(Data("OPTIONS * RTSP/1.0\r\nCSeq: 1\nX-Injected: yes\r\n\r\n".utf8))
        let why = try await ending(rig, count: 1, "头部里带着换行")
        XCTAssertEqual(why, "unreadable: malformed（RTSP 头部里有单独的回车或换行）")
        // 没有应答：这条连接上读到的只有「对面关了」。
        var answered = Data()
        for await chunk in raw.incoming { answered.append(chunk) }
        XCTAssertEqual(answered, Data(), "被挂断的连接上不该有应答")
        let everything = rig.world.notes.notes.flatMap { note in note.fields.map(\.value) }.joined(
            separator: " ")
        XCTAssertFalse(everything.contains("Injected"), "对面塞进来的字不进诊断")
        XCTAssertFalse(rig.run.isDone, "被挂断的连接不让投屏结束")
        await raw.close()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("控制通道上带着换行的请求")
    }

    /// 事件通道上，头部里单独带着回车或换行的请求不答：`CSeq` 的值是原样带回应答的，答了就等于让对面往我们的
    /// 应答里写一行它自己的头。这条通道不再往下读，收场那一笔写明原因；控制通道、画面不受牵连。
    func testAnEventRequestSmugglingALineBreakIsNotAnswered() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone()
        let call = try await phone.call(width: 1280, height: 720)

        await call.sendEventRequest("POST", "/notify", cseq: 7)
        try await waitUntil("正常的那条答了") { call.repliesToEventRequests.count == 1 }

        await call.sendEventBytes(
            Data("POST /notify RTSP/1.0\r\nCSeq: 8\nX-Injected: yes\r\nContent-Length: 0\r\n\r\n".utf8))
        let notes = rig.world.notes
        try await waitUntil("事件通道收场记了一笔") { !notes.notes(about: "carplay.receiver.eventChannel").isEmpty }
        XCTAssertEqual(
            rig.trail("carplay.receiver.eventChannel"),
            [
                "event=ended call=1 requests=1 sent=1 replies=1 rejected=0 "
                    + "why=malformed: malformed（RTSP 头部里有单独的回车或换行）"
            ])
        XCTAssertEqual(call.repliesToEventRequests.count, 1, "带着换行的那条没有得到应答")
        XCTAssertFalse(rig.trail("carplay.receiver.eventChannel").joined().contains("Injected"))

        // 控制通道照常。
        let status = try await phone.ask(call, "POST", uri: "/feedback")
        XCTAssertEqual(status, 200)

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("事件通道上带着换行的请求")
    }

    // MARK: 量

    /// 稳定之后手机每两秒问一次 `/feedback`：不能一笔一笔记下去，也不能让它把别的请求的名额占掉——只逐条记
    /// 头两条，其余只数数。别的请求每条连接头 48 条逐条记；之后只记没正常答的，最多再 48 条；总数在收场那一笔里。
    func testOnlyTheOpeningRequestsAndTheAbnormalOnesAreNotedOneByOne() async throws {
        let rig = try Rig()
        try await rig.ready()
        let phone = rig.phone()
        let call = try await phone.call(width: 1280, height: 720)
        let opening = rig.trail("carplay.receiver.request").count
        XCTAssertEqual(opening, 9, "验证两条、第一段 SETUP、/info、RECORD、三条命令、流的 SETUP")

        for _ in 0..<60 { _ = try await phone.feedback(call) }
        XCTAssertEqual(rig.trail("carplay.receiver.request").count, opening + 2, "/feedback 只逐条记头两条")

        for _ in 0..<60 {
            let status = try await phone.ask(call, "GET", uri: "/info")
            XCTAssertEqual(status, 200)
        }
        XCTAssertEqual(rig.trail("carplay.receiver.request").count, 48, "别的正常请求逐条记到第 48 条为止")

        for _ in 0..<60 {
            let status = try await phone.ask(call, "POST", uri: "/not-implemented")
            XCTAssertEqual(status, 501)
        }
        let noted = rig.world.notes.notes(about: "carplay.receiver.request")
        XCTAssertEqual(noted.count, 96, "之后没正常答的再记 48 条")
        XCTAssertEqual(noted[48]["n"], "130", "第 49 笔是第一条 501：它是第 130 条请求")
        XCTAssertTrue(noted[48...].allSatisfy { $0["status"] == "501" })

        _ = try await phone.feedback(call)
        XCTAssertEqual(rig.trail("carplay.receiver.request").count, 96)
        await call.hangUp()
        _ = try await ending(rig, count: 1, "挂断")
        XCTAssertEqual(
            rig.trail("carplay.receiver.control", without: ["conn"]).last,
            "event=ended call=1 requests=190 feedback=61 notImplemented=60 why=disconnected",
            "总数都在收场那一笔里")

        await phone.shutdown()

        // 配对 / 验证走不下去的那一条，应答的状态码是 200（错误在正文里）——过了头 48 条也要记。
        let raw = try await rig.rawControl()
        // 把应答读掉、数着：52 条都答了再关（关早了，最后那条的应答发不出去，收场的原因就不一样了）。
        let answers = Locked(0)
        let reading = Task {
            for await chunk in raw.incoming {
                let text = String(decoding: chunk, as: UTF8.self)
                answers.update { $0 += text.components(separatedBy: "RTSP/1.0 ").count - 1 }
            }
        }
        for cseq in 1...50 { try await raw.send(VirtualCarPlayPhone.request("OPTIONS", "*", cseq: cseq)) }
        try await raw.send(
            VirtualCarPlayPhone.request(
                "POST", "/pair-verify", cseq: 51, body: Data([0xFF]), type: "application/pairing+tlv8"))
        try await raw.send(VirtualCarPlayPhone.request("OPTIONS", "*", cseq: 52))
        try await waitUntil("另一条连接上 52 条都答了") { answers.value == 52 }
        await raw.close()
        await reading.value
        _ = try await ending(rig, count: 2, "另一条连接断开")
        XCTAssertEqual(
            rig.trail("carplay.receiver.request", without: ["conn", "in", "out", "ms"]).last,
            "n=51 method=POST path=/pair-verify status=200 enc=0 next=failed")
        XCTAssertEqual(rig.trail("carplay.receiver.request").count, 96 + 49)
        XCTAssertEqual(
            rig.trail("carplay.receiver.control", without: ["conn"]).last,
            "event=ended call=- requests=52 feedback=0 notImplemented=0 why=disconnected")

        try await rig.stop()
        await rig.world.assertNothingLeftBehind("问了一百多次的手机")
    }

    // MARK: 不带敏感内容

    /// 把不该离开手机的东西都放进去走一遍，再把诊断里的每一个字翻一遍。
    func testNothingSensitiveEverReachesTheNotes() async throws {
        let leaky = Leaky()
        let rig = try Rig(
            authSetup: { body in
                if body == Data("throw".utf8) { throw leaky }
                return Data("AUTH-REPLY-SECRET-0123456789".utf8)
            }, knowsThePhone: false)
        try await rig.ready()

        // 一通完整的电话：配件认证（正文是可辨认的字）、配对、验证、问尺寸、出画面、要声音、问反馈。
        let phone = rig.phone { manners in
            manners.opensWithOptions = true
            manners.authSetup = Data("AUTH-REQUEST-SECRET-0123456789".utf8)
            manners.pairsWithPIN = Self.pin
            manners.timingPort = 51234
        }
        let call = try await phone.callAtTheAnnouncedSize()
        XCTAssertEqual(call.authSetupReply?.body, Data("AUTH-REPLY-SECRET-0123456789".utf8))
        for _ in 0..<3 { try await call.sendFrame() }
        let session = rig.session
        try await waitUntil("画面到车机那头") { session.frames.count == 3 }
        _ = try await phone.startAudio(
            call, type: 102, audioType: "PURPOSE-SECRET", streamID: 0x5EC2_E7ED_5EC2_E7ED,
            formatBits: 0x40_0000)
        _ = try await phone.feedback(call)
        _ = try await phone.ask(call, "GET", uri: "/info?token=QUERY-SECRET")
        let secret = try XCTUnwrap(call.sharedSecret)

        // 另外几条连接：路径里带主机和会话号的、方法是乱码的、处理器抛错的。
        let plist = try BinaryPlist.serialize(.dict(["ekey": .data(Data("SETUP-BODY-SECRET".utf8))]))
        let early = try await rig.rawControl()
        try await early.send(
            VirtualCarPlayPhone.request(
                "SETUP", "rtsp://10.11.12.13/SESSION-SECRET", cseq: 1, body: plist,
                type: CarPlayReceiverControl.plistType))
        _ = try await ending(rig, count: 1, "没验证就 SETUP")

        let odd = try await rig.rawControl()
        try await odd.send(
            VirtualCarPlayPhone.request("MÉTH\u{1}ODE", "/chemin/é\u{7}?q=QUERY-SECRET", cseq: 1))
        try await waitUntil("乱码方法的那条记了一笔") {
            rig.world.notes.notes(about: "carplay.receiver.request").contains {
                $0["status"] == "501" && $0["n"] == "1"
            }
        }

        let throwing = try await rig.rawControl()
        try await throwing.send(
            VirtualCarPlayPhone.request(
                "POST", "/auth-setup", cseq: 1, body: Data("throw".utf8), type: "application/octet-stream"))
        let thrown = try await ending(rig, count: 2, "处理器抛错")
        XCTAssertTrue(thrown.hasPrefix("refused POST /auth-setup: "), thrown)
        XCTAssertTrue(thrown.hasSuffix("#1"), "处理器抛的错只留「错误域#错误码」：\(thrown)")

        await call.hangUp()
        _ = try await ending(rig, count: 3, "挂断")
        await early.close()
        await odd.close()
        await throwing.close()
        await phone.shutdown()
        try await rig.stop()

        let everything = rig.everything
        // 两头的长期密钥、这一通的共享密钥：哪种写法都不能出现。
        let identities = rig.identities
        for (name, bytes) in [
            ("接收端的长期私钥", identities.accessoryLTSK), ("接收端的长期公钥", identities.accessoryLTPK),
            ("手机的长期私钥", identities.controllerLTSK), ("手机的长期公钥", identities.controllerLTPK),
            ("这一通的共享密钥", secret),
        ] {
            XCTAssertNil(leak(of: bytes, in: everything), "诊断里出现了\(name)")
        }
        // 正文里的字、对面发来的路径里的主机 / 会话号 / 查询串、不认得的用途名、错误的描述、手机的名字。
        for word in [
            "AUTH-REQUEST-SECRET", "AUTH-REPLY-SECRET", "SETUP-BODY-SECRET", "10.11.12.13", "SESSION-SECRET",
            "QUERY-SECRET", "PURPOSE-SECRET", "ERROR-DESCRIPTION-SECRET", "SECRET",
            String(decoding: identities.controllerID, as: UTF8.self),
        ] {
            XCTAssertFalse(everything.contains(word), "诊断里出现了「\(word)」：\n\(everything)")
        }
        // 流号（它是派生这一路密钥的输入）不记。
        XCTAssertFalse(everything.contains("\(0x5EC2_E7ED_5EC2_E7ED as UInt64)"))
        XCTAssertFalse(everything.contains("\(Int64(bitPattern: 0x5EC2_E7ED_5EC2_E7ED))"))
        // 每一个值都是可见的 ASCII 加上本仓库自己写的那几句中文——没有控制字符，也没有对面发来的别的字。
        let odd501 = try XCTUnwrap(
            rig.world.notes.notes(about: "carplay.receiver.request").first {
                $0["path"]?.hasPrefix("/chemin") == true
            })
        // 协议内核自己也可能先收拾一遍（把不可见的字丢掉），所以不钉死是哪一种写法：只要求可见、不超长。
        let (method, path) = (odd501["method"] ?? "", odd501["path"] ?? "")
        XCTAssertTrue(["M?TH?ODE", "MTHODE"].contains(method), method)
        XCTAssertTrue(["/chemin/??", "/chemin/"].contains(path), path)
        for note in rig.world.notes.notes {
            for field in note.fields where note.topic == "carplay.receiver.request" {
                XCTAssertTrue(
                    field.value.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) }, "\(note)")
                XCTAssertLessThanOrEqual(field.value.count, 48, "\(note)")
            }
        }
        await rig.world.assertNothingLeftBehind("把敏感内容都走了一遍")
    }
}
