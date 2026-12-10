import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlayLoopback
@testable import Simulation

/// 带种子的随机场景，打在车载界面的接收端上：一串随机动作落在一次正在进行的投屏上——
/// 手机这一头的（发几帧、挂了再打、没挂又来一通、只停画面再起、事件口断了重连），
/// 接收端这一头的（触控、要关键帧、报昼夜、停了再投），
/// 网络上的（复位一条连接、之后的连接变差、别的地址来敲四个口、手机自己的地址上来几条不说话的控制连接）。
///
/// 手机是脚本手机，每一通的做派随机：照真手机的先后还是早先的先后、先不先问 OPTIONS、按不按接收端报的
/// 尺寸出图。接收端只收手机那个地址来的连接（同机那条路的配置）。
///
/// 同一个种子给出同一串动作（动作之间的真实时序仍会有出入）。每个动作之后都要求：这一通还出得了画面，
/// 接收端交给车机那头的画面从关键帧开始、一帧不坏。全部做完：喊停限时返回，什么都不剩。失败时把种子和
/// 动作记录打出来，照着种子就能重跑。
///
/// 平时跑 2 个种子、每个 30 步；长跑用环境变量加量，例如
/// `CASTLINK_SOAK_SEEDS=200 CASTLINK_SOAK_STEPS=60 swift test --filter CarPlayRandomScenarioTests`。
final class CarPlayRandomScenarioTests: XCTestCase {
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

    private typealias Event = CarPlayLoopbackSource.ReceiverEvent

    private static let width = 1280
    private static let height = 720
    /// 手机的地址（同机那条路上就是本机自己的地址），和同一个网络里的另一台。
    private static let phoneAddress = "172.20.10.1"
    private static let strangerAddress = "172.20.10.7"
    private static let ports = [7000, 7100, 7200, 7300]

    /// 一次投屏：进度记录、编排任务。
    private struct Cast {
        let log: SessionLog
        let run: Outcome<Void>
    }

    /// 一通电话和打它的那部手机（只停画面、重连事件口这些要经手机去做）。
    private struct Line {
        let phone: ScriptedCarPlayPhone
        let call: ScriptedCarPlayPhone.Call
        let manner: String
    }

    private func environmentCount(_ name: String, default fallback: Int) -> Int {
        ProcessInfo.processInfo.environment[name].flatMap(Int.init) ?? fallback
    }

    /// 种子数：全轮数 6 个（`StressRounds`），平时 2 个。也可以用 `CASTLINK_SOAK_SEEDS` /
    /// `CASTLINK_SOAK_STEPS` / `CASTLINK_SOAK_FIRST_SEED` 直接指定。
    func testSeededRandomScenariosOnTheCarPlayReceiver() async throws {
        let seeds = environmentCount("CASTLINK_SOAK_SEEDS", default: StressRounds.count(full: 6, quick: 2))
        let steps = environmentCount("CASTLINK_SOAK_STEPS", default: 30)
        let first = environmentCount("CASTLINK_SOAK_FIRST_SEED", default: 1)
        var calls = 0
        for seed in first..<(first + max(1, seeds)) {
            var journal: [String] = []
            do {
                calls += try await runScenario(seed: UInt64(seed), steps: steps, journal: &journal)
            } catch {
                XCTFail("种子 \(seed)（\(steps) 步）：\(error)\n动作记录：\n  " + journal.joined(separator: "\n  "))
                return
            }
        }
        print("车载界面随机场景：\(seeds) 个种子 × \(steps) 步，一共打了 \(calls) 通，每个动作之后都出得了画面")
    }

