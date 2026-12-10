import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 被判的只是画面这一路的口（控制口、视频口），业务口两条没事：不拆会话，只把这两条口关掉，等车机
/// 自己连回来，业务口和声音不动。
///
/// 背景：断网几秒又通了，控制口和业务口先活过来、画面口还卡在重传里（见 `EasyConnChannelWatchTests`）。
/// 以前一判就整条重连：发邀请、声音重新声明、车机闪一下它自己的连接页。真接收端认握手里的
/// `mirrorRequestReconnect`：手机关掉画面的口之后 0.66 秒，它把控制口、视频口重新连上、重发视频配置，
/// 业务口和声音不断（测试台实测）。
///
/// 这里的车机是手写的：握手走完之后四条连接都由用例摆布——哪一秒拉帧、哪一秒发心跳、口被关了之后
/// 隔多久连回来。时间都走虚拟时钟；手机这头不预取、没帧时不回保活的空帧，所以没有按真实时间来的东西。
final class EasyConnMirrorRebuildTests: XCTestCase {
    /// 手写车机的一条连接。
    private struct Channel: Sendable {
        let transport: any Transport
        let reader: ChannelReader
    }

    /// 手写的车机。应答邀请、按真车的次序把四条连接建起来、走完握手；之后什么都不自己做。
    private final class HandCar: @unchecked Sendable {
        private let fabric: InMemoryFabric
        private let lock = NSLock()
        private var invites = 0
        private var info = Data()
        private var business: (c2p: Channel, p2c: Channel)?
        private var mirror: (ctrl: Channel, media: Channel)?
        private var audioStartCount = 0
        private var audioPacketCount = 0
        private var heartbeatCount = 0

        init(_ fabric: InMemoryFabric) {
            self.fabric = fabric
            fabric.serve(TransportEndpoint("car:10930")) { invite in
                Task { await self.answer(invite) }
            }
        }

        /// 应答过的邀请数。
        var invitesAnswered: Int { lock.withLock { invites } }
        /// 手机在握手的 `0x10011` 里报的那段 JSON。
        var phoneInfo: [String: Any] {
            let body = lock.withLock { info }
            return ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? [:]
        }
        var audioStarts: Int { lock.withLock { audioStartCount } }
        var audioPackets: Int { lock.withLock { audioPacketCount } }
        /// 业务口第二条上收到的手机的心跳个数（每个都应答了）。
        var heartbeats: Int { lock.withLock { heartbeatCount } }
        var ctrl: Channel? { lock.withLock { mirror?.ctrl } }
        var media: Channel? { lock.withLock { mirror?.media } }

        private func answer(_ invite: any Transport) async {
            _ = try? await ChannelReader(invite).nextBusiness()
            lock.withLock { invites += 1 }
            try? await invite.send(EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
            await invite.close()
            guard let c2p = await connect(10922) else { return }
            try? await c2p.transport.send(EasyConnFraming.business(0x10000))
            _ = try? await c2p.reader.nextBusiness()  // 0x10001
            try? await c2p.transport.send(EasyConnFraming.business(0x10010, Data("{}".utf8)))
            let reply = try? await c2p.reader.nextBusiness()  // 0x10011
            lock.withLock { info = reply?.body ?? Data() }
            guard let p2c = await connect(10922) else { return }
            try? await p2c.transport.send(EasyConnFraming.business(0x20000))
            _ = try? await p2c.reader.nextBusiness()  // 0x20001
            lock.withLock { business = (c2p, p2c) }
            // 业务口第二条上手机发来的声音：数一数。手机的心跳：数一数，应答。
            Task {
                while let packet = try? await p2c.reader.nextBusiness() {
                    if packet.command == 0x7000_0000 {
                        self.lock.withLock { self.heartbeatCount += 1 }
                        try? await p2c.transport.send(
                            EasyConnFraming.business(0x7000_0001, extra: packet.extra))
                    } else if packet.command == EasyConnAudio.startCommand {
                        self.lock.withLock { self.audioStartCount += 1 }
                    } else if EasyConnAudio.audioType(forDataCommand: packet.command) != nil {
                        self.lock.withLock { self.audioPacketCount += 1 }
                    }
                }
            }
            await openMirror()
        }

        private func connect(_ port: Int) async -> Channel? {
            guard let transport = try? await fabric.connect(to: TransportEndpoint("phone:\(port)")) else {
                return nil
            }
            return Channel(transport: transport, reader: ChannelReader(transport))
        }

        /// 连控制口，走视频配置、心跳、启动，再连视频口：握手时做一次，重建画面时用例再叫它做一次。
        /// 返回连没连成。
        @discardableResult
        func openMirror(width: Int = 1908, height: Int = 672) async -> Bool {
            guard let ctrl = await connect(10711) else { return false }
            let config = EasyConnCapture.encode(EasyConnCapture.Config(width: width, height: height))
            try? await ctrl.transport.send(EasyConnFraming.control(0x10, config))
            _ = try? await ctrl.reader.nextControl()  // 0x11
            try? await ctrl.transport.send(EasyConnFraming.control(0x40))
            _ = try? await ctrl.reader.nextControl()  // 0x41
            try? await ctrl.transport.send(EasyConnFraming.control(0x70))
            _ = try? await ctrl.reader.nextControl()  // 0x71
            guard let media = await connect(10710) else { return false }
            lock.withLock { mirror = (ctrl, media) }
            return true
        }

        /// 同 `openMirror`，但先连视频口、再连控制口走握手（真车不是这个次序；用来把「视频口这一头正在换
        /// 连接」和「控制口那一头握完手」摆成指定的先后）。`between` 在视频口连上之后、连控制口之前调。
        @discardableResult
        func openMirrorVideoFirst(between: () async throws -> Void) async rethrows -> Bool {
            guard let media = await connect(10710) else { return false }
            try await between()
            guard let ctrl = await connect(10711) else { return false }
            let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 1908, height: 672))
            try? await ctrl.transport.send(EasyConnFraming.control(0x10, config))
            _ = try? await ctrl.reader.nextControl()  // 0x11
            try? await ctrl.transport.send(EasyConnFraming.control(0x40))
            _ = try? await ctrl.reader.nextControl()  // 0x41
            try? await ctrl.transport.send(EasyConnFraming.control(0x70))
            _ = try? await ctrl.reader.nextControl()  // 0x71
            lock.withLock { mirror = (ctrl, media) }
            return true
        }

