import CarLifeSink
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 补齐 `ResourceSoakTests` 对 `CarLifeSink`（7 通道监听）的 200 轮反复启停资源清点。
///
/// 平时跑 40 轮，`CASTLINK_FULL_ROUNDS=1` 拉满 200 轮：
/// 覆盖正常推流、握手中途取消、车机断电重连、按住触控喊停 4 类场景，校验对象释放、零残留监听/连接/定时器，
/// 以及进程 FD / 线程 / 常驻内存不随轮数增长。
final class CarLifeResourceSoakTests: XCTestCase {
    private static let rounds = StressRounds.count(full: 200, quick: 40)
    private static let baselineRound = rounds / 5

    private struct WatchedCarLifeSink: ProjectionSink {
        let inner: CarLifeSink
        let watch: ReleaseWatch
        let label: String

        var id: SinkID { inner.id }
        var capabilities: SinkCapabilities { inner.capabilities }
        func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }

        func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
            let session = try await inner.connect(to: peer, env: env)
            watch.watch(session as AnyObject, "\(label)的 CarLife 会话")
            return session
        }
    }

    private func processFootprint() -> (fds: Int, threads: Int, residentBytes: Int)? {
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8),
            let fdEntries = try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")
        else { return nil }
        func field(_ name: String) -> Int? {
            for line in status.split(separator: "\n") where line.hasPrefix(name + ":") {
                return Int(line.split(whereSeparator: { $0 == " " || $0 == "\t" }).dropFirst().first ?? "")
            }
            return nil
        }
        guard let threads = field("Threads"), let residentKB = field("VmRSS") else { return nil }
        return (fdEntries.count, threads, residentKB * 1024)
    }

    func testCarLifeTwoHundredRoundsLeaveNothingBehind() async throws {
        let sessions = ReleaseWatch()
        let sources = ReleaseWatch()
        var baseline: (fds: Int, threads: Int, residentBytes: Int)?
        var reconnected = 0

        func runRound(_ round: Int, _ what: String) async throws {
            let world = FaultWorld(seed: UInt64(round) + 1)
            let car = ScriptedCarLifeCar(fabric: world.wire)
            try car.start()
            let sink = WatchedCarLifeSink(
                inner: CarLifeSink(
                    handshakeTimeoutNanos: 30_000_000_000, random: { Data(repeating: 7, count: $0) }),
                watch: sessions, label: what)
            let peer = DiscoveredPeer(id: "carlife-car:7999", name: "scripted", sinkID: sink.id)

            if round % 4 == 2 {
                // 握手中途喊停，验 7 个通道监听器无一残留。
                let source = ScriptedSource()
                sources.watch(source, "\(what)的内容源")
                let env = world.env
                let run = Outcome {
                    try await SessionCoordinator().run(source: source, sink: sink, peer: peer, env: env)
                }
                try await Task.sleep(nanoseconds: UInt64.random(in: 0...5_000_000))
                run.cancel()
                await source.stop()
                try await waitUntil("\(what)：喊停后收尾", timeoutSeconds: 10) { run.isDone }
            } else {
                let running = try await FaultScenarios.startStreaming(
                    world: world, receiver: car, sink: sink, peer: peer)
                sources.watch(running.source, "\(what)的内容源")
                try await waitUntil("\(what)：车机收到 5 帧") { (car.latestFrames?.count ?? 0) >= 5 }
                switch round % 4 {
                case 1:
                    // 车机断电后重连再停。
                    let before = car.sessionCount
                    await car.powerOff()
                    try await FaultScenarios.assertPictureRecovers(car, afterSessions: before, what)
                    reconnected += 1
                case 3:
                    // 手指按着时停，验触控释放且无挂起。
                    await car.sendTouch(action: 0, contacts: [(0, 400, 240)])
                    let source = running.source
                    try await waitUntil("\(what)：按下回注到内容源") { source.heldSlots == [0] }
                default:
                    break
                }
                try await FaultScenarios.stop(running)
            }
            await car.shutdown()
            await world.assertNothingLeftBehind(what)
        }

        for round in 0..<Self.rounds {
            let what = "CarLife 第 \(round) 轮"
            try await runRound(round, what)
            await sessions.assertAllReleased(what)
            await sources.assertAllReleased(what)
            if round == Self.baselineRound { baseline = processFootprint() }
        }
        XCTAssertEqual(reconnected, Self.rounds / 4)

        if let baseline, let now = processFootprint() {
            print(
                "CarLife \(Self.rounds) 轮：FD \(baseline.fds) → \(now.fds)，"
                    + "线程 \(baseline.threads) → \(now.threads)，"
                    + "常驻内存 \(baseline.residentBytes / 1_048_576) → \(now.residentBytes / 1_048_576) MB")
            XCTAssertLessThanOrEqual(
                now.fds - baseline.fds, 2, "CarLife FD 异常增长（\(baseline.fds) → \(now.fds)）")
            XCTAssertLessThanOrEqual(
                now.threads, baseline.threads + 8,
                "CarLife 线程数增长（\(baseline.threads) → \(now.threads)）")
            XCTAssertLessThan(
                now.residentBytes - baseline.residentBytes, 24 * 1024 * 1024,
                "CarLife 常驻内存增长超过 24 MB")
        }
    }
}
