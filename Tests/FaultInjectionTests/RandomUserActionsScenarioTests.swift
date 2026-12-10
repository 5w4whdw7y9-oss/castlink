import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 用户乱点：投、停、没等上一下办完又点、切到后台再回来、拨声音开关（拨完立刻点停）、换深浅色，中间夹着断网——一串带种子的
/// 随机动作打在真控制器 + 亿连宿（产品默认值）+ 虚拟亿连车机（照真接收端的实测行为）上，时间全走虚拟时钟。
///
/// 别的场景用例各摆一种事故；控制器这一层「几样事交叉着来」的路太多，摆不完，所以随机走、每一步之后查
/// 不管怎么点都该成立的几条：
/// - 快照自己对得上（有在投的，就是投给选定的那种协议的；用户最后一下是停，就没有在投的）；
/// - 用户最后一下是投、网络通着：过一阵一定在出画面，要不然就是这一次明明白白失败结束了（不会停在半路）；
/// - 用户停了之后手机这头一条连接都不剩——「停止」返回的那一刻就不剩，监听口也都放了。只有一种例外：
///   断着网判了失败收尾的那一次，宿把四条连接留着晚点关（记了 `easyconn.held`），最后也都关掉；
/// - 一下点按（投、停）链路再坏也在半秒（虚拟时间）之内返回；别的动作不超过发送卡住的时限（见 `press`）；
/// - 车机没有因为首帧不对拒过帧，手机没有在车机到手机那条口上主动发过东西；
/// - 最后停下来：每一次开始都有一次结束，连接、监听口、定时器回到开始之前的数。
///
/// 平时 2 个种子（不到 1 秒）；加量用 `CASTLINK_SOAK_SEEDS / _FIRST_SEED / _STEPS`。失败信息里带着动作记录，
/// 拿同一个种子重放。
final class RandomUserActionsScenarioTests: XCTestCase {
    override func setUp() {
        super.setUp()
        QuietPoint.shared.install()
    }

    override func tearDown() {
        QuietPoint.shared.remove()
        super.tearDown()
    }

    private static let stepNanos: Int64 = 50_000_000
    /// 「过一阵」是多久（虚拟时间）：比重连额度用完（约 25 秒）再宽一些。
    private static let patienceSteps = 800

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

    private struct Broken: Error, CustomStringConvertible {
        let description: String
    }

