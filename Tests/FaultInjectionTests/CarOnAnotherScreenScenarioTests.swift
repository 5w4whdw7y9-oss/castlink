import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 司机在车机上切到别的界面再切回来，走完整的一条路：真控制器 → 编排器 → 真的亿连宿（产品默认参数）→
/// 故障注入层 → 虚拟车机。车机照真车的规矩：两种心跳、10 秒的时限、首帧校验都开着；任一条连接被手机关了就拆
/// 整条会话；会话还连着时邀请只应答不执行；应用在后台时来了邀请会被拉回前台（记在 `mirror.foregroundHijacks`，
/// 司机会看到自己被踢回投屏页面）。
///
/// 会话这一层、编排器这一层各自的用例在 `EasyConnBackgroundTests`、`SessionCoordinatorPresenceTests`。这里看叠在
/// 一起的情形：内容源一直在出画面和声音，一次投屏里来回切好几趟，切回来时车机要的尺寸变了，车机不声不响地把
/// 画面的口重建一遍，车机在断网期间切走（它的通知各等各的重传），车机在别的界面时网络断了几秒，用户在这期间
/// 停止再投。时间走虚拟时钟，每步 50 毫秒，每步内容源出一帧画面、一包声音；每一步都等这一步该到车机的东西
/// 确实到了再走下一步。
final class CarOnAnotherScreenScenarioTests: XCTestCase {
    override func setUp() {
        super.setUp()
        QuietPoint.shared.install()
    }

    override func tearDown() {
        QuietPoint.shared.remove()
        super.tearDown()
    }

    private static let stepNanos: Int64 = 50_000_000

    /// 这一步之后车机那头该看到什么。
    private enum Arrives {
        /// 车机在投屏页面：这一步出的画面和声音都到。
        case pictureAndSound
        /// 车机在别的界面：声音到，画面不发。
        case soundOnly
        /// 说不准（断网中、手机在重连）：只等各方不再动。
        case whatever
        /// 内容源这一步什么都不出（来电话、喊语音助手的那几秒）：等到点的心跳都被应答、车机接着来要画面的
        /// 那一次到了手机。
        case nothing
    }

    private final class Rig: @unchecked Sendable {
        let clock = VirtualClock()
        let faults: FaultInjectingFabric
        let car: VirtualEasyConnCar
        let source = ScriptedSource(audio: true)
        // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
        let sink = EasyConnReverseSink(audioCushion: nil)
        /// 宿连成的会话（见 `SessionCatchingSink`）：拨钟之前等手机把车机的拉帧请求处理完要用。
        let sessions: CaughtSessions
        let notes = RecordingNotes()
        let controller: CastController
        private let lock = NSLock()
        private var soundsEmitted = 0
        private var phasesSeen: [String] = []
        private var heartbeatsWrittenOff = 0

