import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 带种子的随机场景：一串随机动作打在一次正在进行的亿连投屏上——点屏幕、车机断电、连接被复位、
/// 全部连接变黑洞、车机僵住、一阵子不拉帧、热点断一下、链路变差、停了再投。
///
/// 同一个种子给出同一串动作（动作之间的真实时序仍会有出入）。每个会打断会话的动作之后都要求：
/// 限时内重新出画面，车机每一条会话收到的画面都从关键帧开始、一帧不坏，首帧尺寸检查一次不丢。
/// 全部动作做完：喊停限时返回，清点为 0，会话对象都释放，内容源那头没有还按着的手指。
/// 失败时把种子和动作记录打出来，照着种子就能重跑。
///
/// 平时跑 6 个种子、每个 30 步；长跑用环境变量加量，例如
/// `CASTLINK_SOAK_SEEDS=200 CASTLINK_SOAK_STEPS=60 swift test --filter RandomScenarioTests`。
final class RandomScenarioTests: XCTestCase {
    /// SplitMix64：给定种子，序列固定。
    private struct Dice {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func upTo(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func between(_ low: Int, _ high: Int) -> Int { low + upTo(high - low + 1) }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// 把接收端包一层，记下它交出来的每一条会话，收尾后核对都已释放。
    private struct WatchedSink: ProjectionSink {
        let inner: any ProjectionSink
        let watch: ReleaseWatch

        var id: SinkID { inner.id }
        var capabilities: SinkCapabilities { inner.capabilities }
        func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }

        func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
            let session = try await inner.connect(to: peer, env: env)
            watch.watch(session as AnyObject, "一条亿连会话")
            return session
        }
    }

    /// 一次投屏：内容源、进度记录、编排任务。
    private struct Cast {
        let source: ScriptedSource
        let log: SessionLog
        let run: Outcome<Void>
    }

    private func environmentCount(_ name: String, default fallback: Int) -> Int {
        ProcessInfo.processInfo.environment[name].flatMap(Int.init) ?? fallback
    }

    /// 种子数：全轮数 6 个（`StressRounds`），平时 1 个——一个种子 30 步约 5 秒，是真时钟上的判活和等待。
    /// 也可以用 `CASTLINK_SOAK_SEEDS` / `CASTLINK_SOAK_STEPS` / `CASTLINK_SOAK_FIRST_SEED` 直接指定。
    func testSeededRandomScenariosOnEasyConn() async throws {
        let seeds = environmentCount("CASTLINK_SOAK_SEEDS", default: StressRounds.count(full: 6, quick: 1))
        let steps = environmentCount("CASTLINK_SOAK_STEPS", default: 30)
        var interruptions = 0
        let first = environmentCount("CASTLINK_SOAK_FIRST_SEED", default: 1)
        for seed in first..<(first + max(1, seeds)) {
            var journal: [String] = []
            do {
                interruptions += try await runScenario(seed: UInt64(seed), steps: steps, journal: &journal)
            } catch {
                XCTFail("种子 \(seed)（\(steps) 步）：\(error)\n动作记录：\n  " + journal.joined(separator: "\n  "))
                return
            }
        }
        print("随机场景：\(seeds) 个种子 × \(steps) 步，共打断会话 \(interruptions) 次，全部恢复")
    }

    /// 跑一个种子。返回会话被打断（并恢复）的次数。
    private func runScenario(seed: UInt64, steps: Int, journal: inout [String]) async throws -> Int {
        var dice = Dice(state: seed)
        let world = FaultWorld(seed: seed)
        let env = world.env
        let monitor = world.link
        let car = ScriptedEasyConnCar(fabric: world.wire)
        try car.start()
        let sessions = ReleaseWatch()
        let sink = WatchedSink(
            // 握手时限给 3 秒（时间是真的，这里的握手是该成的，不压）。
            inner: EasyConnReverseSink(
                handshakeTimeoutNanos: 3_000_000_000, pullHoldNanos: 5_000_000,
                livenessTimeout: .milliseconds(400), inviteCooldown: .milliseconds(5)),
            watch: sessions)
        let peer = DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: sink.id)
        var sources: [ScriptedSource] = []
        var interruptions = 0