    #if DEBUG
    /// 同一串随机动作，把接收端里那些有名字的空当按固定的几个种子随机撑开再跑（每处最多停 300 微秒）：每个动作
    /// 之后照样出得了画面，收尾照样什么都不剩。撑开的是「定下来」和「去办」两步之间别的任务插进来的机会
    /// （`ReceiverInterleaving`）。这里只是平时就守着的一小组；更大的上限、更多的种子用
    /// `Tools/ci/stretch-gaps.sh` 按更多种子与更大延迟上限连跑。
    func testTheRandomScenarioHoldsWithTheReceiversGapsStretched() async throws {
        for gapSeed in [UInt64(2), 5, 9, 14] {
            let original = ReceiverInterleaving.install(
                ReceiverInterleaving.stretcher.noise(seed: gapSeed, mostMicros: 300))
            defer { ReceiverInterleaving.install(original) }
            var journal: [String] = []
            do {
                _ = try await runScenario(seed: 1, steps: 30, journal: &journal)
            } catch {
                XCTFail(
                    "空当的种子 \(gapSeed)（动作的种子 1、30 步）：\(error)\n重放：设 CASTLINK_INTERLEAVE=\(gapSeed):300 "
                        + "CASTLINK_SOAK_SEEDS=1 单跑 testSeededRandomScenariosOnTheCarPlayReceiver\n动作记录：\n  "
                        + journal.joined(separator: "\n  "))
                return
            }
        }
    }
    #endif

