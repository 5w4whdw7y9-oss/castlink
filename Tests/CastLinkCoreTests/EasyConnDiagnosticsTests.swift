import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 亿连会话期给诊断留的几笔：车机是哪种、投屏应用哪个版本；车机发了哪些我们没有专门处理的命令；
/// 车机做没做授权校验；以及「车机的投屏应用没有激活」这种断法——那不是掉线，重连没有用。
///
/// 前三组用手写的车机（握手走完之后四条连接都由用例摆布）；最后一组走编排器和虚拟车机。
final class EasyConnDiagnosticsTests: XCTestCase {
    /// 手写车机的一条连接。
    private struct Channel: Sendable {
        let transport: any Transport
        let reader: ChannelReader
    }

    /// 手写的车机：应答邀请、按真车的次序把四条连接建起来、走完握手（握手里报的车机信息由用例给），
    /// 之后什么都不自己做。
    private final class HandCar: @unchecked Sendable {
        struct Channels: Sendable {
            let c2p: Channel
            let p2c: Channel
            let ctrl: Channel
            let media: Channel
        }

        /// 握手还没走完就发一条授权校验、读到手机的应答之后关掉一条连接的车机。
        struct Drop: Sendable {
            enum Stage: Sendable {
                /// 业务口第一条刚握完手就查，随后关的是它。
                case business
                /// 控制口握完手才查（校验照旧发在业务口第一条上），随后只关控制口。
                case control
            }
            let stage: Stage
            let check: UInt32
            /// 读到应答之后、关连接之前做的事（用例在这里拨钟）。
            let beforeClosing: @Sendable () -> Void
        }

        private let lock = NSLock()
        private var ready: Channels?
        private var invited = 0
        private let drop: Drop?

        init(_ fabric: InMemoryFabric, carInfo: Data = Data("{}".utf8), drop: Drop? = nil) {
            self.drop = drop
            fabric.serve(TransportEndpoint("car:10930")) { invite in
                self.lock.withLock { self.invited += 1 }
                Task { await self.answer(invite, fabric, carInfo) }
            }
        }

        var channels: Channels? { lock.withLock { ready } }
        /// 手机来过几次邀请。
        var invites: Int { lock.withLock { invited } }

        private func answer(_ invite: any Transport, _ fabric: InMemoryFabric, _ carInfo: Data) async {
            func connect(_ port: Int) async -> Channel? {
                guard let transport = try? await fabric.connect(to: TransportEndpoint("phone:\(port)")) else {
                    return nil
                }
                return Channel(transport: transport, reader: ChannelReader(transport))
            }
            _ = try? await ChannelReader(invite).nextBusiness()
            try? await invite.send(EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
            await invite.close()
            guard let c2p = await connect(10922) else { return }
            try? await c2p.transport.send(EasyConnFraming.business(0x10000))
            _ = try? await c2p.reader.nextBusiness()  // 0x10001
            try? await c2p.transport.send(EasyConnFraming.business(0x10010, carInfo))
            _ = try? await c2p.reader.nextBusiness()  // 0x10011
            /// 发授权校验，读手机的应答（「不支持」），做完用例要做的事，关掉给的那条连接。
            func checkThenClose(_ drop: Drop, _ closing: Channel) async {
                try? await c2p.transport.send(
                    EasyConnFraming.business(drop.check, Data(#"{"uuid":"X"}"#.utf8)))
                _ = try? await c2p.reader.nextBusiness()
                drop.beforeClosing()
                await closing.transport.close()
            }
            if let drop, case .business = drop.stage { return await checkThenClose(drop, c2p) }
            guard let p2c = await connect(10922) else { return }
            try? await p2c.transport.send(EasyConnFraming.business(0x20000))
            _ = try? await p2c.reader.nextBusiness()  // 0x20001
            guard let ctrl = await connect(10711) else { return }
            let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 1908, height: 672))
            try? await ctrl.transport.send(EasyConnFraming.control(0x10, config))
            _ = try? await ctrl.reader.nextControl()  // 0x11
            try? await ctrl.transport.send(EasyConnFraming.control(0x40))
            _ = try? await ctrl.reader.nextControl()  // 0x41
            try? await ctrl.transport.send(EasyConnFraming.control(0x70))
            _ = try? await ctrl.reader.nextControl()  // 0x71
            if let drop, case .control = drop.stage { return await checkThenClose(drop, ctrl) }
            guard let media = await connect(10710) else { return }
            lock.withLock { ready = Channels(c2p: c2p, p2c: p2c, ctrl: ctrl, media: media) }
        }
    }

    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let car: HandCar
        let env: RuntimeEnv
        let sink: EasyConnReverseSink
        let peer: DiscoveredPeer

        /// - Parameter telling: 给了的话，手机这头用的网络包上它：接进来的连接能被用例说成「发送卡满时限、
        ///   我们自己判死的」（见 `TellingFabric`）。车机那头用的还是里面那张。
        /// - Parameter announces: 这台车机在局域网上宣告的编号（发现时拿到的那个）；不给就是没宣告。
        init(
            carInfo: Data = Data("{}".utf8), recordsUnhandledCommandBodies: Bool = false,
            telling: TellingFabric.Book? = nil, announces: String? = nil
        ) {
            peer = DiscoveredPeer(
                id: "car:10930", name: "手写车机", sinkID: SinkID("easyconn.reverse"), identity: announces)
            car = HandCar(fabric, carInfo: carInfo)
            var phone: any TransportFabric = fabric
            if let telling { phone = TellingFabric(fabric, telling) }
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: phone, notes: notes)
            // 手机不在业务口第二条上发心跳（手写车机不答它），也不回保活的空帧：没有按真实时间来的东西。
            sink = EasyConnReverseSink(
                pullHoldNanos: 0, liveness: EasyConnLiveness(p2cHeartbeatInterval: nil), inviteCooldown: nil,
                recordsUnhandledCommandBodies: recordsUnhandledCommandBodies)
        }

        /// 连上，并等车机那头四条连接都就位。
        func connect() async throws -> (session: any SinkSession, car: HandCar.Channels) {
            let (sink, peer, env, car) = (self.sink, self.peer, self.env, self.car)
            let session = try await withTimeout("连上手写车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            try await waitUntil("车机那头四条连接都就位", timeoutSeconds: 10) { car.channels != nil }
            return (session, try XCTUnwrap(car.channels))
        }

        func noted(_ topic: String) -> [DiagnosticNote] { notes.notes(about: topic) }
    }