        /// - Parameter mirrorDelays: 车机的第几条会话在连控制口之前多等多久（见 `VirtualEasyConnCar.init`）。
        init(mirrorDelays: [TimeSpan] = []) {
            let wire = InMemoryFabric(clock: clock)
            faults = FaultInjectingFabric(wire, clock: clock, seed: 1)
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                videoSilenceTimeout: VirtualEasyConnCar.measuredVideoSilenceTimeout,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval,
                controlHeartbeatInterval: VirtualEasyConnCar.measuredControlHeartbeatInterval,
                mirrorDelays: mirrorDelays)
            // 车机从它自己的地址连过来：手机这头看得到来源地址（回来时新连的两口只认它）。
            car.start(
                env: RuntimeEnv(clock: clock, random: DeterministicRandom(seed: 2), fabric: wire.host("car")))
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 1), fabric: faults, notes: notes)
            let source = self.source
            let catching = SessionCatchingSink(sink)
            sessions = catching.caught
            controller = CastController(
                CastEnvironment(
                    runtime: runtime, sinks: [catching],
                    sources: [SourceOption(id: SourceID("scripted")) { source }],
                    store: InMemoryKeyValueStore()))
        }

        var nowSeconds: Double { Double(clock.now().nanos) / 1e9 }

        /// 没有墙钟时限的那几个 await（发起投屏、车机进后台 / 回前台 / 重连两口、停止）都从这里过：一分钟没返回
        /// 就红，并打出现场，不让整个测试进程挂着。挤着跑挂过一遍（`testSeededRandomTrips…`）：进程里
        /// 三条线程全闲着，线程栈说不出停在哪个 await 上。这几处等的事要是得拨钟才会来，就永远等不到——拨钟的
        /// 正是在等的这条用例。
        ///
        /// 就是各测试包共用的 `withTimeout`，带上这个台子自己的现场：到点时失败信息里先是「谁在等谁的什么」
        /// （仿真件自己登记的，`StallWatch`——那一次是「车机等手机对 C2P 请求 0x10460 的回包」）和各只钟，后面
        /// 接 `scene()` 里台子知道的这几行。
        func guarded<T: Sendable>(
            _ what: String, file: StaticString = #filePath, line: UInt = #line,
            _ work: @escaping @Sendable () async throws -> T
        ) async throws -> T {
            try await withTimeout(
                what, seconds: 60, file: file, line: line, scene: { await self.scene() }, work)
        }

        /// 台子自己知道的现场：钟和挂着的定时器、手机走过的阶段、画面这一路的进度、假链路上还挂着什么、
        /// 最近的记录。
        func scene() async -> String {
            let recent = notes.notes.suffix(16).map { note in
                ([note.topic] + note.fields.map { "\($0.name)=\($0.value)" }).joined(separator: " ")
            }
            let video = await car.mirror.videoTimeline.suffix(6)
            return [
                "钟在第 \(nowSeconds) 秒，手机的定时器 \(clock.pendingDelays)，车机的 \(clock.fixturePendingDelays)",
                "手机走过的阶段 \(phases)",
                "画面这一路最近 \(Array(video))",
                "假链路：\(faults.leftovers().joined(separator: "；"))",
                "最近的记录：\(recent.joined(separator: " | "))",
            ].joined(separator: "\n  ")
        }
        var soundCount: Int { lock.withLock { soundsEmitted } }
        /// 每一步记下的阶段（去掉连着重复的）。
        var phases: [String] { lock.withLock { phasesSeen } }

        /// 发起投屏，等到两头都就位、钟还一步没走（车机握手之后的事也都做完了：心跳的闹钟挂上了、
        /// 第一个拉帧请求发出去了）。
        func start() async throws {
            let (controller, sink) = (self.controller, self.sink)
            try await guarded("发起投屏") { try await controller.cast(toHost: "car", port: 10930, via: sink.id) }
            try await waitUntilBothSidesAreUp("开始投屏")
            XCTAssertEqual(clock.now(), Instant(nanos: 0), "前提——握手期间钟没走")
        }

        func waitUntilBothSidesAreUp(_ what: String) async throws {
            let clock = self.clock
            try await waitUntil("\(what)：手机在出画面，车机的心跳和拉帧都已就位") {
                guard await self.isStreaming() else { return false }
                // 车机自己的三个定时器都在：控制口心跳、业务口心跳、发出拉帧请求时挂的静默计时。
                let delays = clock.fixturePendingDelays
                return delays.contains(VirtualEasyConnCar.measuredControlHeartbeatInterval)
                    && delays.contains(VirtualEasyConnCar.measuredHeartbeatInterval)
                    && delays.contains(VirtualEasyConnCar.measuredVideoSilenceTimeout)
            }
        }

        func phase() async -> SessionPhase? { await controller.snapshot.session?.phase }

        func isStreaming() async -> Bool {
            if case .streaming? = await phase() { return true }
            return false
        }

        /// 车机按次序收到的画面：帧号（读不出来的记成 -1）、是否关键帧。
        func pictures() async -> [(sequence: Int, keyframe: Bool)] {
            await car.recorder.frames.compactMap { frame -> (sequence: Int, keyframe: Bool)? in
                guard case .video(let video) = frame else { return nil }
                guard let read = ScriptedFrames.read(video.annexB) else { return (-1, false) }
                return (read.sequence, read.keyframe)
            }
        }

        /// 车机按次序收到的声音包的内容。
        func sounds() async -> [Data] {
            await car.recorder.frames.compactMap { frame -> Data? in
                guard case .audio(let audio) = frame else { return nil }
                return audio.payload
            }
        }

        private func lastPictureSequence() async -> Int? {
            for frame in await car.recorder.frames.reversed() {
                if case .video(let video) = frame { return ScriptedFrames.read(video.annexB)?.sequence }
            }
            return nil
        }

        private func lastSound() async -> Data? {
            for frame in await car.recorder.frames.reversed() {
                if case .audio(let audio) = frame { return audio.payload }
            }
            return nil
        }

        /// 各方此刻的进度摘成几个数：连续几次读到的都一样，就当这一步的事都做完了。只在数不了任务片段的时候
        /// 用（`QuietPoint` 没装上，比如不在 Linux 上）。
        private func fingerprint() async -> [Int] {
            let links = faults.summary()
            return [
                links.count, links.reduce(0) { $0 + $1.sends }, links.reduce(0) { $0 + $1.receives },
                links.reduce(0) { $0 + $1.bytesSent + $1.bytesReceived }, clock.pendingCount,
                clock.fixturePendingCount, await car.mirror.invitesAnswered, await car.recorder.frames.count,
                await car.mirror.controlHeartbeatsAnswered, await car.mirror.heartbeatsAnswered,
                notes.notes.count,
            ]
        }

        func settle() async {
            if await QuietPoint.shared.reached() { return }
            var last = await fingerprint()
            var unchanged = 0
            for _ in 0..<400 {
                try? await Task.sleep(nanoseconds: 500_000)
                let current = await fingerprint()
                if current == last {
                    unchanged += 1
                    if unchanged >= 3 { return }
                } else {
                    unchanged = 0
                    last = current
                }
            }
        }

        /// 虚拟时间走一步：拨钟；手机在出画面的话内容源出一帧画面、一包声音；等这一步该到车机的都到了。
        func step(_ arrives: Arrives) async throws {
            clock.advance(by: TimeSpan(nanos: CarOnAnotherScreenScenarioTests.stepNanos))
            let phase = await self.phase()
            lock.withLock {
                let name = Self.name(phase)
                if phasesSeen.last != name { phasesSeen.append(name) }
            }
            var picture: Int?
            var sound: Data?
            if case .streaming? = phase, arrives != .nothing {
                picture = source.emitVideo()
                let index = lock.withLock { () -> Int in
                    defer { soundsEmitted += 1 }
                    return soundsEmitted
                }
                source.emitAudio()
                sound = ScriptedSource.audioPayload(index)
            }
            let at = String(format: "第 %.2f 秒", nowSeconds)
            switch arrives {
            case .pictureAndSound:
                guard let picture, let sound else {
                    throw WaitTimeout(description: "\(at)：手机没在出画面（\(Self.name(phase))）")
                }
                try await waitUntil("\(at)：这一步的画面（帧号 \(picture)）和声音到了车机，心跳都被应答") {
                    guard await self.lastPictureSequence() == picture, await self.lastSound() == sound else {
                        return false
                    }
                    return await self.heartbeatsAreAnswered()
                }
                // 画面到了车机，不等于车机跟着发的拉帧请求手机已经处理了：手机会预先发几幅，请求没处理到
                // 也照样往外发。不等的话钟可以连拨好几步、请求才被处理——记成「车机取一幅花了一两百毫秒」。
                try await sessions.waitUntilThePullsAreHandled(at)
            case .soundOnly:
                guard let sound else { throw WaitTimeout(description: "\(at)：手机没在出画面（\(Self.name(phase))）") }
                try await waitUntil("\(at)：这一步的声音到了车机，心跳都被应答") {
                    guard await self.lastSound() == sound else { return false }
                    return await self.heartbeatsAreAnswered()
                }
            case .whatever:
                break
            case .nothing:
                try await waitUntil("\(at)：内容源什么都没出，到点的心跳都被应答") { await self.heartbeatsAreAnswered() }
                // 手机拿空帧答过车机之后，它接着发的那一次拉帧请求到了手机再拨下一步：不然钟连拨几步，视频口在
                // 虚拟的钟上就成了「好几秒没动静」（真车机歇 30 毫秒就再来要）。
                try await sessions.waitUntilTheCarsNextPullArrived(at)
            }
            await settle()
        }

        /// 车机到点的业务口心跳都被手机应答了（随旧会话一起没了的那几个不算）。
        private func heartbeatsAreAnswered() async -> Bool {
            let writtenOff = lock.withLock { heartbeatsWrittenOff }
            return await car.mirror.heartbeatsAnswered + writtenOff >= car.heartbeatsDue
        }

        /// 会话重连过：旧会话里发出去、再也等不到应答的心跳不再等。
        func writeOffUnansweredHeartbeats() async {
            let unanswered = car.heartbeatsDue - (await car.mirror.heartbeatsAnswered)
            lock.withLock { heartbeatsWrittenOff = max(0, unanswered) }
        }

        func run(_ seconds: Double, _ arrives: Arrives) async throws {
            let steps = Int((seconds * 1e9 / Double(CarOnAnotherScreenScenarioTests.stepNanos)).rounded())
            for _ in 0..<steps { try await step(arrives) }
        }

        /// 走到虚拟时间的第 `seconds` 秒。
        func run(until seconds: Double, _ arrives: Arrives) async throws {
            while nowSeconds < seconds - 1e-6 { try await step(arrives) }
        }

        /// 内容源什么都不出地过 `seconds` 秒；每过 1 秒等手机又拿空帧答过车机一次，返回这期间一共答了几次。
        ///
        /// 为什么要等：车机来要画面而手机没有新的，手机等 80 毫秒回一个空帧——这 80 毫秒是照真的钟数的
        /// （`Task.sleep`），而假车机「10.08 秒等不到任何应答就放手」是照这只虚拟的钟数的。钟一步 50 毫秒地拨、
        /// 真的时间只过几十微秒，12 秒拨完手机一个空帧都还没来得及发，假车机就放手了（真车上它每 0.1 秒左右就被
        /// 答一次）。每秒等一次，两只钟在这件事上就对得上：手机要是真不答了，这里等不到。
        func runQuiet(_ seconds: Int) async throws -> Int {
            let sessions = self.sessions
            let before = sessions.latestEasyConn?.pullStats?.emptyPulls ?? 0
            for second in 1...max(seconds, 1) {
                let answered = sessions.latestEasyConn?.pullStats?.emptyPulls ?? 0
                try await run(1.0, .nothing)
                try await waitUntil("静着的第 \(second) 秒：车机来要画面，手机拿空帧答了它") {
                    (sessions.latestEasyConn?.pullStats?.emptyPulls ?? 0) > answered
                }
                // 它读到空帧接着又来要的那一次到了手机再拨：不然视频口在虚拟的钟上会显得「该来要而没来」。
                try await sessions.waitUntilTheCarsNextPullArrived("静着的第 \(second) 秒")
                await settle()
            }
            return (sessions.latestEasyConn?.pullStats?.emptyPulls ?? 0) - before
        }

        /// 这次会话里手机这头连到某个端口的各条连接（按建立的先后）。
        func links(_ port: Int) -> [FaultyLink] {
            faults.links().filter { $0.id.endpoint == "phone:\(port)" }
        }

        private static func name(_ phase: SessionPhase?) -> String {
            switch phase {
            case .streaming?: return "出画面"
            case .reconnecting?: return "重连"
            case .starting?: return "等第一帧"
            case .connecting?: return "连接"
            case .waitingForLink?: return "等链路"
            case nil: return "没有会话"
            }
        }

        private func count(_ topic: String) -> Int { notes.notes(about: topic).count }

        /// 车机切到别的界面：关画面那两条口，半秒后在业务口上报「已到后台」。走到手机知道为止。
        func carLeaves() async throws {
            let notes = self.notes
            let (ended, away) = (notes.easyConnMirrorEndsNoted, count("easyconn.background"))
            let car = self.car
            let closed = try await guarded("车机切到别的界面") { await car.goToBackground() }
            // 手机发现口关了、开始等车机的说法（它的时限从这一刻起算）之后再拨钟。关掉的两条都处理完了
            // 才算（见 `RecordingNotes.easyConnMirrorEndsNoted`）。
            try await waitUntil("手机发现画面的口关了") { notes.easyConnMirrorEndsNoted >= ended + closed }
            try await run(Double(VirtualEasyConnCar.measuredBackgroundAnnounceDelay.nanos) / 1e9, .soundOnly)
            try await waitUntil("手机知道车机到后台了") { notes.notes(about: "easyconn.background").count > away }
        }

        /// 车机回到投屏页面：先报「回到前台」，再把两条口连回来。等到手机接住、向内容源要了关键帧
        /// （之后内容源出的下一帧就是关键帧）。
        func carReturns() async throws {
            let (notes, source) = (self.notes, self.source)
            let (back, requests) = (count("easyconn.foreground"), source.keyframeRequests)
            let car = self.car
            try await guarded("车机回到投屏页面") { await car.returnToForeground() }
            try await waitUntil("手机知道车机回来了，向内容源要了关键帧") {
                notes.notes(about: "easyconn.foreground").count > back && source.keyframeRequests > requests
            }
        }

        /// 车机按另一个尺寸回到投屏页面（司机顺手换了一档布局）。等到手机接住、内容源换成了新尺寸
        /// （之后内容源出的下一帧就是新尺寸的关键帧）。
        func carReturns(width: Int, height: Int) async throws {
            let (notes, source) = (self.notes, self.source)
            let (back, reformats) = (count("easyconn.foreground"), source.formatsReformattedTo.count)
            car.setRequestedSize(width: width, height: height)
            let car = self.car
            try await guarded("车机按 \(width)×\(height) 回到投屏页面") { await car.returnToForeground() }
            try await waitUntil("手机知道车机回来了，内容源换成了 \(width)×\(height)") {
                notes.notes(about: "easyconn.foreground").count > back
                    && source.formatsReformattedTo.count > reformats
            }
        }

        /// 车机不声不响地关掉画面那两条口（不报前后台）。等到手机发现（它等车机连回来的时限从这一刻起算）。
        func carClosesTheMirrorWithoutAWord() async throws {
            let notes = self.notes
            let ended = notes.easyConnMirrorEndsNoted
            let car = self.car
            let closed = try await guarded("车机不声不响地关画面的口") { await car.goToBackground(announceAfter: nil) }
            try await waitUntil("手机发现画面的口关了") { notes.easyConnMirrorEndsNoted >= ended + closed }
        }

        /// 车机自己把那两条口连回来（不报前后台；给了尺寸就按新尺寸要）。等到手机接住，并且向内容源要了关键帧
        /// 或者让它换了尺寸（之后内容源出的下一帧就是关键帧）。
        func carReopensTheMirror(width: Int? = nil, height: Int? = nil) async throws {
            let (notes, source) = (self.notes, self.source)
            let (reopened, requests, reformats) = (
                count("easyconn.mirror.reopened"), source.keyframeRequests, source.formatsReformattedTo.count
            )
            if let width, let height { car.setRequestedSize(width: width, height: height) }
            let car = self.car
            try await guarded("车机把两条口连回来") { await car.reopenMirror() }
            let resized = width != nil
            try await waitUntil("手机接住了车机连回来的两口") {
                guard notes.notes(about: "easyconn.mirror.reopened").count > reopened else { return false }
                return resized
                    ? source.formatsReformattedTo.count > reformats : source.keyframeRequests > requests
            }
        }

        /// 停止投屏，核对什么都没剩下。
        func finish(_ what: String) async {
            let (controller, faults) = (self.controller, self.faults)
            // 到点的那一下 `guarded` 已经记了失败、打了现场：后面的核对不做了。
            guard (try? await guarded("\(what)：停止投屏") { await controller.stopCasting() }) != nil else {
                return
            }
            let released: Void? = try? await guarded("\(what)：放掉假链路上留着的对端") {
                for link in faults.links() { await link.releasePeer() }
            }
            guard released != nil else { return }
            let census = await faults.settledCensus()
            XCTAssertTrue(
                census.isQuiet, "\(what)：收尾后还剩 \(census)；\(faults.leftovers().joined(separator: "；"))")
            XCTAssertGreaterThanOrEqual(source.stopCount, source.startCount, "\(what)：内容源停掉了")
        }
    }

    private static func seconds(_ value: Double?) -> String {
        value.map { String(format: "%.2f 秒", $0) } ?? "一直没有"
    }

    /// 车机收到的全部画面真解码器解不解得了：第一帧是关键帧，每个增量帧都紧跟它的前一帧。
    private func assertDecodable(_ rig: Rig, _ what: String) async {
        let recorded = await rig.car.recorder.frames.compactMap { frame -> Data? in
            guard case .video(let video) = frame else { return nil }
            return video.annexB
        }
        var whole = ReceivedFrames()
        for frame in recorded { whole.accept(frame) }
        XCTAssertTrue(whole.firstIsKeyframe && whole.isClean, "\(what)：车机收到的全部画面 \(whole.summary)")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "\(what)：没有帧被车机的首帧校验丢掉")
    }

    // MARK: - 一次投屏里来回切好几趟

    /// 一次投屏里司机切走三趟（车机报「已到后台」之后各待 6.5 秒、3 秒、0.6 秒；头一趟比判活的时限还长），
    /// 内容源一直在出画面和声音。
    /// 全程是同一条会话：手机一直在「正在出画面」，没有再发邀请，车机应用没有被拉回前台；声音一包不少、次序不乱；
    /// 车机在别的界面时一帧画面都不发；每次回来先是补发的上一个关键帧、再是新的关键帧，之后每一帧都接得上。
    func testTripsToOtherScreensDuringOneCastKeepTheSameSession() async throws {
        let rig = Rig()
        try await rig.start()
        try await rig.run(1.0, .pictureAndSound)

        for (trip, away) in [6.5, 3.0, 0.6].enumerated() {
            let what = "第 \(trip + 1) 趟（\(away) 秒）"
            let before = await rig.pictures()
            let lastBefore = try XCTUnwrap(before.last?.sequence)
            try await rig.carLeaves()
            try await rig.run(away, .soundOnly)
            let during = await rig.pictures()
            XCTAssertEqual(during.count, before.count, "\(what)：车机在别的界面时一帧画面都没发")

            let emittedBeforeReturn = rig.source.emittedFrames
            try await rig.carReturns()
            try await rig.run(1.0, .pictureAndSound)
            let after = Array(await rig.pictures().dropFirst(before.count))
            // 回来之后：补发的上一个关键帧（切走之前出的），新的关键帧（回来之后出的），之后一帧接一帧。
            XCTAssertGreaterThanOrEqual(after.count, 21, "\(what)：回来后的一秒里每一步的画面都到了")
            XCTAssertTrue(after[0].keyframe, "\(what)：回来后的第一帧是关键帧")
            XCTAssertLessThanOrEqual(after[0].sequence, lastBefore, "\(what)：它是补发的、切走之前的那个关键帧")
            XCTAssertTrue(after[1].keyframe, "\(what)：接着是新的关键帧")
            XCTAssertEqual(after[1].sequence, emittedBeforeReturn, "\(what)：它是回来之后内容源出的第一帧")
            XCTAssertEqual(
                after.dropFirst(1).map(\.sequence),
                Array(emittedBeforeReturn..<(emittedBeforeReturn + after.count - 1)),
                "\(what)：之后一帧不少")
            XCTAssertFalse(after.dropFirst(2).contains { $0.keyframe }, "\(what)：之后不用再发关键帧")
        }

        XCTAssertEqual(rig.phases, ["出画面"], "手机全程在「正在出画面」")
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.lastEnding)
        XCTAssertEqual(snapshot.session?.reconnects, 0, "没有重连过")
        let (invites, hijacks, audioStarts) = await (
            rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks, rig.car.mirror.audioStarts
        )
        XCTAssertEqual(invites, 1, "全程只发过开头那一次邀请")
        XCTAssertEqual(hijacks, 0, "车机应用没有被拉回前台")
        XCTAssertEqual(audioStarts, 1, "声音没有重新开始过")
        let sounds = await rig.sounds()
        XCTAssertEqual(
            sounds, (0..<rig.soundCount).map { ScriptedSource.audioPayload($0) }, "声音一包不少、次序不乱（车机在别的界面时照送）")
        await assertDecodable(rig, "三趟")
        XCTAssertEqual(rig.source.startCount, 1, "内容源没有被重新启动")
        XCTAssertEqual(rig.source.formatsReformattedTo.count, 0, "尺寸没变，不动内容源的格式")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.background").count, 3)
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.foreground").map { $0["awayMillis"] }, ["6500", "3000", "600"],
            "记下了每趟在别的界面待了多久")
        // 投着的时候隔一阵记一笔进度（进程中途没了也有数可读）：这一趟十几秒，过了第 5 秒那一档至少有一笔；
        // 画面一帧没丢。
        let progress = rig.notes.notes(about: "easyconn.progress")
        XCTAssertGreaterThanOrEqual(progress.count, 1, "投着的时候没有记进度")
        XCTAssertEqual(progress.last?["dropped"], "0")
        XCTAssertGreaterThan(Int(progress.last?["pulls"] ?? "") ?? 0, 50)
        await rig.finish("三趟")
    }

    /// 切回来时车机要的尺寸变了（司机顺手换了一档布局），内容源正出着画面：走「会话中途改格式」，不重连。
    /// 旧尺寸的画面一帧都不发给车机（补发的那个关键帧尺寸对不上，也不补），新尺寸的关键帧过得了车机重新做的
    /// 首帧校验；控制器报的格式跟着换。再切走、按原来的尺寸回来，同样。
    func testComingBackAtAnotherSizeWhileTheSourceKeepsProducing() async throws {
        let rig = Rig()
        try await rig.start()
        try await rig.run(1.0, .pictureAndSound)

        for (trip, size) in [(1280, 720), (1908, 672)].enumerated() {
            let what = "第 \(trip + 1) 趟，按 \(size.0)×\(size.1) 回来"
            let before = await rig.pictures().count
            let timelineBefore = await rig.car.mirror.videoTimeline.count
            try await rig.carLeaves()
            try await rig.run(1.0, .soundOnly)
            let emittedBeforeReturn = rig.source.emittedFrames
            try await rig.carReturns(width: size.0, height: size.1)
            try await rig.run(1.0, .pictureAndSound)

            let after = Array(await rig.pictures().dropFirst(before))
            XCTAssertEqual(
                after.map(\.sequence), Array(emittedBeforeReturn..<(emittedBeforeReturn + after.count)),
                "\(what)：车机收到的都是回来之后才出的画面，一帧不少")
            XCTAssertEqual(after.first?.keyframe, true, "\(what)：第一帧是关键帧")
            let negotiated = try XCTUnwrap(rig.source.formatsReformattedTo.last)
            let timeline = Array(await rig.car.mirror.videoTimeline.dropFirst(timelineBefore))
            XCTAssertEqual(
                Array(timeline.prefix(2)),
                [
                    "应答 \(negotiated.width)×\(negotiated.height)",
                    "关键帧 \(negotiated.width)×\(negotiated.height)",
                ],
                "\(what)：应答的是新尺寸，到车机的第一帧是新尺寸的关键帧")
            // 同一个新尺寸的关键帧可以再来一个（宿在画面回来时向源要的那一次，赶在换格式之后才到，源就再出一个）；
            // 不许有的是别的尺寸的。
            let sameSizeKeyframe = "关键帧 \(negotiated.width)×\(negotiated.height)"
            XCTAssertEqual(
                Set(timeline.dropFirst(2)).subtracting([sameSizeKeyframe]), ["帧"],
                "\(what)：之后没有别的尺寸的关键帧")
            guard case .streaming(let format)? = await rig.phase() else {
                return XCTFail("\(what)：手机应当在出画面")
            }
            XCTAssertEqual(format.width, negotiated.width, "\(what)：控制器报的格式跟着换了")
            XCTAssertEqual(format.height, negotiated.height)
        }

        XCTAssertEqual(rig.phases, ["出画面"], "手机全程在「正在出画面」")
        XCTAssertEqual(
            rig.source.formatsReformattedTo.map { "\($0.width)×\($0.height)" }, ["1280×720", "1904×672"])
        XCTAssertEqual(rig.source.startCount, 1, "内容源没有被重新启动")
        let (invites, hijacks) = await (rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks)
        XCTAssertEqual(invites, 1)
        XCTAssertEqual(hijacks, 0)
        let sounds = await rig.sounds()
        XCTAssertEqual(sounds, (0..<rig.soundCount).map { ScriptedSource.audioPayload($0) }, "声音一包不少、次序不乱")
        await assertDecodable(rig, "换尺寸回来")
        await rig.finish("换尺寸回来")
    }

    /// 车机不声不响地把画面那两条口关掉、过一会儿自己连回来（来电时它把画面挪到另一块屏就是这样），连着两次：
    /// 隔 0.3 秒、隔 2 秒，第二次连回来时要的尺寸还变了。内容源一直在出画面和声音。
    /// 同一条会话：不重连、不发邀请、声音一包不少；每次连回来新画面都从关键帧起；等过 1.5 秒的那一次记了一笔
    /// 「正在等它自己连回来」，没有哪一次被当成掉线。
    func testTheCarRebuildingItsMirrorWithoutAWordWhileTheSourceKeepsProducing() async throws {
        let rig = Rig()
        try await rig.start()
        try await rig.run(1.0, .pictureAndSound)

        let rounds: [(gap: Double, size: (Int, Int)?)] = [(0.3, nil), (2.0, (1280, 720))]
        for (index, round) in rounds.enumerated() {
            let what = "第 \(index + 1) 次（隔 \(round.gap) 秒）"
            let before = await rig.pictures().count
            try await rig.carClosesTheMirrorWithoutAWord()
            try await rig.run(round.gap, .soundOnly)
            let during = await rig.pictures().count
            XCTAssertEqual(during, before, "\(what)：两条口关着的时候没有画面发给车机")
            let emittedBeforeReopen = rig.source.emittedFrames
            try await rig.carReopensTheMirror(width: round.size?.0, height: round.size?.1)
            try await rig.run(1.0, .pictureAndSound)
            let after = Array(await rig.pictures().dropFirst(before))
            let fresh = after.drop { $0.sequence < emittedBeforeReopen }
            XCTAssertEqual(fresh.first?.keyframe, true, "\(what)：连回来之后的第一帧新画面是关键帧")
            XCTAssertEqual(
                fresh.map(\.sequence), Array(emittedBeforeReopen..<(emittedBeforeReopen + fresh.count)),
                "\(what)：之后一帧不少")
            XCTAssertGreaterThanOrEqual(fresh.count, 20, "\(what)")
        }

        XCTAssertEqual(rig.phases, ["出画面"], "手机全程在「正在出画面」")
        let (invites, hijacks, audioStarts) = await (
            rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks, rig.car.mirror.audioStarts
        )
        XCTAssertEqual(invites, 1, "全程只发过开头那一次邀请")
        XCTAssertEqual(hijacks, 0)
        XCTAssertEqual(audioStarts, 1, "声音没有重新开始过")
        let sounds = await rig.sounds()
        XCTAssertEqual(sounds, (0..<rig.soundCount).map { ScriptedSource.audioPayload($0) }, "声音一包不少、次序不乱")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.waiting").count, 1, "只有隔 2 秒的那一次等过了 1.5 秒")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.lost").count, 0, "没有哪一次被当成掉线")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.background").count, 0, "车机没有报过到后台")
        XCTAssertEqual(rig.source.formatsReformattedTo.map { "\($0.width)×\($0.height)" }, ["1280×720"])
        await assertDecodable(rig, "车机自己重建画面")
        await rig.finish("车机自己重建画面")
    }

    // MARK: - 车机在断网期间切走

    /// 车机在断网期间切到别的界面：它关口的通知、「已到后台」的通知都要等各自那条连接重传才到手机，
    /// 谁先到、差多久，看断网落在各条连接节拍的哪里。不管哪种先后：手机不重连、不发邀请，最后知道车机在别的界面；
    /// 司机切回来，画面照常。
    ///
    /// - Parameters:
    ///   - cutAt: 断网从第几秒开始。车机在断网 0.1 秒时切走，再过 0.5 秒发「已到后台」。
    ///   - outage: 断多久。
    ///   - videoClosesAt: 前提——视频口的结束通知第几秒到手机。
    ///   - noticeArrivesAt: 前提——业务口上攒着的（含「已到后台」）第几秒到手机。
    private func carLeavesDuringAnOutage(
        _ what: String, cutAt: Double, outage: Double, videoClosesAt: Double, noticeArrivesAt: Double
    ) async throws {
        let rig = Rig()
        try await rig.start()
        try await rig.run(until: cutAt, .pictureAndSound)
        rig.faults.beginOutage()
        try await rig.run(until: cutAt + 0.1, .whatever)
        _ = try await rig.guarded("断网中车机切到别的界面") { await rig.car.goToBackground() }
        // 车机关口的那一下到了手机这头的网络层（记下的时刻就是这一刻）之后再拨钟。
        try await waitUntil("\(what)：车机关口的通知已经在途") {
            rig.links(10710).contains { $0.oldestUndelivered(.inbound) != nil }
                && rig.links(10711).contains { $0.oldestUndelivered(.inbound) != nil }
        }
        try await rig.run(until: cutAt + outage, .whatever)

        func next(_ port: Int) -> Double? {
            let now = rig.clock.now()
            return rig.links(port).compactMap { $0.oldestUndelivered(.inbound) }.map {
                Double(RetransmissionSchedule().nextRetransmission(of: $0, notBefore: now).nanos) / 1e9
            }.min()
        }
        let (video, business) = (next(10710), next(10922))
        let line =
            "第 \(cutAt) 秒断网、断 \(outage) 秒，车机在断网期间切走；到手机的时刻：视频口的结束通知 "
            + "\(Self.seconds(video))，业务口上的「已到后台」\(Self.seconds(business))"
        XCTAssertEqual(try XCTUnwrap(video, "\(what)：前提——视频口的结束通知在途"), videoClosesAt, accuracy: 0.011, line)
        XCTAssertEqual(
            try XCTUnwrap(business, "\(what)：前提——业务口上有东西在途"), noticeArrivesAt, accuracy: 0.011, line)

        await rig.faults.endOutage(pendingConnects: .goThrough, recovery: .atNextRetransmission())
        // 走到两样都到了、断网期间攒着的声音也到了（第一包是断网后 0.05 秒发的，3.20 秒重传）之后。
        try await rig.run(until: max(videoClosesAt, noticeArrivesAt, cutAt + 3.2) + 0.5, .whatever)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.background").count, 1, "\(what)：手机知道车机在别的界面了；\(line)")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.lost").count, 0, "\(what)：没有被当成掉线；\(line)")
        try await rig.run(0.5, .soundOnly)
        try await rig.carReturns()
        try await rig.run(1.0, .pictureAndSound)

        XCTAssertEqual(rig.phases, ["出画面"], "\(what)：手机全程在「正在出画面」；\(line)")
        let (invites, hijacks) = await (rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks)
        XCTAssertEqual(invites, 1, "\(what)：没有再发邀请；\(line)")
        XCTAssertEqual(hijacks, 0, "\(what)：车机应用没有被拉回前台；\(line)")
        let sounds = await rig.sounds()
        XCTAssertEqual(
            sounds, (0..<rig.soundCount).map { ScriptedSource.audioPayload($0) }, "\(what)：声音一包不少（断网期间的晚到）")
        await assertDecodable(rig, what)
        print(
            "\(what)：\n  \(line)\n  手机没有重连，记了："
                + rig.notes.topics.filter {
                    $0.hasPrefix("easyconn.mirror") || $0.hasPrefix("easyconn.back")
                        || $0.hasPrefix("easyconn.fore")
                }.joined(separator: " → "))
        await rig.finish(what)
    }

    /// 「已到后台」先到（网络恢复后 0.07 秒），关口的通知后到（1.25 秒）：先报后关，手机认。
    func testTheCarLeavingDuringAnOutageWhenItsNoticeArrivesBeforeThePortsClose() async throws {
        try await carLeavesDuringAnOutage(
            "断网期间切走，通知先到", cutAt: 4.0, outage: 2.0, videoClosesAt: 7.25, noticeArrivesAt: 6.07)
    }

    /// 关口的通知先到（网络恢复后 0.02 秒），「已到后台」卡在业务口的重传里、晚 1.63 秒才到：这期间手机只知道
    /// 画面的口关了，等车机的说法（等过 1.5 秒时记一笔「正在等」），不重连；通知到了就是「在别的界面」。
    func testTheCarLeavingDuringAnOutageWhenItsNoticeIsStuckBehindARetransmission() async throws {
        try await carLeavesDuringAnOutage(
            "断网期间切走，通知晚到", cutAt: 2.95, outage: 1.55, videoClosesAt: 4.52, noticeArrivesAt: 6.15)
    }

    // MARK: - 车机在别的界面时网络断了一下

    private struct AwayOutage {
        /// 手机离开「正在出画面」的时刻（虚拟时间，秒）；一直没离开为 nil。
        var gaveUpAt: Double?
        var lines: [String] = []
    }

    /// 车机在别的界面时断一次网，量手机怎么办。
    ///
    /// 车机在别的界面期间，手机能收到的只有业务口上的心跳（3 的倍数秒上，每 3 秒一个；测试台上的一版真接收端另有
    /// 每 2 秒的两种轮询，在后台时照发，别的版本和实车上发不发没有验证过，虚拟车机不发）。断网期间发出的那个心跳要等
    /// 车机重传才到；手机平常的判活是「最后一个包之后满 6 秒」，车机不在投屏页面期间放宽到
    /// `EasyConnLiveness.awaySilenceLimit`。
    ///
    /// - Parameters:
    ///   - cutAt: 断网从虚拟时间第几秒开始。
    ///   - outage: 断多久。
    ///   - heartbeatArrivesAt: 前提——断网期间车机发的那个心跳，网络恢复之后的下一次重传在第几秒。
    private func outageWhileTheCarIsAway(
        _ what: String, cutAt: Double, outage: Double, heartbeatArrivesAt: Double
    ) async throws -> (rig: Rig, result: AwayOutage) {
        let rig = Rig()
        try await rig.start()
        try await rig.run(1.0, .pictureAndSound)
        try await rig.carLeaves()
        try await rig.run(until: cutAt, .soundOnly)
        let answered = await rig.car.mirror.heartbeatsAnswered
        XCTAssertEqual(answered, Int(cutAt / 3), "\(what)：前提——断网前到点的心跳都被应答了，最后一个在第 \(Int(cutAt / 3) * 3) 秒")

        var result = AwayOutage()
        rig.faults.beginOutage()
        try await rig.run(until: cutAt + outage, .whatever)
        let held = rig.links(10922).compactMap { $0.oldestUndelivered(.inbound) }
        let sent = try XCTUnwrap(held.first, "\(what)：前提——断网期间车机发了一个心跳，还没到手机")
        let next = RetransmissionSchedule().nextRetransmission(of: sent, notBefore: rig.clock.now())
        result.lines.append(
            String(
                format: "第 %.2f 秒断网、断 %.2f 秒；车机第 %.2f 秒发的心跳下一次重传在第 %.2f 秒",
                cutAt, outage, Double(sent.nanos) / 1e9, Double(next.nanos) / 1e9))
        XCTAssertEqual(
            Double(next.nanos) / 1e9, heartbeatArrivesAt, accuracy: 0.011, "\(what)：前提；\(result.lines[0])")

        await rig.faults.endOutage(pendingConnects: .goThrough, recovery: .atNextRetransmission())
        // 走到那个心跳到了之后一秒。
        while rig.nowSeconds < heartbeatArrivesAt + 1.0 - 1e-6 {
            try await rig.step(.whatever)
            let streaming = await rig.isStreaming()
            if result.gaveUpAt == nil, !streaming { result.gaveUpAt = rig.nowSeconds }
        }
        return (rig, result)
    }

    /// 断 2 秒，车机的心跳赶上了一次重传（断网 1 秒时发的，发出后 1.47 秒那一次落在网络恢复之后）：
    /// 手机 4.47 秒没收到东西，不到判活的时限。会话还是那一条，没有邀请，车机应用没有被拉回前台；
    /// 之后司机切回来，画面照常。
    func testAShortOutageWhileTheCarIsOnAnotherScreenIsRiddenOutWhenTheHeartbeatGetsThrough() async throws {
        let what = "断 2 秒，心跳赶上了"
        let (rig, result) = try await outageWhileTheCarIsAway(
            what, cutAt: 8.0, outage: 2.0, heartbeatArrivesAt: 10.47)
        print("车机在别的界面时断网 2 秒（心跳赶上了重传）：\n  " + result.lines.joined(separator: "\n  "))
        XCTAssertNil(result.gaveUpAt, "\(what)：手机不该判死；\(result.lines)")
        // 断网期间攒着的声音也到了之后（第一包是断网后 0.05 秒发的，3.20 秒重传），接着走。
        try await rig.run(until: 11.5, .whatever)
        try await rig.run(0.5, .soundOnly)
        try await rig.carReturns()
        try await rig.run(1.0, .pictureAndSound)
        XCTAssertEqual(rig.phases, ["出画面"], "\(what)：手机全程在「正在出画面」")
        let (invites, hijacks) = await (rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks)
        XCTAssertEqual(invites, 1, "\(what)：没有再发邀请")
        XCTAssertEqual(hijacks, 0, "\(what)：车机应用没有被拉回前台")
        let sounds = await rig.sounds()
        XCTAssertEqual(
            sounds, (0..<rig.soundCount).map { ScriptedSource.audioPayload($0) }, "\(what)：声音一包不少（断网期间的晚到）")
        await assertDecodable(rig, what)
        await rig.finish(what)
    }

    /// 同样断 2 秒，只是断网开始的时刻不同：心跳是断网 0.05 秒时发的，发出后 1.47 秒那一次重传还在断网里，
    /// 下一次要到 3.15 秒（第 12.15 秒）。手机上一次收到东西是第 6 秒的心跳——照平常「满 6 秒」的判活，第 12 秒到点。
    ///
    /// 照平常的时限判的话，手机把会话拆了重连，邀请把车机应用拉回前台——司机正看着收音机，被踢回投屏页面。
    /// 网络只断了 2 秒，车机那头什么都没断（它的时限是 10 秒），再等 0.15 秒心跳就到了。车机在别的界面时没有
    /// 画面可耽误，晚一点发现真断线没有代价，误判的代价却是把司机拉回来。所以车机不在投屏页面期间时限是放宽的
    /// （`EasyConnLiveness.awaySilenceLimit`）：这一格要求不重连、不发邀请、车机应用不被拉回前台，司机自己切回来时
    /// 画面照常。
    func testAShortOutageWhileTheCarIsOnAnotherScreenWhenTheHeartbeatMissesItsRetransmission() async throws {
        let what = "断 2 秒，心跳错过了重传"
        let (rig, result) = try await outageWhileTheCarIsAway(
            what, cutAt: 8.95, outage: 2.0, heartbeatArrivesAt: 12.15)
        let lines = result.lines
        XCTAssertNil(result.gaveUpAt, "\(what)：车机在别的界面时不该因为几秒没动静就重连；\(lines)")
        try await rig.run(0.5, .soundOnly)
        try await rig.carReturns()
        try await rig.run(1.0, .pictureAndSound)
        XCTAssertEqual(rig.phases, ["出画面"], "\(what)：手机全程在「正在出画面」")
        let (invites, hijacks) = await (rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks)
        XCTAssertEqual(invites, 1, "\(what)：没有再发邀请")
        XCTAssertEqual(hijacks, 0, "\(what)：车机应用没有被拉回前台")
        print("车机在别的界面时断网 2 秒（心跳错过了重传）：\n  " + lines.joined(separator: "\n  "))
        await assertDecodable(rig, what)
        await rig.finish(what)
    }

    // MARK: - 车机问手机在哪

    /// 车机问手机在哪：真的亿连宿答「没有位置」，照车机读应答的规矩读得过去。车机没拿到位置照样隔 2 秒问、
    /// 一共问 3 次（测试台实测）——答不答它都问 3 次，答了只是它那头每次都读得过去、不记错。
    /// 问了几次记录里看得出：头一次一笔，之后两次照「又来了」数，间隔就是 2 秒。投屏不受影响。
    func testTheCarAskingWhereThePhoneIsGetsNoFixThreeTimesWhileTheCastGoesOn() async throws {
        let rig = Rig()
        try await rig.start()
        let (car, clock) = (rig.car, rig.clock)
        let interval = VirtualEasyConnCar.measuredLocationQueryInterval
        let alarms: @Sendable () -> Int = { clock.pendingDelays.filter { $0 == interval }.count }
        let before = alarms()
        let asking = Task { await car.queryPhoneLocation() }
        // 车机问过头一次、挂上「2 秒后再问」的闹钟之后再拨钟：拨早了，它的闹钟从拨过的那一刻算，后两次各晚一步
        // （这条用例头一版没等，挤着跑 360 遍红 1 遍）。
        try await waitUntil("车机问了头一次，挂上了 2 秒后再问的闹钟") { alarms() == before + 1 }
        try await rig.run(4.5, .pictureAndSound)
        let outcome = await asking.value
        XCTAssertEqual(outcome, .noFix(asked: 3), "三次都读得过去，说的都是没有位置")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.location.asked").count, 1)
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.command.again").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            },
            [
                "channel=c2p command=0x10430 n=2 afterMs=2000 sinceLastMs=2000",
                "channel=c2p command=0x10430 n=3 afterMs=4000 sinceLastMs=2000",
            ])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.command.unhandled").count, 0)
        XCTAssertEqual(rig.phases, ["出画面"])
        await rig.finish("车机问位置")
    }

    // MARK: - 来电话、喊语音助手的那几秒

    /// 来电话、喊一句语音助手的时候系统把手机的声音打断：音乐那一路停了，画面这几秒也可能一幅不出——内容源
    /// 什么都不交，过后接着交。真记录里有两回（4.9 秒、7.6 秒），都没断。
    /// 这里摆 12 秒：比手机判活的每一档（4.4–6 秒）长，也比车机自己放手的时限（10.08 秒）长。
    ///
    /// 这 12 秒里手机一直在「正在出画面」：不重连、不再发邀请，判活一次不动手，不报「跟不上」；车机没有放手
    /// ——它来要画面，手机等一小会儿拿空帧答它，两种心跳照答。过后的头一幅接着上一幅（不用补关键帧），声音
    /// 一包不少，也不用重新声明。
    func testTwelveSecondsWithNeitherPictureNorSoundIsNotADrop() async throws {
        let rig = Rig()
        try await rig.start()
        try await rig.run(1.0, .pictureAndSound)
        let before = await rig.pictures()
        let controlBeatsBefore = await rig.car.mirror.controlHeartbeatsAnswered

        // 车机每来要一次，手机等一小会儿没有新画面就回一个空帧，它接着来要。车机 10.08 秒等不到任何应答就
        // 放手，它没放手靠的就是这些空帧（这里每秒等到一个，见 `runQuiet`）。
        let empty = try await rig.runQuiet(12)

        let during = await rig.pictures()
        XCTAssertEqual(during.count, before.count, "这 12 秒内容源一幅画面都没出")
        XCTAssertGreaterThanOrEqual(empty, 12, "车机来要画面的时候手机拿空帧答着")
        let controlBeats = await rig.car.mirror.controlHeartbeatsAnswered - controlBeatsBefore
        XCTAssertGreaterThanOrEqual(controlBeats, 10, "控制口的心跳这 12 秒照答")

        let next = rig.source.emittedFrames
        try await rig.run(1.0, .pictureAndSound)
        let after = Array(await rig.pictures().dropFirst(before.count))
        XCTAssertEqual(
            after.map(\.sequence), Array(next..<(next + after.count)), "过后的画面从内容源接着出的那一幅起，一幅不少")
        XCTAssertGreaterThanOrEqual(after.count, 20, "过后的一秒里每一步的画面都到了")
        XCTAssertFalse(after.contains { $0.keyframe }, "接着上一幅，不用补关键帧")

        XCTAssertEqual(rig.phases, ["出画面"], "手机全程在「正在出画面」")
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.lastEnding)
        XCTAssertEqual(snapshot.session?.reconnects, 0, "没有重连过")
        let (invites, hijacks, audioStarts, rebuilds) = await (
            rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks, rig.car.mirror.audioStarts,
            rig.car.mirror.mirrorRebuilds
        )
        XCTAssertEqual(invites, 1, "全程只发过开头那一次邀请")
        XCTAssertEqual(hijacks, 0)
        XCTAssertEqual(audioStarts, 1, "声音没有重新声明过")
        XCTAssertEqual(rebuilds, 0, "画面的口没有被重建过")
        for topic in [
            "easyconn.liveness", "easyconn.mirror.lost", "easyconn.mirror.waiting", "session.interrupted",
            "link.lost", "cast.pace",
        ] {
            XCTAssertEqual(rig.notes.notes(about: topic).count, 0, "这 12 秒里不该有 \(topic)")
        }
        let sounds = await rig.sounds()
        XCTAssertEqual(
            sounds, (0..<rig.soundCount).map { ScriptedSource.audioPayload($0) }, "声音一包不少、次序不乱")
        await assertDecodable(rig, "静了 12 秒")
        await rig.finish("静了 12 秒")
    }

    // MARK: - 一次投屏投很久

    /// 这一刻挂着什么：被测代码的定时器、仿真设施的定时器、监听口、没关的连接、还占着的连接、卡着的写、
    /// 没连上的连接、在路上的数据块。每一轮走完、回到「正在出画面」之后取一次。
    private struct Pending: Equatable, CustomStringConvertible {
        var timers: Int
        var fixtureTimers: Int
        var census: FaultCensus

        var description: String { "定时器 \(timers) + 设施 \(fixtureTimers)，\(census)" }
    }

    private enum Trouble: String, CaseIterable {
        case trip = "切走再回来"
        case rebuild = "重建画面的口"
        case restart = "车机应用关掉再开"
    }

    /// 一次投屏里一轮一轮地出事，每一轮之后正常投 `calm` 秒。每一轮走完、回到「正在出画面」时：挂着的
    /// 定时器、开着的监听口和连接都和上一次同一种事之后一样多；收尾时每个主题的记录没有越记越快，也没有
    /// 「卡了几下」的记录（内容源一直按节拍出画面，车机取得也不慢）。
    ///
    /// - Returns: 重连了几次、各主题记了多少笔（头一圈之后 → 最后）。
    private func soak(
        _ rig: Rig, rounds: Int, troubles: [Trouble], calm: Double
    ) async throws -> (restarts: Int, notes: [String]) {
        func pending() -> Pending {
            rig.faults.forgetFinishedLinks()
            return Pending(
                timers: rig.clock.pendingCount, fixtureTimers: rig.clock.fixturePendingCount,
                census: rig.faults.census)
        }
        func counts() -> [String: Int] { Dictionary(rig.notes.topics.map { ($0, 1) }, uniquingKeysWith: +) }
        var after: [Trouble: Pending] = [:]
        var afterFirstLap: [String: Int] = [:]
        var restarts = 0
        for round in 0..<rounds {
            let trouble = troubles[round % troubles.count]
            let what = "第 \(round + 1) 轮（\(trouble.rawValue)）"
            switch trouble {
            case .trip:
                try await rig.carLeaves()
                try await rig.run(1.0, .soundOnly)
                try await rig.carReturns()
            case .rebuild:
                try await rig.carClosesTheMirrorWithoutAWord()
                try await rig.run(0.5, .whatever)
                try await rig.carReopensTheMirror()
            case .restart:
                let (requests, invited) = (rig.source.keyframeRequests, await rig.car.mirror.invitesAnswered)
                try await rig.guarded("\(what)：车机把会话整个断掉") { await rig.car.dropSession() }
                var waited = 0.0
                while true {
                    let invites = await rig.car.mirror.invitesAnswered
                    if invites > invited, await rig.isStreaming(), rig.source.keyframeRequests > requests {
                        break
                    }
                    XCTAssertLessThan(waited, 20, "\(what)：20 秒内应当重新连上；阶段 \(rig.phases)")
                    guard waited < 20 else { break }
                    try await rig.step(.whatever)
                    // 重连上之后内容源每一步都在出画面、手机预先往外发：下一步拨钟之前等车机的拉帧请求被
                    // 处理完（这里没有断网，车机在就一定来拉；见 `step` 里那一句）。
                    try await rig.sessions.waitUntilThePullsAreHandled(what)
                    waited += 0.05
                }
                await rig.writeOffUnansweredHeartbeats()
                restarts += 1
            }
            try await rig.run(calm, .pictureAndSound)

            var now = pending()
            // 车机自己的定时器只有三只（两种心跳、发拉帧请求时挂的静默计时），每只都是到点 / 有了应答撤掉、
            // 再挂下一只：数的那一刻正好撞在「撤了还没挂」上就少一只（挤着跑、数不了任务片段的时候撞到过，
            // 3 对 2）。它们不是被测代码的，这里只管没有越攒越多：不超过三只；别的照旧要和上一次一模一样。
            XCTAssertLessThanOrEqual(now.fixtureTimers, 3, "\(what)：车机自己的定时器多出来了：\(now)")
            now.fixtureTimers = 0
            if let before = after[trouble] {
                XCTAssertEqual(now, before, "\(what)：挂着的东西和上一次\(trouble.rawValue)之后不一样多了")
            }
            after[trouble] = now
            if round == troubles.count - 1 { afterFirstLap = counts() }
        }

        // 头一圈（每种事各一次）之后每个主题记了多少笔；之后每多一圈最多再多这么多——哪个主题越记越快
        // （一圈比一圈多）就在这里红。隔一阵记一笔的进度不随圈数走，另算：一条会话三小时也就 47 笔。
        let (total, laps) = (counts(), rounds / troubles.count)
        var table: [String] = []
        for (topic, count) in total.sorted(by: { $0.key < $1.key }) {
            let first = afterFirstLap[topic] ?? 0
            table.append("\(topic) \(first)→\(count)")
            let allowed = topic == "easyconn.progress" ? max(first * laps, 60) : max(first, 1) * laps + 4
            XCTAssertLessThanOrEqual(count, allowed, "\(topic)：头一圈 \(first) 笔，\(rounds) 轮之后 \(count) 笔")
        }
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.video.hitches").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }, [], "没有谁卡过，不该有「卡了几下」的记录")
        let hijacks = await rig.car.mirror.foregroundHijacks
        XCTAssertEqual(hijacks, 0, "车机应用没有被拉回前台")
        return (restarts, table)
    }

    /// 一次投屏投很久，中间一趟一趟地出事：司机切到别的界面再回来（同一条会话）、车机不声不响把画面的口重建
    /// 一遍（同一条会话）、车机的投屏应用被关掉再开（四条连接一起断，手机重连成新的会话）。没有哪样东西随着
    /// 轮数越攒越多（见 `soak`）。平时 60 轮（20 次重连），`CASTLINK_FULL_ROUNDS=1` 时 1500 轮（500 次重连）。
    func testALongCastWithTripsRebuildsAndCarRestartsPilesNothingUp() async throws {
        let rounds = StressRounds.count(full: 1500, quick: 60)
        let rig = Rig()
        try await rig.start()
        try await rig.run(1.0, .pictureAndSound)

        // 每轮之间正常投 4 秒：一条会话（三轮）活过 10 秒，编排器就不把接连的重连当成「连不稳」累计起来
        // （`SessionCoordinator.stableAfter`；每条会话不到 10 秒就断、接连九次的话，它会结束这次投屏）。
        let (restarts, notes) = try await soak(rig, rounds: rounds, troubles: Trouble.allCases, calm: 4)
        print(
            "一次投屏 \(rounds) 轮（重连 \(restarts) 次），到第 \(Int(rig.nowSeconds)) 秒；各主题的记录："
                + notes.joined(separator: "，"))
        XCTAssertEqual(restarts, rounds / 3)
        let invites = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1 + restarts, "只有车机应用关掉再开的那几轮才重新邀请")
        await rig.finish("一次投屏 \(rounds) 轮")
    }

    /// 同一条会话连着投很久（平时约 6 分钟，全轮数约 4 小时的虚拟时间），中间司机切走再回来、车机重建画面的
    /// 口，一轮一轮地来，每轮之间正常投 10 秒。全程是同一条会话、没有再发邀请；判活的两种心跳一直有来有回；
    /// 没有哪样东西越攒越多。
    func testOneSessionLastingHoursWithTripsAndRebuildsPilesNothingUp() async throws {
        let rounds = StressRounds.count(full: 1200, quick: 30)
        let rig = Rig()
        try await rig.start()
        try await rig.run(1.0, .pictureAndSound)

        let (restarts, notes) = try await soak(rig, rounds: rounds, troubles: [.trip, .rebuild], calm: 10)
        print(
            "一条会话 \(rounds) 轮，到第 \(Int(rig.nowSeconds)) 秒；各主题的记录：" + notes.joined(separator: "，"))
        XCTAssertEqual(restarts, 0)
        XCTAssertEqual(rig.phases, ["出画面"], "手机全程在「正在出画面」")
        let invites = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "没有再发邀请")
        await assertDecodable(rig, "一条会话 \(rounds) 轮")
        await rig.finish("一条会话 \(rounds) 轮")
    }

    // MARK: - 车机在别的界面时停止、再投

    /// 车机在别的界面时用户停止投屏：收得干净。马上再投：这次的邀请是用户要的，车机应用被叫到前台、画面出来。
    func testStoppingAndCastingAgainWhileTheCarIsOnAnotherScreen() async throws {
        let rig = Rig()
        try await rig.start()
        try await rig.run(1.0, .pictureAndSound)
        try await rig.carLeaves()
        try await rig.run(2.0, .soundOnly)
        let firstCast = await rig.pictures().count

        try await rig.guarded("停止投屏") { await rig.controller.stopCasting() }
        let stopped = await rig.controller.snapshot
        XCTAssertNil(stopped.session, "停止之后没有会话")
        try await rig.run(0.5, .whatever)
        for link in rig.faults.links() { await link.releasePeer() }
        let census = await rig.faults.settledCensus()
        XCTAssertTrue(census.isQuiet, "停止之后还剩 \(census)；\(rig.faults.leftovers().joined(separator: "；"))")
        let hijacksBefore = await rig.car.mirror.foregroundHijacks
        XCTAssertEqual(hijacksBefore, 0, "停止不会把车机应用拉回前台")

        let (controller, sink) = (rig.controller, rig.sink)
        let casting = Task { try await controller.cast(toHost: "car", port: 10930, via: sink.id) }
        var waited = 0.0
        while !(await rig.isStreaming()) {
            XCTAssertLessThan(waited, 10, "再投 10 秒内应当出画面；阶段 \(rig.phases)")
            guard waited < 10 else { break }
            try await rig.step(.whatever)
            waited += 0.05
        }
        try await casting.value
        try await rig.run(1.0, .pictureAndSound)

        let second = Array(await rig.pictures().dropFirst(firstCast))
        XCTAssertEqual(second.first?.keyframe, true, "再投的第一帧是关键帧")
        XCTAssertGreaterThanOrEqual(second.count, 20)
        let (invites, hijacks) = await (rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks)
        XCTAssertEqual(invites, 2, "两次投屏各一个邀请")
        XCTAssertEqual(hijacks, 1, "再投的邀请把车机应用叫到了前台（这次是用户要的）")
        XCTAssertEqual(rig.source.startCount, 2)
        await assertDecodable(rig, "停止再投")
        await rig.finish("停止再投")
    }

    // MARK: - 车机应用刚起来的头一次连接

    /// 发起投屏，一步一步拨钟到出画面为止；返回从发起到出画面用了多少虚拟时间（秒）。`limit` 秒内没出画面就报错。
    ///
    /// - Parameter carWaits: 这条会话车机在连控制口之前要多等一段（`mirrorDelays`）：等它挂上那个定时器再拨钟，
    ///   量出来的才是从发起算起的。
    private func castAndStepUntilStreaming(
        _ rig: Rig, _ what: String, carWaits: Bool, limit: Double = 10
    ) async throws -> Double {
        let (controller, sink, car) = (rig.controller, rig.sink, rig.car)
        let (began, waits) = (rig.nowSeconds, car.mirrorDelaysBegun)
        let casting = Task { try await controller.cast(toHost: "car", port: 10930, via: sink.id) }
        if carWaits {
            try await waitUntil("\(what)：车机握完业务口，开始等了") { car.mirrorDelaysBegun == waits + 1 }
        }
        while !(await rig.isStreaming()) {
            guard rig.nowSeconds - began < limit else {
                casting.cancel()
                throw WaitTimeout(description: "\(what)：\(limit) 秒内没出画面；阶段 \(rig.phases)")
            }
            try await rig.step(.whatever)
        }
        try await casting.value
        return rig.nowSeconds - began
    }

    /// 实车上较新的车机应用起来之后的头一条会话：业务口两条握完手，它要多等约 5 秒才来连控制口。手机这头
    /// 就等着——握手的时限是 10 秒——不报失败、不再发邀请，第 5 秒出画面，之后照常。停止再投是第二条会话，
    /// 车机不等，一秒之内出画面。
    func testTheFirstCastAfterTheCarAppStartsWaitsOutItsFiveSeconds() async throws {
        let rig = Rig(mirrorDelays: [VirtualEasyConnCar.measuredFirstSessionMirrorDelay])
        let first = try await castAndStepUntilStreaming(rig, "头一次投", carWaits: true)
        XCTAssertEqual(first, 5.0, accuracy: 0.001, "头一次：车机等满 5 秒才来连控制口，连上就出画面")
        XCTAssertEqual(rig.car.mirrorDelaysBegun, 1)
        try await rig.run(1.0, .pictureAndSound)
        let invites = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "等的那 5 秒里没有再发邀请")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.handshake.timeout").count, 0)
        XCTAssertEqual(rig.phases.last, "出画面")
        XCTAssertFalse(rig.phases.contains("重连"), "没有当成失败去重连；阶段 \(rig.phases)")
        let firstCast = await rig.pictures().count
        XCTAssertGreaterThanOrEqual(firstCast, 20)

        try await rig.guarded("停止投屏") { await rig.controller.stopCasting() }
        try await rig.run(0.5, .whatever)
        for link in rig.faults.links() { await link.releasePeer() }
        let second = try await castAndStepUntilStreaming(rig, "停止再投", carWaits: false)
        XCTAssertLessThan(second, 1.0, "第二条会话车机不等")
        XCTAssertEqual(rig.car.mirrorDelaysBegun, 1)
        try await rig.run(1.0, .pictureAndSound)
        await assertDecodable(rig, "头一次连接等 5 秒")
        await rig.finish("头一次连接等 5 秒")
    }

    /// 车机头一次连接正等着那 5 秒（业务口握完手、控制口还没来连）的时候用户点停止：当场停，不等握手的时限，
    /// 也不等车机那 5 秒；收得干净。马上再投：车机发现上一次断了、回到空闲，新的邀请照常接，一秒内出画面
    /// （这是它的第二条会话，不再等）。上一次留下的那一段等待到点时什么都不动。
    func testStoppingWhileTheCarIsInItsFiveSecondWaitStopsAtOnceAndTheNextCastWorks() async throws {
        let rig = Rig(mirrorDelays: [VirtualEasyConnCar.measuredFirstSessionMirrorDelay])
        let (controller, sink, car) = (rig.controller, rig.sink, rig.car)
        let casting = Task { try? await controller.cast(toHost: "car", port: 10930, via: sink.id) }
        try await waitUntil("车机握完业务口，开始等了") { car.mirrorDelaysBegun == 1 }
        try await rig.run(2.0, .whatever)
        let streaming = await rig.isStreaming()
        XCTAssertFalse(streaming, "前提——车机还在等，手机这头握手没走完")

        let took = await stopTakes(rig)
        XCTAssertEqual(try XCTUnwrap(took, "点了停止 8 秒还没返回"), 0, accuracy: 0.0101, "握手途中点停止：当场返回")
        await casting.value
        let stopped = await rig.controller.snapshot
        XCTAssertNil(stopped.session, "停止之后没有会话")
        try await rig.run(0.5, .whatever)
        for link in rig.faults.links() { await link.releasePeer() }
        let census = await rig.faults.settledCensus()
        XCTAssertTrue(census.isQuiet, "停止之后还剩 \(census)；\(rig.faults.leftovers().joined(separator: "；"))")

        // 再投：第二条会话，车机不等。走过上一次那段等待到点的时刻（第 5 秒）也没有事。
        let second = try await castAndStepUntilStreaming(rig, "停止再投", carWaits: false)
        XCTAssertLessThan(second, 1.0, "第二条会话车机不等")
        try await rig.run(until: 6.5, .pictureAndSound)
        XCTAssertEqual(car.mirrorDelaysBegun, 1)
        let invites = await car.mirror.invitesAnswered
        XCTAssertEqual(invites, 2, "两次投屏各一个邀请")
        XCTAssertEqual(rig.phases.last, "出画面")
        await assertDecodable(rig, "等的时候点停止再投")
        await rig.finish("等的时候点停止再投")
    }

    // MARK: - 点停止的时候链路正卡着

    /// 点停止的那一刻，哪些发送正卡着。
    private enum Jam: String, CaseIterable {
        case goodbyeOnly = "写声音的任务闲着，业务口一个字节都写不进去"
        case writerBeforeAnyByte = "写声音的任务卡在一包的开头"
        case writerHalfway = "写声音的任务卡在一包的中间"
        case twoKindsOfSound = "声明过两种声音，写声音的任务闲着，业务口一个字节都写不进去"
        case everything = "四条连接都写不进去，声明过两种声音，画面和声音各卡着一包"

        /// 点停止到返回，虚拟钟上该走多久（秒）。
        var stopTakes: Double {
            switch self {
            case .goodbyeOnly: return 0.1
            case .writerBeforeAnyByte: return 0.1
            case .writerHalfway: return 0.1
            case .twoKindsOfSound: return 0.1
            case .everything: return 0.2
            }
        }
    }

    /// 点停止到 `stopCasting()` 返回，虚拟钟走了多久（一步 10 毫秒）。`limit` 秒还没返回就不等了，返回 nil。
    private func stopTakes(_ rig: Rig, limit: Double = 8) async -> Double? {
        let controller = rig.controller
        let begun = rig.nowSeconds
        let stopping = Outcome { await controller.stopCasting() }
        while rig.nowSeconds - begun < limit {
            await rig.settle()
            if stopping.isDone { return rig.nowSeconds - begun }
            rig.clock.advance(by: .milliseconds(10))
        }
        return nil
    }

    /// 链路卡着（对端不收，发送缓冲满了，连接还没被判成断）的时候用户点停止：不等哪一次卡住的发送到它的停滞
    /// 时限（5 秒）。收尾是在一个已经取消的任务里做的，卡着的每一次发送只再等一个宽限（0.1 秒）就放手：
    /// - 写声音的任务手上那一包：一个宽限；
    /// - 收尾补给车机的「停止声音」，声明过几种就是几句：写不进去的每句一个宽限；
    /// - 编排器手上卡着的那一帧画面：一个宽限。
    ///
    /// 一条连接上只等得到头一个宽限：卡着的那一次发送放手的同时这条连接作废，后面要在它上面发的当场失败。
    /// 所以业务口不管声明过几种声音都是一个宽限，四条口都卡着时是业务口一个加视频口一个。假链路在这一点上
    /// 原来比真适配器宽（卡在一包开头的发送放手之后连接照旧能用，后面每一句各等一个宽限，量到 0.2 / 0.2 /
    /// 0.4 秒），和真适配器对齐之后是现在这几个数。
    func testStoppingWhileSendsAreStuckWaitsOnlyTheCancelGraceForEach() async throws {
        var lines: [String] = []
        for jam in Jam.allCases {
            let what = jam.rawValue
            let rig = Rig()
            try await rig.start()
            try await rig.run(1.0, .pictureAndSound)
            let downlink = try XCTUnwrap(rig.faults.links(.accepted("phone:10922", ordinal: 1)).first)
            let ours = rig.faults.links().filter { $0.id.endpoint.hasPrefix("phone:") }
            var stuck = 0
            switch jam {
            case .goodbyeOnly:
                downlink.stallSends()
            case .writerBeforeAnyByte:
                downlink.stallSends()
                rig.source.emitAudio()
                stuck = 1
            case .writerHalfway:
                downlink.stallSends(afterBytes: 10)
                rig.source.emitAudio()
                stuck = 1
            case .twoKindsOfSound, .everything:
                let before = await rig.sounds().count
                rig.source.emitAudio(on: .alternate, sampleRate: 16000, channels: 1, mark: 0x5A)
                try await waitUntil("\(what)：另一种声音到了车机（声明过了）") { await rig.sounds().count > before }
                guard jam == .everything else {
                    downlink.stallSends()
                    break
                }
                XCTAssertEqual(ours.count, 4, "\(what)：前提——手机这头四条连接")
                for link in ours { link.stallSends() }
                // 先出声音（写声音的任务卡住），再出画面（编排器卡在这一帧上）：反过来的话声音排在画面后面，到不了
                // 写声音的任务手里。
                rig.source.emitAudio()
                await rig.settle()
                rig.source.emitVideo()
                stuck = 2
            }
            await rig.settle()
            XCTAssertEqual(rig.faults.census.parkedSends, stuck, "\(what)：前提——卡着的发送")

            let took = await stopTakes(rig)
            lines.append("\(what)：\(Self.seconds(took))")
            XCTAssertEqual(
                try XCTUnwrap(took, "\(what)：点了停止 8 秒还没返回"), jam.stopTakes, accuracy: 0.0101,
                "\(what)：点停止到返回")
            await rig.finish(what)
        }
        print("链路卡着时点停止，到返回用了（虚拟钟）：\n  " + lines.joined(separator: "\n  "))
    }

    // MARK: - 随机的来回

    private struct Dice {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func between(_ low: Int, _ high: Int) -> Int { low + Int(next() % UInt64(high - low + 1)) }
    }

    private func environmentCount(_ name: String, default fallback: Int) -> Int {
        ProcessInfo.processInfo.environment[name].flatMap(Int.init) ?? fallback
    }

    /// 带种子的随机来回：每趟在投屏页面待多久、在别的界面待多久、回来时换不换尺寸都是随机的。
    /// 不管怎么来回：同一条会话、没有邀请、车机应用不被拉回前台、声音一包不少、画面每一帧都解得了、首帧校验一帧不拒；
    /// 定时器不随趟数增长；收尾后什么都不剩。种子与趟数可用环境变量给（`CASTLINK_SOAK_FIRST_SEED`、
    /// `CASTLINK_SOAK_SEEDS`、`CASTLINK_SOAK_STEPS`），失败时打出种子和动作记录。
    func testSeededRandomTripsKeepOneSessionAndLeaveNothingBehind() async throws {
        let seeds = environmentCount("CASTLINK_SOAK_SEEDS", default: 1)
        let first = environmentCount("CASTLINK_SOAK_FIRST_SEED", default: 1)
        let trips = environmentCount("CASTLINK_SOAK_STEPS", default: 16)
        for seed in first..<(first + max(1, seeds)) {
            var journal: [String] = []
            do {
                try await randomTrips(seed: UInt64(seed), trips: trips, journal: &journal)
            } catch {
                XCTFail("种子 \(seed)（\(trips) 趟）：\(error)\n动作记录：\n  " + journal.joined(separator: "\n  "))
                return
            }
        }
    }

    private func randomTrips(seed: UInt64, trips: Int, journal: inout [String]) async throws {
        var dice = Dice(state: seed)
        let sizes = [(1908, 672), (1280, 720), (800, 480)]
        var size = 0
        let rig = Rig()
        try await rig.start()
        try await rig.run(0.5, .pictureAndSound)
        let timersAtStart = (rig.clock.pendingCount, rig.clock.fixturePendingCount)

        for trip in 1...trips {
            let (showing, away) = (dice.between(1, 12), dice.between(0, 30))
            let resize = dice.between(0, 2) == 0
            if resize { size = (size + dice.between(1, 2)) % sizes.count }
            journal.append(
                "第 \(trip) 趟：在投屏页面 \(showing) 步，切走，报到后台之后 \(away) 步，"
                    + (resize ? "按 \(sizes[size].0)×\(sizes[size].1) 回来" : "回来"))
            try await rig.run(Double(showing) * 0.05, .pictureAndSound)
            let before = await rig.pictures().count
            try await rig.carLeaves()
            try await rig.run(Double(away) * 0.05, .soundOnly)
            let during = await rig.pictures().count
            guard during == before else {
                throw WaitTimeout(description: "第 \(trip) 趟：车机在别的界面时收到了 \(during - before) 帧画面")
            }
            let emittedBeforeReturn = rig.source.emittedFrames
            if resize {
                try await rig.carReturns(width: sizes[size].0, height: sizes[size].1)
            } else {
                try await rig.carReturns()
            }
            try await rig.step(.pictureAndSound)
            let fresh = await rig.pictures().dropFirst(before).first { $0.sequence >= emittedBeforeReturn }
            guard fresh?.keyframe == true, fresh?.sequence == emittedBeforeReturn else {
                throw WaitTimeout(
                    description: "第 \(trip) 趟：回来之后的第一帧新画面应当是关键帧，实际 \(String(describing: fresh))")
            }
        }

        try await rig.run(0.5, .pictureAndSound)
        let what = "种子 \(seed)"
        XCTAssertEqual(rig.phases, ["出画面"], "\(what)：手机全程在「正在出画面」")
        let (invites, hijacks, audioStarts) = await (
            rig.car.mirror.invitesAnswered, rig.car.mirror.foregroundHijacks, rig.car.mirror.audioStarts
        )
        XCTAssertEqual(invites, 1, "\(what)：全程只有开头那一次邀请")
        XCTAssertEqual(hijacks, 0, "\(what)：车机应用没有被拉回前台")
        XCTAssertEqual(audioStarts, 1, "\(what)：声音没有重新开始过")
        let sounds = await rig.sounds()
        XCTAssertEqual(
            sounds, (0..<rig.soundCount).map { ScriptedSource.audioPayload($0) }, "\(what)：声音一包不少、次序不乱")
        await assertDecodable(rig, what)
        XCTAssertEqual(rig.source.startCount, 1, "\(what)：内容源没有被重新启动")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.background").count, trips, "\(what)")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.foreground").count, trips, "\(what)")
        let timersAtEnd = (rig.clock.pendingCount, rig.clock.fixturePendingCount)
        XCTAssertEqual(timersAtEnd.0, timersAtStart.0, "\(what)：挂着的定时器不随趟数增长")
        XCTAssertEqual(timersAtEnd.1, timersAtStart.1, "\(what)：车机那头挂着的定时器也不增长")
        await rig.finish(what)
    }
}
