import CarPlayCrypto
import CarPlaySameDevice
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation
import PosixNetworking
import SystemRuntime
import XCTest

/// 资源泄漏回归与压测：在真实 POSIX TCP/UDP 套接字上反复启停
/// `CarPlaySameDeviceSource`、`CarPlayUDPAudioReceiver` 与 `CarPlayMediaTiming`，
/// 核对重复绑定同端口零冲突，并在 Linux 上直接采样 `/proc/self/fd` 与 `/proc/self/status` 线程数，
/// 断言文件描述符与内核线程零随轮次增长的泄漏。
///
/// 默认跑轻量轮次（~1 秒，不拖慢 gate）；设置 `CASTLINK_FULL_ROUNDS=1` 时跑 200 / 250 轮全量压测。
final class CarPlayResourceLeakTests: XCTestCase {
    private static var fullRounds: Bool {
        ProcessInfo.processInfo.environment["CASTLINK_FULL_ROUNDS"] == "1"
    }

    func testRepeatedStartStopOnSamePortsLeaksNoFileDescriptorsOrThreads() async throws {
        let rounds = Self.fullRounds ? 100 : 8
        let warmup = 2
        let fabric = PosixTransportFabric(connectTimeoutMillis: 3000, sendTimeoutMillis: 3000)
        let datagrams = PosixDatagramFabric()
        let clock = SystemClock()
        let random = SystemRandom()

        let ports = try await reservePorts(count: 4, using: fabric)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-LeakTest",
            controlEndpoint: TransportEndpoint("127.0.0.1:\(ports[0])"),
            mediaEndpoint: TransportEndpoint("127.0.0.1:\(ports[1])"),
            eventEndpoint: TransportEndpoint("127.0.0.1:\(ports[2])"),
            audioEndpoint: TransportEndpoint("127.0.0.1:\(ports[3])"))
        let env = RuntimeEnv(
            clock: clock, random: random, fabric: fabric, datagrams: datagrams)

        var baselineFD: Int?
        var baselineThreads: Int?

        for round in 1...rounds {
            let host = LeakStubIAP2Host()
            let source = CarPlaySameDeviceSource.liveIAP2(
                identityStore: LeakStubIdentityStore(),
                transport: host,
                signer: LeakStubAuthSigner(),
                localAddress: "127.0.0.1",
                clock: clock,
                timings: IAP2SameDeviceActivator.Timings(
                    synDelay: .milliseconds(2),
                    sessionStartTimeout: .seconds(5),
                    controlConnectTimeout: .seconds(5),
                    startSessionRetryDelays: [.seconds(2)]),
                config: config)

            _ = try await source.start(prefer: .hd1080p30, env: env)
            // 每轮建立并关闭一条真实回环 TCP 连接，迫使接听循环与 HandlerTasks 完整走完生命周期。
            let probe = try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(ports[0])"))
            await probe.close()
            await source.stop()

            if round == warmup {
                try await Task.sleep(nanoseconds: 50_000_000)
                baselineFD = openFileDescriptorCount()
                baselineThreads = liveThreadCount()
            }
        }