    /// 在业务口第一条上发一条命令，读手机的应答。
    private func ask(
        _ car: HandCar.Channels, _ command: UInt32, _ body: Data = Data(), file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> EasyConnFraming.Packet {
        try await car.c2p.transport.send(EasyConnFraming.business(command, body))
        let reader = car.c2p.reader
        let reply = try await withTimeout(
            "手机应答 0x\(String(command, radix: 16))", seconds: 10, file: file, line: line
        ) {
            try await reader.nextBusiness()
        }
        return try XCTUnwrap(reply, file: file, line: line)
    }

    /// 在控制口上发一个心跳、等应答：应答回来时，控制口上此前发的东西手机都处理过了。
    private func settleControl(_ car: HandCar.Channels) async throws {
        try await car.ctrl.transport.send(EasyConnFraming.control(0x40))
        let reader = car.ctrl.reader
        let reply = try await withTimeout("控制口的心跳被应答", seconds: 10) { try await reader.nextControl() }
        XCTAssertEqual(reply?.command, 0x41)
    }

    /// 控制口上刚发了一条手机不认得的命令：它回「不支持」（`0x7f02`，空体）。
    private func expectUnsupported(
        _ car: HandCar.Channels, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let reader = car.ctrl.reader
        let reply = try await withTimeout("手机回了「不支持」", seconds: 10, file: file, line: line) {
            try await reader.nextControl()
        }
        XCTAssertEqual(reply?.command, EasyConnCommand.Control.unsupported, file: file, line: line)
        XCTAssertEqual(reply?.body, Data(), "空体", file: file, line: line)
    }

    private func describe(_ notes: [DiagnosticNote]) -> Set<String> {
        Set(notes.map { "\($0["channel"] ?? "?") \($0["command"] ?? "?") \($0["bytes"] ?? "?")" })
    }

    // MARK: - 车机是哪种

    /// 握手里车机报的型号、投屏应用的包名和版本记一笔，一条会话一次；车机的编号、蓝牙地址、配对码不记。
    func testTheCarsModelAndAppVersionAreNotedWithoutItsIdentifiers() async throws {
        let info: [String: Any] = [
            "HUName": "HU+ 大屏", "carBrand": "Demo", "carModel": "Wide",
            "package_name": "net.easyconn.carman.demo", "version_name": "1.2.3", "version_code": 1230,
            "channel": "demo", "flavor": "production", "sdkVersion": "3.2.1", "pxcVersion": "1.4",
            "productType": "HU", "screenType": 1, "dpi": 160, "supportMirrorReconnect": true,
            "supportMic": false, "HUID": "HU-SECRET-0001", "uuid": "UUID-SECRET",
            "btAddress": "AA:BB:CC:DD:EE:FF",
            "btPin": "0000", "btName": "HU",
            "socketTimeoutPeriod": 9, "socketTimeoutPeriodWifi": 12, "supportScreenTouch": true,
            "supportHID": false, "supportSyncCorrectTime": true,
        ]
        let rig = Rig(carInfo: try JSONSerialization.data(withJSONObject: info))
        let (session, _) = try await rig.connect()
        XCTAssertEqual(session.receiverHasMicrophone, false, "车机报 supportMic=false 应透出到 SinkSession")

        let notes = rig.noted("easyconn.car")
        XCTAssertEqual(notes.count, 1)
        let note = try XCTUnwrap(notes.first)
        XCTAssertEqual(
            note.fields.map { "\($0.name)=\($0.value)" },
            [
                "name=HU+ 大屏", "brand=Demo", "model=Wide", "app=net.easyconn.carman.demo",
                "appVersion=1.2.3", "appBuild=1230", "channel=demo", "flavor=production", "sdk=3.2.1",
                "pxc=1.4", "product=HU", "screenType=1", "dpi=160", "mirrorReconnect=true", "mic=false",
                "socketTimeout=9", "socketTimeoutWifi=12", "touch=true", "syncTime=true",
                // 编号本身不记；只记它和局域网上宣告的那个对不对得上（这台没宣告）、报的那个有多长。
                "identity=not_announced", "identityBytes=14",
            ])
        let everything = note.fields.map(\.value).joined(separator: " ")
        for secret in ["HU-SECRET-0001", "UUID-SECRET", "AA:BB:CC:DD:EE:FF", "0000"] {
            XCTAssertFalse(everything.contains(secret), "不该记下 \(secret)")
        }
        await session.teardown()
    }

    /// 车机报来的文字是对端给的：每一项去掉控制字符和换行、成串的不透明数据换成长度，再截到 64 个字符。
    /// 一项不许带出一大段东西，也不许靠换行在导出的记录里伪造出另一行。
    func testWhatTheCarSaysAboutItselfIsCleanedAndCutShort() async throws {
        let info: [String: Any] = [
            "HUName": String(repeating: "屏", count: 200),
            "carBrand": "Demo\neasyconn.fake topic=injected\u{07}",
            "carModel": "\u{01}\u{02}",
            "package_name": String(repeating: "0123456789abcdef", count: 4),
            "version_name": "1.2.3",
        ]
        let rig = Rig(carInfo: try JSONSerialization.data(withJSONObject: info))
        let (session, _) = try await rig.connect()
        XCTAssertNil(session.receiverHasMicrophone, "车机未报 supportMic 时应保持 nil")
        let note = try XCTUnwrap(rig.noted("easyconn.car").first)
        let fields = Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
        XCTAssertEqual(
            fields["name"], String(repeating: "屏", count: EasyConnReverseSession.carFieldLimit) + "…",
            "太长的截到 \(EasyConnReverseSession.carFieldLimit) 个字符")
        XCTAssertEqual(fields["brand"], "Demo easyconn.fake topic=injected", "换行变成空格、控制字符去掉：还是一行")
        XCTAssertNil(fields["model"], "只有控制字符的一项：不记")
        XCTAssertEqual(fields["appVersion"], "1.2.3")
        let app = try XCTUnwrap(fields["app"])
        XCTAssertFalse(app.contains("0123456789abcdef"), "成串的十六进制不原样写：\(app)")
        for value in note.fields.map(\.value) {
            XCTAssertLessThanOrEqual(value.count, EasyConnReverseSession.carFieldLimit + 1)
            XCTAssertFalse(value.contains("\n"))
        }
        await session.teardown()
    }

    /// 车机什么都没报（空的 JSON）：照样记一笔，里面只有「编号没报」这一项——看得出「它没报」。
    func testACarThatReportsNothingStillLeavesAnEmptyNote() async throws {
        let rig = Rig()
        let (session, _) = try await rig.connect()
        XCTAssertEqual(
            rig.noted("easyconn.car").map { $0.fields.map { "\($0.name)=\($0.value)" } },
            [["identity=not_reported"]])
        await session.teardown()
    }

    /// 车机在会话里报的编号，和它在局域网上宣告的那个放在一起看：记的只有结果和报的那个有多长，两头的原文、
    /// 算出来的摘要都不进记录。对得上、对不上（多三项）各一遍。
    func testTheReportedIdentityIsOnlyComparedWithTheAnnouncedOne() async throws {
        // 「abc」的摘要是公开的示例值。
        let digest = "900150983cd24fb0d6963f7d28e17f72"
        func identity(announces: String) async throws -> [String] {
            let rig = Rig(
                carInfo: try JSONSerialization.data(withJSONObject: ["HUID": "abc"]), announces: announces)
            let (session, _) = try await rig.connect()
            let note = try XCTUnwrap(rig.noted("easyconn.car").first)
            let everything = note.fields.map(\.value).joined(separator: " ")
            XCTAssertFalse(everything.contains("abc"), "报的原文不进记录")
            XCTAssertFalse(everything.contains(digest.prefix(8)), "摘要、宣告的那个都不进记录")
            await session.teardown()
            return note.fields.map { "\($0.name)=\($0.value)" }
        }
        let same = try await identity(announces: digest)
        XCTAssertEqual(same, ["identity=same", "identityBytes=3"])
        let upper = try await identity(announces: digest.uppercased())
        XCTAssertEqual(
            upper,
            [
                "identity=different", "identityBytes=3", "identityRaw=0", "identityRawNoCase=0",
                "identityDigestNoCase=1",
            ])
    }

    // MARK: - 车机说每一类声音要不要经连接收

    /// 车机的声音去向（`0x10020`）：照旧回 `0x10021`；里面五项读出来记一笔，内容变了再记一笔，没变不重复记。
    /// 行为不变——我们现在不看它；哪台车机要是说了「音乐不要经连接发」，记录里看得出来。
    func testTheCarsAudioRoutingIsNotedWhenItChanges() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        func routing() -> [String] {
            rig.noted("easyconn.audio.routing").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        let all = Data(#"{"autoChangeToBT":true,"music":true,"talkie":true,"tts":true,"vr":true}"#.utf8)
        for _ in 0..<2 {
            let reply = try await ask(car, EasyConnAudio.configCommand, all)
            XCTAssertEqual(reply.command, EasyConnAudio.configReply)
        }
        XCTAssertEqual(routing(), ["tts=1 vr=1 talkie=1 music=1 autoChangeToBT=1"], "一样的不重复记")

        _ = try await ask(car, EasyConnAudio.configCommand, Data(#"{"music":false,"tts":1,"vr":0}"#.utf8))
        _ = try await ask(car, EasyConnAudio.configCommand, Data())
        XCTAssertEqual(
            routing(),
            [
                "tts=1 vr=1 talkie=1 music=1 autoChangeToBT=1",
                "tts=1 vr=0 talkie=- music=0 autoChangeToBT=-",
                "tts=- vr=- talkie=- music=- autoChangeToBT=-",
            ])
        await session.teardown()
    }

    // MARK: - 两处跨任务读写的状态

    /// 车机能力信息：业务口的读循环每收到一次 `0x10010` 写一次，别的任务随时在读；上层让车机开录时给的
    /// 参数：`requestCarMic` 写，读循环每收到一包车机麦克风的声音读一次。两样都过会话的那把锁。
    /// 普通构建下打不打架看不出来（这条用例只保证两头同时跑时读到的总是完整的一份）；
    /// 去掉锁要在线程检查（`--sanitize=thread`）下才报。
    func testCarInfoAndMicrophoneSettingsCanBeReadWhileTheyAreWritten() async throws {
        let rig = Rig(carInfo: Data(#"{"HUName":"first","carBrand":"A"}"#.utf8))
        let (session, car) = try await rig.connect()
        let easyConn = try XCTUnwrap(session as? EasyConnReverseSession)
        XCTAssertEqual(easyConn.carInfo?.huName, "first")

        let reading = Task { () -> Int in
            var odd = 0
            for _ in 0..<20_000 {
                let name = easyConn.carInfo?.huName
                if name != "first" && name != "second" { odd += 1 }
                await Task.yield()
            }
            return odd
        }
        let asking = Task {
            for rate in 0..<200 {
                try? await easyConn.requestCarMic(
                    EasyConnMicUplink.StartConfig(sampleRate: 16000 + rate, channel: 1, format: 16))
            }
        }
        for round in 0..<200 {
            let name = round % 2 == 0 ? "second" : "first"
            _ = try await ask(car, 0x10010, Data(#"{"HUName":"\#(name)","carBrand":"A"}"#.utf8))
            _ = try await ask(car, EasyConnMicUplink.audioDataCommand, Data(count: 64))
        }
        await asking.value
        let odd = await reading.value
        XCTAssertEqual(odd, 0, "读到的总是完整的一份")
        await session.teardown()
    }

    // MARK: - 实体按键和触控报文

    /// 实体按键只认点按和长按：车机按一次键依次发「按下、抬起、点按」，往上只送一次。切歌键 500 毫秒之内
    /// 又点一次的不算，从上一次算数的那一下起满 500 毫秒的算；音量键连点都算。每一条照常应答。
    /// 控制口上不带时间戳的 10 字节触控包照收（原来写死至少 18 字节）。
    func testAButtonPressTriggersOnceAndShortTouchPacketsAreRead() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        let inputs = TimedStream(session.inputEvents)
        func button(_ code: Int, _ type: Int) async throws {
            let reply = try await ask(
                car, EasyConnButton.command, Data(#"{"code":\#(code),"type":\#(type)}"#.utf8))
            XCTAssertEqual(reply.command, EasyConnButton.replyCommand, "每一条都照常应答")
        }
        func keys(_ count: Int, _ what: String) async throws -> [InputEvent] {
            var events: [InputEvent] = []
            while events.count < count {
                let taken = try await inputs.next(what, seconds: 10)
                let event = try XCTUnwrap(taken, "\(what)：输入事件的流到头了")
                // 握手、开头的别的事件（要关键帧之类）不算。
                if case .key = event { events.append(event) }
            }
            return events
        }

        // 下一首：按下、抬起、点按——一次。
        try await button(4161, 1)
        try await button(4161, 0)
        try await button(4161, 2)
        // 300 毫秒后又点：不算。再过 200 毫秒（满 500）：算。
        rig.clock.advance(by: .milliseconds(300))
        try await button(4161, 2)
        rig.clock.advance(by: .milliseconds(200))
        try await button(4161, 2)
        // 双击不触发；长按触发（上一首）。音量键连点两次都算。
        try await button(4162, 3)
        try await button(4162, 4)
        try await button(4176, 2)
        try await button(4176, 2)
        let got = try await keys(5, "按键事件")
        XCTAssertEqual(
            got,
            [
                .key(KeyEvent(.next)), .key(KeyEvent(.next)), .key(KeyEvent(.previous)),
                .key(KeyEvent(.volumeUp)), .key(KeyEvent(.volumeUp)),
            ])

        // 控制口上 10 字节的系统按键包（返回键 0x414）：不带时间戳也读得出来。
        var short = Data()
        for field: UInt32 in [4, 0, 0, 0, 0x414] { short += EasyConnFraming.le(field, 2) }
        XCTAssertEqual(short.count, 10)
        try await car.ctrl.transport.send(EasyConnFraming.control(EasyConnTouch.controlCommand, short))
        let back = try await keys(1, "10 字节的系统按键")
        XCTAssertEqual(back, [.key(KeyEvent(.back))])
        await session.teardown()
    }

    // MARK: - 触控和实体按键的总账

    /// 收场时触控和实体按键各记一笔总账，只有次数：往上送了几下（按下 / 移动 / 抬起 / 系统按键），各种没送
    /// 的各几个（包太短、类型不认得、手指编号超出、没按下过就来的移动或抬起、不认得的键），见过的最大手指
    /// 编号；实体按键点按 / 长按送了几次，按下抬起双击、没有语义的键、防抖挡掉的、读不出来的各几次。
    /// 头一个触控包当场另记一笔（多长、哪一种、送上去没有）——会话没正常收场也留得下。
    /// 点了屏幕没反应时，凭这两笔看得出触控包到没到。
    func testTouchAndButtonTotalsAreNotedWhenTheSessionEnds() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        func text(_ topic: String) -> [String] {
            rig.noted(topic).map { note in note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        /// 控制口上发一个 `0x20`：类型、x、y、手指编号、键码，后面带不带 8 个字节的时间戳。
        func control(_ fields: [UInt32], timestamp: Bool = true) async throws {
            var body = Data()
            for field in fields { body += EasyConnFraming.le(field, 2) }
            if timestamp { body += Data(count: 8) }
            try await car.ctrl.transport.send(EasyConnFraming.control(EasyConnTouch.controlCommand, body))
        }

        try await control([2, 100, 50, 0, 0])  // 按下
        try await settleControl(car)
        XCTAssertEqual(text("easyconn.touch.first"), ["bytes=18 kind=touch outcome=down"], "头一个包当场记")
        try await control([3, 110, 50, 0, 0])  // 移动
        try await control([3, 120, 50, 0, 0])  // 移动
        try await control([1, 120, 50, 0, 0])  // 抬起
        try await control([3, 10, 10, 1, 0])  // 另一根手指没按下过就移动
        try await control([1, 10, 10, 1, 0])  // 没按下过就抬起
        try await control([2, 10, 10, 12, 0])  // 手指编号 12
        try await control([7, 0, 0, 0, 0])  // 类型 7：不认得
        try await control([9, 0, 0, 0, 0])  // 类型 9：也不认得
        try await control([4, 0, 0, 0, 0x414])  // 系统按键：返回
        try await control([4, 0, 0, 0, 0x999])  // 系统按键：不认得的键
        try await car.ctrl.transport.send(
            EasyConnFraming.control(EasyConnTouch.controlCommand, Data(count: 9)))
        try await control([2, 5, 5, 2, 0], timestamp: false)  // 10 字节的按下，手指编号 2
        try await settleControl(car)

        func button(_ json: String) async throws {
            _ = try await ask(car, EasyConnButton.command, Data(json.utf8))
        }
        try await button(#"{"code":4161,"type":1}"#)  // 按下：不触发
        try await button(#"{"code":4161,"type":0}"#)  // 抬起：不触发
        try await button(#"{"code":4161,"type":2}"#)  // 点按：下一首
        try await button(#"{"code":4161,"type":2}"#)  // 紧接着又点：防抖
        try await button(#"{"code":4162,"type":3}"#)  // 双击：不触发
        try await button(#"{"code":4162,"type":4}"#)  // 长按：上一首
        try await button(#"{"code":4128,"type":2}"#)  // 导航键：没有语义
        try await button("{}")  // 读不出来
        // 包在车机自定义数据（`0x10600`）里来的按键算在同一本账上：读得出来的照常，读不出来的也记。
        func wrapped(_ json: String) async throws {
            let envelope = EasyConnExtended.Envelope(
                subcommand: EasyConnButton.command, payload: Data(json.utf8))
            _ = try await ask(car, EasyConnExtended.command, EasyConnExtended.encode(envelope))
        }
        try await wrapped(#"{"code":4162,"type":2}"#)  // 点按上一首，紧跟在刚才那次长按后面：防抖
        try await wrapped("{}")  // 读不出来
        try await wrapped("")  // 空的：也读不出来
        XCTAssertEqual(text("easyconn.touch.totals"), [], "总账收场时才记")

        await session.teardown()
        XCTAssertEqual(
            text("easyconn.touch.totals"),
            [
                "packets=13 legacy=0 downs=2 moves=2 ups=1 unplaced=0 badSlot=1 orphans=2 keys=1 unknownKeys=1 "
                    + "tooShort=1 unknownType=2 highestSlot=12"
            ])
        XCTAssertEqual(
            text("easyconn.button.totals"),
            ["clicks=1 longPresses=1 ignored=3 unmapped=1 debounced=2 unreadable=3"])
        XCTAssertEqual(text("easyconn.touch.first").count, 1)
        // 头几笔按键当场就记（键码、报法、送上去没有）：「方向盘切不了歌」是不是车机压根没把按键报过来，
        // 只有这几笔分得出来。这一串的第一下是按下（等抬起），第二下抬起补成一次点按。
        XCTAssertEqual(
            text("easyconn.button.event").prefix(3),
            [
                "n=1 code=4161 type=down outcome=pressed",
                "n=2 code=4161 type=up outcome=sent",
                "n=3 code=4161 type=click outcome=duplicate",
            ])
        await session.teardown()
        XCTAssertEqual(text("easyconn.touch.totals").count, 1, "收场调两遍也只记一次")

        // 一下都没来过的会话：两笔都不记。
        let quiet = Rig()
        let (idle, _) = try await quiet.connect()
        await idle.teardown()
        XCTAssertEqual(
            quiet.noted("easyconn.touch.totals").count + quiet.noted("easyconn.button.totals").count, 0)
        XCTAssertEqual(quiet.noted("easyconn.touch.first").count, 0)
    }

    // MARK: - 车机问手机在哪

    /// 车机问手机在哪（`0x10430`）：答 `0x10431`，内容是「没有位置」——`status` 是假，经纬度两项也带着（车机
    /// 读的时候三项都要在），写成 `0.0`。不回「不支持」：车机得到「不支持」会隔 2 秒重试 3 次。请求带不带
    /// 内容都这样答，包头里的序号带回去。头一次记一笔，不算「没专门处理的命令」。
    func testTheCarAskingWhereThePhoneIsGetsNoFixInsteadOfUnsupported() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()

        for body in [Data(), Data(repeating: 0x5A, count: 12)] {
            let reply = try await ask(car, 0x10430, body)
            XCTAssertEqual(reply.command, 0x10431)
            XCTAssertEqual(
                String(decoding: reply.body, as: UTF8.self),
                #"{"status":false,"longitude":0.0,"latitude":0.0}"#)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
            XCTAssertEqual(object["status"] as? Bool, false)
            XCTAssertNotNil(object["longitude"] as? Double)
            XCTAssertNotNil(object["latitude"] as? Double)
            XCTAssertEqual(object.count, 3)
        }
        XCTAssertEqual(
            rig.noted("easyconn.location.asked").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }, ["bytes=0 answered=noFix"], "一条会话记一次")
        XCTAssertEqual(rig.noted("easyconn.command.unhandled").count, 0)
        XCTAssertEqual(rig.noted("easyconn.command.again").count, 1, "第二次来照「又来了」那样数")

        // 包头里的序号原样带回：车机拿它对应答。
        try await car.c2p.transport.send(EasyConnFraming.business(0x10430, extra: 0x1234_5678))
        let reader = car.c2p.reader
        let numbered = try await withTimeout("手机应答带序号的那一问", seconds: 10) { try await reader.nextBusiness() }
        XCTAssertEqual(numbered?.command, 0x10431)
        XCTAssertEqual(numbered?.extra, 0x1234_5678)

        // 业务口第二条上来一个同样号的（那条口上车机只该发应答）：不答，照没专门处理的记。
        try await car.p2c.transport.send(EasyConnFraming.business(0x10430))
        try await waitUntil("业务口第二条上那一个记下了", timeoutSeconds: 10) {
            rig.noted("easyconn.command.unhandled").count == 1
        }
        XCTAssertEqual(rig.noted("easyconn.location.asked").count, 1)
        await session.teardown()
    }

    /// 车机发来昼夜通知（`0x10200`）却解析不出布尔 `night`：回「不支持」（`0x80000010`）并记一笔
    /// `easyconn.nightmode.unreadable`（只记通道与体长，不记原始载荷），后续再发照「又来了」计数；
    /// 合规载荷照旧回 `0x10201` 且不记该条。
    func testUnreadableNightModeNotificationIsNotedAndCounted() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()

        // 合法昼夜通知：回 0x10201，不记 unreadable。
        let ok = try await ask(car, EasyConnCommand.C2P.nightMode, Data(#"{"night":true}"#.utf8))
        XCTAssertEqual(ok.command, 0x10201)
        XCTAssertEqual(rig.noted("easyconn.nightmode.unreadable").count, 0)

        // 1. 缺字段 / 类型不对：回 0x80000010，头一次记 easyconn.nightmode.unreadable。
        let wrongKey = Data(#"{"mode":"dark"}"#.utf8)
        let first = try await ask(car, EasyConnCommand.C2P.nightMode, wrongKey)
        XCTAssertEqual(first.command, 0x8000_0010)
        XCTAssertEqual(
            rig.noted("easyconn.nightmode.unreadable").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }, ["channel=c2p bytes=\(wrongKey.count)"])

        // 2. 非法 JSON 再来一次：不重复记 unreadable，照「又来了」计数。
        let malformed = Data("not-json".utf8)
        let second = try await ask(car, EasyConnCommand.C2P.nightMode, malformed)
        XCTAssertEqual(second.command, 0x8000_0010)
        XCTAssertEqual(rig.noted("easyconn.nightmode.unreadable").count, 1)
        XCTAssertEqual(rig.noted("easyconn.command.again").count, 1)
        XCTAssertEqual(rig.noted("easyconn.command.again").first?["command"], "0x10200")
        await session.teardown()
    }

    // MARK: - 没有专门处理的命令

    /// 控制口上手机不认得的命令——查版本（`0x30`）、扩展配置（`0x60`）、系统属性（`0x110`）、随便一个新的——
    /// 各回一包「不支持」（`0x7f02`，空体）。回完心跳照常一问一答，没有错位；触控
    /// （`0x20`）照旧一个字节不回。
    /// 改之前：一个字节都不回。车机发完控制命令后同步等回包，等到 9–10 秒超时就会把会话拆掉。
    func testControlCommandsWeDoNotKnowAreAnsweredAsUnsupported() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        for command: UInt32 in [0x30, 0x60, 0x110, 0x99] {
            try await car.ctrl.transport.send(
                EasyConnFraming.control(command, Data(repeating: 0x11, count: 6)))
            try await expectUnsupported(car)
        }
        // 触控不回：后面紧跟的心跳读到的头一包就是它自己的应答。
        try await car.ctrl.transport.send(
            EasyConnFraming.control(EasyConnTouch.controlCommand, Data(count: 16)))
        try await settleControl(car)
        XCTAssertEqual(
            describe(rig.noted("easyconn.command.unhandled")),
            ["control 0x30 6", "control 0x60 6", "control 0x110 6", "control 0x99 6"], "照旧各记一笔")
        await session.teardown()
    }

    /// 三条通道上来了我们没有专门处理的命令：每条通道、每个命令号一条会话只记一次，记号和体长，
    /// 不记内容。业务口第一条上照旧回「不支持」（发完不读应答的那 4 条不回）；业务口第二条上车机只该发
    /// 应答，长得像请求的才记。
    func testCommandsWeDoNotHandleAreNotedOncePerChannelAndNumber() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()

        // 业务口第一条：一条我们不认得的命令来了三次；网络检查另有处理、不算。
        for _ in 1...3 {
            let reply = try await ask(car, 0x10420, Data(repeating: 0x5A, count: 12))
            XCTAssertEqual(reply.command, 0x8000_0010)
        }
        let network = try await ask(car, EasyConnNetworkingCheck.command)
        XCTAssertNotEqual(network.command, 0x8000_0010, "网络检查有专门的应答")
        // 发完不读应答的命令：不回，但也记一笔。
        try await car.c2p.transport.send(
            EasyConnFraming.business(EasyConnCommand.C2P.vehicleInfo, Data([1, 2, 3])))
        let after = try await ask(car, 0x10420, Data(repeating: 0x5A, count: 12))
        XCTAssertEqual(after.command, 0x8000_0010, "中间那条单向命令没有被回过包，应答没有错位")

        // 控制口：老版本的 0x30 来了两次。
        for _ in 1...2 {
            try await car.ctrl.transport.send(EasyConnFraming.control(0x30, Data(count: 8)))
            try await expectUnsupported(car)
        }
        try await settleControl(car)
        // 视频口：不是拉帧请求的东西。号和控制口上那个一样——各记各的。
        try await car.media.transport.send(EasyConnFraming.control(0x30))
        // 业务口第二条：应答（奇数号、「不支持」）不记；长得像请求的记。
        try await car.p2c.transport.send(EasyConnFraming.business(0x20011))
        try await car.p2c.transport.send(EasyConnFraming.business(0x8000_0010))
        try await car.p2c.transport.send(EasyConnFraming.business(0x20460, Data([9])))

        let expected: Set<String> = [
            "c2p 0x10420 12", "c2p 0x102b0 3", "control 0x30 8", "video 0x30 0", "p2c 0x20460 1",
        ]
        try await waitUntil("五笔都记下了", timeoutSeconds: 10) {
            rig.noted("easyconn.command.unhandled").count >= expected.count
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(describe(rig.noted("easyconn.command.unhandled")), expected)
        XCTAssertEqual(rig.noted("easyconn.command.unhandled").count, expected.count, "同一个号没有记第二次")
        XCTAssertEqual(rig.noted("easyconn.command.body").count, 0, "内容不记（那一项默认关着）")
        await session.teardown()
    }

    /// 同一条命令又来了（没专门处理的，和问位置的那一条）：第 2 到第 4 次各记一笔（第几次、离头一次多久、离
    /// 上一次多久），再多的只在收场时记一笔总数。头一次还是只有它自己的那一笔。别的命令、别的口各数各的。
    ///
    /// 车机把哪条命令隔一阵重发，原来的记录看不出来（每条只记头一次）。
    func testACommandThatKeepsComingIsNotedAgainAndCountedAtTheEnd() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        func again() -> [String] {
            rig.noted("easyconn.command.again").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        _ = try await ask(car, 0x10430)
        XCTAssertEqual(again(), [], "头一次不算又来")
        rig.clock.advance(by: .milliseconds(2000))
        _ = try await ask(car, 0x10430)
        rig.clock.advance(by: .milliseconds(1800))
        _ = try await ask(car, 0x10430)
        _ = try await ask(car, 0x10450)
        rig.clock.advance(by: .milliseconds(1600))
        _ = try await ask(car, 0x10430)
        XCTAssertEqual(
            again(),
            [
                "channel=c2p command=0x10430 n=2 afterMs=2000 sinceLastMs=2000",
                "channel=c2p command=0x10430 n=3 afterMs=3800 sinceLastMs=1800",
                "channel=c2p command=0x10430 n=4 afterMs=5400 sinceLastMs=1600",
            ])

        // 第 5 次起不再逐笔记；另一条命令只来了两次，记它的第 2 次。
        for _ in 0..<3 {
            rig.clock.advance(by: .seconds(10))
            _ = try await ask(car, 0x10430)
        }
        _ = try await ask(car, 0x10450)
        XCTAssertEqual(again().count, 4)
        XCTAssertEqual(again().last, "channel=c2p command=0x10450 n=2 afterMs=31600 sinceLastMs=31600")
        // 正好来 4 次的：第 2、3、4 次都逐笔记了，收场不再记总数。来 5 次的：收场记总数。
        for _ in 0..<4 { _ = try await ask(car, 0x10390) }
        for _ in 0..<5 { _ = try await ask(car, 0x10420) }
        XCTAssertEqual(again().count, 10)
        XCTAssertEqual(rig.noted("easyconn.command.unhandled").count, 3, "号和体长那一笔还是每条命令一次")
        XCTAssertEqual(
            rig.noted("easyconn.location.asked").count, 1, "问位置的那一条有专门的应答，头一次记它自己的一笔；照样数")
        XCTAssertEqual(rig.noted("easyconn.command.repeated").count, 0, "总数收场时才记")

        await session.teardown()
        XCTAssertEqual(
            rig.noted("easyconn.command.repeated").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            },
            [
                "channel=c2p command=0x10420 times=5 spanMs=0",
                "channel=c2p command=0x10430 times=7 spanMs=35400",
            ], "来了 7 次、头尾隔 35.4 秒；来 4 次以内的不记总数")
        await session.teardown()
        XCTAssertEqual(rig.noted("easyconn.command.repeated").count, 2, "收场调两遍也只记一次")
    }

    /// 开着「把内容也记下来」，也只记名单里的那几条；名单外的照旧只有号和体长，避免把含账号口令一类
    /// 敏感字段的命令（如 `0x103A0`）原样写进诊断记录。
    ///
    /// 不记内容的：`0x103A0`；车机的运行统计（`0x10370`，读不出来的编码数据）；名单外随便一个号；授权校验的
    /// 两条（平常记成 `easyconn.license.check`，只有号和种类；万一从业务口第二条上来、被当成没处理的命令，
    /// 也不记内容）；业务口第二条、控制口、视频口上来的任何东西。
    func testOnlyListedCommandsHaveTheirContentsNotedEvenWithTheDebugOption() async throws {
        let rig = Rig(recordsUnhandledCommandBodies: true)
        let (session, car) = try await rig.connect()
        let secret = Data(repeating: 0xAB, count: 24)

        for command: UInt32 in [0x103a0, 0x10370, 0x10390, 0x103e0, 0x103b0] {
            _ = try await ask(car, command, secret)
        }
        for command: UInt32 in [0x103e0, 0x103b0, 0x10040, 0x20460] {
            try await car.p2c.transport.send(EasyConnFraming.business(command, secret))
        }
        try await car.ctrl.transport.send(EasyConnFraming.control(0x30, secret))
        try await expectUnsupported(car)
        try await settleControl(car)
        try await car.media.transport.send(EasyConnFraming.control(0x30, secret))
        try await waitUntil("另外三条口上的都记了号和体长", timeoutSeconds: 10) {
            rig.noted("easyconn.command.unhandled").count == 9
        }
        // 名单里的一条排在最后：它的内容记下了，业务口第一条上前面那五条就都处理完了。
        _ = try await ask(car, 0x10040, Data([1, 2, 3]))

        XCTAssertEqual(
            rig.noted("easyconn.command.body").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }, ["channel=c2p command=0x10040 bytes=3 part=1/1 hex=010203"])
        XCTAssertEqual(
            describe(rig.noted("easyconn.command.unhandled")),
            [
                "c2p 0x103a0 24", "c2p 0x10370 24", "c2p 0x10390 24", "p2c 0x103e0 24", "p2c 0x103b0 24",
                "p2c 0x10040 24", "p2c 0x20460 24", "control 0x30 24", "video 0x30 24", "c2p 0x10040 3",
            ])
        XCTAssertEqual(
            rig.noted("easyconn.license.check").map { "\($0["command"] ?? "") \($0["kind"] ?? "")" },
            ["0x103e0 serial", "0x103b0 carUuid"])
        await session.teardown()
    }

    /// 调试构建里开着「把内容也记下来」：白名单里的命令头一次来，除了号和体长，再把内容记一笔——十六进制、
    /// 每 4 个字节一组；长的分两笔、最多记 1200 字节；空的不记；同一个号第二次来不再记，用于观测不同车机版本的载荷。
    func testWithTheDebugOptionTheContentsOfListedCommandsAreNotedOnce() async throws {
        let rig = Rig(recordsUnhandledCommandBodies: true)
        let (session, car) = try await rig.connect()
        func bodies() -> [String] {
            rig.noted("easyconn.command.body").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        _ = try await ask(car, 0x10040, Data(0..<10))
        _ = try await ask(car, 0x10040, Data(repeating: 0xEE, count: 10))
        _ = try await ask(car, 0x10390)
        XCTAssertEqual(
            bodies(), ["channel=c2p command=0x10040 bytes=10 part=1/1 hex=00010203 04050607 0809"],
            "头一次的内容记了；第二次不记；名单外的不记")
        XCTAssertEqual(rig.noted("easyconn.command.unhandled").count, 2, "号和体长照旧各记一笔")

        // 1500 字节：记前 1200 字节，分两笔（800 + 400）。
        _ = try await ask(car, 0x10450, Data((0..<1500).map { UInt8($0 % 251) }))
        let long = rig.noted("easyconn.command.body").dropFirst().map { note in
            Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
        }
        XCTAssertEqual(long.map { $0["part"] }, ["1/2", "2/2"])
        XCTAssertEqual(long.map { $0["bytes"] }, ["1500", "1500"])
        let hex = long.compactMap { $0["hex"] }
        XCTAssertEqual(hex.map { $0.split(separator: " ").count }, [200, 100], "每组 4 个字节：800 字节、400 字节")
        XCTAssertTrue(hex[0].hasPrefix("00010203 04050607 "))
        XCTAssertTrue(hex[1].hasPrefix("2f303132 "), "第二笔从第 800 个字节接着（800 % 251 = 47 = 0x2f）")
        for value in hex {
            // 落盘时一个值最多 2000 个字符，成串 16 个以上的十六进制字符会被遮掉：这个写法两样都碰不到。
            XCTAssertLessThanOrEqual(value.count, 2000)
            XCTAssertEqual(ErrorDigest.redacting(value), value)
        }
        await session.teardown()
    }

    /// 哪台车机不停地换着号发：一条会话最多记 32 笔。
    func testNoMoreThanThirtyTwoUnhandledCommandsAreNotedPerSession() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        for index in 0..<40 {
            let reply = try await ask(car, 0x0001_0800 + UInt32(index) * 0x10)
            XCTAssertEqual(reply.command, 0x8000_0010)
        }
        XCTAssertEqual(rig.noted("easyconn.command.unhandled").count, 32)
        await session.teardown()
    }

    // MARK: - 车机取画面的累计数

    private static let picture = SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672)

    private func video(keyframe: Bool) -> MediaFrame {
        let delta = Data([0, 0, 0, 1, 0x41, 0x9A, 0x01])
        return .video(
            VideoFrame(codec: .h264, annexB: keyframe ? Self.picture : delta, ptsNanos: 0, keyframe: keyframe)
        )
    }

    /// 在视频口上发一次拉帧请求，读回应答的帧体（空帧就是空的）。
    private func pull(_ car: HandCar.Channels, _ what: String) async throws -> Data {
        try await car.media.transport.send(EasyConnFraming.control(0x72))
        let reader = car.media.reader
        let frame = try await withTimeout(what, seconds: 10) { await reader.readPulledFrame() }
        return try XCTUnwrap(frame, what)
    }

    /// 车机每来要一次画面记一次：来的时候帧已经在等它，等待是 0；来了之后过 40 毫秒才有帧，等待就是
    /// 40 毫秒。会话随时读得到累计数，收场时记一笔。
    func testPullsAndHowLongTheCarWaitedAreCounted() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        XCTAssertEqual(session.pullStats, SinkPullStats(), "还没来要过")

        try await session.send(video(keyframe: true))
        _ = try await pull(car, "帧已经在等：马上拿到")
        // 这一帧是提前发的，车机读到它的时候它那个拉帧请求手机不一定已经收到：等手机数上这一次。
        try await waitUntil("手机数上了这一次取画面", timeoutSeconds: 10) { session.pullStats?.pulls == 1 }
        XCTAssertEqual(session.pullStats, SinkPullStats(pulls: 1, emptyPulls: 0, waitNanos: 0))

        // 先来要，40 毫秒之后才有帧。
        try await car.media.transport.send(EasyConnFraming.control(0x72))
        try await car.media.transport.send(EasyConnFraming.control(0x99))
        try await waitUntil("拉帧请求手机收到了（它后面那个不认得的包都记下了）", timeoutSeconds: 10) {
            rig.noted("easyconn.command.unhandled").count == 1
        }
        rig.clock.advance(by: .milliseconds(40))
        try await session.send(video(keyframe: false))
        let reader = car.media.reader
        let late = try await withTimeout("晚到的帧", seconds: 10) { await reader.readPulledFrame() }
        XCTAssertNotNil(late)
        XCTAssertEqual(session.pullStats, SinkPullStats(pulls: 2, emptyPulls: 0, waitNanos: 40_000_000))

        await session.teardown()
        let summary = try XCTUnwrap(rig.noted("easyconn.pulls").first)
        XCTAssertEqual(
            summary.fields.map { "\($0.name)=\($0.value)" },
            ["pulls=2", "empty=0", "avgWaitMillis=20.0", "dropped=0", "jumps=0", "clears=0", "skipped=0"])
        XCTAssertEqual(rig.noted("easyconn.pulls").count, 1)
    }

    /// 「跟不上」那两条用的车机和会话。
    ///
    /// 这两条里每一幅都是源交来的那一下发出去的（会话最多提前发一幅，车机来要之前这一幅已经在路上），
    /// **没有哪一幅是车机来要的那一下才发的**：`session.send` 返回时这一下写已经写完了，之后才拨钟。
    /// 要是让读循环那头去发，「写完了」这件事用例看不到，拨钟可能落在它写到一半的时候——那一下写就像
    /// 花了很久，慢在哪一头会被判成链路（这两条的头一版就是这样，机器忙的时候 480 遍里红 12 遍）。
    private struct PacedRig {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let session: any SinkSession
        let car: HandCar.Channels
        private var requests = 0

        init() async throws {
            let fabric = InMemoryFabric()
            let hand = HandCar(fabric)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let sink = EasyConnReverseSink(
                prefetch: 1, pullHoldNanos: 0, liveness: EasyConnLiveness(p2cHeartbeatInterval: nil),
                inviteCooldown: nil)
            let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
            session = try await withTimeout("连上手写车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            try await waitUntil("车机那头四条连接都就位", timeoutSeconds: 10) { hand.channels != nil }
            car = try XCTUnwrap(hand.channels)
        }

        /// 源交来一幅 `bytes` 字节的增量帧（不给就是关键帧，29 字节）。
        func picture(_ bytes: Int? = nil) async throws {
            guard let bytes else {
                return try await session.send(
                    .video(
                        VideoFrame(
                            codec: .h264, annexB: EasyConnDiagnosticsTests.picture, ptsNanos: 0,
                            keyframe: true)))
            }
            let body = Data([0, 0, 0, 1, 0x41, 0x9A, 0x01]) + Data(repeating: 0xFF, count: bytes - 7)
            try await session.send(
                .video(VideoFrame(codec: .h264, annexB: body, ptsNanos: 0, keyframe: false)))
        }

        /// 过了 `millis` 毫秒车机来要下一幅；等会话收到这一下（它来要的那一幅早在路上了，收到就记数）。
        mutating func request(after millis: Int64) async throws {
            clock.advance(by: .milliseconds(millis))
            try await car.media.transport.send(EasyConnFraming.control(0x72))
            requests += 1
            let (session, expected) = (session, requests)
            try await waitUntil("会话收到第 \(expected) 次来要", timeoutSeconds: 10) {
                session.pullStats?.pulls == expected
            }
        }

        func cleared(_ count: Int) async throws {
            let notes = notes
            try await waitUntil("清了第 \(count) 次", timeoutSeconds: 10) {
                notes.notes(about: "easyconn.video.cleared").count == count
            }
        }

        /// 等实时状态里读到队空了。清队那一笔和「队头换了」是 `MediaChannel` 先后两下报出去的，实时状态又是
        /// 不等人地读：等到记了清队就去读，会赶在队头改过来之前（快等模式下挤着跑撞到过）。
        func queueEmptied(file: StaticString = #filePath, line: UInt = #line) async throws {
            let session = session
            try await waitUntil("实时状态里队空了", timeoutSeconds: 10, file: file, line: line) {
                session.liveStats?.backlog == .milliseconds(0)
            }
        }

        /// 清完队车机照样接着取：关键帧接上，之后一要一给、各隔 10 毫秒，取走 `MediaChannel` 要的那么多幅
        /// （多给两幅：开头路上还有没取走的）。「跟不上」要等它接着取够了数才往上报。
        mutating func keepTaking() async throws {
            try await picture()
            for _ in 0..<62 {
                try await request(after: 10)
                try await picture(7)
            }
        }
    }

    /// 车机取画面取得慢，排着的画面 10 秒之内被整队清掉两次、之后它照样接着取：会话往上报一次「跟不上」
    /// （它每秒取走几幅），
    /// 记一笔 `easyconn.video.behind`，带着这段时间送到的每一幅多大、车机隔多久来要下一幅。上层据此提示用户
    /// 把这台车机的帧率上限降下来。这里只送到三幅，慢在哪一头比不出来：记录里照实写 `unclear`，口子上只有
    /// 两种原因，算在 `.receiver` 里。
    func testTwoQueueClearsCloseTogetherAreReportedUpwardsAsFallingBehind() async throws {
        var rig = try await PacedRig()
        let paces = TimedStream(rig.session.paceChanges)
        let atFirst = try await paces.next("一开始：跟得上", seconds: 10)
        XCTAssertEqual(atFirst, .keepingUp)

        // 关键帧在路上，车机来要；下一幅也发了，再下一幅排着。车机 0.6 秒才用完关键帧、再来要：
        // 排着的那一幅等过了半秒，整队清空（第 1 次）。
        try await rig.picture()
        try await rig.request(after: 0)
        try await rig.picture(7)
        try await rig.picture(7)
        try await rig.request(after: 600)
        try await rig.cleared(1)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.video.behind").count, 0, "清一次不算")
        // 关键帧接上；车机 0.1 秒用完前面那一幅，又过 0.6 秒才用完这个关键帧：排着的又清（第 2 次）。
        try await rig.picture()
        try await rig.request(after: 100)
        try await rig.picture(7)
        try await rig.picture(7)
        try await rig.request(after: 600)
        try await rig.cleared(2)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.video.behind").count, 0, "清了两次先不报：等它接着取够数")
        try await rig.keepTaking()

        let then = try await paces.next("往上报了跟不上", seconds: 10)
        XCTAssertEqual(then, .fallingBehind(why: .receiver, takenPerSecond: 3), "0.7 秒里发出去 2 幅")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.video.behind").map(fields),
            [
                "cause=unclear takenPerSecond=3 withinMs=700 busyPercent=0 kbps=0 atOneRatePercent=100 "
                    + "otherSizes=1 pictures=3 recent=29k:600.0 7:100.0 29k:600.0"
            ])
        await rig.session.teardown()
        let afterTeardown = try await paces.next("会话收尾，这条流结束", seconds: 10)
        XCTAssertNil(afterTeardown)
    }

    /// 给人看的实时状态里亿连这一头的数：发了几幅、没送几幅、清队几次、队头等了多久；随时读得到，会话收尾
    /// 之后也读得出最后的累计，和收场那一笔总账（`easyconn.pulls`）对得上。
    func testLiveStatsFollowTheSessionAndAgreeWithTheClosingTotals() async throws {
        var rig = try await PacedRig()
        XCTAssertEqual(
            rig.session.liveStats,
            SinkLiveStats(backlog: .milliseconds(0), backlogClearsAt: .milliseconds(500)), "还没发过")

        // 关键帧在路上，车机来要；下一幅也发了，再下一幅排着：0.25 秒之后它等了 250 毫秒。
        try await rig.picture()
        try await rig.request(after: 0)
        try await rig.picture(7)
        try await rig.picture(7)
        rig.clock.advance(by: .milliseconds(250))
        XCTAssertEqual(
            rig.session.liveStats,
            SinkLiveStats(
                videoFramesSent: 2, backlog: .milliseconds(250), backlogClearsAt: .milliseconds(500)))

        // 再过 0.35 秒车机才来要：排着的那一幅等过了半秒，整队清空——没送 1 幅、清了 1 次、队空了。
        try await rig.request(after: 350)
        try await rig.cleared(1)
        try await rig.queueEmptied()
        XCTAssertEqual(
            rig.session.liveStats,
            SinkLiveStats(
                videoFramesSent: 2, videoFramesDropped: 1, queueClears: 1, backlog: .milliseconds(0),
                backlogClearsAt: .milliseconds(500)))
        // 等关键帧的时候到了一幅增量帧，用不上、当场扔了：也算没送。
        try await rig.picture(7)
        XCTAssertEqual(rig.session.liveStats?.videoFramesDropped, 2)
        // 关键帧接上，车机取走了前面那一幅。
        try await rig.picture()
        try await rig.request(after: 20)
        XCTAssertEqual(
            rig.session.liveStats,
            SinkLiveStats(
                videoFramesSent: 3, videoFramesDropped: 2, queueClears: 1, backlog: .milliseconds(0),
                backlogClearsAt: .milliseconds(500)))

        await rig.session.teardown()
        // 收尾之后照样读得出最后的累计；和收场的总账是同一套数：没送的 = dropped + skipped，清队次数一样，
        // 发出去的 = 车机要到画面的次数 + 提前发了、它还没来要的那一幅。
        let closing = try XCTUnwrap(rig.notes.notes(about: "easyconn.pulls").last)
        XCTAssertEqual(
            fields(closing), "pulls=3 empty=0 avgWaitMillis=0.0 dropped=1 jumps=0 clears=1 skipped=1")
        let after = try XCTUnwrap(rig.session.liveStats)
        XCTAssertEqual(after.videoFramesSent, 3)
        XCTAssertEqual(after.videoFramesDropped, 2)
        XCTAssertEqual(after.queueClears, 1)
    }

    /// 投着的时候车机有一幅花了 0.3 秒才回头来要、内容源有一次隔了 0.4 秒才交下一幅：收场时记一笔
    /// `easyconn.video.hitches`，两头各一下、各多久。有人说「偶尔卡一下」的时候，凭它分得出卡在哪一头。
    func testACastThatHitchedAtEitherEndSaysSoWhenItEnds() async throws {
        var rig = try await PacedRig()
        // 内容源第 0、10、50、90 毫秒各交一幅（正常节拍）；车机第 10 毫秒来要过一次，之后卡住了。
        try await rig.picture()
        try await rig.request(after: 10)
        try await rig.picture(7)
        for _ in 0..<2 {
            rig.clock.advance(by: .milliseconds(40))
            try await rig.picture(7)
        }
        // 第 310 毫秒它才回头：关键帧这一幅花了 0.3 秒。后面两幅各 10 毫秒取走。
        try await rig.request(after: 220)
        try await rig.request(after: 10)
        try await rig.request(after: 10)
        // 内容源到第 490 毫秒才交来下一幅：离上一幅 0.4 秒。
        rig.clock.advance(by: .milliseconds(160))
        try await rig.picture(7)

        await rig.session.teardown()
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.video.hitches").map(fields),
            ["slow=1 slowestMs=300 pauses=1 longestPauseMs=400"])
        XCTAssertEqual(
            rig.notes.topics.filter { $0 == "easyconn.pulls" || $0 == "easyconn.video.hitches" },
            ["easyconn.pulls", "easyconn.video.hitches"])
    }

    // MARK: - 会话是怎么没的

    /// 一条口上的发送卡满了时限、是我们自己把连接判死关掉的（适配器在那条连接上说得出卡了多久）：那条口的
    /// 读循环到头时记一笔 `easyconn.send.stalled`——哪条口、卡了多久。车机关的、说不出的不记。
    /// 用于在记录中区分对端停止接收导致的本端判死关断与常规断连。
    func testAConnectionWeGaveUpOnBecauseSendsStalledIsNoted() async throws {
        let book = TellingFabric.Book()
        let rig = Rig(telling: book)
        let (session, car) = try await rig.connect()
        let notes = rig.notes
        @Sendable func stalls() -> [String] {
            notes.notes(about: "easyconn.send.stalled").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        // 控制口是车机关的（适配器说不出什么）：不记。
        await car.ctrl.transport.close()
        try await waitUntil("手机发现控制口关了") { rig.noted("easyconn.mirror.closed").count == 1 }
        XCTAssertEqual(stalls(), [])
        // 视频口：卡了 5003 毫秒被我们判死。业务口第二条（声音走它）：5010 毫秒。
        book.say(port: 10710, connection: 0, stalledMillis: 5003)
        await car.media.transport.close()
        try await waitUntil("视频口那一笔") { stalls() == ["channel=video ms=5003"] }
        book.say(port: 10922, connection: 1, stalledMillis: 5010)
        await car.p2c.transport.close()
        try await waitUntil("业务口第二条那一笔") { stalls() == ["channel=video ms=5003", "channel=p2c ms=5010"] }
        await session.teardown()
        XCTAssertEqual(stalls().count, 2, "收尾不重记")

        // 另一条会话：控制口、业务口第一条也各认各的。
        let otherBook = TellingFabric.Book()
        let other = Rig(telling: otherBook)
        let (second, otherCar) = try await other.connect()
        let otherNotes = other.notes
        otherBook.say(port: 10711, connection: 0, stalledMillis: 4000)
        await otherCar.ctrl.transport.close()
        otherBook.say(port: 10922, connection: 0, stalledMillis: 6200)
        await otherCar.c2p.transport.close()
        try await waitUntil("控制口、业务口第一条各一笔") {
            otherNotes.notes(about: "easyconn.send.stalled").count == 2
        }
        XCTAssertEqual(
            Set(other.noted("easyconn.send.stalled").map(fields)),
            ["channel=control ms=4000", "channel=c2p ms=6200"])
        await second.teardown()
    }

    /// 会话判失败的那一刻，四条口各自最后一次收到车机的东西是多久以前，记一笔 `easyconn.lastheard`：
    /// 差不多同时没了动静（车机下电、网没了）、只有一条早就不动了、都刚收到过（车机自己关的），分得出来。
    /// 一次都没收到过的口写 `-`。用户停的（没有判失败）不记。是哪条口读到头才判的失败，末尾带一项 `ended=`：
    /// 几条口一起没了的时候（Wi‑Fi 掉了），看得出最先报出来的是哪一条。
    func testWhenTheSessionFailsItSaysHowLongAgoEachChannelWasLastHeard() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        // 判活开始之后：第 1 秒业务口第一条上一个心跳，第 1.5 秒控制口一个心跳，第 2 秒视频口来要一帧；
        // 业务口第二条上车机一直没发过东西。
        rig.clock.advance(by: .seconds(1))
        _ = try await ask(car, 0x7000_0000)
        rig.clock.advance(by: .milliseconds(500))
        try await car.ctrl.transport.send(EasyConnFraming.control(0x40))
        let ctrlReader = car.ctrl.reader
        _ = try await withTimeout("控制口的心跳被应答", seconds: 10) { try await ctrlReader.nextControl() }
        rig.clock.advance(by: .milliseconds(500))
        try await session.send(
            .video(VideoFrame(codec: .h264, annexB: Self.picture, ptsNanos: 0, keyframe: true)))
        try await car.media.transport.send(EasyConnFraming.control(0x72))
        try await waitUntil("手机收到了拉帧请求") { session.pullStats?.pulls == 1 }
        XCTAssertEqual(rig.noted("easyconn.lastheard").count, 0)

        // 第 4 秒车机把业务口第一条关了：会话判失败。
        rig.clock.advance(by: .seconds(2))
        await car.c2p.transport.close()
        await session.closed()
        XCTAssertEqual(
            rig.noted("easyconn.lastheard").map(fields),
            ["c2pMs=3000 p2cMs=- controlMs=2500 videoMs=2000 ended=c2p"])
        await session.teardown()
        XCTAssertEqual(rig.noted("easyconn.lastheard").count, 1)

        // 好好的会话用户停了：不记。
        let quiet = Rig()
        let (stopped, _) = try await quiet.connect()
        await stopped.teardown()
        XCTAssertEqual(quiet.noted("easyconn.lastheard").count, 0)
    }

    /// 投着的时候车机有一幅隔了 1.5 秒才回头来要：它回头的那一刻当场记一笔 `easyconn.video.stall`，停了多久。
    /// 收尾的那一刻路上还有一幅等了 2 秒没有回音（链路卡着时用户点了停止）：也记一笔，标明没等到它回头。
    /// 有人说「卡了一下」的时候按时刻对得上是哪一段、停了多久。
    func testACastWhosePictureStoodStillSaysWhenAndForHowLong() async throws {
        var rig = try await PacedRig()
        try await rig.picture()
        try await rig.request(after: 10)
        try await rig.picture(7)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.video.stall").count, 0)
        // 关键帧第 10 毫秒起在它手上（它来要过了），第 1510 毫秒它才回头。
        try await rig.request(after: 1500)
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.video.stall").map(fields), ["n=1 ms=1500 recovered=true"])

        // 后面那一幅从这一刻起在它手上；2 秒没有回音，会话收尾。
        rig.clock.advance(by: .seconds(2))
        await rig.session.teardown()
        await rig.session.teardown()
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.video.stall").map(fields),
            ["n=1 ms=1500 recovered=true", "n=2 ms=2000 recovered=false"])
    }

    /// 链路窄：有大有小的画面都按同一个速率过（这里每个字节 1 毫秒，折 8 kbps），写却一点不花时间。会话
    /// 往上报的是「慢在链路」，记录里带着折出来的数和每一幅的原始数（关键帧带 k）。每次清队的那一笔也带着
    /// 当时的线索和原始数：头一次清的时候才送到 6 幅，不下结论。
    func testFallingBehindOnANarrowLinkIsReportedAsTheLink() async throws {
        var rig = try await PacedRig()
        let paces = TimedStream(rig.session.paceChanges)
        _ = try await paces.next("一开始：跟得上", seconds: 10)

        // 每来要一次，用完的是上上次发的那一幅；隔多久照那一幅的字节数。
        try await rig.picture()
        try await rig.request(after: 0)
        for (next, took) in [(35, 29), (70, 35), (140, 70), (280, 140), (600, 280)] {
            try await rig.picture(next)
            try await rig.request(after: Int64(took))
        }
        // 600 字节的那一幅要 0.6 秒；这期间排着的一幅等过了半秒：车机再来要时整队清空（第 1 次）。
        try await rig.picture(50)
        try await rig.picture(7)
        try await rig.request(after: 600)
        try await rig.cleared(1)
        // 关键帧接上；再来一幅 600 字节的，它后面排着的又清（第 2 次）。
        try await rig.picture()
        try await rig.request(after: 50)
        try await rig.picture(600)
        try await rig.request(after: 29)
        try await rig.picture(35)
        try await rig.picture(7)
        try await rig.request(after: 600)
        try await rig.cleared(2)
        try await rig.keepTaking()

        let then = try await paces.next("往上报了跟不上", seconds: 10)
        XCTAssertEqual(then, .fallingBehind(why: .link, takenPerSecond: 4), "0.679 秒里发出去 3 幅")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.video.behind").map(fields),
            [
                "cause=link takenPerSecond=4 withinMs=679 busyPercent=0 kbps=8 atOneRatePercent=100 "
                    + "otherSizes=7 pictures=9 "
                    + "recent=29k:29.0 35:35.0 70:70.0 140:140.0 280:280.0 600:600.0 50:50.0 29k:29.0 600:600.0"
            ])
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.video.cleared").map(fields),
            [
                "n=1 dropped=1 cause=unclear kbps=8 atOneRatePercent=100 otherSizes=5 pictures=6 "
                    + "recent=29k:29.0 35:35.0 70:70.0 140:140.0 280:280.0 600:600.0",
                "n=2 dropped=1 cause=link kbps=8 atOneRatePercent=100 otherSizes=7 pictures=9 "
                    + "recent=29k:29.0 35:35.0 70:70.0 140:140.0 280:280.0 600:600.0 50:50.0 29k:29.0 600:600.0",
            ])
        await rig.session.teardown()
    }

    /// 车机来要的时候没有新画面、等到保活时限回了空帧：算一次「空取」。一次都没来要过的会话收场时不记。
    func testAPullAnsweredWithAnEmptyFrameCountsAsEmpty() async throws {
        let (clock, fabric, notes) = (VirtualClock(), InMemoryFabric(), RecordingNotes())
        let car = HandCar(fabric)
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        // 这一条里手机没帧时压 1 毫秒（真实时间）就回空帧。
        let sink = EasyConnReverseSink(
            pullHoldNanos: 1_000_000, liveness: EasyConnLiveness(p2cHeartbeatInterval: nil),
            inviteCooldown: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
        let session = try await withTimeout("连上手写车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        try await waitUntil("车机那头四条连接都就位", timeoutSeconds: 10) { car.channels != nil }
        let channels = try XCTUnwrap(car.channels)

        let empty = try await pull(channels, "没有帧：等到保活时限拿到空帧")
        XCTAssertEqual(empty, Data())
        XCTAssertEqual(session.pullStats, SinkPullStats(pulls: 1, emptyPulls: 1, waitNanos: 0))
        await session.teardown()
        XCTAssertEqual(
            notes.notes(about: "easyconn.pulls").first?.fields.map { "\($0.name)=\($0.value)" },
            ["pulls=1", "empty=1", "avgWaitMillis=0.0", "dropped=0", "jumps=0", "clears=0", "skipped=0"])

        let idle = Rig()
        let (untouched, _) = try await idle.connect()
        await untouched.teardown()
        XCTAssertEqual(idle.noted("easyconn.pulls").count, 0, "一次都没来要过：不记")
    }

    // MARK: - 码流自己说了什么

    private func bytes(_ hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return data
    }

    private func frame(_ units: [Data], keyframe: Bool) -> MediaFrame {
        let annexB = units.reduce(into: Data()) { $0 += Data([0, 0, 0, 1]) + $1 }
        return .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: keyframe))
    }

    private func fields(_ note: DiagnosticNote) -> String {
        note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
    }

    // 片头开头的比特：`first_mb_in_slice` = 0，接着是 `slice_type`（7 = I，5 = P，1 = B）。
    private static let instantRefresh = Data([0x65, 0x88, 0x84, 0x21])
    private static let predictedSlice = Data([0x41, 0x9A, 0x01])
    private static let bidirectionalSlice = Data([0x41, 0xA0, 0x01])

    /// 源交来的序列参数集第一次出现、或者换了，记一笔它自己说了什么：档次、级别、尺寸、显示顺序的
    /// 编码方式、参考帧数、有没有声明「不重排」。同一个参数集只记一次。两份参数集是真编码器的
    /// （苹果硬件编码器的没声明，x264 的声明了重排 0 帧）；期望值由另写的一份参照实现算出。
    func testWhatTheStreamSaysAboutItselfIsNotedWhenItsParameterSetsAppearOrChange() async throws {
        let rig = Rig()
        let (session, _) = try await rig.connect()
        let apple = bytes("274d0020898b280ee0ab6001818002ee0000bb82f7be0a")
        let x264 = bytes("6742c020da01dc156840000003004000000f03c60ca8")
        let pps = SyntheticH264.pps

        try await session.send(frame([apple, pps, Self.instantRefresh], keyframe: true))
        try await session.send(frame([Self.predictedSlice], keyframe: false))
        try await session.send(frame([apple, pps, Self.instantRefresh], keyframe: true))
        XCTAssertEqual(
            rig.noted("easyconn.video.stream").map(fields),
            ["profile=77 level=32 size=1904x672 pocType=0 refFrames=4 reorder=undeclared"],
            "同一个参数集只记一次")

        try await session.send(frame([x264, pps, Self.instantRefresh], keyframe: true))
        XCTAssertEqual(
            rig.noted("easyconn.video.stream").map(fields).last,
            "profile=66 level=32 size=1904x672 pocType=2 refFrames=1 reorder=0")
        XCTAssertEqual(rig.noted("easyconn.video.stream").count, 2)
        XCTAssertEqual(rig.noted("easyconn.video.bslice").count, 0)
        await session.teardown()
    }

    /// 三种片各见过多少帧，收场时记一笔；第一次见到 B 片当场记一笔，只记一次。一帧画面都没交来过的
    /// 会话什么都不记。
    func testSliceKindsAreCountedAndTheFirstBSliceIsNoted() async throws {
        let rig = Rig()
        let (session, _) = try await rig.connect()
        let keyframe = [SyntheticH264.sps(displayWidth: 1904, displayHeight: 672), SyntheticH264.pps]
        try await session.send(frame(keyframe + [Self.instantRefresh], keyframe: true))
        for _ in 0..<3 { try await session.send(frame([Self.predictedSlice], keyframe: false)) }
        XCTAssertEqual(rig.noted("easyconn.video.bslice").count, 0, "还没见过 B 片")
        try await session.send(frame([Self.bidirectionalSlice], keyframe: false))
        XCTAssertEqual(rig.noted("easyconn.video.bslice").count, 1)
        try await session.send(frame([Self.bidirectionalSlice], keyframe: false))
        XCTAssertEqual(rig.noted("easyconn.video.bslice").count, 1, "只记第一次")
        XCTAssertEqual(rig.noted("easyconn.video.slices").count, 0, "收场才记")

        await session.teardown()
        XCTAssertEqual(rig.noted("easyconn.video.slices").map(fields), ["i=1 p=3 b=2"])

        let idle = Rig()
        let (untouched, _) = try await idle.connect()
        await untouched.teardown()
        XCTAssertEqual(idle.noted("easyconn.video.slices").count, 0)
        XCTAssertEqual(idle.noted("easyconn.video.stream").count, 0)
    }

    // MARK: - 授权校验

    /// 已激活的车机每次连接都发 `0x103E0`：回「不支持」（它据此静默跳过），记一笔、只记一次，
    /// 不算「没有专门处理的命令」。会话照常。
    func testTheSerialCheckOfAnActivatedCarIsRefusedAndNotedOnce() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        for _ in 1...2 {
            let reply = try await ask(car, EasyConnCommand.C2P.checkSN, Data(#"{"sn":"X"}"#.utf8))
            XCTAssertEqual(reply.command, 0x8000_0010, "不替车机的授权机制编结果")
        }
        let checks = rig.noted("easyconn.license.check")
        XCTAssertEqual(checks.map { "\($0["command"] ?? "") \($0["kind"] ?? "")" }, ["0x103e0 serial"])
        XCTAssertEqual(rig.noted("easyconn.command.unhandled").count, 0)
        // 这之后马上断（0.4 秒）：查序列号的车机是激活过的，这就是掉线，和授权没有关系。
        rig.clock.advance(by: .milliseconds(400))
        await car.c2p.transport.close()
        try await withTimeout("会话判失败", seconds: 10) { await session.closed() }
        XCTAssertNil(session.terminalFailure)
        XCTAssertEqual(rig.noted("easyconn.car.notActivated").count, 0)
        await session.teardown()
    }

    /// 没有授权文件的车机发 `0x103B0`，收到「不支持」之后约 0.1 秒把连接断了：这是「车机的投屏应用没有
    /// 激活」，会话带着这个原因结束。过了 1 秒才断的不算（差 1 毫秒算）。
    /// （真接收端是握手还没走完就断的，见下一条；这里是握手已经走完的情形，别的版本的车机也许如此。）
    func testACarThatDropsRightAfterItsUuidCheckIsReportedAsNotActivated() async throws {
        for (millis, attributed) in [(Int64(100), true), (1000, true), (1001, false)] {
            let rig = Rig()
            let (session, car) = try await rig.connect()
            let reply = try await ask(car, EasyConnCommand.C2P.checkCarUuid, Data(#"{"uuid":"X"}"#.utf8))
            XCTAssertEqual(reply.command, 0x8000_0010)
            XCTAssertNil(session.terminalFailure, "还连着：没有原因")
            rig.clock.advance(by: .milliseconds(millis))
            for channel in [car.media, car.ctrl, car.p2c, car.c2p] { await channel.transport.close() }
            try await withTimeout("会话判失败", seconds: 10) { await session.closed() }
            let what = "\(millis) 毫秒后断"
            if attributed {
                XCTAssertEqual(
                    session.terminalFailure as? SinkConnectError, .receiverNotActivated,
                    "\(what)：应当归因为没有激活")
            } else {
                XCTAssertNil(session.terminalFailure, what)
            }
            XCTAssertEqual(rig.noted("easyconn.car.notActivated").count, attributed ? 1 : 0, what)
            XCTAssertEqual(
                rig.noted("easyconn.license.check").map { "\($0["command"] ?? "") \($0["kind"] ?? "")" },
                ["0x103b0 carUuid"], what)
            await session.teardown()
        }
    }

    /// 会话是我们自己等到了时限才判掉线的（车机关了画面的两条口，十秒没有连回来），不是车机这时候把连接
    /// 断了：即使它半秒前刚查过授权，也不算「没有激活」。
    func testATimeoutOfOurOwnRightAfterAUuidCheckIsNotBlamedOnActivation() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        let clock = rig.clock
        // 两条口都关了、手机都处理过了，再等「关口之后新挂上的」那只闹钟：只等到头一条口关了挂的那一只就拨钟，
        // 第二条口随后才被处理、等待从拨过之后的时刻重新起算，后面按「一共十秒」拨就不到点（快等模式下挤着跑
        // 160 遍撞到 1 遍）。
        let (timers, ended) = (clock.scheduledCount, rig.notes.easyConnMirrorEndsNoted)
        await car.media.transport.close()
        await car.ctrl.transport.close()
        let notes = rig.notes
        try await waitUntil("手机发现画面的两条口都关了", timeoutSeconds: 10) {
            notes.easyConnMirrorEndsNoted >= ended + 2
        }
        let waiting = await clock.newTimer(
            since: timers, lasting: EasyConnReverseSink.defaultMirrorRecoveryNotice)
        XCTAssertTrue(waiting, "开始等车机连回来；钟上 \(clock.pendingDelays)")
        clock.advance(by: EasyConnReverseSink.defaultMirrorRecoveryNotice)
        XCTAssertEqual(rig.noted("easyconn.mirror.waiting").count, 1)
        // 离十秒的时限还有半秒时车机查授权。
        clock.advance(by: .milliseconds(8000))
        let reply = try await ask(car, EasyConnCommand.C2P.checkCarUuid, Data(#"{"uuid":"X"}"#.utf8))
        XCTAssertEqual(reply.command, 0x8000_0010)
        clock.advance(by: .milliseconds(500))
        try await withTimeout("等满十秒：判掉线", seconds: 10) { await session.closed() }
        XCTAssertEqual(rig.noted("easyconn.mirror.lost").count, 1, "是等车机连回来等满了时限")
        XCTAssertNil(session.terminalFailure, "不是车机把连接断了：照常重连")
        XCTAssertEqual(rig.noted("easyconn.car.notActivated").count, 0)
        await session.teardown()
    }

    /// 握手还没走完车机就把连接断了（真接收端实测是这一种：收到应答约 0.1 秒就拆，画面的口还没来连）：
    /// 这次连接以「车机没有激活」结束，不当成一般的「连到一半断了」。它是几条连接一起关的，手机先发现哪一条都一样（这里分别只关业务口、只关控制口）。
    /// 对照：同样的时机断开、查的却是序列号（激活过的车机才查它），那就是掉线。
    func testACarThatDropsDuringTheHandshakeAfterItsUuidCheckRefusesTheConnect() async throws {
        let cases: [(HandCar.Drop.Stage, UInt32, Bool)] = [
            (.business, EasyConnCommand.C2P.checkCarUuid, true),
            (.control, EasyConnCommand.C2P.checkCarUuid, true),
            (.business, EasyConnCommand.C2P.checkSN, false),
            (.control, EasyConnCommand.C2P.checkSN, false),
        ]
        for (stage, check, refused) in cases {
            let what = "\(stage)，查的是 0x\(String(check, radix: 16))"
            let (clock, fabric, notes) = (VirtualClock(), InMemoryFabric(), RecordingNotes())
            let drop = HandCar.Drop(stage: stage, check: check) {
                clock.advance(by: VirtualEasyConnCar.measuredNotActivatedTeardown)
            }
            let car = HandCar(fabric, drop: drop)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let sink = EasyConnReverseSink(
                pullHoldNanos: 0, liveness: EasyConnLiveness(p2cHeartbeatInterval: nil), inviteCooldown: nil)
            let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
            do {
                let session = try await withTimeout("\(what)：连接有了结论", seconds: 10) {
                    try await sink.connect(to: peer, env: env)
                }
                await session.teardown()
                XCTFail("\(what)：车机握手到一半就断了，不该连上")
            } catch SinkConnectError.receiverNotActivated {
                XCTAssertTrue(refused, "\(what)：这是掉线，不是车机不接受")
            } catch TransportError.closed {
                XCTAssertFalse(refused, "\(what)：应当以「车机不接受」结束")
            }
            XCTAssertEqual(notes.notes(about: "easyconn.car.notActivated").count, refused ? 1 : 0, what)
            XCTAssertEqual(notes.notes(about: "easyconn.connected").count, 0, what)
            XCTAssertNil(car.channels, what)
        }
    }

    // MARK: - 没有激活的车机：到此为止，不重连

    /// 一直不出帧、也不结束的内容源。
    private final class QuietSource: ProjectionSource, @unchecked Sendable {
        let id = SourceID("quiet")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: 60, providesAudio: false)
        private let lock = NSLock()
        private var continuation: AsyncStream<MediaFrame>.Continuation?

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            AsyncStream { continuation in self.lock.withLock { self.continuation = continuation } }
        }

        func inject(_ event: InputEvent) async {}
        func stop() async { lock.withLock { continuation }?.finish() }
    }

    /// 一次投屏（编排器跑着）是怎么结束的。
    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Void, any Error>?
        private var task: Task<Void, Never>?

        init(_ work: @escaping @Sendable () async throws -> Void) {
            task = Task {
                do {
                    try await work()
                    self.lock.withLock { self.result = .success(()) }
                } catch {
                    self.lock.withLock { self.result = .failure(error) }
                }
            }
        }

        var ended: Result<Void, any Error>? { lock.withLock { result } }
        func cancel() { task?.cancel() }
    }

    /// 在给的网络上起一次投屏（编排器 + 一直不出帧的源）。
    private func cast(
        clock: VirtualClock, fabric: InMemoryFabric, notes: RecordingNotes,
        sink: EasyConnReverseSink = EasyConnReverseSink(inviteCooldown: nil)
    ) -> Outcome {
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: sink.id)
        return Outcome {
            try await SessionCoordinator().run(source: QuietSource(), sink: sink, peer: peer, env: env)
        }
    }

    private func cast(to car: VirtualEasyConnCar) -> (
        clock: VirtualClock, notes: RecordingNotes, outcome: Outcome
    ) {
        let (clock, fabric, notes) = (VirtualClock(), InMemoryFabric(), RecordingNotes())
        car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric))
        return (clock, notes, cast(clock: clock, fabric: fabric, notes: notes))
    }

    private func assertEndedAsNotActivated(
        _ outcome: Outcome, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case .failure(let error)? = outcome.ended else {
            return XCTFail("应当以「车机没有激活」结束，实际 \(String(describing: outcome.ended))", file: file, line: line)
        }
        XCTAssertEqual(error as? SinkConnectError, .receiverNotActivated, file: file, line: line)
    }

    /// 车机的投屏应用没有激活（照真接收端实测的样子）：它握完业务口就查授权、收到「不支持」、0.1 秒后
    /// 把连接断了，画面的口没来连。这次投屏到此结束，原因是「车机没有激活」，没有第二个邀请——再连也是
    /// 同样的结果，而每连一次车机都弹一次「软件尚未激活」。
    func testACarThatIsNotActivatedEndsTheCastWithoutReconnecting() async throws {
        let car = VirtualEasyConnCar(
            width: 1908, height: 672, pullCount: 1_000_000,
            disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime, license: .notActivated)
        let (clock, notes, outcome) = cast(to: car)
        try await waitUntil("车机查了授权、手机回了「不支持」", timeoutSeconds: 10) {
            await car.mirror.notActivatedTeardowns == 1
        }
        XCTAssertNil(outcome.ended, "车机还没拆：还在握手")
        clock.advance(by: VirtualEasyConnCar.measuredNotActivatedTeardown)

        try await waitUntil("投屏结束", timeoutSeconds: 10) { outcome.ended != nil }
        assertEndedAsNotActivated(outcome)
        // 给重连留出机会（退避 0.2 秒起）：没有第二个邀请。
        clock.advance(by: .seconds(5))
        try await Task.sleep(nanoseconds: 50_000_000)
        let invites = await car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "没有重连")
        XCTAssertEqual(notes.notes(about: "easyconn.car.notActivated").count, 1)
        XCTAssertEqual(notes.notes(about: "easyconn.connected").count, 0, "握手没有走完")
        XCTAssertEqual(notes.notes(about: "session.interrupted").count, 0, "不算一次中断")
        XCTAssertEqual(
            notes.notes(about: "easyconn.license.check").map { $0["kind"] ?? "" }, ["carUuid"])
    }

    /// 握手已经走完、投屏在跑的时候车机才查授权并断开（别的版本的车机也许如此）：编排器看到会话带着
    /// 「车机没有激活」这个原因结束，不重连，这次投屏以它结束。
    func testACarThatDropsAfterTheHandshakeEndsTheCastWithoutReconnecting() async throws {
        let rig = Rig()
        let outcome = cast(clock: rig.clock, fabric: rig.fabric, notes: rig.notes, sink: rig.sink)
        let hand = rig.car
        try await waitUntil("握手走完，投屏在跑", timeoutSeconds: 10) {
            hand.channels != nil && rig.noted("easyconn.connected").count == 1
        }
        let car = try XCTUnwrap(hand.channels)
        let reply = try await ask(car, EasyConnCommand.C2P.checkCarUuid, Data(#"{"uuid":"X"}"#.utf8))
        XCTAssertEqual(reply.command, 0x8000_0010)
        XCTAssertNil(outcome.ended, "车机还没拆：投屏还在")
        rig.clock.advance(by: VirtualEasyConnCar.measuredNotActivatedTeardown)
        for channel in [car.media, car.ctrl, car.p2c, car.c2p] { await channel.transport.close() }

        try await waitUntil("投屏结束", timeoutSeconds: 10) { outcome.ended != nil }
        assertEndedAsNotActivated(outcome)
        rig.clock.advance(by: .seconds(5))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(hand.invites, 1, "没有重连")
        XCTAssertEqual(rig.noted("easyconn.car.notActivated").count, 1)
        XCTAssertEqual(rig.noted("session.rejected").count, 1)
        XCTAssertEqual(rig.noted("session.interrupted").count, 0, "不算一次中断")
    }

    /// 对照：已激活的车机查的是另一条，手机同样回「不支持」，它静默跳过——投屏照常。
    func testAnActivatedCarsCheckDoesNotEndTheCast() async throws {
        let car = VirtualEasyConnCar(
            width: 1908, height: 672, pullCount: 1_000_000,
            disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime, license: .activated)
        let (clock, notes, outcome) = cast(to: car)
        try await waitUntil("车机查了授权", timeoutSeconds: 10) {
            notes.notes(about: "easyconn.license.check").count == 1
        }
        try await waitUntil("手机回了「不支持」", timeoutSeconds: 10) { await car.unansweredC2P().isEmpty }
        clock.advance(by: .seconds(1))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(outcome.ended, "投屏照常")
        let (teardowns, ended) = await (car.mirror.notActivatedTeardowns, car.mirror.c2pEnded)
        XCTAssertEqual(teardowns, 0)
        XCTAssertFalse(ended)
        XCTAssertEqual(notes.notes(about: "easyconn.license.check").map { $0["kind"] ?? "" }, ["serial"])
        XCTAssertEqual(notes.notes(about: "easyconn.car.notActivated").count, 0)
        outcome.cancel()
        try await waitUntil("喊停之后收尾", timeoutSeconds: 10) { outcome.ended != nil }
    }
}

/// 包一层的网络：手机这头接进来的每一条连接，用例可以让它说自己是「发送卡满时限、被我们自己判死的」
/// （`Transport.sendStalledMillis`——真适配器在判死的那一刻自己记下，仿真的网络没有这回事）。别的都转给里面。
private final class TellingFabric: TransportFabric, @unchecked Sendable {
    /// 用例往里写「哪个端口上接进来的第几条连接卡了多久」。
    final class Book: @unchecked Sendable {
        private let lock = NSLock()
        private var stalled: [String: Int] = [:]
        private var accepted: [UInt16: Int] = [:]

        func say(port: UInt16, connection: Int, stalledMillis: Int) {
            lock.withLock { stalled["\(port)#\(connection)"] = stalledMillis }
        }

        fileprivate func nextOrdinal(on port: UInt16) -> Int {
            lock.withLock {
                defer { accepted[port, default: 0] += 1 }
                return accepted[port, default: 0]
            }
        }

        fileprivate func stalledMillis(port: UInt16, connection: Int) -> Int? {
            lock.withLock { stalled["\(port)#\(connection)"] }
        }
    }

    private struct Telling: Transport {
        let inner: any Transport
        let said: @Sendable () -> Int?
        var incoming: AsyncStream<Data> { inner.incoming }
        var peerAddress: String? { inner.peerAddress }
        var sendStalledMillis: Int? { said() }
        func send(_ data: Data) async throws { try await inner.send(data) }
        func close() async { await inner.close() }
    }

    private struct Listener: TransportListener {
        let inner: any TransportListener
        let connections: AsyncStream<any Transport>
        var port: UInt16 { inner.port }
        func close() async { await inner.close() }
    }

    private let inner: InMemoryFabric
    private let book: Book

    init(_ inner: InMemoryFabric, _ book: Book) {
        self.inner = inner
        self.book = book
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await inner.connect(to: endpoint)
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let listener = try inner.listen(on: endpoint)
        let (book, port) = (self.book, listener.port)
        let (connections, continuation) = AsyncStream<any Transport>.makeStream()
        Task {
            for await transport in listener.connections {
                let ordinal = book.nextOrdinal(on: port)
                continuation.yield(
                    Telling(inner: transport) { book.stalledMillis(port: port, connection: ordinal) })
            }
            continuation.finish()
        }
        return Listener(inner: listener, connections: connections)
    }
}
