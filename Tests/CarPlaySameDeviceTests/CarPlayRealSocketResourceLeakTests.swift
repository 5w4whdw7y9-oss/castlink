import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CarPlayPairing
import CarPlayReceiverControl
import CarPlaySameDevice
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation
import PosixNetworking
import RTSPMessage
import SystemRuntime
import TLV8
import XCTest

@testable import Simulation

/// 真实 POSIX TCP/UDP 套接字下 `CarPlaySameDeviceSource` / `CarPlayUDPAudioReceiver` / `CarPlayMediaTiming`
/// 反复开始/停止的资源泄漏压测。
///
/// 平时跑轻量轮数（< 2 秒），设 `CASTLINK_FULL_ROUNDS=1` 时拉满 200 轮：
/// 实测 Linux `/proc/self/fd` 套接字/描述符数、`/proc/self/status` 线程数与 `VmRSS` 常驻内存，
/// 同时用弱引用盯死每次启停的对象全部释放（零循环引用、零 FD 泄漏、零线程/内存随轮数增长）。
final class CarPlayRealSocketResourceLeakTests: XCTestCase {
    private static let isFull = ProcessInfo.processInfo.environment["CASTLINK_FULL_ROUNDS"] == "1"
    private static let sourceRounds = isFull ? 200 : 6
    private static let udpRounds = isFull ? 200 : 40

    private struct Footprint {
        let fds: Int
        let threads: Int
        let residentBytes: Int
    }