        /// 真车的次序：先连控制口、走完握手，再连视频口。`between` 在控制口握完手之后、连视频口之前调，
        /// 拿到的是新的那条控制口——用来站在「新的控制口到了、新的视频口还没到」那一会儿上。
        @discardableResult
        func openMirrorControlFirst(between: (Channel) async throws -> Void) async rethrows -> Bool {
            guard let ctrl = await connect(10711) else { return false }
            let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 1908, height: 672))
            try? await ctrl.transport.send(EasyConnFraming.control(0x10, config))
            _ = try? await ctrl.reader.nextControl()  // 0x11
            try? await ctrl.transport.send(EasyConnFraming.control(0x40))
            _ = try? await ctrl.reader.nextControl()  // 0x41
            try? await ctrl.transport.send(EasyConnFraming.control(0x70))
            _ = try? await ctrl.reader.nextControl()  // 0x71
            try await between(ctrl)
            guard let media = await connect(10710) else { return false }
            lock.withLock { mirror = (ctrl, media) }
            return true
        }

        /// 只换控制口：连一条新的、走完握手，视频口还是原来那条。
        @discardableResult
        func replaceControl() async -> Bool {
            guard let ctrl = await connect(10711) else { return false }
            let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 1908, height: 672))
            try? await ctrl.transport.send(EasyConnFraming.control(0x10, config))
            _ = try? await ctrl.reader.nextControl()  // 0x11
            try? await ctrl.transport.send(EasyConnFraming.control(0x40))
            _ = try? await ctrl.reader.nextControl()  // 0x41
            try? await ctrl.transport.send(EasyConnFraming.control(0x70))
            _ = try? await ctrl.reader.nextControl()  // 0x71
            return lock.withLock { () -> Bool in
                guard let media = mirror?.media else { return false }
                mirror = (ctrl, media)
                return true
            }
        }

        /// 只连一条新的视频口，控制口还是现在这条。
        @discardableResult
        func connectVideo() async -> Bool {
            guard let media = await connect(10710) else { return false }
            return lock.withLock { () -> Bool in
                guard let ctrl = mirror?.ctrl else { return false }
                mirror = (ctrl, media)
                return true
            }
        }

        /// 在现有的控制口上再发一次视频配置（车机改了尺寸），等手机应答。
        func reconfigure(width: Int, height: Int, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let ctrl = try XCTUnwrap(self.ctrl, file: file, line: line)
            let config = EasyConnCapture.encode(EasyConnCapture.Config(width: width, height: height))
            try await ctrl.transport.send(EasyConnFraming.control(0x10, config))
            let reply = try await withTimeout("新的视频配置被应答", seconds: 10, file: file, line: line) {
                try await ctrl.reader.nextControl()
            }
            XCTAssertEqual(reply?.command, 0x11, file: file, line: line)
        }

        /// 在视频口上拉一帧，返回帧体（去掉长度前缀）。
        func pull(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws -> Data {
            let media = try XCTUnwrap(self.media, file: file, line: line)
            try await media.transport.send(EasyConnFraming.control(0x72))
            let frame = try await withTimeout(what, seconds: 10, file: file, line: line) {
                await media.reader.readPulledFrame()
            }
            return try XCTUnwrap(frame, "\(what)：视频口读到头了", file: file, line: line)
        }

        /// 只发拉帧请求，不等帧。
        func sendPull() async { try? await media?.transport.send(EasyConnFraming.control(0x72)) }

        /// 在控制口上发一个心跳，等手机应答。
        func controlBeat(file: StaticString = #filePath, line: UInt = #line) async throws {
            let ctrl = try XCTUnwrap(self.ctrl, file: file, line: line)
            try await ctrl.transport.send(EasyConnFraming.control(0x40))
            let reply = try await withTimeout("控制口的心跳被应答", seconds: 10, file: file, line: line) {
                try await ctrl.reader.nextControl()
            }
            XCTAssertEqual(reply?.command, 0x41, file: file, line: line)
        }

        /// 只发控制口的心跳，不等应答。
        func sendControlBeat() async { try? await ctrl?.transport.send(EasyConnFraming.control(0x40)) }

        /// 在当前这条控制口上发一个触控（`0x20`）：类型（2 按下、3 移动、1 抬起）、位置、手指编号。
        func touch(_ type: UInt32, x: UInt32 = 100, y: UInt32 = 50, slot: UInt32 = 0) async {
            var body = Data()
            for field in [type, x, y, slot, 0] { body += EasyConnFraming.le(field, 2) }
            body += Data(count: 8)
            try? await ctrl?.transport.send(EasyConnFraming.control(EasyConnTouch.controlCommand, body))
        }

        /// 在业务口第一条上报投屏应用到了后台 / 回到前台（`0x10460`），等手机应答。
        func report(_ status: EasyConnCarStatus.RunStatus, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let c2p = try XCTUnwrap(lock.withLock { business?.c2p }, file: file, line: line)
            try await c2p.transport.send(
                EasyConnFraming.business(EasyConnCarStatus.command, EasyConnCarStatus.encode(status)))
            let reply = try await withTimeout("车机状态被应答", seconds: 10, file: file, line: line) {
                try await c2p.reader.nextBusiness()
            }
            XCTAssertEqual(reply?.command, EasyConnCarStatus.replyCommand, file: file, line: line)
        }

        /// 在业务口第一条上发一个心跳，等手机应答：这条连接还通着。
        func businessBeat(file: StaticString = #filePath, line: UInt = #line) async throws {
            let c2p = try XCTUnwrap(lock.withLock { business?.c2p }, file: file, line: line)
            try await c2p.transport.send(EasyConnFraming.business(0x7000_0000))
            let reply = try await withTimeout("业务口的心跳被应答", seconds: 10, file: file, line: line) {
                try await c2p.reader.nextBusiness()
            }
            XCTAssertEqual(reply?.command, 0x7000_0001, file: file, line: line)
        }
    }

    /// 记到指定的主题时停住，等用例放行：把被测代码「记完这一笔之后、做下一件事之前」的那一会儿撑开，
    /// 用例在这一会儿里做别的事。别的主题照常记。停住的是被测代码所在的那个线程，所以最多停 10 秒。
    private final class HoldingNotes: DiagnosticNotes, @unchecked Sendable {
        private let recorded: RecordingNotes
        private let topic: String
        private let lock = NSLock()
        private var holding = false
        private var used = false
        private let release = DispatchSemaphore(value: 0)

        init(_ recorded: RecordingNotes, holdingAt topic: String) {
            self.recorded = recorded
            self.topic = topic
        }

        /// 被测代码此刻正停在那一笔上。
        var isHolding: Bool { lock.withLock { holding } }

        func record(_ note: DiagnosticNote) {
            recorded.record(note)
            // 只停第一次。
            let stop = lock.withLock { () -> Bool in
                guard note.topic == topic, !used else { return false }
                used = true
                holding = true
                return true
            }
            guard stop else { return }
            _ = release.wait(timeout: .now() + 10)
            lock.withLock { holding = false }
        }

        func letGo() { release.signal() }
    }

    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        /// 给了 `holdingAt` 才有：被测代码记到那个主题时停住（见 `HoldingNotes`）。
        let hold: HoldingNotes?
        let car: HandCar
        let env: RuntimeEnv
        let sink: EasyConnReverseSink
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: SinkID("easyconn.reverse"))

        /// 手机这头平常不在业务口第二条上发心跳（那条连接不是这里要看的）。
        /// - Parameters:
        ///   - rebuildLimit: 等车机把画面连回来的时限；nil 是不做「只重建画面」。
        ///   - holdingAt: 被测代码记到这个主题时停住，等用例 `hold.letGo()`。
        ///   - nudges: 视频口单独断了、车机像是不知道的时候，要不要把控制口关掉叫它重建画面。
        ///   - heartbeat: 手机在业务口第二条上每隔多久发一个心跳；nil 是不发。
        ///   - link: 给了的话会话看得到「网络此刻通不通」（报着断的时候收尾，连接留着晚点关）。
        ///   - videoStallAfter: 视频口静默多久算卡住。这里的用例摆的是「判了之后怎么重建」，各条的时刻都是照
        ///     3.3 秒排的（产品原来的值），所以默认给 3.3 秒；产品现在的默认值（5 秒）由
        ///     `testWithTheStandardThreshold…` 那一条钉着。
        ///   - prefetch: 领先车机预先发几幅。这里的用例一拉一发地数帧，默认不预先发；产品的默认值是 4。
        init(
            rebuildLimit: TimeSpan? = EasyConnLiveness.standard.mirrorRebuildLimit,
            holdingAt topic: String? = nil, nudges: Bool = true,
            heartbeat: TimeSpan? = nil, link: VirtualConnectivityMonitor? = nil,
            videoStallAfter: TimeSpan = .milliseconds(3300), prefetch: Int = 0
        ) {
            car = HandCar(fabric)
            let recorded = notes
            var holding: HoldingNotes?
            if let topic { holding = HoldingNotes(recorded, holdingAt: topic) }
            hold = holding
            let sinkNotes: any DiagnosticNotes = holding ?? recorded
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, connectivity: link,
                notes: sinkNotes)
            sink = EasyConnReverseSink(
                // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
                prefetch: prefetch, pullHoldNanos: 0, audioCushion: nil,
                liveness: EasyConnLiveness(
                    videoStallAfter: videoStallAfter, p2cHeartbeatInterval: heartbeat,
                    mirrorRebuildLimit: rebuildLimit),
                inviteCooldown: nil, nudgesMirror: nudges)
        }

        func connect() async throws -> any SinkSession {
            let (sink, peer, env, car) = (self.sink, self.peer, self.env, self.car)
            let session = try await withTimeout("连上手写车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            // 手机这头握完手的时候，车机那头「视频口连上了」的那一步可能还没轮到记下来。
            try await waitUntil("车机那头四条连接都就位", timeoutSeconds: 10) { car.media != nil }
            return session
        }

        var seconds: Int { Int(clock.now().nanos / 1_000_000_000) }

        /// 把钟拨到第 `second` 秒（整秒），每一步停在下一个整秒上；每到一个整秒，车机照给的做：控制口发
        /// 一个心跳、业务口第一条每逢 3 的倍数秒发一个心跳、视频口拉一帧（先让源出一帧增量帧给它拉）。
        func run(
            to second: Int, session: any SinkSession, controlBeats: Bool = true, businessBeats: Bool = true,
            pulls: Bool = false
        ) async throws {
            while seconds < second {
                advance(toMillis: Int64(seconds + 1) * 1000)
                if controlBeats { try await car.controlBeat() }
                if businessBeats, seconds % 3 == 0 { try await car.businessBeat() }
                if pulls {
                    try await session.send(EasyConnMirrorRebuildTests.delta())
                    _ = try await car.pull("第 \(seconds) 秒拉一帧")
                }
            }
        }

        /// 把钟拨到某个不在整秒上的时刻（毫秒，从连上算起）。
        func advance(toMillis millis: Int64) {
            let now = clock.now().nanos / 1_000_000
            if millis > now { clock.advance(by: .milliseconds(millis - now)) }
        }

        func count(_ topic: String) -> Int { notes.notes(about: topic).count }
    }

    /// 会话有没有判失败。
    private final class Failure: @unchecked Sendable {
        private let lock = NSLock()
        private var failed = false

        init(_ session: any SinkSession) {
            Task {
                await session.closed()
                self.lock.withLock { self.failed = true }
            }
        }

        var happened: Bool { lock.withLock { failed } }
    }

    /// 会话报出来的「在不在投屏页面」，和向源要关键帧的次数。
    private final class Watcher: @unchecked Sendable {
        private let lock = NSLock()
        private var presences: [SinkPresence] = []
        private var presencesEnded = false
        private var requests = 0
        private var requestsEnded = false

        init(_ session: any SinkSession) {
            let (changes, events) = (session.presenceChanges, session.inputEvents)
            Task {
                for await value in changes { self.lock.withLock { self.presences.append(value) } }
                self.lock.withLock { self.presencesEnded = true }
            }
            Task {
                for await event in events where event == .keyframeRequest {
                    self.lock.withLock { self.requests += 1 }
                }
                self.lock.withLock { self.requestsEnded = true }
            }
        }

        /// 到这一刻读到的。两条流都是后台任务在读的：会话报了几回和它读到第几个没有先后（挤着跑时别处
        /// 碰到过一个都还没读的），所以只拿来等（`waitUntil`），不当场核对。
        var presence: [SinkPresence] { lock.withLock { presences } }
        var keyframeRequests: Int { lock.withLock { requests } }

        /// 会话收尾、流到头之后读到的全部取值：「除了这几个没有报过别的」这时才说得出。
        func wholePresence(afterEnding session: any SinkSession) async throws -> [SinkPresence] {
            await session.teardown()
            try await waitUntil("「在不在投屏页面」的流到头", timeoutSeconds: 10) {
                self.lock.withLock { self.presencesEnded }
            }
            return presence
        }

        /// 会话收尾、输入流到头之后数到的：整场一共向源要过几次关键帧。「只要了这么多次」这时才说得出。
        func wholeKeyframeRequests(afterEnding session: any SinkSession) async throws -> Int {
            await session.teardown()
            try await waitUntil("输入流到头", timeoutSeconds: 10) { self.lock.withLock { self.requestsEnded } }
            return keyframeRequests
        }
    }

    private static let picture = SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672)

    private static func keyframe() -> MediaFrame {
        .video(VideoFrame(codec: .h264, annexB: picture, ptsNanos: 0, keyframe: true))
    }

    private static func delta() -> MediaFrame {
        .video(
            VideoFrame(
                codec: .h264, annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x01]), ptsNanos: 0, keyframe: false))
    }

    private static func sound(_ index: UInt8) -> MediaFrame {
        .audio(
            AudioFrame(
                encoding: .pcm, payload: Data([index, 0, 0, 0]), ptsNanos: 0, sampleRate: 48000, channels: 2))
    }

    /// 连上，车机拉走三帧（视频口从此算「会定期来拉帧」），之后不再拉。钟在第 0 秒。
    private func connectAndShowThreeFrames(_ rig: Rig) async throws -> any SinkSession {
        let session = try await rig.connect()
        try await session.send(Self.keyframe())
        let first = try await rig.car.pull("拉到关键帧")
        XCTAssertEqual(first, EasyConnMirrorVideo.wireFrame(annexB: Self.picture))
        for index in 2...3 {
            try await session.send(Self.delta())
            _ = try await rig.car.pull("拉到第 \(index) 帧")
        }
        return session
    }

    /// 预先发着的时候（`Rig(prefetch:)` 不是 0）帧先到车机、它的拉帧请求后到手机：`car.pull` 读到帧就返回，
    /// 手机这头那次请求可能还没处理。拨钟之前等手机把它们都处理完，不然会被记在拨过之后的时刻上
    /// （视频口「最后一次有动静」就晚了）。
    private func waitUntilThePullsAreHandled(
        _ session: any SinkSession, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let live = try XCTUnwrap(session as? EasyConnReverseSession, file: file, line: line)
        try await waitUntil("手机处理完车机的拉帧请求", timeoutSeconds: 10, file: file, line: line) {
            await live.framesAheadOfTheCarsPulls == 0
        }
    }

    /// 视频口不再有动静、控制口每秒的心跳照常：第 3.3 秒起嫌疑，第 4 秒控制口的下一个心跳到了就判。
    /// 钟停在第 4 秒，那个心跳已经发出（没等应答：手机可能先把口关了）。
    private func stallTheVideoPort(_ rig: Rig, _ session: any SinkSession) async throws {
        try await rig.run(to: 3, session: session)
        rig.advance(toMillis: 3300)
        rig.advance(toMillis: 3550)
        rig.advance(toMillis: 3999)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.count("easyconn.liveness"), 0, "别的通道还没有新包：不判")
        rig.advance(toMillis: 4000)
        await rig.car.sendControlBeat()
    }

    private func expectClosedByPhone(
        _ channel: Channel?, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let channel = try XCTUnwrap(channel, file: file, line: line)
        try await withTimeout(what, seconds: 10, file: file, line: line) {
            await channel.reader.drainUntilClosed()
        }
    }

    /// 手机有没有在 `seconds` 秒之内把这条连接关掉。
    private func closedByPhone(_ channel: Channel, within seconds: Double) async -> Bool {
        if case .value = await raceAgainstTimeout(
            seconds: seconds, { await channel.reader.drainUntilClosed() })
        {
            return true
        }
        return false
    }

    /// 视频口单独断了、控制口上听到过车机：把钟拨到第 1 秒。再拨 0.5 秒就到「等够了、动手关控制口」。
    private func loseTheVideoPortAlone(_ rig: Rig) async throws -> (ctrl: Channel, media: Channel) {
        let car = rig.car
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        await old.media.transport.close()
        try await waitUntil("手机发现视频口断了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }
        rig.advance(toMillis: 1000)
        try await car.controlBeat()
        return old
    }

    // MARK: - 握手里的声明

    /// 要车机「画面的口断了只重建画面」，得在握手的 `0x10011` 里声明；不做这件事时不声明。
    func testTheHandshakeDeclaresMirrorRebuildOnlyWhenItIsWanted() async throws {
        let wanted = Rig()
        let session = try await wanted.connect()
        XCTAssertEqual(wanted.car.phoneInfo["mirrorRequestReconnect"] as? Bool, true)
        await session.teardown()

        let unwanted = Rig(rebuildLimit: nil)
        let other = try await unwanted.connect()
        XCTAssertNil(unwanted.car.phoneInfo["mirrorRequestReconnect"])
        XCTAssertEqual(unwanted.car.phoneInfo["phoneOs"] as? String, "iOS", "别的键照旧")
        await other.teardown()
    }

    // MARK: - 视频口卡住

    /// 产品默认的门槛（视频口 5 秒）：视频口从第 0.3 秒起没了动静，控制口每秒的心跳照常。原来的门槛（3.3 秒）
    /// 过了不判——第 4、5 秒的心跳到了都不动；静默满 5 秒（第 5.3 秒）起嫌疑，第 6 秒控制口的下一个心跳到了判，
    /// 那时视频口静默了 5.7 秒。判下来照旧只重建画面。
    func testWithTheStandardThresholdAStalledVideoPortIsRebuiltAfterFiveSeconds() async throws {
        let rig = Rig(videoStallAfter: EasyConnLiveness.standard.videoStallAfter)
        let session = try await connectAndShowThreeFrames(rig)
        rig.advance(toMillis: 300)
        try await session.send(Self.delta())
        _ = try await rig.car.pull("第 0.3 秒拉一帧，之后不再拉")
        let (oldCtrl, oldMedia) = (rig.car.ctrl, rig.car.media)

        try await rig.run(to: 5, session: session)
        for millis in [Int64(5300), 5550, 5999] { rig.advance(toMillis: millis) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.count("easyconn.liveness"), 0, "静默满 5 秒起了嫌疑，别的通道还没有新包：不判")
        rig.advance(toMillis: 6000)
        await rig.car.sendControlBeat()
        try await expectClosedByPhone(oldCtrl, "手机关了控制口")
        try await expectClosedByPhone(oldMedia, "手机关了视频口")
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-stalled")
        XCTAssertEqual(verdict["channel"], "video")
        XCTAssertEqual(verdict["silentMillis"], "5700")
        XCTAssertEqual(verdict["witness"], "control")
        XCTAssertEqual(verdict["action"], "rebuild-mirror")
        XCTAssertEqual(rig.count("easyconn.liveness"), 1)
        await session.teardown()
    }

    // MARK: - 视频口静默满时限：只重建画面还是整条重连

    /// 视频口第 0.3 秒之后没动静，到第 6.3 秒静满时限（6 秒）。控制口第 1、2 秒各一个心跳，之后也没了。
    /// 业务口第一条在给的那几个时刻各一个心跳。钟停在第 6.299 秒，到那时一笔都没判——第 5.3 秒视频口静默满
    /// 5 秒时，别的口最近 1.5 秒里没有新包，第 3 条规则不成立；轮到第 6.3 秒「这一条静默满时限」来定。
    private func letTheVideoPortGoSilentForTheLimit(
        _ rig: Rig, _ session: any SinkSession, businessBeatsAtMillis: [Int64]
    ) async throws {
        rig.advance(toMillis: 300)
        try await session.send(Self.delta())
        _ = try await rig.car.pull("第 0.3 秒拉一帧，之后不再拉")
        let beats =
            businessBeatsAtMillis.map { (at: $0, control: false) }
            + [1000, 2000].map { (at: $0, control: true) }
        for beat in beats.sorted(by: { $0.at < $1.at }) {
            rig.advance(toMillis: beat.at)
            if beat.control { try await rig.car.controlBeat() } else { try await rig.car.businessBeat() }
        }
        for millis in [Int64(5300), 5550, 6299] { rig.advance(toMillis: millis) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.count("easyconn.liveness"), 0, "还没静满 6 秒，别的口也没有刚到的包：不判")
    }

    /// 要只重建画面，得有别的口在最近「时限的五分之三」（3.6 秒）之内收到过东西（`ChannelWatch.hasWitness`）。
    ///
    /// 这里两条画面的口都卡住了，活着的只剩业务口第一条——车机 3 秒一个心跳，这一遍落在第 0.7、3.7 秒。
    /// 视频口静满 6 秒的那一刻，它最近一个心跳是 2.6 秒前的，在窗口里：网络是通的，坏的只是画面那两条口，
    /// 只重建画面、会话不断。（窗口要是照第 3 条规则取 1.5 秒，这一遍会被当成整条链路没了。）
    func testAVideoPortSilentForTheLimitIsRebuiltWhenTheBusinessPortIsStillBeating() async throws {
        let rig = Rig(videoStallAfter: EasyConnLiveness.standard.videoStallAfter)
        let session = try await connectAndShowThreeFrames(rig)
        let failure = Failure(session)
        let (oldCtrl, oldMedia) = (rig.car.ctrl, rig.car.media)
        try await letTheVideoPortGoSilentForTheLimit(rig, session, businessBeatsAtMillis: [700, 3700])

        rig.advance(toMillis: 6300)
        try await expectClosedByPhone(oldCtrl, "手机关了控制口")
        try await expectClosedByPhone(oldMedia, "手机关了视频口")
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-silent")
        XCTAssertEqual(verdict["channel"], "video")
        XCTAssertEqual(verdict["silentMillis"], "6000")
        XCTAssertEqual(verdict["action"], "rebuild-mirror")
        XCTAssertEqual(rig.count("easyconn.liveness"), 1)
        XCTAssertFalse(failure.happened, "只重建画面，会话不断")
        await session.teardown()
    }

    /// 对照：整条链路没了。和上一条只差业务口第 3.7 秒那一个心跳——这里没有，业务口最后一个在第 0.7 秒，
    /// 控制口最后一个在第 2 秒，之后什么都收不到。视频口静满 6 秒的那一刻，别的口最近的一个包（控制口
    /// 第 2 秒的心跳）是 4.3 秒前的，出了 3.6 秒的窗口：各条口是前后脚没的，没有谁能作证网络还通着——
    /// 整条重连，不先只重建画面、白等它的 3 秒。
    ///
    /// 头一版拿各口自己的 `stallAfter` 当窗口：控制口 4.3 秒 < 它的 4.4 秒，算它作证，这一遍就成了只重建
    /// 画面。
    func testAVideoPortSilentForTheLimitIsAReconnectWhenEveryPortWentQuietAroundTheSameTime() async throws {
        let rig = Rig(videoStallAfter: EasyConnLiveness.standard.videoStallAfter)
        let session = try await connectAndShowThreeFrames(rig)
        let failure = Failure(session)
        try await letTheVideoPortGoSilentForTheLimit(rig, session, businessBeatsAtMillis: [700])
        XCTAssertFalse(failure.happened)

        rig.advance(toMillis: 6300)
        try await waitUntil("整条链路没了：整条重连", timeoutSeconds: 10) { failure.happened }
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-silent")
        XCTAssertEqual(verdict["channel"], "video")
        XCTAssertEqual(verdict["silentMillis"], "6000")
        XCTAssertEqual(verdict["action"], "reconnect")
        XCTAssertEqual(rig.count("easyconn.liveness"), 1)
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild"), 0, "没有先只重建画面")
        await session.teardown()
    }

    /// 产品默认会领先车机预先发几幅（`prefetch` 4）。车机从第 0.3 秒起不来拉了，画面隔一秒才动一下（进度条、
    /// 时钟那样）：第 1、2、3、4 秒各有一幅靠预取发了出去。「视频口从什么时候起没动静」不跟着这几幅往后挪——
    /// 照样是从它最后一次来拉算起满 5 秒（第 5.3 秒）起嫌疑，第 6 秒控制口的心跳到了判，静默 5.7 秒。
    ///
    /// 原来每预先发一幅就把「从这一刻起该有数据」重记一遍：这里要到第 9 秒才起嫌疑；两秒一幅的话是第 13 秒，
    /// 拖过了车机自己 10 秒的判死——它把整条会话拆掉，「只重建画面、声音不断」就轮不到了。
    func testFramesSentAheadWhileTheCarIsNotPullingDoNotPostponeTheStall() async throws {
        let rig = Rig(videoStallAfter: EasyConnLiveness.standard.videoStallAfter, prefetch: 4)
        let session = try await connectAndShowThreeFrames(rig)
        try await waitUntilThePullsAreHandled(session)
        rig.advance(toMillis: 300)
        try await session.send(Self.delta())
        _ = try await rig.car.pull("第 0.3 秒拉一帧，之后不再拉")
        try await waitUntilThePullsAreHandled(session)
        let (oldCtrl, oldMedia) = (rig.car.ctrl, rig.car.media)

        for second in 1...5 {
            rig.advance(toMillis: Int64(second) * 1000)
            try await rig.car.controlBeat()
            if second == 3 { try await rig.car.businessBeat() }
            // 正好 4 幅：车机没来拉，都是靠预取发出去的（`send` 返回时已经交给了传输）。
            if second <= 4 { try await session.send(Self.delta()) }
        }
        for millis in [Int64(5300), 5550, 5999] { rig.advance(toMillis: millis) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.count("easyconn.liveness"), 0, "静默满 5 秒起了嫌疑，别的通道还没有新包：不判")
        rig.advance(toMillis: 6000)
        await rig.car.sendControlBeat()
        try await expectClosedByPhone(oldCtrl, "手机关了控制口")
        try await expectClosedByPhone(oldMedia, "手机关了视频口")
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-stalled")
        XCTAssertEqual(verdict["channel"], "video")
        XCTAssertEqual(verdict["silentMillis"], "5700", "从它最后一次来拉算起，不是从最后一幅预先发出去算起")
        XCTAssertEqual(verdict["action"], "rebuild-mirror")
        await session.teardown()
    }

    /// 视频口卡住、控制口和业务口照常：手机只把控制口、视频口关掉，业务口两条不动；记下判的理由和
    /// 「只重建画面」。车机 0.66 秒后把两条口连回来：先补发上一个关键帧，向源要一个新的，新关键帧之前的
    /// 增量帧不发。全程同一条会话：没有判失败、没有再发邀请、声音只声明过一次且一包不少，
    /// 上层没被告知过任何变化。
    func testAStalledVideoPortIsRebuiltWithoutTouchingTheBusinessChannels() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, watcher, car) = (Failure(session), Watcher(session), rig.car)
        try await session.send(Self.sound(0))
        let (oldCtrl, oldMedia) = (car.ctrl, car.media)

        try await stallTheVideoPort(rig, session)
        try await expectClosedByPhone(oldCtrl, "手机关了控制口")
        try await expectClosedByPhone(oldMedia, "手机关了视频口")
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-stalled")
        XCTAssertEqual(verdict["channel"], "video")
        XCTAssertEqual(verdict["silentMillis"], "4000")
        XCTAssertEqual(verdict["witness"], "control")
        XCTAssertEqual(verdict["action"], "rebuild-mirror")
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild"), 1)
        // 业务口两条照常：心跳照答，声音照送。
        try await car.businessBeat()
        try await session.send(Self.sound(1))
        try await waitUntil("重建期间的声音到了车机", timeoutSeconds: 10) { car.audioPackets == 2 }
        // 这期间的画面不发、不排队。
        try await session.send(Self.delta())

        rig.clock.advance(by: .milliseconds(660))
        let opened = await car.openMirror()
        XCTAssertTrue(opened, "手机还在控制口、视频口上听着")
        try await waitUntil("画面接上了，向源要了关键帧", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") == 1 && watcher.keyframeRequests >= 1
        }
        let primed = try await car.pull("新的视频口上先拉到补发的关键帧")
        XCTAssertEqual(primed, EasyConnMirrorVideo.wireFrame(annexB: Self.picture))
        try await session.send(Self.delta())
        try await session.send(Self.keyframe())
        let next = try await car.pull("再拉到新的关键帧")
        XCTAssertEqual(next, EasyConnMirrorVideo.wireFrame(annexB: Self.picture), "关键帧之前的增量帧没有发")
        try await session.send(Self.sound(2))
        try await waitUntil("之后的声音到了车机", timeoutSeconds: 10) { car.audioPackets == 3 }

        XCTAssertFalse(failure.happened)
        XCTAssertEqual(car.invitesAnswered, 1, "没有再发邀请")
        XCTAssertEqual(car.audioStarts, 1, "声音只声明过一次：没有断过")
        XCTAssertEqual(rig.count("easyconn.mirror.waiting"), 0)
        XCTAssertEqual(rig.count("easyconn.liveness"), 1)
        let presence = try await watcher.wholePresence(afterEnding: session)
        XCTAssertEqual(presence, [.presenting], "0.66 秒就接上了：上层没被告知过「正在恢复画面」")
    }

    /// 反过来，控制口卡住（车机的心跳、触控都过不来）、视频口照常在拉帧：同样只重建画面。
    func testAStalledControlPortIsRebuiltToo() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        let (oldCtrl, oldMedia) = (car.ctrl, car.media)
        // 头 3 秒控制口每秒一个心跳（握完手之后见过 3 个：算「会定期有心跳」），之后没有了；视频口每秒拉一帧。
        try await rig.run(to: 3, session: session, pulls: true)
        try await rig.run(to: 7, session: session, controlBeats: false, pulls: true)
        // 第 7.4 秒控制口静默满 4.4 秒，视频口 0.4 秒前有包：起嫌疑；第 8 秒视频口的下一次拉帧到了就判。
        rig.advance(toMillis: 7400)
        rig.advance(toMillis: 7650)
        rig.advance(toMillis: 7999)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.count("easyconn.liveness"), 0)
        rig.advance(toMillis: 8000)
        await car.sendPull()

        try await expectClosedByPhone(oldCtrl, "手机关了控制口")
        try await expectClosedByPhone(oldMedia, "手机关了视频口")
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-stalled")
        XCTAssertEqual(verdict["channel"], "control")
        XCTAssertEqual(verdict["silentMillis"], "5000")
        XCTAssertEqual(verdict["witness"], "video")
        XCTAssertEqual(verdict["action"], "rebuild-mirror")
        try await car.businessBeat()
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    // MARK: - 没治好

    /// 车机没有把两条口连回来（它不认那个键而又没拆会话，或者它那头真的坏了）：等 1.5 秒上层被告知
    /// 「正在恢复画面」，满 3 秒整条重连（差 1 毫秒不判）。
    func testIfTheCarDoesNotComeBackWithinThreeSecondsTheWholeSessionIsReconnected() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, watcher) = (Failure(session), Watcher(session))
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") == 1 }

        rig.advance(toMillis: 5499)
        try await Task.sleep(nanoseconds: 50_000_000)
        try await waitUntil("差 1 毫秒到 1.5 秒：上层还没被告知", timeoutSeconds: 10) {
            watcher.presence == [.presenting]
        }
        rig.advance(toMillis: 5500)
        try await waitUntil("等了 1.5 秒：上层被告知正在恢复画面", timeoutSeconds: 10) {
            watcher.presence == [.presenting, .recovering]
        }
        rig.advance(toMillis: 6999)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(failure.happened, "差 1 毫秒到 3 秒：不判")
        rig.advance(toMillis: 7000)
        try await waitUntil("满 3 秒没连回来：整条重连", timeoutSeconds: 10) { failure.happened }
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild.timeout"), 1)
        XCTAssertEqual(rig.count("easyconn.mirror.lost"), 0)
        await session.teardown()
    }

    /// 重建之后不到 10 秒视频口又卡住：重建没治好，这一次整条重连。
    func testASecondStallSoonAfterARebuildReconnectsTheWholeSession() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") == 1 }
        rig.advance(toMillis: 4660)
        let opened = await car.openMirror()
        XCTAssertTrue(opened)
        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") >= 1 }
        // 新的视频口上拉走两帧（又算「会定期来拉帧」），之后又不拉了；控制口每秒的心跳照常。
        _ = try await car.pull("补发的关键帧")
        try await session.send(Self.keyframe())
        _ = try await car.pull("新的关键帧")
        try await rig.run(to: 7, session: session, businessBeats: false)
        // 第 7.96 秒视频口又静默满 3.3 秒（控制口第 7 秒有心跳）：起嫌疑；第 8 秒控制口的心跳是新数据，
        // 嫌疑站满 0.25 秒（第 8.21 秒）就判——离上一次重建（第 4 秒）不到 10 秒，整条重连。
        rig.advance(toMillis: 7960)
        try await rig.run(to: 8, session: session, businessBeats: false)
        rig.advance(toMillis: 8209)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(failure.happened)
        rig.advance(toMillis: 8210)
        try await waitUntil("又卡住了：整条重连", timeoutSeconds: 10) { failure.happened }
        let verdicts = rig.notes.notes(about: "easyconn.liveness")
        XCTAssertEqual(verdicts.map { $0["action"] }, ["rebuild-mirror", "reconnect"])
        XCTAssertEqual(verdicts.last?["channel"], "video")
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild"), 1)
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 1, "画面接上只算一次")
        await session.teardown()
    }

    /// 重建之后过了 10 秒视频口才又卡住：照样只重建画面。
    func testAStallLongAfterARebuildIsRebuiltAgain() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") == 1 }
        rig.advance(toMillis: 4660)
        let opened = await car.openMirror()
        XCTAssertTrue(opened)
        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") >= 1 }
        _ = try await car.pull("补发的关键帧")
        try await session.send(Self.keyframe())
        _ = try await car.pull("新的关键帧")
        // 到第 11 秒每秒都拉一帧，之后不拉了：第 14.3 秒起嫌疑，第 15 秒控制口的心跳到了就判。
        try await rig.run(to: 11, session: session, pulls: true)
        try await rig.run(to: 14, session: session)
        rig.advance(toMillis: 14_300)
        rig.advance(toMillis: 14_550)
        rig.advance(toMillis: 15_000)
        await car.sendControlBeat()
        try await waitUntil("离上一次重建 11 秒：又只重建画面", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.rebuild") == 2
        }
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.liveness").map { $0["action"] },
            ["rebuild-mirror", "rebuild-mirror"])
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 1, "画面接上只算一次")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 手机判了「只重建画面」、还没来得及去关那两条口，车机已经把新的两条连上来了（手机这头被换下去
    /// 了一会儿，或者车机动作快）：手机关的是判的那一刻的两条，新连上来的不动——画面接上了，拉得到帧，
    /// 控制口的心跳有应答。
    ///
    /// 改之前：要关哪两条，是记完「只重建画面」那一笔之后才去取「当前的」；这一会儿里车机连上来了，
    /// 取到、关掉的就是新的那两条。限核全量里撞到过两次（「画面接上了」等满 10 秒）；把这一会儿撑开，
    /// 改之前必现。
    func testConnectionsTheCarOpensBeforeThePhoneClosesTheOldOnesAreLeftAlone() async throws {
        let rig = Rig(holdingAt: "easyconn.mirror.rebuild")
        let hold = try XCTUnwrap(rig.hold)
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        let old = (ctrl: car.ctrl, media: car.media)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("手机判了只重建画面，停在记这一笔上", timeoutSeconds: 10) { hold.isHolding }

        // 车机这时就把两条新的连上来。
        rig.advance(toMillis: 4660)
        let opened = await car.openMirror()
        XCTAssertTrue(opened)
        hold.letGo()

        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") >= 1 }
        try await expectClosedByPhone(old.ctrl, "判的那一刻的控制口被手机关掉")
        try await expectClosedByPhone(old.media, "判的那一刻的视频口被手机关掉")
        // 新的两条都还通着。
        _ = try await car.pull("补发的关键帧")
        try await session.send(Self.keyframe())
        _ = try await car.pull("新的关键帧")
        try await car.controlBeat()
        XCTAssertFalse(failure.happened)
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild"), 1)
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild.timeout"), 0)
        await session.teardown()
    }

    /// 画面「回来了」要等新的视频连接真的换到位才算，而且只算一次。
    ///
    /// 摆法：车机先连视频口——手机接住了，旧的那条从视频通道上放下了，新的还没接上，停在这儿；这时
    /// 车机连控制口、握完手，控制口那一头去看「两条口都连着了吗」：还没有。新的接上之后，画面才算回来，
    /// 补发的关键帧走的是新连接。
    ///
    /// 改之前：新连接一接住就算「视频口连着」，控制口那一头握完手就把画面当成回来了（补发的关键帧送进
    /// 还没换上的通道、多要一次关键帧、多记一笔），视频口这一头换好之后又算一次。真车是先连控制口的，
    /// 撞上要靠调度凑巧；限核全量里撞到过（两笔记录落在同一次查看之间，等「正好一笔」的用例等满 10 秒）。
    func testTheMirrorIsBackOnlyOnceTheNewVideoConnectionIsInPlace() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") >= 1 }
        rig.advance(toMillis: 4660)

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.videoDetached)
        let opened = try await car.openMirrorVideoFirst {
            try await waitUntil("手机接住了新的视频连接，还没把它接上视频通道", timeoutSeconds: 10) {
                order.visits(.videoDetached) == 1
            }
        }
        XCTAssertTrue(opened)
        // 控制口握完手了；给它那一头的判断留出时间。
        try await car.controlBeat()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 0, "新的视频连接还没换上：画面不算回来")

        order.letGo(.videoDetached)
        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") >= 1 }
        _ = try await car.pull("补发的关键帧走的是新连接")
        try await session.send(Self.keyframe())
        _ = try await car.pull("新的关键帧")
        try await car.controlBeat()
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 1, "只算一次")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 车机新连上一条视频口，换到一半（旧的放下了、新的还没接到视频通道上）会话收尾了：这条新连接已经归
    /// 收尾处置（关掉，或者留着晚点关——留着的不许读写），所以回过头来不把它当成「视频口连着」，不在它上面
    /// 起读循环，画面也不算回来。
    ///
    /// 改之前：换的那一头走完剩下的几步时不再看会话收没收，照样把连接接到视频通道上、记成连着、起读循环。
    func testAVideoConnectionHalfAdoptedWhenTheSessionEndsIsLeftAlone() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let car = rig.car
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") >= 1 }
        rig.advance(toMillis: 4660)

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.videoDetached)
        // 车机接着去连控制口时会话已经收了尾，那条连不上：这里不看它连没连上。
        _ = try await car.openMirrorVideoFirst {
            try await waitUntil("手机接住了新的视频连接，还没把它接上视频通道", timeoutSeconds: 10) {
                order.visits(.videoDetached) == 1
            }
            // 就在这一刻会话收尾。
            await session.teardown()
        }
        order.letGo(.videoDetached)
        try await waitUntil("换视频口的那一头走到了「接上了」那一步", timeoutSeconds: 10) {
            order.visits(.videoAttached) == 1
        }
        // 给它留出往下走的时间：改之前它会接着起读循环（走到 `.videoReading`）。
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(order.visits(.videoReading), 0, "会话已经收尾：不在这条连接上起读循环")
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 0, "画面不算回来")
    }

    /// 两头各问一遍「画面回来了吗」，画面也只算回来一次。
    ///
    /// 摆法（`GapOrder`）：车机连回来，控制口那一头的读循环起来之后先不问，等视频口那一头把新连接换到位；
    /// 视频口那一头换到位之后也先不问，等控制口那一头问完。于是控制口那一头先问到「两条口都连着了」，
    /// 画面回来；视频口那一头再问时，画面已经是在这条新连接上开始的了——不用再来一遍。
    ///
    /// 改之前：视频口那一头只知道「我刚接上一条新连接、画面看着一直在发」，于是从关键帧重新开始一遍：
    /// 上一个关键帧补发两份、向源要两次、记两笔；要是这第二遍落在源的新关键帧发出去之后，新关键帧后面的
    /// 增量帧全被当成「还在等关键帧」丢掉，直到源再出一个。真车上控制口那一头握手要走网络，这个先后要靠
    /// 手机这头被换下去一会儿才撞得到；按种子撑开空当连跑，12 个种子里 8 个现形。
    func testBothSidesAskingBringsTheMirrorBackOnce() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, watcher, car) = (Failure(session), Watcher(session), rig.car)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") == 1 }
        let requestsBefore = watcher.keyframeRequests

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.controlReading, until: .videoReading)
        order.hold(.videoReading, until: .returnJudged)
        rig.advance(toMillis: 4660)
        let opened = await car.openMirror()
        XCTAssertTrue(opened)
        try await waitUntil("两头都问过了", timeoutSeconds: 10) { order.visits(.returnJudged) == 2 }
        order.remove()
        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") >= 1 }
        // 给多出来的那一遍（改之前有）留出时间。
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 1, "画面接上只算一次")
        try await waitUntil("向源要了关键帧", timeoutSeconds: 10) {
            watcher.keyframeRequests == requestsBefore + 1
        }

        // 补发的关键帧只有一份；新关键帧后面的增量帧照发。
        _ = try await car.pull("补发的关键帧")
        try await session.send(Self.keyframe())
        _ = try await car.pull("新的关键帧")
        try await session.send(Self.delta())
        let next = try await car.pull("新关键帧后面的增量帧")
        XCTAssertEqual(next, EasyConnMirrorVideo.wireFrame(annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x01])))
        XCTAssertFalse(failure.happened)
        let requests = try await watcher.wholeKeyframeRequests(afterEnding: session)
        XCTAssertEqual(requests - requestsBefore, 1, "只向源要一次关键帧")
    }

    /// 画面回来时补发上一个关键帧，是给「还没有关键帧可发」的车机垫一下；源的新关键帧要是已经先到了，
    /// 就不补——补的那个更旧。
    ///
    /// 摆法：车机连回来，手机这头定了「画面回来了」、从缓存里取出上一个关键帧、还没交给视频通道，停在
    /// 这儿；这时源的新关键帧到了（画面已经算回来了，照发）。放行之后车机拉到的是新关键帧和它后面的
    /// 增量帧。
    ///
    /// 改之前：放行之后旧的那个照样补进去，排在新关键帧后面，而且从此又等关键帧——车机先出新画面，
    /// 再跳回旧画面，停在那儿直到源再出一个。车机回来时要是换了尺寸，源正好在这前后按新尺寸重出关键帧，
    /// 两件事挨得近；按种子撑开空当连跑时现形（多出一个关键帧）。
    func testANewKeyframeThatArrivesFirstIsNotFollowedByTheOldOne() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, watcher, car) = (Failure(session), Watcher(session), rig.car)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") == 1 }
        let requestsBefore = watcher.keyframeRequests

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.returnPriming)
        rig.advance(toMillis: 4660)
        let opened = await car.openMirror()
        XCTAssertTrue(opened)
        try await waitUntil("画面算回来了，上一个关键帧取出来了、还没补", timeoutSeconds: 10) {
            order.visits(.returnPriming) == 1
        }
        // 向源要新关键帧的那一声不排在补旧的后面：还没补，已经要过了（源出一个要时间，早要早到；
        // 这一会儿里源交来的增量帧都在等它）。
        try await waitUntil("还没补旧的，已经向源要过新的了", timeoutSeconds: 10) {
            watcher.keyframeRequests == requestsBefore + 1
        }
        let fresh = SyntheticH264.keyframe(
            displayWidth: 1904, displayHeight: 672, payload: Data([0x88, 0x99]))
        try await session.send(.video(VideoFrame(codec: .h264, annexB: fresh, ptsNanos: 0, keyframe: true)))
        order.letGo(.returnPriming)
        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") == 1 }

        try await session.send(Self.delta())
        let first = try await car.pull("源的新关键帧")
        XCTAssertEqual(first, EasyConnMirrorVideo.wireFrame(annexB: fresh))
        let second = try await car.pull("新关键帧后面的增量帧")
        XCTAssertEqual(
            second, EasyConnMirrorVideo.wireFrame(annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x01])),
            "旧的关键帧没有补在新的后面")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 画面回来的那一下车机又改了一次尺寸：从缓存里取出来的上一个关键帧是旧尺寸的，不能补给车机。
    ///
    /// 摆法：车机连回来，手机这头按当时的尺寸从缓存里取出上一个关键帧、还没交给视频通道，停在这儿；这时
    /// 车机在新的控制口上再发一次视频配置（换了尺寸），手机清掉旧尺寸的帧、正要应答——这才放行。
    /// 之后车机拉到的第一帧是新尺寸的关键帧。
    ///
    /// 改之前：补帧不看尺寸换没换。清队之后视频通道正好在等关键帧，旧尺寸的那个就补了进去，成了车机按
    /// 新尺寸建的解码器收到的第一帧——真接收端的首帧校验对不上尺寸，此后一直黑屏。
    func testAnOldSizeKeyframeIsNotPrimedAfterTheCarChangedTheSize() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") == 1 }

        let order = GapOrder()
        defer { order.remove() }
        // 第 1 次「正要应答视频配置」是车机连回来时的那一次，第 2 次是改尺寸的那一次。
        order.hold(.returnPriming, until: .formatAnswering, visited: 2)
        rig.advance(toMillis: 4660)
        let opened = await car.openMirror()
        XCTAssertTrue(opened)
        try await waitUntil("画面算回来了，上一个关键帧取出来了、还没补", timeoutSeconds: 10) {
            order.visits(.returnPriming) == 1
        }
        try await car.reconfigure(width: 1280, height: 720)
        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") == 1 }

        let resized = SyntheticH264.keyframe(displayWidth: 1280, displayHeight: 720)
        try await session.send(.video(VideoFrame(codec: .h264, annexB: resized, ptsNanos: 0, keyframe: true)))
        let first = try await car.pull("新尺寸的关键帧")
        XCTAssertEqual(first, EasyConnMirrorVideo.wireFrame(annexB: resized), "旧尺寸的关键帧没有补给车机")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 尺寸换过之后画面再回来：补发的是新尺寸的上一个关键帧（补帧认的是「取出来之后尺寸换没换」，
    /// 不是「这条会话换没换过尺寸」）。
    func testAfterTheSizeChangedTheKeyframeOfTheNewSizeIsStillPrimed() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        try await car.reconfigure(width: 1280, height: 720)
        let resized = SyntheticH264.keyframe(displayWidth: 1280, displayHeight: 720)
        try await session.send(.video(VideoFrame(codec: .h264, annexB: resized, ptsNanos: 0, keyframe: true)))
        let shown = try await car.pull("新尺寸的关键帧")
        XCTAssertEqual(shown, EasyConnMirrorVideo.wireFrame(annexB: resized))

        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") == 1 }
        rig.advance(toMillis: 4660)
        let opened = await car.openMirror(width: 1280, height: 720)
        XCTAssertTrue(opened)
        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") == 1 }
        let primed = try await car.pull("补发的新尺寸关键帧")
        XCTAssertEqual(primed, EasyConnMirrorVideo.wireFrame(annexB: resized))
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 时限到点的回调已经开始跑、还没来得及看这一段等待还作不作数，车机抢先把两条口连回来了：
    /// 画面接上，那个回调醒来发现这一段等待已经有了结果，什么都不做——会话保住。
    func testAReturnJustBeforeTheExpiryIsJudgedKeepsTheSession() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car, clock) = (Failure(session), rig.car, rig.clock)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") == 1 }
        rig.advance(toMillis: 6999)

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.waitExpiryDue)
        let expiring = Task { clock.advance(by: .milliseconds(1)) }
        try await waitUntil("时限到点的回调开始跑了", timeoutSeconds: 10) { order.visits(.waitExpiryDue) == 1 }
        let opened = await car.openMirror()
        XCTAssertTrue(opened)
        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") == 1 }
        order.letGo(.waitExpiryDue)
        await expiring.value

        _ = try await car.pull("补发的关键帧")
        try await session.send(Self.keyframe())
        _ = try await car.pull("新的关键帧")
        try await car.controlBeat()
        XCTAssertFalse(failure.happened, "车机赶在判之前连回来了：不判")
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild.timeout"), 0)
        await session.teardown()
    }

    /// 等车机连回来等满了，「到点了」和「会话判失败」是同一步：到点之后才连回来的不算数。
    ///
    /// 摆法：时限到点，手机在锁里定了、还没记那一笔，停在这儿；这时车机把两条口连回来。
    /// 结局只有一个：整条重连，画面不算接上过，车机新连上来的两条被手机关掉。
    ///
    /// 改之前：锁里只定「到点了」，出了锁才去判失败。这一会儿里车机连回来的话，画面先被接上
    /// （记了「画面接上了」、补了关键帧、向源要了新的），紧接着又被这个过时的结论拆掉。
    func testAReturnAfterTheWaitExpiredDoesNotReviveTheSession() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car, clock) = (Failure(session), rig.car, rig.clock)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("开始只重建画面", timeoutSeconds: 10) { rig.count("easyconn.mirror.rebuild") == 1 }
        rig.advance(toMillis: 6999)

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.waitExpiryJudged)
        // 到点的那一下是在拨钟的线程上办的，会停在空当上：放到别的任务里去拨。
        let expiring = Task { clock.advance(by: .milliseconds(1)) }
        try await waitUntil("时限到点，手机定了、还没去办", timeoutSeconds: 10) {
            order.visits(.waitExpiryJudged) == 1
        }
        await car.openMirror()
        // 给「画面接上了」（改之前会有）留出时间。
        try await Task.sleep(nanoseconds: 50_000_000)
        order.letGo(.waitExpiryJudged)
        await expiring.value

        try await waitUntil("满 3 秒没连回来：整条重连", timeoutSeconds: 10) { failure.happened }
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 0, "到点之后才连回来的不算")
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild.timeout"), 1)
        try await expectClosedByPhone(car.ctrl, "到点之后才连上来的控制口被手机关掉")
        try await expectClosedByPhone(car.media, "到点之后才连上来的视频口被手机关掉")
        await session.teardown()
    }

    // MARK: - 车机自己换连接：四件事读到的先后
    //
    // 车机重建画面的那一对口，手机这头有四件事：旧控制口断、旧视频口断、新控制口到、新视频口到。它们各走
    // 各的连接、各有各的读循环，读到的先后没有保证。手机只认读到的：一条连接在读到它断开（或者被同一个
    // 口上新来的换掉）之前都算连着。**不提前把哪一条当成「车机已经不要了」**——读到断开之前，分不出车机
    // 是不要它了还是留着它；猜错的话画面接不上，干等到时限、整条会话重连。下面几条把各种先后摆出来：
    // 最后都得在车机现在用的那一对口上接上，会话不掉。
    //
    // 试过提前作废（不在显示时来了新控制口，就不再算手上的视频连接连着）：下面第一条的「记两笔」没了，
    // 后面四条全部干等到超时。没有进主干。

    /// 先读到旧控制口断开，新的控制口就到了，旧视频口的断开一直没读到；随后新的视频口到。
    ///
    /// 眼下的结果（已知，没有改）：新控制口一到，手机拿它和还没断的旧视频口凑成一对，画面当场算接上一次；
    /// 新视频口到了换上去、从关键帧重新开始，又记一笔。多记的一笔、多要的一个关键帧自己会过去；要紧的是
    /// 最后画面在新的视频口上、会话没掉。（真接收端上同一条会话里还没抓到过这个先后。）
    func testANewControlConnectionWhileTheOldVideoOneLingersStillEndsOnTheNewVideoConnection() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, watcher, car) = (Failure(session), Watcher(session), rig.car)
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        let requestsBefore = watcher.keyframeRequests
        await old.ctrl.transport.close()
        try await waitUntil("手机发现控制口被关了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }

        let opened = try await car.openMirrorControlFirst { _ in
            try await waitUntil("新控制口和没断的旧视频口：画面算接上", timeoutSeconds: 10) {
                rig.count("easyconn.mirror.reopened") == 1
            }
        }
        XCTAssertTrue(opened)
        try await waitUntil("新的视频口换上了：从关键帧重新开始", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") == 2 && watcher.keyframeRequests == requestsBefore + 2
        }
        try await expectClosedByPhone(old.media, "被换掉的旧视频口由手机关掉")
        _ = try await car.pull("补发的关键帧走的是新的视频口")
        try await session.send(Self.keyframe())
        _ = try await car.pull("新的关键帧")
        try await session.send(Self.delta())
        _ = try await car.pull("新关键帧后面的增量帧")
        try await car.controlBeat()
        XCTAssertEqual(rig.count("easyconn.mirror.closed"), 1, "旧视频口是被换掉的，不算画面又断了一次")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 同上，但旧视频口的断开在两条新口之间读到了：画面先算接上一次（新控制口 + 还没断的旧视频口），
    /// 读到旧视频口断开又回去等，新的视频口到了再接上。最后在新的视频口上，会话没掉。
    func testTheOldVideoConnectionEndingBetweenTheTwoNewOnesStillEndsOnTheNewVideoConnection() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        await old.ctrl.transport.close()
        try await waitUntil("手机发现控制口被关了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }

        let opened = try await car.openMirrorControlFirst { _ in
            try await waitUntil("新控制口和没断的旧视频口：画面算接上", timeoutSeconds: 10) {
                rig.count("easyconn.mirror.reopened") == 1
            }
            await old.media.transport.close()
            try await waitUntil("读到旧视频口断了：又在等", timeoutSeconds: 10) {
                rig.count("easyconn.mirror.closed") == 2
            }
        }
        XCTAssertTrue(opened)
        try await waitUntil("新的视频口到了：画面接上", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") == 2
        }
        _ = try await car.pull("补发的关键帧走的是新的视频口")
        try await session.send(Self.keyframe())
        _ = try await car.pull("新的关键帧")
        try await car.controlBeat()
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 会话回传的触控依次记成「按下#编号」之类。
    private final class Touches: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        init(_ session: any SinkSession) {
            let events = session.inputEvents
            Task {
                for await event in events {
                    guard case .touch(let touch) = event else { continue }
                    let phase: String
                    switch touch.phase {
                    case .began: phase = "按下"
                    case .moved: phase = "移动"
                    case .ended: phase = "抬起"
                    case .cancelled: phase = "取消"
                    }
                    self.lock.withLock { self.lines.append("\(phase)#\(touch.pointerID)") }
                }
            }
        }

        var events: [String] { lock.withLock { lines } }
    }

    /// 手指按着屏的时候车机换了一条控制口（旧的那条它没先关）：那根手指在手机那头放开（取消）。原来不放——
    /// 旧口读到头时已经不是当前这一条，收尾什么都不动——手机上那根手指就一直按着，直到同一个编号再按一次。
    /// 新口上这根手指接着来的移动、抬起不往上送（它已经放开了）；重新按下算新的一次。
    func testAFingerHeldWhenTheCarSwapsItsControlConnectionIsLetGo() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (touches, car) = (Touches(session), rig.car)
        await car.touch(2)
        await car.touch(2, slot: 1)
        try await waitUntil("两根手指按下了") { touches.events == ["按下#0", "按下#1"] }

        let replaced = await car.replaceControl()
        XCTAssertTrue(replaced)
        try await waitUntil("换口的那一刻两根都放开了") { touches.events == ["按下#0", "按下#1", "取消#0", "取消#1"] }
        // 新口上：0 号接着移动、抬起（不往上送），1 号重新按下再抬起（照常）。
        await car.touch(3)
        await car.touch(1)
        await car.touch(2, slot: 1)
        await car.touch(1, slot: 1)
        try await car.controlBeat()
        try await waitUntil("新口上重新按下的照常") { touches.events.count == 6 }
        XCTAssertEqual(touches.events.suffix(2), ["按下#1", "抬起#1"])
        await session.teardown()
    }

    /// 新的控制口换上之后、旧的还没关的那一会儿，旧口上又到了一个按下：不收。换口的那一刻按着的手指都已经
    /// 放开了，旧口上再收一个按下，就再没有谁来报它的抬起——那根手指会在手机上一直按着。旧口这时照常读着
    /// （心跳照答）；新口上同一个编号重新按下、抬起照常。
    func testAfterTheSwapTouchesStillArrivingOnTheOldControlConnectionAreDropped() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (touches, car) = (Touches(session), rig.car)
        let order = GapOrder()
        defer { order.remove() }
        order.hold(.controlSwapped)
        let replacing = Task { await car.replaceControl() }
        try await waitUntil("新的控制口换上了，旧的还没关") { order.visits(.controlSwapped) == 1 }
        // 这时车机这头记着的还是旧口：按下发在旧口上，接着的心跳也是。
        await car.touch(2, slot: 3)
        try await car.controlBeat()
        XCTAssertEqual(touches.events, [], "旧口上晚到的按下不收")

        order.letGo(.controlSwapped)
        let replaced = await replacing.value
        XCTAssertTrue(replaced)
        await car.touch(2, slot: 3)
        await car.touch(1, slot: 3)
        try await waitUntil("新口上的按下、抬起照常") { touches.events.count == 2 }
        XCTAssertEqual(touches.events, ["按下#3", "抬起#3"])
        await session.teardown()
    }

    /// 手指按着屏的时候车机报「投屏应用到后台了」（切到别的界面、弹出倒车影像），控制口没关：那根手指放开。
    /// 之后它在同一条控制口上补来的抬起不往上送；回到前台后重新按下照常。
    func testAFingerHeldWhenTheCarGoesToTheBackgroundIsLetGo() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (touches, car) = (Touches(session), rig.car)
        await car.touch(2)
        try await waitUntil("手指按下了") { touches.events == ["按下#0"] }

        try await car.report(.background)
        try await waitUntil("到后台的那一刻放开了") { touches.events == ["按下#0", "取消#0"] }
        await car.touch(1)
        try await car.controlBeat()
        try await car.report(.foreground)
        await car.touch(2)
        await car.touch(1)
        try await car.controlBeat()
        try await waitUntil("回到前台后重新按下的照常") { touches.events.count == 4 }
        XCTAssertEqual(touches.events, ["按下#0", "取消#0", "按下#0", "抬起#0"])
        await session.teardown()
    }

    /// 画面正在显示时车机只换了一条控制口（视频口没动）：视频口照旧算连着、照旧被判活看着——之后它卡住，
    /// 照样判得出来、照样只重建画面。
    func testANewControlConnectionWhileShowingKeepsTheVideoConnectionWatched() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        let replaced = await car.replaceControl()
        XCTAssertTrue(replaced)
        try await car.controlBeat()
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 0)
        XCTAssertEqual(rig.count("easyconn.mirror.closed"), 0)

        // 视频口卡住、新控制口每秒的心跳照常：和没换过控制口时一样，判的是「视频口卡住」，只重建画面。
        try await stallTheVideoPort(rig, session)
        try await waitUntil("视频口卡住被判出来，开始只重建画面", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.rebuild") == 1
        }
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-stalled")
        XCTAssertEqual(verdict["channel"], "video")
        XCTAssertEqual(verdict["witness"], "control")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 画面正显示着，车机换了一条视频口；换到一半（旧的放下了、新的还没接上）源交来一个关键帧。新连接一接上，
    /// 这一幅靠预取当场发了出去——那一刻会话还没把新连接算作「连着」，「该车机来拉了」只是记下、没告诉判活。
    /// 之后它一直欠着（预取着发，欠的数不回到零以上），判活那边得在下一次收发时补上「从此该有数据」：不然
    /// 这条新视频口再卡住就没人管了。摆法（`GapOrder`）：把换连接的那一头停在「旧的放下了」那一步。
    func testAFrameSentAheadWhileANewVideoConnectionIsBeingAdoptedStillGetsItWatched() async throws {
        let rig = Rig(prefetch: 4)
        let session = try await connectAndShowThreeFrames(rig)
        try await waitUntilThePullsAreHandled(session)
        let (failure, car) = (Failure(session), rig.car)
        let order = GapOrder()
        defer { order.remove() }
        order.hold(.videoDetached)
        let connected = await car.connectVideo()
        XCTAssertTrue(connected)
        try await waitUntil("旧的视频连接放下了", timeoutSeconds: 10) { order.visits(.videoDetached) >= 1 }
        try await session.send(Self.keyframe())
        order.letGo(.videoDetached)
        let first = try await car.pull("新连接上先到的是刚才那个关键帧")
        XCTAssertEqual(first, EasyConnMirrorVideo.wireFrame(annexB: Self.picture))
        for index in 2...3 {
            try await session.send(Self.delta())
            _ = try await car.pull("新连接上拉到第 \(index) 帧")
        }
        try await waitUntilThePullsAreHandled(session)
        try await car.controlBeat()

        // 新的视频口从此不再来拉、控制口每秒的心跳照常：照样判得出「视频口卡住」，只重建画面。
        try await stallTheVideoPort(rig, session)
        try await waitUntil("新视频口卡住被判出来，开始只重建画面", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.rebuild") == 1
        }
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-stalled")
        XCTAssertEqual(verdict["channel"], "video")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 两条旧口都断了、手机在等。这一次新的视频口先到、手机这头已经把它换到位，新的控制口后到：控制口
    /// 一到画面就接上，只算一次。（真车总是先连控制口；这个先后是手写车机摆出来的。把「新控制口到时手上
    /// 的视频连接」当旧的作废的话，这里作废的是刚连上的新连接，之后不会再有第三条来。）
    func testANewVideoConnectionInPlaceFirstBringsTheMirrorBackWhenTheControlOneArrives() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, watcher, car) = (Failure(session), Watcher(session), rig.car)
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        let requestsBefore = watcher.keyframeRequests
        let asks = GapOrder()
        defer { asks.remove() }
        await old.ctrl.transport.close()
        try await waitUntil("手机发现控制口被关了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }
        await old.media.transport.close()
        try await waitUntil("手机读到视频口也断了", timeoutSeconds: 10) { asks.visits(.channelEndJudged) >= 2 }

        let opened = try await car.openMirrorVideoFirst {
            // 等手机把新的视频连接换到位：它那一头问过一遍「两条口都连着了吗」（还没有，控制口没到）。
            try await waitUntil("新的视频连接换到位了", timeoutSeconds: 10) { asks.visits(.returnJudged) >= 1 }
            XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 0, "控制口还没到：画面不算接上")
        }
        XCTAssertTrue(opened)
        try await waitUntil("控制口也到了：画面接上", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") >= 1
        }
        _ = try await car.pull("补发的关键帧")
        try await session.send(Self.keyframe())
        _ = try await car.pull("新的关键帧")
        try await car.controlBeat()
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 1, "画面接上只算一次")
        XCTAssertFalse(failure.happened)
        let requests = try await watcher.wholeKeyframeRequests(afterEnding: session)
        XCTAssertEqual(requests, requestsBefore + 1, "只向源要了一次关键帧")
    }

    /// 画面还在显示时车机先连了一条新的视频口（手机当场换上、从关键帧重新开始），然后旧的控制口断了、
    /// 新的控制口到了。手上这条视频连接是新的：控制口一到画面就接上。
    func testAVideoConnectionReplacedWhileShowingIsKeptWhenTheControlOneIsReplacedNext() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, watcher, car) = (Failure(session), Watcher(session), rig.car)
        let oldCtrl = try XCTUnwrap(car.ctrl)
        let requestsBefore = watcher.keyframeRequests
        let connected = await car.connectVideo()
        XCTAssertTrue(connected)
        try await waitUntil("换上新的视频连接、向源要了关键帧", timeoutSeconds: 10) {
            watcher.keyframeRequests == requestsBefore + 1 && rig.count("easyconn.mirror.reopened") == 1
        }
        await oldCtrl.transport.close()
        try await waitUntil("手机发现控制口被关了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }
        let replaced = await car.replaceControl()
        XCTAssertTrue(replaced)
        try await waitUntil("新的控制口到了：画面接上", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") == 2
        }
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 旧的视频口先断、新的视频口跟着到（旧的控制口这时还连着，画面当场算接上），然后旧的控制口断了、
    /// 新的控制口到了。手上这条视频连接是新的：控制口一到画面又接上。
    func testAVideoConnectionReopenedBeforeTheControlOneEndedIsKept() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        await old.media.transport.close()
        try await waitUntil("手机发现视频口被关了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }
        let connected = await car.connectVideo()
        XCTAssertTrue(connected)
        try await waitUntil("新的视频口和旧的控制口：画面算接上", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") == 1
        }
        await old.ctrl.transport.close()
        try await waitUntil("手机发现控制口被关了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 2 }
        let replaced = await car.replaceControl()
        XCTAssertTrue(replaced)
        try await waitUntil("新的控制口到了：画面又接上", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") == 2
        }
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 车机只换了控制口：旧的断了（手机读到了、在等），连一条新的上来，视频口还是原来那条、它没有关。
    /// 手机分不出「这条视频连接车机不要了、只是断开还没读到」和「车机留着它」——留着的话画面该接上。
    func testOnlyTheControlConnectionReplacedAfterItEndedBringsTheMirrorBack() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        let oldCtrl = try XCTUnwrap(car.ctrl)
        await oldCtrl.transport.close()
        try await waitUntil("手机发现控制口被关了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }
        let replaced = await car.replaceControl()
        XCTAssertTrue(replaced)
        try await waitUntil("新的控制口到了、视频口留着：画面接上", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") >= 1
        }
        try await session.send(Self.keyframe())
        _ = try await car.pull("留着的视频口上拉到新的关键帧")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    // MARK: - 视频口单独断了，车机却像是不知道

    /// 视频口读到头了，控制口还连着：先当它是车机自己关的，等。等了 1.5 秒画面没回来，这期间控制口上
    /// 车机的心跳照来——车机多半不知道视频口没了（真机上见过：Wi‑Fi 闪一下，系统把视频口废了，对端
    /// 一个字节没收到）。把控制口关掉，车机照「只重建画面」把两条都连回来，会话不断。
    func testAVideoPortGoneAloneWhileTheControlPortKeepsTalkingGetsTheCarNudged() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        await old.media.transport.close()
        try await waitUntil("手机发现视频口断了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }

        rig.advance(toMillis: 1000)
        try await car.controlBeat()
        rig.advance(toMillis: 1499)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(rig.count("easyconn.mirror.nudged"), 0, "还没等够 1.5 秒：不动")

        rig.advance(toMillis: 1500)
        try await waitUntil("等够了，控制口上也听到过车机：动手", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.nudged") == 1
        }
        try await expectClosedByPhone(old.ctrl, "那条控制口被手机关了")
        let order = rig.notes.topics.filter {
            $0 == "easyconn.mirror.waiting" || $0 == "easyconn.mirror.nudged"
        }
        XCTAssertEqual(order, ["easyconn.mirror.waiting", "easyconn.mirror.nudged"], "记录里先是等满了，再是动手")

        let opened = await car.openMirror()
        XCTAssertTrue(opened)
        try await waitUntil("车机把两条口连回来：画面接上", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") == 1
        }
        _ = try await car.pull("补发的关键帧")
        XCTAssertFalse(failure.happened, "会话没有断")
        XCTAssertEqual(rig.count("easyconn.mirror.nudged"), 1, "一段等待里只动一次手")
        await session.teardown()
    }

    /// 同上，但视频口断了之后控制口上一直没有车机的东西（网断着）：等够了 1.5 秒也不动——这时关，关闭到不了
    /// 车机，控制口白搭上。等控制口上再来一个包（网通了）才动手。
    func testTheCarIsNudgedOnlyOnceItIsHeardFromAgain() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let car = rig.car
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        await old.media.transport.close()
        try await waitUntil("手机发现视频口断了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }

        rig.advance(toMillis: 2600)
        try await waitUntil("过了 1.5 秒：对上层说正在恢复画面", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.waiting") == 1
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(rig.count("easyconn.mirror.nudged"), 0, "控制口上没听到过车机：不动")

        await car.sendControlBeat()
        try await waitUntil("控制口上来了一个包：动手", timeoutSeconds: 10) { rig.count("easyconn.mirror.nudged") == 1 }
        try await expectClosedByPhone(old.ctrl, "那条控制口被手机关了")
        await session.teardown()
    }

    /// 视频口刚断的那一下控制口上到的包不算「之后又听到过」：它可能是断之前就在路上的。
    func testAControlPacketRightAfterTheVideoPortEndedDoesNotCount() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let car = rig.car
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        await old.media.transport.close()
        try await waitUntil("手机发现视频口断了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }

        rig.advance(toMillis: 199)
        try await car.controlBeat()
        rig.advance(toMillis: 2600)
        try await waitUntil("过了 1.5 秒：对上层说正在恢复画面", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.waiting") == 1
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(rig.count("easyconn.mirror.nudged"), 0, "只有断开那一下的包：不算听到过")
        await session.teardown()
    }

    /// 车机自己换视频口（旧的断了，一秒后连一条新的上来，控制口没动）：新的到了这一段就不归这里管，
    /// 等够 1.5 秒也不去关控制口。
    func testANewVideoConnectionArrivingFirstMeansNoNudge() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        await old.media.transport.close()
        try await waitUntil("手机发现视频口断了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }

        rig.advance(toMillis: 1000)
        try await car.controlBeat()
        let connected = await car.connectVideo()
        XCTAssertTrue(connected)
        try await waitUntil("新的视频口和原来的控制口：画面接上", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") == 1
        }
        rig.advance(toMillis: 3000)
        try await car.controlBeat()
        XCTAssertEqual(rig.count("easyconn.mirror.nudged"), 0)
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 定了要关控制口、还没关上的那一下，车机正好自己把视频口连回来了：那条控制口已经不作数，不能拿它当
    /// 「两条口都连着」。当了的话画面先算回来一次，控制口随后一关又算断一次。
    func testAControlPortAboutToBeClosedAsANudgeNoLongerCountsAsConnected() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car) = (Failure(session), rig.car)
        let old = try await loseTheVideoPortAlone(rig)

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.waitNoticeJudged)
        // 定时器的回调在拨钟的那个线程上跑、会停在空当上：另起一个任务去拨。
        let clock = rig.clock
        let advancing = Task.detached { clock.advance(by: .milliseconds(500)) }
        try await waitUntil("等够了 1.5 秒：定了要关控制口，还没关", timeoutSeconds: 10) {
            order.visits(.waitNoticeJudged) == 1
        }
        let askedBefore = order.visits(.returnJudged)
        let connected = await car.connectVideo()
        XCTAssertTrue(connected)
        try await waitUntil("新的视频口接上了，问过一次「画面回来了吗」", timeoutSeconds: 10) {
            order.visits(.returnJudged) > askedBefore
        }
        XCTAssertEqual(rig.count("easyconn.mirror.reopened"), 0, "那条控制口定了要关：不算两条口都连着")

        order.letGo(.waitNoticeJudged)
        await advancing.value
        try await expectClosedByPhone(old.ctrl, "那条控制口被手机关了")
        let replaced = await car.replaceControl()
        XCTAssertTrue(replaced)
        try await waitUntil("车机把控制口连回来：画面接上", timeoutSeconds: 10) {
            rig.count("easyconn.mirror.reopened") == 1
        }
        _ = try await car.pull("补发的关键帧")
        XCTAssertEqual(rig.count("easyconn.mirror.closed"), 1, "没有第二次「画面的口断了」")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 定了要关控制口、还没关上的那一下会话好好收尾了：那条控制口由收尾关，收尾返回时已经关上；晚到的那一步
    /// 不再动手，也不记「催过车机」。
    func testTeardownBetweenDecidingToNudgeAndNudgingClosesTheControlPortItself() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let old = try await loseTheVideoPortAlone(rig)

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.waitNoticeJudged)
        let clock = rig.clock
        let advancing = Task.detached { clock.advance(by: .milliseconds(500)) }
        try await waitUntil("定了要关控制口，还没关", timeoutSeconds: 10) {
            order.visits(.waitNoticeJudged) == 1
        }
        await session.teardown()
        let closed = await closedByPhone(old.ctrl, within: 1)
        XCTAssertTrue(closed, "收尾返回时那条控制口已经关了")

        order.letGo(.waitNoticeJudged)
        await advancing.value
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.count("easyconn.mirror.nudged"), 0, "会话收尾了：没有催过车机")
    }

    /// 同上，但收尾时监听正报着断、连接留着晚点关：那条控制口和别的连接一起留着，晚到的那一步不去关它
    /// （断着的时候关，关闭到不了车机）。
    func testTeardownThatHoldsTheConnectionsAlsoHoldsAControlPortAboutToBeClosedAsANudge() async throws {
        let link = VirtualConnectivityMonitor()
        let rig = Rig(link: link)
        let session = try await connectAndShowThreeFrames(rig)
        let old = try await loseTheVideoPortAlone(rig)

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.waitNoticeJudged)
        let clock = rig.clock
        let advancing = Task.detached { clock.advance(by: .milliseconds(500)) }
        try await waitUntil("定了要关控制口，还没关", timeoutSeconds: 10) {
            order.visits(.waitNoticeJudged) == 1
        }
        link.set(.down)
        await session.teardown()
        XCTAssertEqual(rig.notes.notes(about: "easyconn.held").map { $0["n"] }, ["4"], "四条都留着")

        order.letGo(.waitNoticeJudged)
        await advancing.value
        let closed = await closedByPhone(old.ctrl, within: 0.3)
        XCTAssertFalse(closed, "留着的控制口没有被关")
        XCTAssertEqual(rig.count("easyconn.mirror.nudged"), 0)
    }

    /// 判了「只重建画面」、还没去关那两条口，监听报了断、会话收尾把连接留着了：那两条口也留着，晚到的那一步
    /// 不去关。
    func testTeardownThatHoldsTheConnectionsAlsoHoldsTheTwoAboutToBeClosedForARebuild() async throws {
        let link = VirtualConnectivityMonitor()
        let rig = Rig(link: link)
        let session = try await connectAndShowThreeFrames(rig)
        let car = rig.car
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.rebuildNoted)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("判了只重建画面，还没去关那两条口", timeoutSeconds: 10) {
            order.visits(.rebuildNoted) == 1
        }
        link.set(.down)
        await session.teardown()
        XCTAssertEqual(rig.notes.notes(about: "easyconn.held").map { $0["n"] }, ["4"], "四条都留着")

        order.letGo(.rebuildNoted)
        let controlClosed = await closedByPhone(old.ctrl, within: 0.3)
        let videoClosed = await closedByPhone(old.media, within: 0.3)
        XCTAssertFalse(controlClosed, "留着的控制口没有被关")
        XCTAssertFalse(videoClosed, "留着的视频口没有被关")
    }

    /// 判了「只重建画面」、还没去关那两条口，会话好好收尾了：那两条口由收尾关，收尾返回时已经关上。
    func testTeardownAfterARebuildWasJudgedClosesTheTwoConnectionsItself() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let car = rig.car
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.rebuildNoted)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("判了只重建画面，还没去关那两条口", timeoutSeconds: 10) {
            order.visits(.rebuildNoted) == 1
        }
        await session.teardown()
        let controlClosed = await closedByPhone(old.ctrl, within: 1)
        let videoClosed = await closedByPhone(old.media, within: 1)
        XCTAssertTrue(controlClosed, "收尾返回时控制口已经关了")
        XCTAssertTrue(videoClosed, "收尾返回时视频口已经关了")
        order.letGo(.rebuildNoted)
    }

    /// 该发心跳了、还没发出去的那一下，监听报了断、会话收尾把连接留着了：那个心跳不再发——断着的时候往留着
    /// 的连接上写，系统会把它废掉。
    func testAHeartbeatDueJustBeforeTheConnectionsAreHeldIsNotWritten() async throws {
        let link = VirtualConnectivityMonitor()
        let rig = Rig(heartbeat: .seconds(2), link: link)
        let session = try await rig.connect()
        let car = rig.car
        rig.advance(toMillis: 2000)
        try await waitUntil("第一个心跳到了车机", timeoutSeconds: 10) { car.heartbeats == 1 }
        // 车机的应答到了、手机这头评完了：之后到下一个心跳之前没有别的事。
        try await Task.sleep(nanoseconds: 100_000_000)

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.livenessJudged)
        let clock = rig.clock
        let advancing = Task.detached { clock.advance(by: .seconds(2)) }
        try await waitUntil("第二个心跳定了要发，还没发", timeoutSeconds: 10) {
            order.visits(.livenessJudged) == 1
        }
        link.set(.down)
        await session.teardown()
        XCTAssertEqual(rig.count("easyconn.held"), 1, "前提：连接留着了")

        order.letGo(.livenessJudged)
        await advancing.value
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(car.heartbeats, 1, "留着的连接上不写心跳")
    }

    /// 握手里没要「只重建画面」的会话、或者把这个做法关掉的宿：视频口单独断了只是等，不去关控制口。
    func testWithoutMirrorRebuildOrWithNudgingOffTheControlPortIsLeftAlone() async throws {
        for rig in [Rig(rebuildLimit: nil), Rig(nudges: false)] {
            let session = try await connectAndShowThreeFrames(rig)
            let car = rig.car
            let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
            await old.media.transport.close()
            try await waitUntil("手机发现视频口断了", timeoutSeconds: 10) {
                rig.count("easyconn.mirror.closed") == 1
            }
            rig.advance(toMillis: 1000)
            try await car.controlBeat()
            rig.advance(toMillis: 2000)
            try await car.controlBeat()
            XCTAssertEqual(rig.count("easyconn.mirror.nudged"), 0)
            await session.teardown()
        }
    }

    /// 已经在等的时候又一条口读到头：记一笔 `easyconn.mirror.closed.later`，带是哪条口——诊断里看得出两条口
    /// 谁先断、谁后断，用例也拿它等「两条的断开都处理完了」。一段等待里最多记两笔：车机这期间反复连上
    /// 又断开，不会把诊断记录刷满；画面接上之后重新数。
    func testAConnectionEndingWhileAlreadyWaitingIsNotedAtMostTwicePerWait() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let (failure, car, notes) = (Failure(session), rig.car, rig.notes)
        let ends = GapCount()
        defer { ends.remove() }
        let later: @Sendable () -> [String?] = {
            notes.notes(about: "easyconn.mirror.closed.later").map { $0["channel"] }
        }

        // 车机照平常的次序关：先视频口、后控制口。
        let old = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        await old.media.transport.close()
        try await waitUntil("手机发现视频口被关了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 1 }
        XCTAssertEqual(notes.notes(about: "easyconn.mirror.closed").first?["channel"], "video")
        await old.ctrl.transport.close()
        try await waitUntil("控制口的断开也记了一笔", timeoutSeconds: 10) { later() == ["control"] }

        // 还在等：车机连上一条控制口又断开，三次。只再记一笔。
        for round in 1...3 {
            let replaced = await car.replaceControl()
            XCTAssertTrue(replaced)
            await car.ctrl?.transport.close()
            try await waitUntil("第 \(round) 次连上又断开，手机读到了", timeoutSeconds: 10) {
                ends.visits(.channelEndJudged) >= 2 + round
            }
        }
        try await waitUntil("多记了一笔", timeoutSeconds: 10) { later().count >= 2 }
        XCTAssertFalse(failure.happened)

        // 车机把两条口连回来：画面接上。下一段等待重新数——这一次控制口先断。
        let opened = await car.openMirror()
        XCTAssertTrue(opened)
        try await waitUntil("画面接上了", timeoutSeconds: 10) { rig.count("easyconn.mirror.reopened") == 1 }
        let again = (ctrl: try XCTUnwrap(car.ctrl), media: try XCTUnwrap(car.media))
        await again.ctrl.transport.close()
        try await waitUntil("手机发现控制口被关了", timeoutSeconds: 10) { rig.count("easyconn.mirror.closed") == 2 }
        await again.media.transport.close()
        try await waitUntil("视频口的断开记了一笔", timeoutSeconds: 10) { later().last == "video" }
        XCTAssertEqual(later(), ["control", "control", "video"], "上一段等待里连上又断开三次，只多记了一笔")
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    // MARK: - 撑开空当

    /// 上面几条场景，在固定的几个种子下把会话里的空当随机撑开（`Interleaving`）再各跑一遍：先后被撑开了，
    /// 该成立的照样成立。此处为默认套件内的少量固定种子回归；多轮长连跑由 `Tools/ci/stretch-gaps.sh` 执行。
    func testTheRebuildScenariosHoldWithTheGapsStretched() async {
        let visited = await runUnderSeededGaps([
            ("卡住的视频口只重建画面", testAStalledVideoPortIsRebuiltWithoutTouchingTheBusinessChannels),
            ("重建之后不久又卡住，整条重连", testASecondStallSoonAfterARebuildReconnectsTheWholeSession),
            ("重建之后很久又卡住，再重建一次", testAStallLongAfterARebuildIsRebuiltAgain),
            ("三秒没连回来，整条重连", testIfTheCarDoesNotComeBackWithinThreeSecondsTheWholeSessionIsReconnected),
        ])
        XCTAssertEqual(SeededGapRuns.rebuilding.subtracting(visited), [], "这几条场景该走到的空当，有没走到的")
    }

    // MARK: - 不归这条路管的

    /// 卡住的是业务口第一条（画面的两条口照常）：那不是重建画面治得了的，整条重连。
    func testAStalledBusinessChannelStillReconnectsTheWholeSession() async throws {
        let rig = Rig()
        let session = try await connectAndShowThreeFrames(rig)
        let failure = Failure(session)
        // 第 3、6 秒业务口有心跳，之后没有了；控制口的心跳、视频口的拉帧照常。
        try await rig.run(to: 6, session: session, pulls: true)
        try await rig.run(to: 11, session: session, businessBeats: false, pulls: true)
        // 第 11.4 秒业务口第一条静默满 5.4 秒，别的通道 0.4 秒前有包：起嫌疑；过了 0.25 秒的复查，第 11.7 秒别的
        // 通道的新包到了就判。（等到第 12 秒就满 6 秒的绝对时限了，那是另一条规则。）
        rig.advance(toMillis: 11_400)
        rig.advance(toMillis: 11_650)
        rig.advance(toMillis: 11_700)
        await rig.car.sendControlBeat()
        try await waitUntil("业务口卡住：整条重连", timeoutSeconds: 10) { failure.happened }
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-stalled")
        XCTAssertEqual(verdict["silentMillis"], "5700")
        XCTAssertEqual(verdict["channel"], "c2p")
        XCTAssertEqual(verdict["action"], "reconnect")
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild"), 0)
        await session.teardown()
    }

    /// 配置里关掉「只重建画面」：视频口卡住照旧整条重连。
    func testWithRebuildingTurnedOffAStalledVideoPortReconnectsTheWholeSession() async throws {
        let rig = Rig(rebuildLimit: nil)
        let session = try await connectAndShowThreeFrames(rig)
        let failure = Failure(session)
        try await stallTheVideoPort(rig, session)
        try await waitUntil("视频口卡住：整条重连", timeoutSeconds: 10) { failure.happened }
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["channel"], "video")
        XCTAssertEqual(verdict["action"], "reconnect")
        XCTAssertEqual(rig.count("easyconn.mirror.rebuild"), 0)
        await session.teardown()
    }
}