    /// 跑一个种子。返回一共打了几通。
    private func runScenario(seed: UInt64, steps: Int, journal: inout [String]) async throws -> Int {
        var dice = Dice(state: seed)
        let world = FaultWorld(seed: seed)
        let identities = CarPlayIdentities()
        let source = CarPlayLoopbackSource(
            accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
            accessoryLTPK: identities.accessoryLTPK,
            knownControllers: [identities.controllerID: identities.controllerLTPK],
            peerAdmission: PeerAdmissions.only([Self.phoneAddress]))
        let started = Locked<[Int]>([])
        source.observeReceiver { event in
            if case .callStarted(let call) = event { started.update { $0.append(call) } }
        }
        let sink = StagedSink()
        let peer = sink.peer
        let env = world.env
        let phoneWire = world.wire.host(Self.phoneAddress)
        let strangerWire = world.wire.host(Self.strangerAddress)
        var phones: [ScriptedCarPlayPhone] = []
        var strays: [any Transport] = []
        var streamID: UInt64 = 0x7000_0000

        func startCast() async throws -> Cast {
            let log = SessionLog()
            let before = sink.sessions.count
            let run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 0,
                    onEvent: { log.record($0) })
            }
            try await self.settle("内容源启动、接收端开始监听", 10) {
                (log.count("streaming") >= 1 && sink.sessions.count > before) || run.isDone
            }
            if let error = run.error { throw Failure(description: "投屏没起来：\(error)") }
            if run.isDone { throw Failure(description: "投屏刚起来就结束了") }
            return Cast(log: log, run: run)
        }

        /// 车机那头现在这条会话。
        func session() -> StagedSession { sink.sessions[sink.sessions.count - 1] }

        /// 接收端报的通话号在一次投屏里一路往上、不重（每次启动从头编）。核完清掉，给下一次投屏用。
        func checkCallNumbers(_ when: String) throws {
            let calls = started.update { numbers -> [Int] in
                defer { numbers = [] }
                return numbers
            }
            guard calls == calls.sorted(), Set(calls).count == calls.count else {
                throw Failure(description: "\(when)：接收端报的通话号不是一路往上的：\(calls)")
            }
        }

        /// 接收端交出去的画面，每一条会话的都得是干净的。
        func checkPictures(_ when: String) throws {
            for (index, session) in sink.sessions.enumerated() {
                let frames = session.frames
                guard frames.count > 0 else { continue }
                guard frames.firstIsKeyframe, frames.isClean else {
                    throw Failure(description: "\(when)：交给车机的第 \(index) 条会话的画面 \(frames.summary)")
                }
            }
        }

        /// 打一通，做派随机。
        func dial() async throws -> Line {
            var manners = ScriptedCarPlayPhone.Manners.faithful
            manners.order = dice.upTo(4) == 0 ? .streamsBeforeRecord : .observed
            manners.opensWithOptions = dice.upTo(4) == 0
            let asksSize = dice.upTo(3) == 0
            let phone = ScriptedCarPlayPhone(fabric: phoneWire, identities: identities, manners: manners)
            phones.append(phone)
            let manner =
                "\(manners.order == .observed ? "真先后" : "早先的先后")"
                + (manners.opensWithOptions ? "、先问 OPTIONS" : "") + (asksSize ? "、按报的尺寸出图" : "")
            do {
                let call =
                    asksSize
                    ? try await phone.callAtTheAnnouncedSize()
                    : try await phone.call(width: Self.width, height: Self.height)
                return Line(phone: phone, call: call, manner: manner)
            } catch {
                throw Failure(description: "打不通（\(manner)）：\(error)")
            }
        }

        /// 这一通还出得了画面：手机再发一帧，车机那头多收到至少一帧，至今的画面都是干净的。
        func stillCasts(_ line: Line, _ what: String) async throws {
            let before = session().frames.count
            do {
                try await line.call.sendFrame()
            } catch {
                throw Failure(description: "\(what)之后手机发不出帧：\(error)")
            }
            try await self.settle("\(what)之后车机那头又收到画面", 15) { session().frames.count > before }
            try checkPictures("\(what)之后")
        }

        var cast = try await startCast()
        var line = try await dial()
        journal.append("开场：打通（\(line.manner)）")
        try await stillCasts(line, "头一通")

        for step in 0..<steps {
            switch dice.upTo(15) {
            case 0, 1:
                let nanos = dice.between(5, 30) * 1_000_000
                journal.append("\(step) 等 \(nanos / 1_000_000) 毫秒")
                try await Task.sleep(nanoseconds: UInt64(nanos))
            case 2, 3:
                let count = dice.between(1, 4)
                journal.append("\(step) 手机发 \(count) 帧")
                let before = session().frames.count
                for _ in 0..<count { try await line.call.sendFrame() }
                try await settle("发的 \(count) 帧都到了车机那头", 15) { session().frames.count >= before + count }
                try checkPictures("发了 \(count) 帧之后")
            case 4:
                journal.append("\(step) 车机那头点一下")
                let before = line.call.touchReports.count
                session().touchDown(slot: 0)
                try await settle("触控经事件口到了手机", 15) { line.call.touchReports.count > before }
            case 5:
                await line.call.hangUp()
                line = try await dial()
                journal.append("\(step) 手机挂了再打（\(line.manner)）")
                try await stillCasts(line, "挂了再打")
            case 6:
                let old = line
                line = try await dial()
                journal.append("\(step) 没挂又来一通（\(line.manner)）")
                try await stillCasts(line, "没挂又来一通")
                await old.call.hangUp()
            case 7:
                journal.append("\(step) 手机只停画面再起")
                do {
                    try await line.phone.stopVideo(line.call)
                    if dice.upTo(2) == 0 {
                        try await Task.sleep(nanoseconds: UInt64(dice.between(1, 10)) * 1_000_000)
                    }
                    streamID += 1
                    try await line.phone.startVideoAgain(line.call, streamID: streamID)
                } catch {
                    throw Failure(description: "只停画面再起没走通：\(error)")
                }
                try await stillCasts(line, "只停画面再起")
            case 8:
                journal.append("\(step) 事件口断了重连")
                let openings = line.call.nightModes.count
                await line.phone.closeEventChannel(line.call)
                do {
                    try await line.phone.reopenEventChannel(line.call)
                } catch {
                    throw Failure(description: "事件口重连没走通：\(error)")
                }
                // 等新的事件连接真的挂上了再点（它的开场——一条昼夜——到了手机就是挂上了）。手机关掉旧连接到接收端
                // 读到这件事之间有一小段：这时发的命令是往旧连接上发的，发了也到不了，这是换通道那一下免不了的。
                try await settle("新的事件连接挂上了（开场到了手机）", 15) { line.call.nightModes.count > openings }
                let before = line.call.touchReports.count
                session().touchDown(slot: 0)
                try await settle("事件口重连之后触控又到了手机", 15) { line.call.touchReports.count > before }
                try await stillCasts(line, "事件口断了重连")
            case 9:
                journal.append("\(step) 车机那头要关键帧")
                // 四分之一秒之内重复要的接收端只发一次，所以不数手机收到几次请求，只看画面照样走、照样干净。
                session().requestKeyframe()
                try await stillCasts(line, "要关键帧")
            case 10:
                let night = dice.upTo(2) == 0
                journal.append("\(step) 车机那头报\(night ? "夜里" : "白天")")
                await source.inject(.nightMode(night))
                try await settle("手机收到的最后一条昼夜是\(night ? "夜里" : "白天")", 15) {
                    line.call.nightModes.last == night
                }
            case 11:
                let open = world.faults.links().filter {
                    $0.summary.fate == .open && !$0.summary.closedByOwner
                }
                guard !open.isEmpty else {
                    journal.append("\(step) （想复位一条连接，但此刻没有开着的）")
                    continue
                }
                let link = open[dice.upTo(open.count)]
                await link.cut(.reset)
                // 被复位的可能是控制、事件、画面里的任一条，也可能是敲门的那几条：手机挂了重拨。
                await line.call.hangUp()
                line = try await dial()
                journal.append("\(step) 复位 \(link.id)，手机重拨（\(line.manner)）")
                try await stillCasts(line, "复位 \(link.id) 后重拨")
            case 12:
                let count = dice.between(1, 3)
                var knocked: [String] = []
                for _ in 0..<count {
                    let port = Self.ports[dice.upTo(Self.ports.count)]
                    let garbage = dice.upTo(2) == 0
                    let stays = dice.upTo(2) == 0
                    guard
                        let raw = try? await strangerWire.connect(
                            to: TransportEndpoint("carplay-receiver:\(port)"))
                    else { continue }
                    if garbage {
                        try? await raw.send(
                            Data((0..<dice.between(1, 200)).map { _ in UInt8(dice.upTo(256)) }))
                    }
                    if stays { strays.append(raw) } else { await raw.close() }
                    knocked.append("\(port)\(garbage ? "+乱字节" : "")\(stays ? "" : "（随即走了）")")
                }
                journal.append("\(step) 别的地址来敲门：\(knocked.joined(separator: "、"))")
                try await stillCasts(line, "别的地址敲门")
            case 13:
                let count = dice.between(1, 6)
                for _ in 0..<count {
                    guard
                        let raw = try? await phoneWire.connect(to: TransportEndpoint("carplay-receiver:7000"))
                    else { continue }
                    if dice.upTo(2) == 0 {
                        try? await raw.send(Data("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\n".utf8))
                    }
                    strays.append(raw)
                }
                journal.append("\(step) 手机的地址上来了 \(count) 条没验证的控制连接")
                try await stillCasts(line, "来了几条没验证的控制连接")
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
                    await source.stop()
                    try await settle("喊停后收尾", 5) { cast.run.isDone }
                    await line.call.hangUp()
                    try checkCallNumbers("停了再投之前")
                    world.faults.clearFaults()
                    cast = try await startCast()
                    line = try await dial()
                    journal.append("\(step) 再投之后打通（\(line.manner)）")
                    try await stillCasts(line, "停了再投")
                }
            }
        }

        journal.append("收尾：喊停")
        cast.run.cancel()
        await source.stop()
        try await settle("最后喊停后收尾", 5) { cast.run.isDone }
        try checkPictures("全部做完")
        for phone in phones { await phone.shutdown() }
        for stray in strays { await stray.close() }
        try checkCallNumbers("全部做完")
        let census = await world.faults.settledCensus()
        guard census.isQuiet else {
            throw Failure(description: "收尾后还剩 \(census)；\(world.faults.leftovers().joined(separator: "；"))")
        }
        try await settle("时间源上的定时器都撤了", 5) { world.clock.pendingTimers == 0 }
        return phones.count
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
