import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 司机在车机上切到别的界面再切回来，从编排器这一层看：不重连、不算失败、不发邀请（车机应用不被拉回
/// 前台）、声音照送，只往上报「车机在别的界面 / 回来了」；回来时源被要一个关键帧，要的尺寸变了就让源
/// 按新尺寸重来。业务口真断了才重连。
///
/// 真的亿连宿对虚拟车机：车机照真车的规矩（任一条被手机关了就拆整条、会话连着时邀请只应答不执行、
/// 每 3 秒一个心跳、首帧校验），从它自己的地址连过来；手机这头判活照产品默认（6 秒）。时间走虚拟时钟。
final class SessionCoordinatorPresenceTests: XCTestCase {
    /// 逐帧可控的源：记着自己该按什么尺寸出、被要过几次关键帧、被要求换过哪些格式。
    private final class ManualSource: ProjectionSource, @unchecked Sendable {
        let id = SourceID("manual.presence")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: 60, providesAudio: true)
        private let lock = NSLock()
        private var continuation: AsyncStream<MediaFrame>.Continuation?
        private var current: NegotiatedFormat?
        private var asked: [String] = []
        private var keyframeRequests = 0
        private var stops = 0

        var isStarted: Bool { lock.withLock { continuation != nil } }
        var reformats: [String] { lock.withLock { asked } }
        var keyframeRequestCount: Int { lock.withLock { keyframeRequests } }
        var stopCount: Int { lock.withLock { stops } }

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            AsyncStream { made in
                lock.withLock {
                    continuation = made
                    current = prefer
                }
            }
        }

        /// 先把新格式的关键帧交出去，再记「按它重来过了」：用例是看到这一笔才接着出自己的帧的，倒过来的话
        /// 这里的关键帧会落在用例那几帧的后面（机器忙时，记了、还没交的那一下被别的线程插进来）。
        func reformat(to format: NegotiatedFormat) async -> Bool {
            lock.withLock { current = format }
            emitKeyframe()
            lock.withLock { asked.append("\(format.width)×\(format.height)") }
            return true
        }

        func emitKeyframe() {
            let (made, format) = lock.withLock { (continuation, current) }
            guard let format else { return }
            let frame = VideoFrame(
                codec: .h264,
                annexB: SyntheticH264.keyframe(displayWidth: format.width, displayHeight: format.height),
                ptsNanos: 0, keyframe: true)
            made?.yield(.video(frame))
        }

        func emitDelta() {
            let frame = VideoFrame(
                codec: .h264, annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x01]), ptsNanos: 0, keyframe: false)
            _ = lock.withLock { continuation }?.yield(.video(frame))
        }

        func emitSound(_ index: UInt8) {
            let frame = AudioFrame(
                encoding: .pcm, payload: Data([index, 0, 0, 0]), ptsNanos: 0, sampleRate: 48000, channels: 2)
            _ = lock.withLock { continuation }?.yield(.audio(frame))
        }

        func inject(_ event: InputEvent) async {
            if case .keyframeRequest = event { lock.withLock { keyframeRequests += 1 } }
        }

        func stop() async { lock.withLock { stops += 1 } }
    }

    /// 编排器报上来的东西。
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var presences: [SinkPresence] = []
        private var formats: [String] = []

        func note(_ event: SessionEvent) {
            lock.withLock {
                switch event {
                case .streaming: events.append("出帧")
                case .interrupted: events.append("中断")
                case .connected: events.append("连上")
                default: break
                }
            }
        }

        func note(_ presence: SinkPresence) { lock.withLock { presences.append(presence) } }
        func note(_ format: NegotiatedFormat) {
            lock.withLock { formats.append("\(format.width)×\(format.height)") }
        }

        func count(_ event: String) -> Int { lock.withLock { events.filter { $0 == event }.count } }
        var presence: [SinkPresence] { lock.withLock { presences } }
        var formatChanges: [String] { lock.withLock { formats } }
    }

    /// 夹在编排器和亿连宿中间，只做一件事：把连出来的那条会话记下来。`Rig.pass` 拨钟之前要问它
    /// 「视频口此刻是不是轮到车机来拉」。
    private final class SessionTap: ProjectionSink, @unchecked Sendable {
        private let inner: EasyConnReverseSink
        private let lock = NSLock()
        private var latest: EasyConnReverseSession?

        init(_ inner: EasyConnReverseSink) { self.inner = inner }

        var id: SinkID { inner.id }
        var capabilities: SinkCapabilities { inner.capabilities }
        var wantsGoodbyeBeforeLinkLoss: Bool { inner.wantsGoodbyeBeforeLinkLoss }
        func castBegins() { inner.castBegins() }
        func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }
        func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
            inner.peerEvents(env: env)
        }

        func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
            let session = try await inner.connect(to: peer, env: env)
            lock.withLock { latest = session as? EasyConnReverseSession }
            return session
        }

        var isWaitingForTheCarsPull: Bool { lock.withLock { latest }?.isWaitingForTheCarsPull ?? false }
    }

    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        let notes = RecordingNotes()
        // 手机不在业务口第二条上发心跳。这里拨钟只等车机自己的心跳被应答；手机发的心跳、车机的应答要是
        // 还在路上而钟已经拨过去十几秒，会话会把它当成「心跳十几秒没应答」判掉。带着那种心跳的切走 /
        // 回来在 `EasyConnBackgroundTests` 里验（那里每一步都等应答落定），这里看的是编排器。
        // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
        let sink = SessionTap(
            EasyConnReverseSink(audioCushion: nil, liveness: EasyConnLiveness(p2cHeartbeatInterval: nil)))
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))
        let source = ManualSource()
        let coordinator = SessionCoordinator()
        let log = Log()

        init() {
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval)
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            car.start(
                env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric.host("car")))
        }

        /// 会话掉了之后等它自己重连上、重新出帧。这一段要过的钟：重连前的退避（编排器默认的 200 毫秒），有时还有
        /// 邀请隔一会儿重发的那一只（车机发现断开后要过 100 毫秒才空下来，赶在那之前到的邀请它只应答、不执行，
        /// 靠重发的那一个接上）——挂上一只、正好拨过一只，重连上了就停。
        ///
        /// 分两段拨。头一段最多只过退避那一只，过完等车机读到「上一条会话的连接关了」（`c2pEnded`：它收尾前等的
        /// 那 100 毫秒这时已经挂在钟上）；车机自己断的会话它当场就读到了，这一段一只都不用过。会话是手机这头判掉
        /// 的时候，旧连接要到退避过完、发新邀请的那一下才关（`easyconn.held.closed by=invite`），车机读到它是
        /// 真时间里稍后的事——不等这一下就接着拨的话，几次邀请重发都赶在车机读到之前拨完（它只应答、不执行），
        /// 拨钟的份数用完，它收尾的那只钟和下一次重发再没人拨，干等到超时。车机晚 10 毫秒读到就够（垫慢扫把业务口
        /// 垫晚撞出来的；机器忙、车机那个任务晚轮到也一样）。
        /// - Parameter mark: 让会话掉线的那一步之前钟上的记号。
        func reconnected(since mark: Int, file: StaticString = #filePath, line: UInt = #line) async {
            let (log, car) = (log, car)
            let backoff = TimeSpan.milliseconds(200)
            let retry = EasyConnReverseSink.defaultInviteRetryInterval ?? .milliseconds(500)
            let noticed = await clock.passing([backoff], since: mark, upTo: 1, withinSeconds: 10) {
                await car.mirror.c2pEnded
            }
            XCTAssertTrue(
                noticed.reached, "车机读到上一条会话的连接关了（拨过 \(noticed.passed)）", file: file, line: line)
            let outcome = await clock.passing([backoff, retry], since: mark, upTo: 6, withinSeconds: 10) {
                log.count("出帧") == 2
            }
            XCTAssertTrue(
                outcome.reached, "自动重连上，重新出帧（拨过 \(noticed.passed + outcome.passed)）", file: file,
                line: line)
        }

        func cast() -> Task<Void, any Error> {
            let (coordinator, source, sink, peer, env, log) = (coordinator, source, sink, peer, env, log)
            return Task {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env,
                    onEvent: { log.note($0) }, onFormatChange: { log.note($0) }, onPresence: { log.note($0) })
            }
        }

        /// 投屏并等第一个关键帧到车机、车机放行了它（画出来了）。
        ///
        /// 只等「到了」（时间线上有它）不够：假车机是先把这一帧记进时间线、再拿它过首帧校验的。校验那一下
        /// 要是被拖到用例让车机换了尺寸回来之后（机器忙时撞得到），它拿新的应答尺寸去核这个旧尺寸的关键帧，
        /// 拒掉——时间线上看不出来，只有 `rejectedFrames` 多一。
        func castAndShowTheFirstFrame() async throws -> Task<Void, any Error> {
            let casting = cast()
            try await streaming(1, "开始出帧")
            source.emitKeyframe()
            _ = try await timeline(2, "第一个关键帧到了车机")
            let car = self.car
            try await waitUntil("车机放行了第一个关键帧", timeoutSeconds: 10) {
                await car.recorder.videoCount() >= 1
            }
            return casting
        }

        func streaming(_ count: Int, _ what: String) async throws {
            let (log, source) = (log, source)
            try await waitUntil(what, timeoutSeconds: 10) { log.count("出帧") == count && source.isStarted }
        }

        /// 等车机的视频时间线走到这么多条，返回当时的全部。等不到时把已有的打出来。
        func timeline(_ count: Int, _ what: String) async throws -> [String] {
            let car = self.car
            do {
                try await waitUntil(what, timeoutSeconds: 10) {
                    await car.mirror.videoTimeline.count >= count
                }
            } catch {
                let seen = await car.mirror.videoTimeline
                XCTFail("\(what)：等 \(count) 条，车机的视频时间线停在 \(seen)")
                throw error
            }
            return await car.mirror.videoTimeline
        }

        /// 等车机的视频时间线上最新的一条是不带参数集的画面帧。等不到时把已有的打出来。
        func theLatestAtTheCarIsADelta(_ what: String) async throws {
            let car = self.car
            do {
                try await waitUntil(what, timeoutSeconds: 10) { await car.mirror.videoTimeline.last == "帧" }
            } catch {
                let seen = await car.mirror.videoTimeline
                XCTFail("\(what)：车机的视频时间线停在 \(seen)")
                throw error
            }
        }

        /// 过这么多秒：一步一步地拨钟，每拨一下等到点的心跳都被手机应答了、视频口上车机的下一次拉帧
        /// 也到了手机，再拨下一下。
        func pass(seconds: Int) async throws {
            let (car, sink, notes) = (self.car, self.sink, self.notes)
            var left = seconds
            while left > 0 {
                // 一步 1 秒。画面在显示时视频口也在被判活，而车机的拉帧是按真实时间来的（手机没帧时压
                // 80 毫秒才回空帧）：一步拨得太大、步间真实时间又只有零点几毫秒的话，视频口在虚拟时钟上
                // 会显得「好几秒没动静」。
                //
                // 只等心跳不够：手机回了空帧之后轮到车机再来拉，它的请求其实马上就到，可这一会儿里钟要是
                // 被连拨 6 下，视频口就是「6 秒没动静」，手机把画面的口重建一遍，这台车机随即拆了整条会话
                // （挤着跑时红过：正好拆在心跳到点的那一拍，那一拍再没人应答，等到超时）。所以每一步还等
                // 「不是轮到车机来拉」。
                let step = min(left, 1)
                clock.advance(by: .seconds(Int64(step)))
                left -= step
                do {
                    try await waitUntil("到点的心跳都被应答了，视频口上车机的拉帧也到了", timeoutSeconds: 10) {
                        await car.mirror.heartbeatsAnswered >= car.heartbeatsDue
                            && !sink.isWaitingForTheCarsPull
                    }
                } catch {
                    let answered = await car.mirror.heartbeatsAnswered
                    let verdicts = notes.notes(about: "easyconn.liveness").map {
                        "\($0["rule"] ?? "?") \($0["channel"] ?? "-") \($0["action"] ?? "-")"
                    }
                    XCTFail(
                        "拨到 \(clock.now().nanos / 1_000_000) 毫秒：车机的心跳应答了 \(answered) / \(car.heartbeatsDue)；"
                            + "视频口轮到车机拉 \(sink.isWaitingForTheCarsPull)；判活记过 \(verdicts)；"
                            + "最后几笔 \(notes.topics.suffix(8))")
                    throw error
                }
            }
        }

        /// 车机切到别的界面，等「已到后台」报到上层。
        func carLeaves() async throws {
            let (notes, log) = (self.notes, self.log)
            let (ended, away) = (notes.easyConnMirrorEndsNoted, log.presence.filter { $0 == .away }.count)
            let closed = await car.goToBackground()
            // 关掉的两条口手机都处理完了才往下（见 `RecordingNotes.easyConnMirrorEndsNoted`）。
            try await waitUntil("手机开始等车机的说法", timeoutSeconds: 10) {
                notes.easyConnMirrorEndsNoted >= ended + closed
            }
            clock.advance(by: VirtualEasyConnCar.measuredBackgroundAnnounceDelay)
            try await waitUntil("上层知道车机在别的界面了", timeoutSeconds: 10) {
                log.presence.filter { $0 == .away }.count == away + 1 && log.presence.last == .away
            }
        }

        func stop(_ casting: Task<Void, any Error>) async throws {
            casting.cancel()
            _ = try await withTimeout("停止投屏", seconds: 10) { await casting.result }
        }
    }

    /// 车机在别的界面停 10 分钟再回来：一次都不重连、不算中断、不发邀请（车机应用没有被拉回前台），
    /// 声音这期间一直送到；源照常出的画面一帧都不发给车机。回来之后上层被告知，源被要一个关键帧，
    /// 车机先拿到补发的上一个关键帧，再是新的关键帧，首帧校验一帧不拒。
    func testTenMinutesOnAnotherScreenThenBackWithoutAReconnect() async throws {
        let rig = Rig()
        let casting = try await rig.castAndShowTheFirstFrame()
        rig.source.emitSound(0)

        try await rig.carLeaves()
        let car = rig.car
        for minute in 1...10 {
            // 源照常出画面和声音。
            rig.source.emitDelta()
            rig.source.emitKeyframe()
            rig.source.emitSound(UInt8(minute))
            try await rig.pass(seconds: 60)
            try await waitUntil("第 \(minute) 分钟的声音送到了车机", timeoutSeconds: 10) {
                await car.recorder.audioCount() == minute + 1
            }
        }
        XCTAssertEqual(rig.log.presence, [.away])
        XCTAssertEqual(rig.log.count("中断"), 0, "不算中断")
        XCTAssertEqual(rig.log.count("连上"), 1, "没有重连")
        let away = await car.mirror.videoTimeline
        XCTAssertEqual(away, ["应答 1904×672", "关键帧 1904×672"], "这 10 分钟里没有画面发给车机")
        let requestsBefore = rig.source.keyframeRequestCount

        await car.returnToForeground()
        let (log, source) = (rig.log, rig.source)
        try await waitUntil("上层知道车机回来了", timeoutSeconds: 10) { log.presence == [.away, .presenting] }
        try await waitUntil("向源要了关键帧", timeoutSeconds: 10) {
            source.keyframeRequestCount > requestsBefore
        }
        rig.source.emitDelta()
        rig.source.emitKeyframe()
        rig.source.emitDelta()
        let timeline = try await rig.timeline(6, "回来之后的画面到了车机")
        XCTAssertEqual(
            Array(timeline.dropFirst(2)), ["应答 1904×672", "关键帧 1904×672", "关键帧 1904×672", "帧"],
            "先是补发的上一个关键帧，再是新的关键帧和它后面的帧；关键帧之前的增量帧没有发")
        let (rejected, invites, hijacks, unsolicited) = await (
            car.mirror.rejectedFrames, car.mirror.invitesAnswered, car.mirror.foregroundHijacks,
            car.mirror.unsolicitedC2P
        )
        XCTAssertEqual(rejected, 0, "首帧校验一帧不拒")
        XCTAssertEqual(invites, 1, "全程只发过开头那一次邀请")
        XCTAssertEqual(hijacks, 0, "车机应用没有被拉回前台")
        XCTAssertEqual(unsolicited, [])
        XCTAssertEqual(rig.log.count("中断"), 0)
        XCTAssertEqual(rig.log.count("出帧"), 1, "同一条会话")
        XCTAssertEqual(rig.source.reformats, [], "尺寸没变，不动源的格式")
        XCTAssertEqual(rig.source.stopCount, 0)
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.foreground").first?["awayMillis"], "600000", "记下在别的界面待了多久")
        try await rig.stop(casting)
    }

    /// 回来时车机要的尺寸变了（司机顺手换了一档布局）：编排器让源按新尺寸重来、把新格式报给上层，
    /// 车机收到的第一帧新画面是新尺寸的关键帧。没有重连。
    func testComingBackAtAnotherSizeReformatsTheSource() async throws {
        let rig = Rig()
        let casting = try await rig.castAndShowTheFirstFrame()
        try await rig.carLeaves()
        try await rig.pass(seconds: 20)

        rig.car.setRequestedSize(width: 1280, height: 720)
        let requestsBefore = rig.source.keyframeRequestCount
        await rig.car.returnToForeground()
        let (log, source) = (rig.log, rig.source)
        try await waitUntil("源被要求按新尺寸重来", timeoutSeconds: 10) { source.reformats == ["1280×720"] }
        try await waitUntil("新格式报给了上层", timeoutSeconds: 10) { log.formatChanges == ["1280×720"] }
        try await waitUntil("上层知道车机回来了", timeoutSeconds: 10) { log.presence == [.away, .presenting] }
        // 源换格式时出的那个关键帧可能早于车机把视频口连回来（那时还不能发，宿把它丢了）：
        // 视频口接上之后宿向源再要一个，源照办。
        try await waitUntil("视频口接上之后向源要了关键帧", timeoutSeconds: 10) {
            source.keyframeRequestCount > requestsBefore
        }
        rig.source.emitKeyframe()
        rig.source.emitDelta()
        let car = rig.car
        try await rig.theLatestAtTheCarIsADelta("新尺寸的画面到了车机")
        let timeline = await car.mirror.videoTimeline
        XCTAssertEqual(
            Array(timeline.prefix(4)), ["应答 1904×672", "关键帧 1904×672", "应答 1280×720", "关键帧 1280×720"],
            "旧尺寸的关键帧不补发；新尺寸的关键帧打头")
        // 换格式时出的那个关键帧赶上了就有两个，没赶上就一个；后面是增量帧。
        XCTAssertTrue(
            [["关键帧 1280×720", "帧"], ["关键帧 1280×720", "关键帧 1280×720", "帧"]].contains(
                Array(timeline.dropFirst(3))),
            "回来之后车机收到的：\(timeline.dropFirst(3))")
        let (rejected, invites, hijacks) = await (
            rig.car.mirror.rejectedFrames, rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks
        )
        XCTAssertEqual(rejected, 0)
        XCTAssertEqual(invites, 1)
        XCTAssertEqual(hijacks, 0)
        XCTAssertEqual(rig.log.count("中断"), 0)
        try await rig.stop(casting)
    }

    /// 来电时车机把投屏应用挪到另一块屏、挂断后挪回来：连着两次「走了又回来」，
    /// 第一次回来要的是另一个尺寸，第二次回来又是原来的尺寸。每次回来源都按车机这次要的尺寸重来，
    /// 车机收到的第一帧新画面是对得上的关键帧；声音从头到尾一包不少，没有重连、没有邀请。
    func testAwayThenBackAtAnotherSizeThenAwayAgainAndBackAtTheOriginalSize() async throws {
        let rig = Rig()
        let casting = try await rig.castAndShowTheFirstFrame()
        let (car, source, log) = (rig.car, rig.source, rig.log)
        var sounds: UInt8 = 0
        /// 源出一包声音，并等它送到车机。
        func soundArrives(_ when: String) async throws {
            sounds += 1
            let expected = Int(sounds)
            source.emitSound(sounds)
            try await waitUntil("\(when)的声音送到了车机", timeoutSeconds: 10) {
                await car.recorder.audioCount() == expected
            }
        }
        /// 车机按给定的屏区回来，等源换好格式、视频口接上；然后源照着要求出关键帧和一个增量帧。
        func carReturns(askingFor area: (Int, Int), stream: String, round: Int) async throws {
            let requestsBefore = source.keyframeRequestCount
            car.setRequestedSize(width: area.0, height: area.1)
            await car.returnToForeground()
            try await waitUntil("第 \(round) 次回来：源按 \(stream) 重来", timeoutSeconds: 10) {
                source.reformats.count == round && source.reformats.last == stream
            }
            // 编排器是在源换完之后才往上报新格式的：最后要核「两次都报了」，这里等到这一次的报上来再往下。
            try await waitUntil("第 \(round) 次回来：新格式报给了上层", timeoutSeconds: 10) {
                log.formatChanges.count == round && log.formatChanges.last == stream
            }
            try await waitUntil("第 \(round) 次回来：上层知道车机回来了", timeoutSeconds: 10) {
                log.presence.count == round * 2 && log.presence.last == .presenting
            }
            try await waitUntil("第 \(round) 次回来：视频口接上之后向源要了关键帧", timeoutSeconds: 10) {
                source.keyframeRequestCount > requestsBefore
            }
            source.emitKeyframe()
            source.emitDelta()
            try await rig.theLatestAtTheCarIsADelta("第 \(round) 次回来：新画面到了车机")
        }

        try await soundArrives("切走之前")
        try await rig.carLeaves()
        try await soundArrives("第一次在别的界面时")
        try await rig.pass(seconds: 4)
        try await carReturns(askingFor: (1280, 720), stream: "1280×720", round: 1)
        try await soundArrives("第一次回来之后")

        try await rig.carLeaves()
        try await soundArrives("第二次在别的界面时")
        try await rig.pass(seconds: 4)
        try await carReturns(askingFor: (1908, 672), stream: "1904×672", round: 2)
        try await soundArrives("第二次回来之后")

        // 车机这头按先后看到的：每次应答之后只有那个尺寸的关键帧（一个或两个，见上一条用例）和增量帧。
        let timeline = await car.mirror.videoTimeline
        var perReply: [[String]] = []
        for entry in timeline {
            if entry.hasPrefix("应答") {
                perReply.append([entry])
            } else {
                perReply[perReply.count - 1].append(entry)
            }
        }
        XCTAssertEqual(perReply.map { $0[0] }, ["应答 1904×672", "应答 1280×720", "应答 1904×672"])
        XCTAssertEqual(perReply[0], ["应答 1904×672", "关键帧 1904×672"])
        XCTAssertEqual(Set(perReply[1].dropFirst()), ["关键帧 1280×720", "帧"], "第一次回来只有新尺寸的画面")
        XCTAssertEqual(Set(perReply[2].dropFirst()), ["关键帧 1904×672", "帧"], "第二次回来只有原尺寸的画面")
        XCTAssertEqual(rig.log.presence, [.away, .presenting, .away, .presenting])
        XCTAssertEqual(rig.log.formatChanges, ["1280×720", "1904×672"])
        let (rejected, invites, hijacks, starts) = await (
            car.mirror.rejectedFrames, car.mirror.invitesAnswered, car.mirror.foregroundHijacks,
            car.mirror.audioStarts
        )
        XCTAssertEqual(rejected, 0, "首帧校验一帧不拒")
        XCTAssertEqual(invites, 1)
        XCTAssertEqual(hijacks, 0)
        XCTAssertEqual(starts, 1, "声音只声明过一次：全程没有断过")
        XCTAssertEqual(rig.log.count("中断"), 0)
        XCTAssertEqual(rig.log.count("连上"), 1)
        try await rig.stop(casting)
    }

    /// 车机在别的界面期间业务口真断了（车机应用被杀）：这才是掉线，编排器照常重连。重连的邀请会把
    /// 车机应用拉回前台一次——这一次是接受的。重连上之后上层看到的是「在显示」。
    func testTheBusinessChannelDroppingWhileAwayReconnectsAndPullsTheCarBackOnce() async throws {
        let rig = Rig()
        let casting = try await rig.castAndShowTheFirstFrame()
        try await rig.carLeaves()
        try await rig.pass(seconds: 20)

        let log = rig.log
        let dropped = rig.clock.scheduledCount
        await rig.car.dropSession()
        try await waitUntil("编排器发现掉线", timeoutSeconds: 10) { log.count("中断") == 1 }
        XCTAssertEqual(rig.log.presence, [.away, .presenting], "这条会话没了：不再是「车机在别的界面」")
        await rig.reconnected(since: dropped)
        rig.source.emitKeyframe()
        let timeline = try await rig.timeline(4, "重连后的画面到了车机")
        XCTAssertEqual(timeline.last, "关键帧 1904×672")
        let (invites, hijacks) = await (rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks)
        XCTAssertEqual(hijacks, 1, "只有重连的那一次邀请把车机应用拉回了前台")
        XCTAssertGreaterThanOrEqual(invites, 2)
        XCTAssertEqual(rig.log.presence, [.away, .presenting])
        try await rig.stop(casting)
    }

    /// 车机关了画面那两条口，什么都不说、也不连回来：编排器这 10 秒里不重连、不算中断（上层 1.5 秒后
    /// 被告知「正在恢复画面」）；满 10 秒会话判失败，编排器照常重连，状态拨回「在显示」。
    func testPortsClosingWithoutAWordIsADropOnlyAfterTenSeconds() async throws {
        let rig = Rig()
        let casting = try await rig.castAndShowTheFirstFrame()
        let notes = rig.notes
        let closed = await rig.car.goToBackground(announceAfter: nil)
        try await waitUntil("手机开始等车机把画面连回来", timeoutSeconds: 10) {
            notes.notes(about: "easyconn.mirror.closed").count == 1 && notes.easyConnMirrorEndsNoted >= closed
        }
        try await rig.pass(seconds: 9)
        rig.clock.advance(by: .milliseconds(999))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.log.count("中断"), 0, "差 1 毫秒到 10 秒：不判")
        XCTAssertEqual(rig.log.presence, [.recovering], "上层被告知过正在恢复画面")
        let log = rig.log
        let dropped = rig.clock.scheduledCount
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("满 10 秒：按掉线处理", timeoutSeconds: 10) { log.count("中断") == 1 }
        await rig.reconnected(since: dropped)
        XCTAssertEqual(rig.log.presence, [.recovering, .presenting], "上层没被告知过「车机在别的界面」")
        try await rig.stop(casting)
    }

    /// 车机不声不响地把画面重建一遍（来电挪屏；2 秒后才连回来）：编排器不重连、不算中断、不发邀请，
    /// 源被要一个关键帧，声音不断；上层看到的是「正在恢复画面」然后回到「在显示」。
    func testTheCarRebuildingItsMirrorWithoutAWordIsNotAnInterruption() async throws {
        let rig = Rig()
        let casting = try await rig.castAndShowTheFirstFrame()
        let (car, source, log, notes) = (rig.car, rig.source, rig.log, rig.notes)
        source.emitSound(1)
        let closed = await car.goToBackground(announceAfter: nil)
        try await waitUntil("手机开始等车机把画面连回来", timeoutSeconds: 10) {
            notes.notes(about: "easyconn.mirror.closed").count == 1 && notes.easyConnMirrorEndsNoted >= closed
        }
        rig.clock.advance(by: .seconds(2))
        try await waitUntil("上层被告知正在恢复画面", timeoutSeconds: 10) { log.presence == [.recovering] }
        source.emitSound(2)
        let requestsBefore = source.keyframeRequestCount
        await car.reopenMirror()
        try await waitUntil("连上了：回到「在显示」", timeoutSeconds: 10) {
            log.presence == [.recovering, .presenting]
        }
        try await waitUntil("向源要了关键帧", timeoutSeconds: 10) { source.keyframeRequestCount > requestsBefore }
        source.emitKeyframe()
        source.emitDelta()
        source.emitSound(3)
        try await waitUntil("新画面和声音都到了车机", timeoutSeconds: 10) {
            let (timeline, sounds) = await (car.mirror.videoTimeline, car.recorder.audioCount())
            return timeline.last == "帧" && sounds == 3
        }
        try await rig.pass(seconds: 12)
        let (invites, hijacks, starts, rejected) = await (
            car.mirror.invitesAnswered, car.mirror.foregroundHijacks, car.mirror.audioStarts,
            car.mirror.rejectedFrames
        )
        XCTAssertEqual(invites, 1)
        XCTAssertEqual(hijacks, 0)
        XCTAssertEqual(starts, 1, "声音没有断过")
        XCTAssertEqual(rejected, 0)
        XCTAssertEqual(rig.log.count("中断"), 0)
        XCTAssertEqual(rig.log.count("连上"), 1)
        try await rig.stop(casting)
    }

    /// 车机在别的界面时用户点了停止：投屏照常结束，源停掉；之后不再有回报。
    func testStoppingTheCastWhileTheCarIsOnAnotherScreen() async throws {
        let rig = Rig()
        let casting = try await rig.castAndShowTheFirstFrame()
        try await rig.carLeaves()
        try await rig.pass(seconds: 5)

        try await rig.stop(casting)
        XCTAssertEqual(rig.source.stopCount, 1)
        XCTAssertEqual(rig.log.count("中断"), 0)
        let seen = rig.log.presence
        XCTAssertEqual(seen, [.away, .presenting], "这次投屏结束时状态拨回「在显示」，不把「在别的界面」留给下一次")
        let car = rig.car
        try await waitUntil("车机看到会话被手机关了", timeoutSeconds: 10) { await car.mirror.c2pEnded }
        let hijacks = await car.mirror.foregroundHijacks
        XCTAssertEqual(hijacks, 0)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.log.presence, seen, "投屏结束之后不再有回报")
    }
}
