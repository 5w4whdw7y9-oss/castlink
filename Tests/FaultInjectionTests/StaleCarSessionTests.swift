import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 「我们已经断了、车机还以为连着」的那段窗口。
///
/// 网络断几秒又恢复。手机这头已经把会话拆了（连通性监听报了掉线，或者自己判活到点），可是拆的时候网络不通，
/// 车机什么都没收到。车机那头照真接收端的实测行为来（`VirtualEasyConnCar` 的保真开关）：
/// - 视频口静默满 10.08 秒它才自己断开；
/// - 会话还在的时候来的邀请，它照样应答，但不反连；
/// - 发现断开之后还有 100 毫秒不理邀请。
///
/// 走真控制器，重连参数是产品的（最多连续失败 8 次、退避 250 毫秒起、5 秒封顶），亿连宿也都是产品默认值
/// （判活 6 秒、再邀请前冷却 200 毫秒、邀请里连接和等应答各只等 1 秒、等不到就换一条连接再邀、
/// 邀请没换来反连就每 500 毫秒重发一次、握手时限 10 秒）。
/// 时间全部走虚拟时钟：每步 50 毫秒，每步之后等各方把手上的事做完再拨下一步。
///
/// 断言：投屏不会因此结束；重新出来的画面解得出来。量：网络恢复之后多久重新出画面。
///
/// 网络怎么个断法，摆了两种：
/// - **照测试台真接收端的实测**：连接没断，只是几秒钟不通
///   （`FaultInjectingFabric.beginOutage()`）。断 2–6 秒两头都扛得过去，不用重连；断得更久，手机这头判活到点、
///   拆了会话，网络一恢复车机就得知旧连接没了（实测 0.07–0.73 秒），随即放手。断网期间发起的那次邀请
///   下落如何，三种都摆：
///   - 连接请求在路上，网络恢复时接着连上（真套接字会重传连接请求）；
///   - 连接请求丢了、救不回来，卡到传输的连接时限（真 Wi-Fi 上重传也没赶上的情形）；
///   - 连接当场连到一个转发层上，邀请发出去没人应，几秒后转发层放手（测试台经模拟器的端口转发就是这样，
///     那里量到 5.5 秒）。
/// - **最坏的情形**：旧连接再也恢复不了，手机的结束通知永远到不了车机，车机只能靠自己的 10.08 秒发现。
final class StaleCarSessionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        QuietPoint.shared.install()
    }

    override func tearDown() {
        QuietPoint.shared.remove()
        super.tearDown()
    }

    enum Outage: String, CaseIterable {
        case reported = "热点掉了，连通性监听报了掉线"
        case silent = "链路不通，没人报，靠判活发现"
    }

    enum Network {
        /// 旧连接再也恢复不了（黑洞），结束通知到不了车机。
        case deadForGood
        /// 连接没断，网络恢复后接上；断网期间发起的连接请求按给定的办法处理。
        case recovers(FaultInjectingFabric.PendingConnects)
        /// 连接没断，网络恢复后接上；断网期间发起的连接当场连到一个转发层上，它过这么久放手。
        case recoversBehindAProxy(givesUpAfter: TimeSpan)
        /// 真机上量到的那一种闪断（系统自己那套网络栈）：网卡一掉，正在往外写的那条连接
        /// （视频口）被系统当场废掉；链路连回来的那一刻又废掉 `lostOnReturn` 里的那几条（那一遍是手机问、
        /// 车机答的那条业务口）；其余的没在写，挺过来了。地址要再过 100 毫秒才配好，这之前关连接，结束通知
        /// 到不了车机，也不再重发。车机那头四条都还「连着」。
        case blip(lostOnReturn: [Lane])
    }

    /// 会话的连接：车机问手机答的那条业务口、手机问车机答的那条业务口、控制口。
    enum Lane {
        case c2p, p2c, control
    }

    private static let stepNanos: Int64 = 50_000_000

    private final class Rig: @unchecked Sendable {
        let clock = VirtualClock()
        let faults: FaultInjectingFabric
        let link = VirtualConnectivityMonitor()
        let car: VirtualEasyConnCar
        let source = ScriptedSource()
        let sink: EasyConnReverseSink
        let notes = RecordingNotes()
        let controller: CastController

        /// - Parameters:
        ///   - partialDrops: 只断了一部分连接时车机多久放手（见 `VirtualEasyConnCar.PartialDropTimes`）；
        ///     不给就是任何一条断了 100 毫秒放手。
        ///   - sink: 被测的亿连宿；不给就是产品默认值的那一个。
        ///   - carRebuildsMirror: 车机认不认「画面的口被手机关了只重建画面」（真接收端认）：认的话控制口被
        ///     手机关掉，它不拆会话，过一会儿自己把两条口连回来——按「它那头视频口还开着」的实测值，1.56 秒；
        ///     控制口上每秒一个心跳也照真的来。
        ///   - doorShutWhileBusy: 车机占着会话的时候邀请口不听、连它被拒（实车上较新的车机应用）；默认是测试台上较旧的那一版那样
        ///     连得上、只应答不执行。
        ///   - networkSaysWhy: 手机这头的网络说不说得出「没连上是因为什么」（真的套接字说得出；内存网络说不出）。
        init(
            partialDrops: VirtualEasyConnCar.PartialDropTimes? = nil,
            sink: EasyConnReverseSink = EasyConnReverseSink(), carRebuildsMirror: Bool = false,
            doorShutWhileBusy: Bool = false, networkSaysWhy: Bool = false
        ) {
            self.sink = sink
            let wire = InMemoryFabric(clock: clock)
            faults = FaultInjectingFabric(wire, clock: clock, seed: 1)
            faults.reportsWhyNotConnected = networkSaysWhy
            // 屏参用一台宽屏车机的；一直拉帧（会话一直「连着」）；两个保真开关都按实测值开。
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                videoSilenceTimeout: VirtualEasyConnCar.measuredVideoSilenceTimeout,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                partialDropTimes: partialDrops, refusesInvitesWhileInSession: doorShutWhileBusy,
                controlHeartbeatInterval: carRebuildsMirror
                    ? VirtualEasyConnCar.measuredControlHeartbeatInterval : nil,
                mirrorRebuildDelay: carRebuildsMirror
                    ? VirtualEasyConnCar.measuredMirrorRebuildDelayWithVideoStillOpen : nil)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(seed: 2), fabric: wire))
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 1), fabric: faults, connectivity: link,
                notes: notes)
            let source = self.source
            controller = CastController(
                CastEnvironment(
                    runtime: runtime, sinks: [sink],
                    sources: [SourceOption(id: SourceID("scripted")) { source }],
                    store: InMemoryKeyValueStore()))
        }

        var nowSeconds: Double { Double(clock.now().nanos) / 1e9 }

        func phase() async -> SessionPhase? { await controller.snapshot.session?.phase }

        func isStreaming() async -> Bool {
            if case .streaming? = await phase() { return true }
            return false
        }

        /// 车机按次序收到的画面帧号（读不出来的记成 -1）与是否关键帧。
        func pictures() async -> [(sequence: Int, keyframe: Bool)] {
            await car.recorder.frames.compactMap { frame -> (sequence: Int, keyframe: Bool)? in
                guard case .video(let video) = frame else { return nil }
                guard let read = ScriptedFrames.read(video.annexB) else { return (-1, false) }
                return (read.sequence, read.keyframe)
            }
        }

        /// 各方此刻的进度摘成几个数：连续几次读到的都一样，就当这一步的事都做完了。只在数不了任务片段的时候
        /// 用（`QuietPoint` 没装上，比如不在 Linux 上）。
        private func fingerprint() async -> [Int] {
            let links = faults.summary()
            return [
                links.count, links.reduce(0) { $0 + $1.sends }, links.reduce(0) { $0 + $1.receives },
                links.reduce(0) { $0 + $1.bytesSent + $1.bytesReceived }, clock.pendingCount,
                await car.mirror.invitesAnswered, await car.recorder.videoCount(),
            ]
        }

        private func settle() async {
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

        /// 虚拟时间走一步：拨钟；在出画面的话出一帧（真的源在没人取的时候不攒帧）；等各方做完。
        func step() async {
            clock.advance(by: TimeSpan(nanos: StaleCarSessionTests.stepNanos))
            if await isStreaming() { source.emitVideo() }
            await settle()
        }

        func run(seconds: Double) async {
            let steps = Int((seconds * 1e9 / Double(StaleCarSessionTests.stepNanos)).rounded())
            for _ in 0..<steps { await step() }
        }

        /// 车机连回来的连接里，这个端口上最新的第 `index` 条（会话里车机在业务口上先后连两条：第一条是
        /// 车机问、手机答的，第二条是手机问、车机答的）。
        func carLink(port: Int, _ index: Int = 0) -> FaultyLink? {
            let onPort = faults.links().filter {
                $0.id.role == .accepted && $0.id.endpoint.hasSuffix(":\(port)")
            }
            let perSession = port == 10922 ? 2 : 1
            let latest = onPort.suffix(perSession)
            return latest.count == perSession ? latest[latest.startIndex + index] : nil
        }
    }

    private struct Measurement {
        /// 断网之后多久手机发现（离开「正在出画面」）。
        var noticedAfter: Double?
        /// 网络恢复之后多久车机重新收到画面（重连时宿先补发上一个关键帧，这是它到的时刻）。
        var pictureAfterRestore: Double?
        /// 网络恢复之后多久车机收到断网之后才出的新画面。
        var livePictureAfterRestore: Double?
        var invitesAnswered = 0
        var invitesIgnored = 0
        var worstAttempt = 0
        /// 断网之后的那些次连接里，宿自己记的：邀请的「连接」这一步、「等应答」这一步各放弃过几次。
        var connectStepsAbandoned = 0
        var answerStepsAbandoned = 0
        /// 宿收尾时先没关、留着的连接：为什么留（记录里的 `why`），后来是谁关的（`by`）。
        var held: [String] = []
        var heldClosedBy: [String] = []
        /// 车机照「只重建画面」动过几次手。
        var mirrorRebuilds = 0
        /// 宿记的 `easyconn.mirror.nudged` 笔数。
        var nudges = 0
    }

    /// - Parameters:
    ///   - reportedAfter: 连通性监听在断网之后过多久才报掉线（真的监听要去抖）；只在 `outage` 是报了的那种时用。
    ///   - partialDrops: 只断了一部分连接时车机多久放手；不给就是任何一条断了 100 毫秒放手。
    ///   - sink: 被测的亿连宿；不给就是产品默认值的那一个。
    private func measure(
        _ outage: Outage, seconds: Double, network: Network = .deadForGood, reportedAfter: Double = 0,
        partialDrops: VirtualEasyConnCar.PartialDropTimes? = nil,
        sink: EasyConnReverseSink = EasyConnReverseSink(), carRebuildsMirror: Bool = false,
        doorShutWhileBusy: Bool = false, networkSaysWhy: Bool = false
    ) async throws -> Measurement {
        let what = "\(outage.rawValue)，\(String(format: "%g", seconds)) 秒后恢复"
        let rig = Rig(
            partialDrops: partialDrops, sink: sink, carRebuildsMirror: carRebuildsMirror,
            doorShutWhileBusy: doorShutWhileBusy, networkSaysWhy: networkSaysWhy)
        try await rig.controller.cast(toHost: "car", port: 10930, via: rig.sink.id)
        try await waitUntil("\(what)：先出画面") { await rig.isStreaming() }
        await rig.run(seconds: 1)
        let before = await rig.pictures()
        XCTAssertGreaterThanOrEqual(before.count, 15, "\(what)：前提——断网之前画面在走")
        let lastSequenceBefore = before.map(\.sequence).max() ?? -1
        let answeredBefore = await rig.car.mirror.invitesAnswered
        let ignoredBefore = await rig.car.mirror.invitesIgnored
        let notesBefore = rig.notes.notes.count

        // 断网。
        switch network {
        case .deadForGood:
            // 已有的连接全部变成黑洞，新的连接请求石沉大海。
            await rig.faults.cutAll(.blackhole)
            rig.faults.swallowConnects(to: "car:10930")
        case .recovers:
            rig.faults.beginOutage()
        case .recoversBehindAProxy(let patience):
            rig.faults.beginOutage(connects: .acceptedByProxy(givesUpAfter: patience))
        case .blip:
            rig.faults.beginOutage(closes: .neverReachPeer)
            let video = try XCTUnwrap(rig.carLink(port: 10710), "\(what)：前提——视频口那条连接在")
            await video.cut(.lostLocally)
        }
        let cutAt = rig.nowSeconds
        var reported = false
        func reportIfDue() {
            guard outage == .reported, !reported, rig.nowSeconds - cutAt >= reportedAfter - 1e-6 else {
                return
            }
            reported = true
            rig.link.set(.down)
        }
        reportIfDue()
        var result = Measurement()

        func observe() async {
            switch await rig.phase() {
            case .streaming?: break
            case .reconnecting(let attempt, _)?:
                result.worstAttempt = max(result.worstAttempt, attempt)
                fallthrough
            default:
                if result.noticedAfter == nil { result.noticedAfter = rig.nowSeconds - cutAt }
            }
        }

        while rig.nowSeconds - cutAt < seconds - 1e-6 {
            await rig.step()
            reportIfDue()
            await observe()
        }
        let duringOutage = await rig.pictures().count
        XCTAssertEqual(duringOutage, before.count, "\(what)：断网期间车机收不到画面")

        // 网络恢复。
        switch network {
        case .deadForGood:
            // 挂着的连接请求接着连上，之后的照常；旧连接不会再活过来。
            rig.faults.stopSwallowingConnects()
        case .recovers(let pendingConnects):
            await rig.faults.endOutage(pendingConnects: pendingConnects)
        case .recoversBehindAProxy:
            await rig.faults.endOutage()
        case .blip(let lostOnReturn):
            // 链路连回来的那一刻又废掉几条（已经被我们自己关掉的不受影响）；地址再过 100 毫秒才配好，
            // 这 100 毫秒里网还是不通的（真机上量到几十到一百多毫秒）。
            for lane in lostOnReturn {
                switch lane {
                case .c2p: await rig.carLink(port: 10922, 0)?.cut(.lostLocally)
                case .p2c: await rig.carLink(port: 10922, 1)?.cut(.lostLocally)
                case .control: await rig.carLink(port: 10711)?.cut(.lostLocally)
                }
            }
            await rig.run(seconds: 0.1)
            await observe()
            await rig.faults.endOutage()
        }
        if reported { rig.link.set(.up) }
        let restoredAt = rig.nowSeconds
        while rig.nowSeconds - restoredAt < 30, result.livePictureAfterRestore == nil {
            await rig.step()
            await observe()
            let pictures = await rig.pictures()
            if pictures.count > before.count, result.pictureAfterRestore == nil {
                result.pictureAfterRestore = rig.nowSeconds - restoredAt
            }
            // 断网之后才出的新画面。手机拆过会话的话，只认关键帧：旧会话在断网那一刻写进缓冲的最后几帧，
            // 网络恢复时也会到车机（然后才是旧连接断开），那几帧不算「恢复」。
            let brokeUp = result.noticedAfter != nil
            if pictures.dropFirst(before.count).contains(where: {
                $0.sequence > lastSequenceBefore && ($0.keyframe || !brokeUp)
            }) {
                result.livePictureAfterRestore = rig.nowSeconds - restoredAt
            }
        }
        // 再走一秒，核对重新出来的画面：第一帧是关键帧，后面一帧接一帧。
        await rig.run(seconds: 1)
        result.mirrorRebuilds = await rig.car.mirror.mirrorRebuilds
        result.invitesAnswered = await rig.car.mirror.invitesAnswered - answeredBefore
        result.invitesIgnored = await rig.car.mirror.invitesIgnored - ignoredBefore
        for note in rig.notes.notes.dropFirst(notesBefore) {
            switch note.topic {
            case "easyconn.connected", "easyconn.invite.failed":
                result.connectStepsAbandoned += Int(note["connectTimeouts"] ?? "") ?? 0
                result.answerStepsAbandoned += Int(note["answerTimeouts"] ?? "") ?? 0
            case "easyconn.held": result.held.append(note["why"] ?? "")
            case "easyconn.held.closed": result.heldClosedBy.append(note["by"] ?? "")
            case "easyconn.mirror.nudged": result.nudges += 1
            default: break
            }
        }

        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.lastEnding, "\(what)：投屏不该因此结束")
        let streaming = await rig.isStreaming()
        XCTAssertTrue(streaming, "\(what)：最后应当在出画面，实际是 \(String(describing: snapshot.session?.phase))")
        XCTAssertNotNil(result.livePictureAfterRestore, "\(what)：恢复之后 30 秒内应当重新出画面")
        let recorded = await rig.car.recorder.frames.compactMap { frame -> Data? in
            guard case .video(let video) = frame else { return nil }
            return video.annexB
        }
        switch network {
        case .recovers, .recoversBehindAProxy:
            // 连接没断：旧会话在断网那一刻写进缓冲的最后几帧，网络恢复时照样到车机，接在断网前的画面后面；
            // 重连过的话，新会话再从关键帧开始。所以从头到尾每一帧都得接得上。
            var whole = ReceivedFrames()
            for frame in recorded { whole.accept(frame) }
            XCTAssertTrue(whole.firstIsKeyframe && whole.isClean, "\(what)：车机收到的全部画面 \(whole.summary)")
        case .deadForGood, .blip:
            var after = ReceivedFrames()
            for frame in recorded.dropFirst(before.count) { after.accept(frame) }
            XCTAssertTrue(after.firstIsKeyframe && after.isClean, "\(what)：重新出来的画面 \(after.summary)")
        }
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "\(what)：没有帧被车机的首帧尺寸检查丢掉")

        await rig.controller.stopCasting()
        for link in rig.faults.links() { await link.releasePeer() }
        let census = await rig.faults.settledCensus()
        XCTAssertTrue(
            census.isQuiet, "\(what)：收尾后还剩 \(census)；\(rig.faults.leftovers().joined(separator: "；"))")
        return result
    }

    private static func seconds(_ value: Double?) -> String {
        value.map { String(format: "%.2f 秒", $0) } ?? "没有"
    }

    /// 照测试台真接收端的实测：连接没断，只是不通。
    ///
    /// - 断 2 / 4 秒：两头都扛得过去，不重连、不发邀请，网络一恢复画面接着走，一帧不坏。
    /// - 断 7 / 9 秒（没人报，6 秒判活到点拆了会话）、或者连通性监听报了掉线：网络恢复后车机随即得知旧连接没了，
    ///   重连只挨一次「车机还没收完尾」的邀请，恢复后 1 秒内出新画面——前提是断网期间发起的那次连接接得上。
    func testAfterARecoverableOutageThePictureIsBackWithinASecond() async throws {
        var lines: [String] = []
        for seconds in [2.0, 4.0] {
            let result = try await measure(.silent, seconds: seconds, network: .recovers(.goThrough))
            lines.append(
                "没人报，断 \(Int(seconds)) 秒：没有重连；恢复后 \(Self.seconds(result.livePictureAfterRestore))画面接着走")
            XCTAssertNil(result.noticedAfter, "断 \(Int(seconds)) 秒：还没到判活时限，不该拆会话")
            XCTAssertEqual(result.invitesAnswered, 0, "断 \(Int(seconds)) 秒：不该重连")
            let live = try XCTUnwrap(result.livePictureAfterRestore)
            XCTAssertLessThan(live, 1, "断 \(Int(seconds)) 秒：网络恢复后画面应当马上接着走")
        }
        for (outage, seconds) in [(Outage.silent, 7.0), (.silent, 9.0), (.reported, 3.0), (.reported, 8.0)] {
            let result = try await measure(outage, seconds: seconds, network: .recovers(.goThrough))
            lines.append(
                "\(outage.rawValue)，断 \(Int(seconds)) 秒：手机在断网后 \(Self.seconds(result.noticedAfter))发现；"
                    + "恢复后 \(Self.seconds(result.livePictureAfterRestore))出新画面；"
                    + "车机应答了 \(result.invitesAnswered) 个邀请，其中 \(result.invitesIgnored) 个没有执行；"
                    + "连续失败最多 \(result.worstAttempt) 次")
            let live = try XCTUnwrap(result.livePictureAfterRestore)
            // 车机收完尾要 100 毫秒，这期间到的邀请不算数，下一次重发（500 毫秒）才连上。
            XCTAssertLessThan(live, 1.5, "\(outage.rawValue)，断 \(Int(seconds)) 秒：恢复后应当很快出新画面")
            XCTAssertLessThanOrEqual(result.worstAttempt, 1)
        }
        print("网络断了几秒又通了，连接没断（虚拟时钟，每步 50 毫秒）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 同上，但断网期间发起的那次连接救不回来（连接请求丢了，网络恢复后也接不上）。
    ///
    /// 邀请里「连上邀请端口」这一步只等 1 秒：等不到就放弃这条连接、换一条再邀，一直试到握手时限。所以网络
    /// 一恢复，下一条连接（最多再等 1 秒）就连上，画面在「断网时长加一两秒」回来，编排器只算一次失败（判活那次）。
    /// 这一步没有单独的时限时，那条救不回来的连接要卡满 10 秒的连接时限，画面到断网后 17 秒多才回来。
    ///
    /// 连通性监听报了掉线的不受这个影响：编排器等链路回来才去连，断网期间没有发起过连接。
    func testAConnectStartedDuringTheOutageThatCannotBeRescuedIsGivenUpAfterASecond() async throws {
        var lines: [String] = []
        for (outage, seconds) in [(Outage.silent, 7.0), (.silent, 9.0), (.reported, 3.0)] {
            let result = try await measure(outage, seconds: seconds, network: .recovers(.stayStuck))
            let live = try XCTUnwrap(result.livePictureAfterRestore)
            lines.append(
                "\(outage.rawValue)，断 \(Int(seconds)) 秒：手机在断网后 \(Self.seconds(result.noticedAfter))发现；"
                    + "恢复后 \(Self.seconds(live))出新画面（断网起 \(Self.seconds(seconds + live))）；"
                    + "连续失败最多 \(result.worstAttempt) 次；放弃过 \(result.connectStepsAbandoned) 次连接")
            switch outage {
            case .silent:
                // 不受打扰时是 0.75 秒。上限放到 2.5 秒：机器很忙时个别步子里各方还没做完钟就拨了，会晚一轮（1 秒）。
                // 要拦的是「卡满连接时限再重来」（恢复后 10 秒以上）。
                XCTAssertLessThan(live, 2.5, "没人报，断 \(Int(seconds)) 秒：网络恢复后一两秒内应当出新画面")
                XCTAssertLessThanOrEqual(result.worstAttempt, 1, "只有判活那一次算失败；卡住的连接在同一次握手里换掉")
                XCTAssertGreaterThanOrEqual(
                    result.connectStepsAbandoned, 1, "前提：断网期间确实有连接卡住、被放弃（否则这条什么都没验）")
            case .reported:
                XCTAssertLessThan(live, 1.5, "报了掉线，断 \(Int(seconds)) 秒：等链路回来才连，不该被卡住的连接拖累")
                XCTAssertEqual(result.worstAttempt, 0, "报了掉线：不算失败")
            }
        }
        print("断网期间发起的连接救不回来（每条连接只等 1 秒）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 测试台上量到的那一种：断网期间发起的邀请，连接当场连到模拟器的
    /// 转发层上，邀请发出去没人应，5.5 秒后转发层才放手。
    ///
    /// 邀请里「等应答」这一步也只等 1 秒：等不到就关掉这条连接、换一条再邀。网络一恢复，下一次邀请就有人应，
    /// 画面在「断网时长加一两秒」回来。这一步没有单独的时限时，手机一直等到转发层放手，测试台量到的是断网后
    /// 12.4–14 秒才回来（这里当时算出来是 12.75 秒）。
    func testAnInviteNobodyAnswersDuringTheOutageIsGivenUpAfterASecond() async throws {
        var lines: [String] = []
        for seconds in [7.0, 9.0] {
            let result = try await measure(
                .silent, seconds: seconds, network: .recoversBehindAProxy(givesUpAfter: .milliseconds(5500)))
            let live = try XCTUnwrap(result.livePictureAfterRestore)
            lines.append(
                "没人报，断 \(Int(seconds)) 秒：手机在断网后 \(Self.seconds(result.noticedAfter))发现；"
                    + "恢复后 \(Self.seconds(live))出新画面（断网起 \(Self.seconds(seconds + live))）；"
                    + "连续失败最多 \(result.worstAttempt) 次；等应答放弃过 \(result.answerStepsAbandoned) 次")
            // 同上一条：不受打扰时是 0.75 秒；要拦的是「等到转发层放手」（恢复后 3.5 秒以上）。
            XCTAssertLessThan(live, 2.5, "没人报，断 \(Int(seconds)) 秒：网络恢复后一两秒内应当出新画面")
            XCTAssertLessThanOrEqual(result.worstAttempt, 1, "只有判活那一次算失败；没人应的邀请在同一次握手里换掉")
            XCTAssertGreaterThanOrEqual(
                result.answerStepsAbandoned, 1, "前提：断网期间确实有邀请发出去没人应、被放弃（否则这条什么都没验）")
        }
        print("断网期间的邀请连到转发层上、没人应（等应答只等 1 秒；转发层 5.5 秒后放手）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 手机自己要离开网络的那一种（车载界面的源让手机重新连一次 Wi‑Fi，离开一秒多）：内容源事先说了，控制器
    /// 让亿连这条会话趁网还在先正常收场——车机收到了结束，当场放手——等内容源说连回来了再邀请。
    /// 不这样的话就是下面那条用例的样子：车机握着旧会话 10 秒，这期间的邀请只应答不执行（真机上
    /// 量到的也是 10 秒，从点开始到出画面 14.7 秒）。
    ///
    /// 断法取最坏的那一种（旧连接成了黑洞、再也恢复不了），断 1.3 秒，照真机上的次序：内容源说要重新连了，
    /// 0.3 秒后网才断。量：网络恢复、内容源说连完了之后多久车机重新出画面；车机有没有哪个邀请应答了却没执行。
    func testRestingTheSinkBeforeThePhoneLeavesTheNetworkBringsThePictureBackWithoutTheTenSecondWait()
        async throws
    {
        var lines: [String] = []
        for outage in Outage.allCases {
            let what = "内容源事先说了要重新连 Wi‑Fi；\(outage.rawValue)"
            let rig = Rig()
            try await rig.controller.cast(toHost: "car", port: 10930, via: rig.sink.id)
            try await waitUntil("\(what)：先出画面") { await rig.isStreaming() }
            await rig.run(seconds: 1)
            let before = await rig.pictures()
            XCTAssertGreaterThanOrEqual(before.count, 15, "\(what)：前提——之前画面在走")
            let answeredBefore = await rig.car.mirror.invitesAnswered
            let ignoredBefore = await rig.car.mirror.invitesIgnored

            // 内容源说要重新连 Wi‑Fi 了；网还在的 0.3 秒里，这条会话正常收场。
            rig.source.report(SourceActivity(isReconnectingWiFi: true, hasReconnectedWiFi: true))
            await rig.run(seconds: 0.3)
            let rested = await rig.phase()
            XCTAssertEqual(rested, .waitingForLink, "\(what)：接收端歇着，在等")
            // 从歇下来之后数起：内容源开口的那一刻已经发出去、还在路上的帧到得了车机（机器忙的时候，上面读
            // `before` 时它还没到），那是歇下来之前的画面。只会是一两帧；这 0.3 秒里要是一直在发，会多出 6 帧。
            let atRest = await rig.pictures().count
            XCTAssertLessThanOrEqual(atRest - before.count, 3, "\(what)：歇下来之后不再发画面，多出来的只有已经在路上的")

            // 断网 1.3 秒：旧连接成了黑洞，新的连接请求石沉大海。
            await rig.faults.cutAll(.blackhole)
            rig.faults.swallowConnects(to: "car:10930")
            if outage == .reported { rig.link.set(.down) }
            await rig.run(seconds: 1.3)
            let duringOutage = await rig.pictures().count
            XCTAssertEqual(duringOutage, atRest, "\(what)：这期间车机收不到画面")
            let invitedWhileAway = await rig.car.mirror.invitesAnswered - answeredBefore
            XCTAssertEqual(invitedWhileAway, 0, "\(what)：内容源说连完之前不去邀请")

            // 网络恢复，内容源说连完了。
            rig.faults.stopSwallowingConnects()
            if outage == .reported { rig.link.set(.up) }
            rig.source.report(SourceActivity(isReconnectingWiFi: false, hasReconnectedWiFi: true))
            let restoredAt = rig.nowSeconds
            var pictureAfterRestore: Double?
            while rig.nowSeconds - restoredAt < 15, pictureAfterRestore == nil {
                await rig.step()
                if await rig.pictures().count > atRest {
                    pictureAfterRestore = rig.nowSeconds - restoredAt
                }
            }
            await rig.run(seconds: 1)

            let back = try XCTUnwrap(pictureAfterRestore, "\(what)：恢复之后 15 秒内应当重新出画面")
            // 车机当场就放手了：恢复之后头一次邀请就执行，连上、补关键帧，一秒之内的事。上限放到 2 秒
            // （机器很忙时个别步子里各方还没做完钟就拨了）；要拦的是「等车机的 10 秒」。
            XCTAssertLessThan(back, 2, "\(what)：不该再等车机自己发现会话没了")
            let answered = await rig.car.mirror.invitesAnswered - answeredBefore
            let ignored = await rig.car.mirror.invitesIgnored - ignoredBefore
            XCTAssertEqual(ignored, 0, "\(what)：车机收到了结束，没有哪个邀请是应答了却不执行的")
            let snapshot = await rig.controller.snapshot
            XCTAssertNil(snapshot.lastEnding, "\(what)：投屏不该因此结束")
            let streaming = await rig.isStreaming()
            XCTAssertTrue(streaming, "\(what)：最后应当在出画面，实际是 \(String(describing: snapshot.session?.phase))")
            XCTAssertFalse(rig.notes.topics.contains("session.interrupted"), "\(what)：不算失败")
            var after = ReceivedFrames()
            let recorded = await rig.car.recorder.frames.compactMap { frame -> Data? in
                guard case .video(let video) = frame else { return nil }
                return video.annexB
            }
            for frame in recorded.dropFirst(atRest) { after.accept(frame) }
            XCTAssertTrue(after.firstIsKeyframe && after.isClean, "\(what)：重新出来的画面 \(after.summary)")
            let rejected = await rig.car.mirror.rejectedFrames
            XCTAssertEqual(rejected, 0, "\(what)：没有帧被车机的首帧尺寸检查丢掉")
            lines.append(
                "\(outage.rawValue)：恢复后 \(Self.seconds(back))车机重新有画面；车机应答了 \(answered) 个邀请，"
                    + "其中 \(ignored) 个没有执行")

            await rig.controller.stopCasting()
            for link in rig.faults.links() { await link.releasePeer() }
            let census = await rig.faults.settledCensus()
            XCTAssertTrue(
                census.isQuiet, "\(what)：收尾后还剩 \(census)；\(rig.faults.leftovers().joined(separator: "；"))")
        }
        print("手机离开网络之前先让接收端歇着（虚拟时钟，每步 50 毫秒）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 投着的时候 Wi‑Fi 闪了一下（见 `Network.blip`；车机按真接收端实测的规矩放手，见
    /// `VirtualEasyConnCar.PartialDropTimes`）。
    ///
    /// 会话是判了失败、或监听报了断才收尾的，那一刻网不通，关连接车机收不到。宿把四条连接先留着，下一次
    /// 邀请的连接连上了才关：车机收到业务口的关闭就放手，画面在网回来后两三秒回来，不用等它自己的 10 秒。
    /// 三种都摆：
    /// - 断 0.7 秒，监听去抖期内不报断，链路回来时手机问车机答的那条业务口也被废了，会话是自己判的失败
    ///   （真机上有一遍是这样）。挺过来的是车机问手机答的那条业务口和控制口，车机收到这两条的关闭 1.3 秒放手。
    /// - 断 4 秒，监听 2.5 秒时报了断，编排器当场收尾；挺过来的业务口同上。
    /// - 断 4 秒、报了断，两条业务口都挺过来了：车机收到手机问车机答的那条的关闭，0.3 秒放手。
    func testAfterABlipTheSurvivingConnectionsAreClosedOnceTheNetworkIsBackSoTheCarLetsGo() async throws {
        var lines: [String] = []
        // 断法；链路回来时又废掉的那几条；收尾的原因；车机收到关闭之后多久放手。
        typealias Case = (
            outage: Outage, seconds: Double, reportedAfter: Double, lost: [Lane], why: String, name: String,
            carLetsGoAfter: Double
        )
        let cases: [Case] = [
            (.silent, 0.7, 0, [.p2c], "failed", "车机问手机答的那条业务口和控制口挺过来了（闪断 0.7 秒）", 1.3),
            (.reported, 4, 2.5, [.p2c], "linkDown", "车机问手机答的那条业务口和控制口挺过来了", 1.3),
            (.reported, 4, 2.5, [.control], "linkDown", "两条业务口都挺过来了", 0.3),
        ]
        for (outage, seconds, reportedAfter, lost, why, name, carLetsGoAfter) in cases {
            let result = try await measure(
                outage, seconds: seconds, network: .blip(lostOnReturn: lost), reportedAfter: reportedAfter,
                partialDrops: .measured)
            let back = seconds + 0.1 + (try XCTUnwrap(result.livePictureAfterRestore))
            let what =
                "断 \(String(format: "%g", seconds)) 秒（\(outage == .reported ? "监听 2.5 秒时报了断" : "没人报")），\(name)"
            lines.append(
                "\(what)：手机在断网后 \(Self.seconds(result.noticedAfter))发现；断网起 \(Self.seconds(back))出新画面；"
                    + "车机应答了 \(result.invitesAnswered) 个邀请，其中 \(result.invitesIgnored) 个没有执行；"
                    + "连续失败最多 \(result.worstAttempt) 次")
            XCTAssertEqual(result.held, [why], "\(what)：收尾时连接先留着")
            XCTAssertEqual(
                result.heldClosedBy, ["invite", "connected"],
                "\(what)：邀请的连接连上了才关业务口和控制口，新会话建好了再关视频口")
            // 网回来（断网时长 + 0.1 秒）→ 邀请连上、关掉留着的 → 车机放手 → 下一次邀请（每 500 毫秒重发）
            // → 握手、补关键帧。上限给车机放手之后 1.5 秒（机器很忙时个别步子里各方还没做完钟就拨了）；
            // 要拦的是「等车机自己的 10 秒」。
            XCTAssertLessThan(back, seconds + 0.1 + carLetsGoAfter + 1.5, "\(what)：新画面回来得太晚")
            XCTAssertLessThanOrEqual(result.worstAttempt, 1, "\(what)：不该因此连着失败")
        }
        print("投着的时候 Wi‑Fi 闪了一下，一部分连接无声地没了（虚拟时钟，每步 50 毫秒）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 实车上较新的车机应用占着旧会话的时候邀请口不听，连它被拒（测试台上较旧的那一版是连得上、只应答不执行）。照实车
    /// 上一遍的时刻表摆：Wi‑Fi 掉 3.2 秒，监听 2.6 秒时报了断。那一遍里 Wi‑Fi 回来之后邀请连了 4 回、
    /// 回回被拒，留着的连接没有等到「邀请口连上了」，断线一共 11.4 秒。
    ///
    /// 被拒说明包到了车机又回来——网是通的，那一下就关留着的业务口和控制口。三种都摆：
    /// - 网络说得出「被拒了」，挺过来的是车机问手机答的那条业务口和控制口：被拒就关，车机 1.3 秒放手、重新听
    ///   邀请，断网起 5 秒出头出新画面。
    /// - 同样的断法，网络说不出原因（改之前就是这个样子：只认「邀请口连上了」）：等到车机自己的 10 秒到点它才
    ///   重新听，11 秒出头——和实车那一遍的 11.4 秒是一个数。
    /// - 网络说得出，可是三条都没挺过来：关了车机也收不到，还是等它自己的 10 秒——这一改救不了的。
    ///
    /// 实车那一遍是头一种还是第三种不知道（哪几条连接挺过了那 3.2 秒，记录里没有）。和实车不一样的一处：这里
    /// 会话是监听报了断才收尾的（`linkDown`），实车那一遍是掉的那一刻四条连接一起报错、会话自己判的失败
    /// （`failed`）；留着、被拒、关、车机放手这几步是一样的。
    func testAfterABlipACarWhoseInviteDoorIsShutWhileBusyIsLetGoAtTheFirstRefusal() async throws {
        var lines: [String] = []
        typealias Case = (saysWhy: Bool, lost: [Lane], name: String, closedBy: [String], rescued: Bool)
        let cases: [Case] = [
            (true, [.p2c], "网络说得出被拒了，业务口第一条和控制口挺过来", ["refused", "connected"], true),
            // 车机自己的 10 秒到点、重新听邀请之后，邀请口才连得上。
            (false, [.p2c], "网络说不出原因（改之前的样子），同样的断法", ["invite", "connected"], false),
            (true, [.p2c, .c2p, .control], "网络说得出被拒了，可是三条都没挺过来", ["refused", "connected"], false),
        ]
        for (saysWhy, lost, name, closedBy, rescued) in cases {
            let result = try await measure(
                .reported, seconds: 3.2, network: .blip(lostOnReturn: lost), reportedAfter: 2.6,
                partialDrops: .measured, doorShutWhileBusy: true, networkSaysWhy: saysWhy)
            let back = 3.2 + 0.1 + (try XCTUnwrap(result.livePictureAfterRestore))
            lines.append(
                "\(name)：断网起 \(Self.seconds(back))出新画面；留着的连接是 \(result.heldClosedBy) 关的；"
                    + "连续失败最多 \(result.worstAttempt) 次")
            XCTAssertEqual(result.held, ["linkDown"], "\(name)：监听报了断才收尾的，连接先留着")
            XCTAssertEqual(result.heldClosedBy, closedBy, "\(name)")
            if rescued {
                // 网回来 3.3 秒 → 头一回被拒就关 → 车机 1.3 秒放手、重新听 → 下一次退避到点连上。上限给到 8 秒
                // （退避一回比一回长，赶上刚错过的那一回要多等一轮）；要拦的是「等车机自己的 10 秒」。
                XCTAssertLessThan(back, 8, "\(name)：不该等到车机自己的 10 秒")
            } else {
                XCTAssertGreaterThan(back, 10, "\(name)：前提——车机要等到 10 秒之后才放手")
                XCTAssertLessThan(back, 14, "\(name)：车机自己放手之后，随后的邀请就连上")
            }
        }
        print("投着的时候 Wi‑Fi 掉了 3.2 秒，车机占着旧会话时邀请口拒连（虚拟时钟，每步 50 毫秒）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 同上，但收尾时当场关连接（改之前的做法）：关闭到不了车机，车机握着旧会话等满它自己的 10 秒。
    /// 留着这条是为了看得见差多少，也钉住上面那条用例的前提——仿真里的这种断法确实会让当场关的丢掉。
    func testClosingAtOnceAfterABlipLeavesTheCarHoldingTheOldSessionForTenSeconds() async throws {
        var lines: [String] = []
        for (outage, seconds, reportedAfter) in [(Outage.silent, 0.7, 0.0), (.reported, 4, 2.5)] {
            let result = try await measure(
                outage, seconds: seconds, network: .blip(lostOnReturn: [.p2c]), reportedAfter: reportedAfter,
                partialDrops: .measured, sink: EasyConnReverseSink(lateCloseLimit: nil))
            let back = seconds + 0.1 + (try XCTUnwrap(result.livePictureAfterRestore))
            lines.append(
                "断 \(String(format: "%g", seconds)) 秒：断网起 \(Self.seconds(back))出新画面；"
                    + "车机应答了 \(result.invitesAnswered) 个邀请，其中 \(result.invitesIgnored) 个没有执行")
            XCTAssertEqual(result.held, [], "当场关，不留")
            XCTAssertGreaterThan(back, 10, "断 \(seconds) 秒：前提——当场关的话车机要等满它自己的 10 秒")
            XCTAssertGreaterThanOrEqual(result.invitesIgnored, 1)
        }
        print("同样的闪断，收尾时当场关连接（改之前）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 闪断时系统只废了视频口（它一直在写，最容易被废），另外三条都活着，监听也没报断。会话不算失败——
    /// 它以为是车机自己把画面收了，等车机连回来；车机那头视频口还「连着」，也在等。量：多久重新有新画面。
    /// 车机照真接收端的来：认「画面的口被手机关了只重建画面」，控制口上每秒一个心跳。
    func testAfterABlipThatOnlyKillsTheVideoConnectionTheCarIsNudgedToRebuildThePicture() async throws {
        var lines: [String] = []
        for nudges in [true, false] {
            let result = try await measure(
                .silent, seconds: 0.7, network: .blip(lostOnReturn: []), partialDrops: .measured,
                sink: EasyConnReverseSink(nudgesMirror: nudges), carRebuildsMirror: true)
            let back = 0.7 + 0.1 + (try XCTUnwrap(result.livePictureAfterRestore))
            lines.append(
                "\(nudges ? "把控制口关掉、叫车机重建画面" : "干等（改之前）")：会话\(result.noticedAfter == nil ? "没断" : "断了")；"
                    + "断网起 \(Self.seconds(back))出新画面；车机应答了 \(result.invitesAnswered) 个邀请；"
                    + "车机重建画面 \(result.mirrorRebuilds) 次")
            if nudges {
                XCTAssertEqual(result.nudges, 1, "动一次手")
                XCTAssertEqual(result.mirrorRebuilds, 1, "车机照「只重建画面」把两条口连回来")
                XCTAssertNil(result.noticedAfter, "会话没有断，不用重新邀请")
                XCTAssertEqual(result.invitesAnswered, 0)
                // 等 1.5 秒确认没连回来（这期间控制口上来过心跳）→ 关控制口 → 车机 1.56 秒后连回来。
                XCTAssertLessThan(back, 5, "不该等车机自己的 10 秒")
            } else {
                XCTAssertEqual(result.nudges, 0)
                XCTAssertGreaterThan(back, 10, "前提：不动手的话，两边干等到车机自己的 10 秒")
            }
        }
        print("闪断只废了视频口，另外三条都活着（车机认只重建画面；虚拟时钟，每步 50 毫秒）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 这个办法救不了的两种，钉在这里（都还是等车机自己的 10 秒）：
    /// - 两条业务口都被废了，挺过来的只有控制口：车机只认业务口的关闭（真接收端实测，只关控制口它不放手）。
    /// - 被废的只有视频口和控制口，两条业务口都活着，监听也没报断：会话不算失败——它以为是车机自己把画面
    ///   那一路收了、在等车机连回来（最多 10 秒）；车机不知道，一直等到自己的静默时限。
    func testWhatLateClosingCannotSaveAfterABlip() async throws {
        var lines: [String] = []
        let cases: [(lost: [Lane], name: String)] = [
            ([.p2c, .c2p], "两条业务口都废了，只有控制口挺过来"),
            ([.control], "废的是视频口和控制口，两条业务口都活着"),
            ([], "废的只有视频口，另外三条都活着"),
        ]
        for (lost, name) in cases {
            let result = try await measure(
                .silent, seconds: 0.7, network: .blip(lostOnReturn: lost), partialDrops: .measured)
            let back = 0.7 + 0.1 + (try XCTUnwrap(result.livePictureAfterRestore))
            XCTAssertGreaterThan(back, 10, "\(name)：车机不放手")
            XCTAssertLessThan(back, 13, "\(name)：车机自己放手之后，下一次重发的邀请就连上")
            lines.append(
                "\(name)：手机在断网后 \(Self.seconds(result.noticedAfter))发现；断网起 \(Self.seconds(back))出新画面")
        }
        print("闪断之后留着晚关也救不了的（车机等满它自己的 10 秒）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 最坏的情形：旧连接再也恢复不了，结束通知到不了车机。断 3 / 5 / 7 / 9 秒，两种断法。
    /// 车机要到断网后 10.2 秒左右才肯执行邀请，所以不管断几秒，新画面都在断网后 10.2–10.8 秒回来：
    /// 邀请每 500 毫秒重发一次，车机一放手，下一次重发就连上，不会白等一个 10 秒的握手时限，
    /// 也只算一次（或零次）失败。
    func testPictureComesBackAfterAnOutageWhileTheCarStillHoldsTheOldSession() async throws {
        var lines: [String] = []
        for outage in Outage.allCases {
            for seconds in [3.0, 5.0, 7.0, 9.0] {
                let result = try await measure(outage, seconds: seconds)
                lines.append(
                    "\(outage.rawValue)，断 \(Int(seconds)) 秒：手机在断网后 \(Self.seconds(result.noticedAfter))发现；"
                        + "恢复后 \(Self.seconds(result.pictureAfterRestore))车机重新有画面（补发的上一个关键帧），"
                        + "\(Self.seconds(result.livePictureAfterRestore))出新画面；"
                        + "车机应答了 \(result.invitesAnswered) 个邀请，其中 \(result.invitesIgnored) 个没有执行；"
                        + "连续失败最多 \(result.worstAttempt) 次")
                let live = try XCTUnwrap(result.livePictureAfterRestore)
                // 车机 10.08 秒静默 + 100 毫秒之后才肯执行邀请，再等到下一次重发（最多 500 毫秒）：10.2–10.7 秒。
                // 上限放到 13 秒：机器很忙时，个别步子里各方还没做完钟就拨了，会晚一两次重发。
                // 要拦的是「白等一个 10 秒的握手时限再重来」（那样是 17 秒以上）。
                XCTAssertLessThan(
                    seconds + live, 13, "\(outage.rawValue)，断 \(Int(seconds)) 秒：新画面回来得比车机放手晚太多")
                XCTAssertGreaterThan(seconds + live, 10, "前提：车机要到 10 秒之后才放手")
                XCTAssertGreaterThanOrEqual(result.invitesIgnored, 1, "前提：这段窗口里确实有邀请被应答却没有执行")
                XCTAssertLessThanOrEqual(result.worstAttempt, 1, "不该因此连着失败")
            }
        }
        print("网络断了又恢复，车机还握着旧会话（虚拟时钟，每步 50 毫秒）：\n  " + lines.joined(separator: "\n  "))
    }
}