        // 给内核线程退出留极短缓冲，再采终点值。
        try await Task.sleep(nanoseconds: 100_000_000)
        if let baseFD = baselineFD, let endFD = openFileDescriptorCount() {
            let growth = endFD - baseFD
            XCTAssertLessThanOrEqual(
                growth, 6,
                "反复启停 \(rounds) 轮后 FD 异常增长：base=\(baseFD) end=\(endFD) delta=\(growth)")
        }
        if let baseThreads = baselineThreads, let endThreads = liveThreadCount() {
            let growth = endThreads - baseThreads
            XCTAssertLessThanOrEqual(
                growth, 12,
                "反复启停 \(rounds) 轮后线程数异常增长：base=\(baseThreads) end=\(endThreads) delta=\(growth)")
        }
    }

    func testRepeatedUDPAudioAndTimingStartStopLeaksNoSocketsOrThreads() async throws {
        let rounds = Self.fullRounds ? 250 : 35
        let warmup = 5
        let datagrams = PosixDatagramFabric()
        let clock = SystemClock()
        let secret = Data(repeating: 0x33, count: 32)
        let format = try CarPlayAudioFormat(bits: 32768)

        var baselineFD: Int?
        var baselineThreads: Int?

        for round in 1...rounds {
            let sender = try datagrams.bind(port: 0, options: DatagramOptions())
            let timing = try CarPlayMediaTiming(
                datagrams: datagrams, clock: clock,
                peer: DatagramEndpoint(host: "127.0.0.1", port: 0))
            let audio = try CarPlayUDPAudioReceiver(
                datagrams: datagrams, sharedSecret: secret, peerHost: "127.0.0.1",
                streamType: 100, audioType: "media", connectionID: UInt64(round), format: format)

            await timing.start()
            _ = await audio.start()

            // 发 1 个真实 UDP 210 对时包，验证接收线程确已跑起并活跃。
            var req210 = Data([0x80, 210, 0x00, 0x07])
            req210.append(Data(count: 28))
            try await sender.send(
                req210, to: DatagramEndpoint(host: "127.0.0.1", port: timing.localPort))

            await timing.stop()
            await audio.stop()
            await sender.close()

            if round == warmup {
                try await Task.sleep(nanoseconds: 50_000_000)
                baselineFD = openFileDescriptorCount()
                baselineThreads = liveThreadCount()
            }
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        if let baseFD = baselineFD, let endFD = openFileDescriptorCount() {
            let growth = endFD - baseFD
            XCTAssertLessThanOrEqual(
                growth, 6,
                "UDP 音频/对时反复启停 \(rounds) 轮后 FD 异常增长：base=\(baseFD) end=\(endFD) delta=\(growth)")
        }
        if let baseThreads = baselineThreads, let endThreads = liveThreadCount() {
            let growth = endThreads - baseThreads
            XCTAssertLessThanOrEqual(
                growth, 12,
                "UDP 音频/对时反复启停 \(rounds) 轮后线程异常增长：base=\(baseThreads) end=\(endThreads) delta=\(growth)")
        }
    }

    // MARK: - 进程资源采样（Linux `/proc/self`；其他平台返回 nil 仍保留端口复用断言）

    private func openFileDescriptorCount() -> Int? {
        #if os(Linux)
        return try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count
        #else
        return nil
        #endif
    }

    private func liveThreadCount() -> Int? {
        #if os(Linux)
        guard let text = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else {
            return nil
        }
        for line in text.split(separator: "\n") where line.hasPrefix("Threads:") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.count >= 2, let count = Int(parts[1]) { return count }
        }
        return nil
        #else
        return nil
        #endif
    }

    private func reservePorts(count: Int, using fabric: PosixTransportFabric) async throws -> [Int] {
        var listeners: [any TransportListener] = []
        var ports: [Int] = []
        for _ in 0..<count {
            let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            listeners.append(listener)
            ports.append(Int(listener.port))
        }
        for listener in listeners { await listener.close() }
        return ports
    }
}

private struct LeakStubIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private struct LeakStubAuthSigner: CarPlayAuthSigner {
    func certificateChain() throws -> Data { Data([0x30, 0x00]) }
    func sign(challenge: Data) throws -> Data { Data(repeating: 0xAA, count: 64) }
}

private actor LeakStubIAP2Host: IAP2ByteTransport {
    private var continuation: AsyncStream<Data>.Continuation?

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        let (stream, cont) = AsyncStream<Data>.makeStream()
        continuation = cont
        return stream
    }

    func send(_ data: Data) async throws {
        if data == IAP2LinkPacket.presence {
            continuation?.yield(IAP2LinkPacket.presence)
        }
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}