    private func measureFootprint() -> Footprint? {
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8),
            let fdEntries = try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")
        else { return nil }
        func field(_ name: String) -> Int? {
            for line in status.split(separator: "\n") where line.hasPrefix(name + ":") {
                return Int(line.split(whereSeparator: { $0 == " " || $0 == "\t" }).dropFirst().first ?? "")
            }
            return nil
        }
        guard let threads = field("Threads"), let rssKB = field("VmRSS") else { return nil }
        return Footprint(fds: fdEntries.count, threads: threads, residentBytes: rssKB * 1024)
    }

    private func assertNoGrowth(
        from baseline: Footprint?, label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let baseline, let now = measureFootprint() else { return }
        let fdDelta = now.fds - baseline.fds
        let rssDeltaMB = Double(now.residentBytes - baseline.residentBytes) / 1_048_576.0
        print(
            "\(label)：FD \(baseline.fds) → \(now.fds)（\(fdDelta >= 0 ? "+" : "")\(fdDelta)），"
                + "线程 \(baseline.threads) → \(now.threads)，"
                + "常驻内存 \(baseline.residentBytes / 1_048_576) → \(now.residentBytes / 1_048_576) MB"
                + "（\(String(format: "%+.1f", rssDeltaMB)) MB）")
        XCTAssertLessThanOrEqual(
            fdDelta, 2, "\(label)：文件描述符疑似泄漏（\(baseline.fds) → \(now.fds)）",
            file: file, line: line)
        XCTAssertLessThanOrEqual(
            now.threads, baseline.threads + 8,
            "\(label)：线程数异常增长（\(baseline.threads) → \(now.threads)）",
            file: file, line: line)
        XCTAssertLessThan(
            now.residentBytes - baseline.residentBytes, 24 * 1024 * 1024,
            "\(label)：常驻内存增长超过 24 MB（\(baseline.residentBytes / 1_048_576) → \(now.residentBytes / 1_048_576) MB）",
            file: file, line: line)
    }

    /// 借操作系统临时分配 N 个空闲回环端口并立即释放（防与其他测试抢固定端口）。
    private func pickFreePorts(count: Int, using fabric: PosixTransportFabric) async throws -> [UInt16] {
        var listeners: [any TransportListener] = []
        var ports: [UInt16] = []
        for _ in 0..<count {
            let l = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            listeners.append(l)
            ports.append(l.port)
        }
        for l in listeners { await l.close() }
        return ports
    }

    // MARK: - 1. 真实 POSIX TCP + UDP 下 CarPlaySameDeviceSource 反复启停（含完整验证 + 加密 SETUP + 并发 stop）

    func testCarPlaySameDeviceStartStopChurnLeaksNoPosixFDsThreadsOrMemory() async throws {
        let fabric = PosixTransportFabric(connectTimeoutMillis: 2000, sendTimeoutMillis: 2000)
        let datagrams = PosixDatagramFabric()
        let clock = SystemClock()
        let random = SystemRandom()

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("soak-iphone".utf8)
        let hd720p30 = NegotiatedFormat(
            width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true)

        let baselineRound = max(2, Self.sourceRounds / 5)
        var baseline: Footprint?

        func runOneRound(_ round: Int) async throws -> WeakRef<CarPlaySameDeviceSource> {
            let ports = try await pickFreePorts(count: 4, using: fabric)
            let controlEP = TransportEndpoint("127.0.0.1:\(ports[0])")
            let config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-LeakSoak",
                controlEndpoint: controlEP,
                mediaEndpoint: TransportEndpoint("127.0.0.1:\(ports[1])"),
                eventEndpoint: TransportEndpoint("127.0.0.1:\(ports[2])"),
                audioEndpoint: TransportEndpoint("127.0.0.1:\(ports[3])"),
                advertisesAirPlayService: false,
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controller.publicKey])

            let activator = SoakStubActivator()
            let source = CarPlaySameDeviceSource(
                identityStore: SoakImportedIdentity(),
                activator: activator,
                config: config)
            let weakSource = WeakRef(source)

            let env = RuntimeEnv(
                clock: clock, random: random, fabric: fabric, datagrams: datagrams)
            _ = try await source.start(prefer: hd720p30, env: env)

            if round % 3 == 0 {
                // 经真实 POSIX TCP 连控制口：pair-verify → 加密 SETUP(timing) + SETUP(audio 102) 开真实 OS UDP 套接字。
                let control = try await fabric.connect(to: controlEP)
                let inbox = CarPlayTestStreamInbox(control.incoming)
                defer { inbox.cancel() }

                func sendAndReadRaw(_ bytes: Data) async throws -> RTSPMessage.Response {
                    try await control.send(bytes)
                    var acc = Data()
                    while true {
                        acc.append(try await inbox.next(description: "soak 明文应答"))
                        if let (resp, consumed) = try RTSPMessage.parseResponse(acc),
                            consumed == acc.count
                        {
                            return resp
                        }
                    }
                }

                let verifier = CarPlayVerifyController(
                    controllerID: controllerID, controllerLTSK: controller.privateKey,
                    accessoryLTPK: accessory.publicKey)
                let m1 = TLV8.encode([
                    TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
                    TLV8.Item(type: PairingTLV.Kind.publicKey, value: verifier.m1PublicKey),
                ])
                let m2Resp = try await sendAndReadRaw(
                    RTSPMessage.encode(
                        RTSPMessage.Request(
                            method: "POST", uri: "/pair-verify",
                            headers: RTSPHeaders([
                                ("CSeq", "1"), ("Content-Type", CarPlayReceiverControl.tlv8Type),
                            ]),
                            body: m1)))
                let m2Items = try TLV8.decode(m2Resp.body)
                let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
                let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))
                let m3Enc = try verifier.finish(accessoryPublicKey: aPub, encrypted: m2Enc)
                let m3 = TLV8.encode([
                    TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
                    TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
                ])
                let m4Resp = try await sendAndReadRaw(
                    RTSPMessage.encode(
                        RTSPMessage.Request(
                            method: "POST", uri: "/pair-verify",
                            headers: RTSPHeaders([
                                ("CSeq", "2"), ("Content-Type", CarPlayReceiverControl.tlv8Type),
                            ]),
                            body: m3)))
                XCTAssertEqual(m4Resp.statusCode, 200)

                let secret = try verifier.sharedSecret(accessoryPublicKey: aPub)
                let cipher = HAPSecureSession(
                    sendKey: CarPlayReceiverControl.deriveControlKey(
                        secret, info: "Control-Write-Encryption-Key"),
                    recvKey: CarPlayReceiverControl.deriveControlKey(
                        secret, info: "Control-Read-Encryption-Key"))

                var plainBuf = Data()
                func sendEncrypted(_ req: RTSPMessage.Request) async throws -> RTSPMessage.Response {
                    try await control.send(try cipher.encrypt(RTSPMessage.encode(req)))
                    while true {
                        if let (resp, consumed) = try RTSPMessage.parseResponse(plainBuf) {
                            plainBuf.removeSubrange(
                                plainBuf.startIndex..<(plainBuf.startIndex + consumed))
                            return resp
                        }
                        let chunk = try await inbox.next(description: "soak 加密应答")
                        for p in try cipher.pushInbound(chunk) { plainBuf.append(p) }
                    }
                }

                // 开真实 UDP 对时口 + 真实 UDP 音频数据口/控制口。
                let setup1 = try await sendEncrypted(
                    RTSPMessage.Request(
                        method: "SETUP", uri: "rtsp://127.0.0.1/1",
                        headers: RTSPHeaders([
                            ("CSeq", "3"), ("Content-Type", CarPlayReceiverControl.plistType),
                        ]),
                        body: try BinaryPlist.serialize(.dict(["timingPort": .integer(0)]))))
                XCTAssertEqual(setup1.statusCode, 200)

                let setup2 = try await sendEncrypted(
                    RTSPMessage.Request(
                        method: "SETUP", uri: "rtsp://127.0.0.1/1",
                        headers: RTSPHeaders([
                            ("CSeq", "4"), ("Content-Type", CarPlayReceiverControl.plistType),
                        ]),
                        body: try BinaryPlist.serialize(
                            .dict([
                                "streams": .array([
                                    .dict([
                                        "type": .integer(100),
                                        "audioFormat": .integer(32768),
                                        "audioType": .string("media"),
                                        "streamConnectionID": .integer(Int64(round + 1)),
                                    ])
                                ])
                            ]))))
                XCTAssertEqual(setup2.statusCode, 200)
                await control.close()
            }

            if round % 2 == 0 {
                // 并发双 stop，验无重入泄漏。
                async let s1: Void = source.stop()
                async let s2: Void = source.stop()
                _ = await (s1, s2)
            } else {
                await source.stop()
            }
            return weakSource
        }

        var refs: [WeakRef<CarPlaySameDeviceSource>] = []
        for round in 0..<Self.sourceRounds {
            let ref = try await runOneRound(round)
            refs.append(ref)
            if round == baselineRound {
                // 让操作系统异步回收上一轮已关套接字后再取基线。
                try? await Task.sleep(nanoseconds: 20_000_000)
                baseline = measureFootprint()
            }
        }

        let snapshot = refs
        // 等所有后台收尾任务让出，确认每个 CarPlaySameDeviceSource 实例全部被 ARC 释放。
        let allReleased = await waitUntil { snapshot.allSatisfy { $0.value == nil } }
        XCTAssertTrue(
            allReleased,
            "CarPlaySameDeviceSource 存在未释放对象：残留 \(snapshot.filter { $0.value != nil }.count) 个")
        assertNoGrowth(
            from: baseline, label: "真 POSIX 套接字 CarPlaySameDeviceSource \(Self.sourceRounds) 轮启停")
    }

    // MARK: - 2. 真实 POSIX UDP 下 CarPlayUDPAudioReceiver + CarPlayMediaTiming 反复启停

    func testUDPAudioAndTimingChurnLeaksNoPosixFDsThreadsOrMemory() async throws {
        let datagrams = PosixDatagramFabric()
        let clock = SystemClock()
        let secret = Data(repeating: 0x2B, count: 32)
        let pcm48k = try CarPlayAudioFormat(bits: 32768)

        let baselineRound = max(2, Self.udpRounds / 5)
        var baseline: Footprint?
        var audioRefs: [WeakRef<CarPlayUDPAudioReceiver>] = []
        var timingRefs: [WeakRef<CarPlayMediaTiming>] = []

        func runOneUDPRound(_ round: Int) async throws -> (
            WeakRef<CarPlayUDPAudioReceiver>, WeakRef<CarPlayMediaTiming>
        ) {
            let receiver = try CarPlayUDPAudioReceiver(
                datagrams: datagrams, sharedSecret: secret, peerHost: "127.0.0.1",
                streamType: 100, audioType: "media", connectionID: UInt64(round + 1), format: pcm48k)
            let timing = try CarPlayMediaTiming(
                datagrams: datagrams, clock: clock,
                peer: DatagramEndpoint(host: "127.0.0.1", port: 0),
                originUnixSeconds: 1_796_480_000.0)
            let wAudio = WeakRef(receiver)
            let wTiming = WeakRef(timing)

            _ = await receiver.start()
            await timing.start()

            if round % 4 == 0 {
                let peerSock = try datagrams.bind(port: 0, options: DatagramOptions())
                let probe210 = Data([0x80, 210, 0, 7]) + Data(count: 28)
                try? await peerSock.send(
                    probe210, to: DatagramEndpoint(host: "127.0.0.1", port: timing.localPort))
                try? await peerSock.send(
                    Data([0x80, 0xD5, 0, 1]),
                    to: DatagramEndpoint(host: "127.0.0.1", port: receiver.controlPort))
                await peerSock.close()
            }

            await receiver.stop()
            await timing.stop()
            return (wAudio, wTiming)
        }

        for round in 0..<Self.udpRounds {
            let (wa, wt) = try await runOneUDPRound(round)
            audioRefs.append(wa)
            timingRefs.append(wt)
            if round == baselineRound {
                try? await Task.sleep(nanoseconds: 20_000_000)
                baseline = measureFootprint()
            }
        }

        let audioSnap = audioRefs
        let timingSnap = timingRefs
        let audioFreed = await waitUntil { audioSnap.allSatisfy { $0.value == nil } }
        let timingFreed = await waitUntil { timingSnap.allSatisfy { $0.value == nil } }
        XCTAssertTrue(audioFreed, "CarPlayUDPAudioReceiver 有对象未释放")
        XCTAssertTrue(timingFreed, "CarPlayMediaTiming 有对象未释放")
        assertNoGrowth(
            from: baseline, label: "真 POSIX UDP 音频+对时 \(Self.udpRounds) 轮启停")
    }

    private func waitUntil(
        attempts: Int = 400, condition: @Sendable () -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }
}

private final class WeakRef<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

private struct SoakImportedIdentity: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private actor SoakStubActivator: SameDeviceActivator {
    func activate(request: SameDeviceActivationRequest) async throws -> any SameDeviceActivationHandle {
        let (stream, cont) = AsyncStream<SameDeviceActivatorEvent>.makeStream()
        return Handle(events: stream, cont: cont)
    }

    private final class Handle: SameDeviceActivationHandle, Sendable {
        let events: AsyncStream<SameDeviceActivatorEvent>
        private let cont: AsyncStream<SameDeviceActivatorEvent>.Continuation
        init(
            events: AsyncStream<SameDeviceActivatorEvent>,
            cont: AsyncStream<SameDeviceActivatorEvent>.Continuation
        ) {
            self.events = events
            self.cont = cont
        }
        func deactivate() async { cont.finish() }
    }
}