        func startCast() async throws -> Cast {
            let source = ScriptedSource()
            let log = SessionLog()
            let run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 200,
                    backoff: .milliseconds(5),
                    onEvent: { log.record($0) })
            }
            try await self.settle("开始推流", 10) { log.count("streaming") >= 1 || run.isDone }
            if let error = run.error { throw Failure(description: "投屏没起来：\(error)") }
            source.startTicking()
            sources.append(source)
            return Cast(source: source, log: log, run: run)
        }

        /// 车机这头每一条会话的画面都得是干净的。
        func checkPictures(_ when: String) throws {
            for (index, session) in car.sessions.enumerated() {
                let frames = session.frames
                guard frames.count > 0 else { continue }
                guard frames.firstIsKeyframe, frames.isClean else {
                    throw Failure(description: "\(when)：车机第 \(index) 条会话的画面 \(frames.summary)")
                }
                guard session.rejectedFirstFrames == 0 else {
                    throw Failure(
                        description: "\(when)：车机第 \(index) 条会话的首帧被尺寸检查丢了 \(session.rejectedFirstFrames) 次")
                }
            }
        }

        /// 被打断之后：限时内车机有了新会话并重新出画面。
        func recover(_ cast: Cast, afterSessions before: Int, _ what: String) async throws {
            try await self.settle("\(what)之后重新出画面", 15) {
                cast.run.isDone || (car.sessionCount > before && (car.latestFrames?.count ?? 0) >= 5)
            }
            if cast.run.isDone {
                throw Failure(description: "\(what)之后投屏结束了：\(cast.run.error.map { "\($0)" } ?? "正常结束")")
            }
            try checkPictures("\(what)之后")
            interruptions += 1
        }

        var cast = try await startCast()
        try await settle("车机收到头几帧", 10) { (car.latestFrames?.count ?? 0) >= 5 }

        for step in 0..<steps {
            let before = car.sessionCount
            switch dice.upTo(12) {
            case 0, 1:
                let nanos = dice.between(10, 50) * 1_000_000
                journal.append("\(step) 等 \(nanos / 1_000_000) 毫秒")
                try await Task.sleep(nanoseconds: UInt64(nanos))
            case 2, 3:
                let (x, y) = (dice.between(0, 1903), dice.between(0, 671))
                journal.append("\(step) 点一下 (\(x), \(y))")
                await car.sendTouch(type: 2, x: x, y: y)
                await car.sendTouch(type: 1, x: x, y: y)
            case 4:
                journal.append("\(step) 按住不放")
                await car.sendTouch(type: 2, x: 400, y: 300)
            case 5:
                journal.append("\(step) 车机断电")
                await car.powerOff()
                try await recover(cast, afterSessions: before, "车机断电")
            case 6:
                let open = world.faults.links().filter {
                    $0.summary.fate == .open && !$0.summary.closedByOwner
                }
                guard !open.isEmpty else {
                    journal.append("\(step) （想复位一条连接，但此刻没有开着的）")
                    continue
                }
                let link = open[dice.upTo(open.count)]
                journal.append("\(step) 复位 \(link.id)")
                await link.cut(.reset)
                try await recover(cast, afterSessions: before, "复位 \(link.id)")
            case 7:
                journal.append("\(step) 全部连接变黑洞")
                let interrupted = cast.log.count("interrupted")
                await world.faults.cutAll(.blackhole)
                try await settle("黑洞之后手机自己发现连接已死", 10) { cast.log.count("interrupted") > interrupted }
                await car.powerOff()
                for link in world.faults.links() { await link.releasePeer() }
                try await recover(cast, afterSessions: before, "黑洞")
            case 8:
                journal.append("\(step) 车机僵住")
                let interrupted = cast.log.count("interrupted")
                car.freeze(true)
                try await settle("僵住的车机被判死", 10) { cast.log.count("interrupted") > interrupted }
                car.freeze(false)
                await car.powerOff()
                try await recover(cast, afterSessions: before, "车机僵住")
            case 9:
                let nanos = dice.between(100, 300) * 1_000_000
                journal.append("\(step) 车机 \(nanos / 1_000_000) 毫秒不拉帧")
                car.holdPulls(true)
                try await Task.sleep(nanoseconds: UInt64(nanos))
                car.holdPulls(false)
                let framesBefore = car.latestFrames?.count ?? 0
                try await settle("恢复拉帧之后画面接着走", 10) {
                    car.sessionCount > before || (car.latestFrames?.count ?? 0) >= framesBefore + 5
                }
                try checkPictures("一阵子不拉帧之后")
            case 10:
                let nanos = dice.between(30, 150) * 1_000_000
                journal.append("\(step) 热点断 \(nanos / 1_000_000) 毫秒")
                monitor.set(.down)
                try await Task.sleep(nanoseconds: UInt64(nanos))
                monitor.set(.up)
                try await recover(cast, afterSessions: before, "热点断了又通")
            default:
                if dice.upTo(2) == 0 {
                    var poor = LinkFaults()
                    poor.latency = .milliseconds(Int64(dice.between(1, 3)))
                    poor.jitter = .milliseconds(Int64(dice.between(0, 3)))
                    poor.inboundChunking = .random(1...dice.between(2, 64))
                    poor.outboundChunking = .random(1...dice.between(2, 512))
                    journal.append("\(step) 之后的连接变差（时延 \(poor.latency)、抖动 \(poor.jitter)、碎包）")
                    world.faults.inject(poor)
                } else {
                    journal.append("\(step) 停了再投")
                    cast.run.cancel()
                    await cast.source.stop()
                    try await settle("喊停后收尾", 5) { cast.run.isDone }
                    world.faults.clearFaults()
                    cast = try await startCast()
                    try await recover(cast, afterSessions: before, "停了再投")
                }
            }
        }

        journal.append("收尾：喊停")
        cast.run.cancel()
        await cast.source.stop()
        try await settle("最后喊停后收尾", 5) { cast.run.isDone }
        try checkPictures("全部做完")
        try await settle("内容源那头没有还按着的手指", 5) { sources.allSatisfy { $0.heldSlots.isEmpty } }
        await car.shutdown()
        let census = await world.faults.settledCensus()
        guard census.isQuiet else {
            throw Failure(description: "收尾后还剩 \(census)；\(world.faults.leftovers().joined(separator: "；"))")
        }
        try await settle("时间源上的定时器都撤了", 5) { world.clock.pendingTimers == 0 }
        try await settle("会话对象都释放了", 5) { sessions.stillAlive.isEmpty }
        return interruptions
    }

    /// 限时等条件成立；等不到就抛错（由调用方连同动作记录一起报）。
    private func settle(_ what: String, _ seconds: Double, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !(await condition()) {
            guard Date() < deadline else { throw Failure(description: "等了 \(Int(seconds)) 秒没等到：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