    private final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func set() { lock.withLock { done = true } }
        var isSet: Bool { lock.withLock { done } }
    }

    private final class Rig: @unchecked Sendable {
        let clock = VirtualClock()
        let faults: FaultInjectingFabric
        let car: VirtualEasyConnCar
        let source = ScriptedSource(audio: true)
        let sink = EasyConnReverseSink()
        let notes = RecordingNotes()
        let controller: CastController

        init() {
            let wire = InMemoryFabric(clock: clock)
            faults = FaultInjectingFabric(wire, clock: clock, seed: 1)
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                videoSilenceTimeout: VirtualEasyConnCar.measuredVideoSilenceTimeout,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval,
                controlHeartbeatInterval: VirtualEasyConnCar.measuredControlHeartbeatInterval)
            car.start(
                env: RuntimeEnv(clock: clock, random: DeterministicRandom(seed: 2), fabric: wire.host("car")))
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 1), fabric: faults, notes: notes)
            let source = self.source
            controller = CastController(
                CastEnvironment(
                    runtime: runtime, sinks: [sink],
                    sources: [SourceOption(id: SourceID("scripted")) { source }],
                    store: InMemoryKeyValueStore()))
        }

        func cast() async throws { try await controller.cast(toHost: "car", port: 10930, via: sink.id) }

        func isStreaming() async -> Bool {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }

        /// 宿按规矩留着、晚一点才关的连接此刻有几条：断着网判了失败收尾的那一次，四条连接先不关（关了通知也
        /// 到不了车机），等下一次邀请连上、或者到时限再关（`HeldConnections`；它留的时候记 `easyconn.held n=`，
        /// 关的时候记 `easyconn.held.closed n=`）。
        var heldConnections: Int {
            let total = { (topic: String) -> Int in
                self.notes.notes(about: topic).reduce(0) { $0 + (Int($1["n"] ?? "") ?? 0) }
            }
            return max(0, total("easyconn.held") - total("easyconn.held.closed"))
        }

        /// 各方此刻的进度摘成几个数。只在数不了任务片段的时候用（`QuietPoint` 没装上）。
        private func fingerprint() async -> [Int] {
            let links = faults.summary()
            return [
                links.count, links.reduce(0) { $0 + $1.sends }, links.reduce(0) { $0 + $1.receives },
                links.reduce(0) { $0 + $1.bytesSent + $1.bytesReceived }, clock.pendingCount,
                clock.fixturePendingCount, await car.recorder.frames.count, notes.notes.count,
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

        /// 虚拟时间走一步：拨钟；手机在出画面的话内容源出一帧画面、一包声音；等各方做完。
        func step() async {
            clock.advance(by: TimeSpan(nanos: RandomUserActionsScenarioTests.stepNanos))
            if await isStreaming() {
                _ = source.emitVideo()
                source.emitAudio()
            }
            await settle()
        }

        func run(steps: Int) async {
            for _ in 0..<steps { await step() }
        }

        /// 办着一个动作的时候时间照常走的那种小步：一次拨 10 毫秒；每满一步（50 毫秒）照 `step()` 那样出一帧。
        func tick(_ index: Int) async {
            clock.advance(by: TimeSpan(nanos: RandomUserActionsScenarioTests.tickNanos))
            if index % 5 == 4, await isStreaming() {
                _ = source.emitVideo()
                source.emitAudio()
            }
        }
    }

    func testWhateverTheUserTapsTheControllerEndsUpWhereTheLastTapSays() async throws {
        let seeds = environmentCount("CASTLINK_SOAK_SEEDS", default: 2)
        let first = environmentCount("CASTLINK_SOAK_FIRST_SEED", default: 1)
        let actions = environmentCount("CASTLINK_SOAK_STEPS", default: 24)
        var pictures = 0
        for seed in first..<(first + max(1, seeds)) {
            var journal: [String] = []
            do {
                pictures += try await randomTaps(seed: UInt64(seed), actions: actions, journal: &journal)
                if ProcessInfo.processInfo.environment["CASTLINK_SOAK_JOURNAL"] == "1" {
                    print("种子 \(seed)：\n  " + journal.joined(separator: "\n  "))
                }
            } catch {
                XCTFail(
                    "种子 \(seed)（\(actions) 个动作）：\(error)\n重放：CASTLINK_SOAK_FIRST_SEED=\(seed) "
                        + "CASTLINK_SOAK_SEEDS=1 CASTLINK_SOAK_STEPS=\(actions)\n动作记录：\n  "
                        + journal.joined(separator: "\n  "))
                return
            }
        }
        XCTAssertGreaterThan(pictures, 0, "这几个种子加起来车机一帧画面都没收到：这条用例什么都没验到")
    }

    private func environmentCount(_ name: String, default fallback: Int) -> Int {
        ProcessInfo.processInfo.environment[name].flatMap { Int($0) } ?? fallback
    }

    /// 返回这一串动作里车机一共收到多少帧画面。
    private func randomTaps(seed: UInt64, actions: Int, journal: inout [String]) async throws -> Int {
        var dice = Dice(state: seed)
        let rig = Rig()
        await rig.settle()
        let atStart = (census: rig.faults.census, timers: rig.clock.pendingCount)
        // 用户最后一下点的是「投」。投屏自己失败结束之后也算不在投（手填的地址不会自动连回去）。
        var wantsCasting = false
        var networkDown = false
        var soundOn = true
        var dark = false

        /// 「停止」说的是返回时会话已经拆完：不等任何人再跑一步，当场看。剩下的只能是宿记了账留着的那几条
        /// （断着网判了失败收尾的，见 `Rig.heldConnections`），监听口一个不剩。
        func stoppedClean(_ index: Int, _ what: String) throws {
            let census = rig.faults.census
            let onlyHeldRemain = census.unclosedLinks == rig.heldConnections
            guard onlyHeldRemain, census.listeners == atStart.census.listeners else {
                throw Broken(
                    description: "第 \(index) 个（\(what)）刚返回：还剩 \(census)（开始之前 \(atStart.census)）。"
                        + scene(rig))
            }
        }

        for index in 1...actions {
            let roll = dice.between(0, 99)
            let what: String
            var tookMillis = 0
            switch roll {
            case 0..<22:
                what = "投"
                tookMillis = try await press(what, rig, within: Self.tapLimitMillis) { try await rig.cast() }
                wantsCasting = true
            case 22..<36:
                what = "停"
                tookMillis = try await press(what, rig, within: Self.tapLimitMillis) {
                    await rig.controller.stopCasting()
                }
                wantsCasting = false
                try stoppedClean(index, what)
            case 36..<44:
                // 两下点按同时到：谁后进控制器谁算数。这里让「停」后发出，再等两下都办完。
                what = "投和停一起点（停在后）"
                tookMillis = try await press(what, rig, within: Self.tapLimitMillis) {
                    async let casting: Void = rig.cast()
                    await Task {}.value
                    async let stopping: Void = rig.controller.stopCasting()
                    _ = try await (casting, stopping)
                }
                // 谁后进控制器不由这里定：看结果，两种都认。
                wantsCasting = await rig.controller.snapshot.session != nil
            case 44..<50:
                what = "连点两下投"
                tookMillis = try await press(what, rig, within: Self.tapLimitMillis) {
                    async let one: Void = rig.cast()
                    async let two: Void = rig.cast()
                    _ = try await (one, two)
                }
                wantsCasting = true
            case 50..<58:
                what = "切到后台"
                tookMillis = try await press(what, rig, within: Self.otherLimitMillis) {
                    await rig.controller.applicationDidEnterBackground()
                }
            case 58..<66:
                what = "回到前台"
                tookMillis = try await press(what, rig, within: Self.otherLimitMillis) {
                    await rig.controller.applicationWillEnterForeground()
                }
            case 66..<74:
                soundOn.toggle()
                what = "投屏时传声音：\(soundOn ? "开" : "关")"
                var settings = await rig.controller.snapshot.settings
                settings.sendsAudio = soundOn
                let chosen = settings
                tookMillis = try await press(what, rig, within: Self.tapLimitMillis) {
                    await rig.controller.updateSettings(chosen)
                }
            case 74..<80:
                dark.toggle()
                what = "手机换成\(dark ? "深" : "浅")色"
                let isDark = dark
                tookMillis = try await press(what, rig, within: Self.otherLimitMillis) {
                    await rig.controller.phoneAppearanceChanged(isDark: isDark)
                }
            case 80..<90:
                if networkDown {
                    what = "网络恢复"
                    await rig.faults.endOutage()
                } else {
                    what = "断网"
                    rig.faults.beginOutage()
                }
                networkDown.toggle()
            case 90..<95:
                // 拨开关后立刻点停。界面上的动作是一个一个办的，「停」排在拨开关后面：拨开关那一下要是等网络，链路
                // 卡着的时候「停止」就跟着按不动（后来改了）。两下合起来也只
                // 许用掉一下「停」的工夫。
                soundOn.toggle()
                what = "投屏时传声音：\(soundOn ? "开" : "关")，紧跟着点停"
                var settings = await rig.controller.snapshot.settings
                settings.sendsAudio = soundOn
                let chosen = settings
                tookMillis = try await press(what, rig, within: Self.tapLimitMillis) {
                    await rig.controller.updateSettings(chosen)
                    await rig.controller.stopCasting()
                }
                wantsCasting = false
                try stoppedClean(index, what)
            default:
                what = "什么都不点"
            }
            let steps = dice.between(0, 30)
            let took = tookMillis > 0 ? "（这一下办了 \(tookMillis) 毫秒）" : ""
            journal.append("第 \(index) 个：\(what)\(took)，然后走 \(steps) 步（第 \(clockSeconds(rig)) 秒起）")
            await rig.settle()
            await rig.run(steps: steps)
            // 投屏自己结束了（断网太久，重连额度用完）：之后就是没在投。
            if wantsCasting, await rig.controller.snapshot.session == nil {
                guard await rig.controller.snapshot.lastFailure != nil else {
                    throw Broken(description: "第 \(index) 个之后：用户要投，却没有在投的，也没有失败可看")
                }
                journal.append("  （这一次投屏失败结束了）")
                wantsCasting = false
            }
            try await check(rig, wantsCasting: wantsCasting, after: "第 \(index) 个（\(what)）")
        }

        // 收场：网络接上，用户要投的话等它出画面（或者失败结束），然后停。
        if networkDown { await rig.faults.endOutage() }
        if wantsCasting {
            var settled = false
            for _ in 0..<Self.patienceSteps {
                let session = await rig.controller.snapshot.session
                if session == nil { break }
                if case .streaming? = session?.phase {
                    settled = true
                    break
                }
                await rig.step()
            }
            let session = await rig.controller.snapshot.session
            guard settled || session == nil else {
                throw Broken(
                    description:
                        "网络通着走了 \(Self.patienceSteps) 步，用户要投，却停在 \(String(describing: session?.phase))")
            }
        }
        try await press("收场的停", rig, within: Self.tapLimitMillis) { await rig.controller.stopCasting() }
        // 车机那头发现断开之后还要收一会儿（断开后的 100 毫秒、它自己的定时器）。
        await rig.run(steps: 40)
        // 宿留着晚点关的连接，到时限（十秒）一定关掉：等到它们关完，最多再走 12 秒。
        for _ in 0..<240 where rig.heldConnections > 0 { await rig.step() }
        try await check(rig, wantsCasting: false, after: "收场")

        let (starts, ends) = (
            rig.notes.notes(about: "cast.start").count, rig.notes.notes(about: "cast.end").count
        )
        guard starts == ends else { throw Broken(description: "开始了 \(starts) 次，结束了 \(ends) 次") }
        let census = rig.faults.census
        guard census.listeners == atStart.census.listeners, census.unclosedLinks == 0 else {
            throw Broken(description: "收场之后还剩：\(census)（开始之前：\(atStart.census)）；\(rig.faults.leftovers())")
        }
        guard rig.clock.pendingCount == atStart.timers else {
            throw Broken(
                description: "收场之后挂着的定时器 \(rig.clock.pendingCount) 个，开始之前 \(atStart.timers) 个："
                    + "\(rig.clock.pendingDelays)")
        }
        let received = await rig.car.recorder.videoCount()
        let invites = await rig.car.mirror.invitesAnswered
        journal.append("（开始过 \(starts) 次，车机应答邀请 \(invites) 次，一共收到 \(received) 帧画面）")
        return received
    }

    /// 办着一个动作的时候，虚拟钟一小步走这么多。
    fileprivate static let tickNanos: Int64 = 10_000_000
    /// 「投」「停」、拨「投屏时传声音」这几种点按最多用掉这么多虚拟时间（毫秒）。链路四条口都卡着、声音声明过
    /// 两种的时候，收尾要挨个等被取消的发送放手（每个 0.1 秒的宽限），仿真里加起来最多 0.5 秒
    /// （量过的五格是 0.1–0.4 秒）；真适配器上更短。超过这个数就是在等别的定时器了。
    ///
    /// 拨声音开关原来要等和车机对完账才返回：链路卡着的时候等到卡着的那一次发送自己放弃（时限 5 秒，量到过
    /// 4.95 秒），界面上的动作又是一个一个办的，紧跟着的「停止」就按不动。现在它当场返回、对账丢到
    /// 会话自己的任务里；规矩是「停止不许排在任何要等网络的动作后面」。
    private static let tapLimitMillis = 500
    /// 进出后台、换深浅色最多用掉这么多虚拟时间（毫秒）。这几下不该等网络，这里只钉一个宽的上限。
    private static let otherLimitMillis = 6_000

    /// 用户的一个动作（点「投」「停」、拨开关、进出后台），办着的时候虚拟钟照常小步走，最多走 `limitMillis`。
    ///
    /// 钟只在各方都歇下来、这个动作还没办完的时候才拨一步——没被定时器挡着的动作一步都不拨，时间线和原来
    /// 一样。早先的规矩是「等的这一会儿钟不走，也得返回」：收尾开始等声音的写任务退出之后它就
    /// 太严了——断着网、写任务正卡在一次发送上的时候，被取消的发送要过传输层的宽限期（0.1 秒）才放手，钟不走
    /// 这 0.1 秒永远过不去（长压里连着几轮撞到）。用户要的是「链路再坏，
    /// 点了停止很快停下」，钉的就是它。
    ///
    /// 钟走满了还没办完，把现场一起打出来：这只钟上挂着哪几个定时器、还开着的连接和监听口、最后记下的十几笔
    /// 记录（看得出收尾走到了哪一步）。
    ///
    /// - Returns: 这个动作用掉了多少毫秒虚拟时间。
    @discardableResult
    private func press(
        _ what: String, _ rig: Rig, within limitMillis: Int,
        _ action: @escaping @Sendable () async throws -> Void
    ) async throws -> Int {
        let finished = Finished()
        let work = Task {
            try await action()
            finished.set()
        }
        let tickMillis = Int(Self.tickNanos / 1_000_000)
        var ticks = 0
        while true {
            await rig.settle()
            if finished.isSet || ticks * tickMillis >= limitMillis { break }
            await rig.tick(ticks)
            ticks += 1
        }
        let millis = ticks * tickMillis
        // 办完了的当场拿结果；没办完的再给一点真时间（万一它不靠钟、只是还差最后几步），然后算卡住。
        switch await raceAgainstTimeout(seconds: 2, { try await work.value }) {
        case .value: return millis
        case .failed(let error): throw error
        case .timedOut:
            work.cancel()
            throw Broken(
                description: "「\(what)」没有返回：虚拟钟为它走了 \(millis) 毫秒（上限 \(limitMillis)），之后真时间又等了 2 秒。"
                    + scene(rig) + "\n\(VirtualClock.describeLiveClocks())")
        }
    }

    /// 此刻的现场：这只钟上挂着哪几个定时器、还开着的连接和监听口、最后记下的十几笔记录。
    private func scene(_ rig: Rig) -> String {
        let recent = rig.notes.notes.suffix(16).map { note in
            ([note.topic] + note.fields.map { "\($0.name)=\($0.value)" }).joined(separator: " ")
        }
        return "这只钟读数 \(clockSeconds(rig)) 秒，挂着的定时器："
            + "\(rig.clock.pendingDelays.map { String(format: "%.3f", Double($0.nanos) / 1e9) })；"
            + "连接和监听口：\(rig.faults.census)；\(rig.faults.leftovers())\n最后的记录：\n    "
            + recent.joined(separator: "\n    ")
    }

    private func clockSeconds(_ rig: Rig) -> String {
        String(format: "%.2f", Double(rig.clock.now().nanos) / 1e9)
    }

    /// 不管刚才点了什么，此刻都该成立的。
    private func check(_ rig: Rig, wantsCasting: Bool, after what: String) async throws {
        let snapshot = await rig.controller.snapshot
        if let session = snapshot.session {
            guard session.peer.sinkID == snapshot.selectedReceiverProtocol else {
                throw Broken(description: "\(what)之后：在投的不是选定的那种协议的")
            }
            guard wantsCasting else {
                throw Broken(description: "\(what)之后：用户最后一下是停，快照里却还有在投的（\(session.phase)）")
            }
        } else if wantsCasting {
            throw Broken(description: "\(what)之后：用户要投，快照里却没有在投的")
        }
        if !wantsCasting {
            let (census, held) = (rig.faults.census, rig.heldConnections)
            guard census.unclosedLinks == held else {
                throw Broken(
                    description: "\(what)之后：没在投，却还有 \(census.unclosedLinks) 条连接没关（宿记了账留着的 \(held) 条）。"
                        + scene(rig))
            }
        }
        let (rejected, unsolicited) = await (rig.car.mirror.rejectedFrames, rig.car.mirror.unsolicitedC2P)
        guard rejected == 0 else { throw Broken(description: "\(what)之后：车机因为首帧不对拒了 \(rejected) 帧") }
        guard unsolicited.isEmpty else {
            throw Broken(description: "\(what)之后：手机在车机到手机那条口上主动发了 \(unsolicited)")
        }
    }
}
