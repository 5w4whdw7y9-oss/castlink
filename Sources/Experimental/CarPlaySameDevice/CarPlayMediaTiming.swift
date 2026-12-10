import CastLinkCore
import CastLinkPorts
import Foundation

/// CarPlay/AirPlay UDP 时钟同步通道（基于 `DatagramFabric` + `TimeSource`，无手写 POSIX 套接字）。
///
/// 协议语义：
/// - 32 字节 NTP 风格报文：请求 `[0x80, 210, 0, 7, ...]`，应答 `[0x80, 211, 0, 7, ...]`；
/// - 收到对端 `210` 请求时回 `211`（携带对端发送时间戳与本端收/发 NTP 时间戳）；
/// - 当对端 `peerPort != 0` 时，按 `syncInterval`（默认 1.0 s）发 `210` 探测，收到匹配 `211` 且
/// `0 <= rtt < 1.0 s` 时修正时钟偏移 `offset`。
public final class CarPlayMediaTiming: Sendable {
    public static let ntpEpochDeltaSeconds: Double = 2_208_988_800
    public static let defaultSyncInterval: TimeSpan = .seconds(1)
    public static let packetLength = 32

    public let localPort: UInt16
    private let state: State

    public init(
        datagrams: any DatagramFabric,
        clock: any TimeSource,
        peer: DatagramEndpoint,
        originUnixSeconds: Double = Date().timeIntervalSince1970,
        syncInterval: TimeSpan = CarPlayMediaTiming.defaultSyncInterval,
        peerAdmits: (@Sendable (String) -> Bool)? = nil
    ) throws {
        let socket = try datagrams.bind(port: 0, options: DatagramOptions())
        self.localPort = socket.localPort
        self.state = State(
            socket: socket, clock: clock, peer: peer,
            originNTPSeconds: originUnixSeconds + Self.ntpEpochDeltaSeconds,
            startInstant: clock.now(), syncInterval: syncInterval, peerAdmits: peerAdmits)
    }

    public func start() async {
        await state.start()
    }

    /// 返回当前对齐后的 64 位 NTP 固定点时间戳（高 32 位秒，低 32 位小数秒）。
    public func currentNTPTimestamp() async -> UInt64 {
        await state.currentNTPTimestamp()
    }

    /// 供测试检查当前已采纳的时钟偏移（秒）。
    public var currentOffsetSeconds: Double {
        get async { await state.currentOffset() }
    }

    public func stop() async {
        await state.stop()
    }

    /// 将秒（含小数）编码为 8 字节大端 NTP 固定点时间戳。
    public static func encodeNTP(_ seconds: Double) -> Data {
        guard seconds.isFinite, seconds > 0 else { return Data(count: 8) }
        let floored = floor(seconds)
        let whole = UInt64(min(floored, Double(UInt32.max)))
        let frac = UInt64(max(0, min(4_294_967_295.0, (seconds - floored) * 4_294_967_296.0)))
        let value = (whole << 32) | (frac & 0xFFFF_FFFF)
        return Data(stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: value >> $0) })
    }

    /// 将 8 字节大端 NTP 时间戳解码为秒；不足 8 字节视为无效并返回 0。
    public static func decodeNTP(_ bytes: Data) -> Double {
        guard bytes.count >= 8 else { return 0 }
        let value = bytes.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Double(value >> 32) + Double(value & 0xFFFF_FFFF) / 4_294_967_296.0
    }
}

extension CarPlayMediaTiming {
    private actor State {
        private let socket: any DatagramSocket
        private let clock: any TimeSource
        private let peer: DatagramEndpoint
        private let originNTPSeconds: Double
        private let startInstant: Instant
        private let syncInterval: TimeSpan
        private let peerAdmits: (@Sendable (String) -> Bool)?

        private var offsetSeconds: Double = 0
        private var pendingProbeStamp: Data?
        private var stopped = false
        private var readTask: Task<Void, Never>?
        private var initialProbeTask: Task<Void, Never>?
        private var syncTimer: (any CancelToken)?

        init(
            socket: any DatagramSocket,
            clock: any TimeSource,
            peer: DatagramEndpoint,
            originNTPSeconds: Double,
            startInstant: Instant,
            syncInterval: TimeSpan,
            peerAdmits: (@Sendable (String) -> Bool)?
        ) {
            self.socket = socket
            self.clock = clock
            self.peer = peer
            self.originNTPSeconds = originNTPSeconds
            self.startInstant = startInstant
            self.syncInterval = syncInterval
            self.peerAdmits = peerAdmits
        }

        func start() {
            guard !stopped, readTask == nil else { return }
            let incoming = socket.incoming
            readTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.readLoop(incoming)
            }
            if !peer.host.isEmpty, peer.port != 0 {
                initialProbeTask = Task { [weak self] in
                    await self?.sendProbeAndReschedule()
                }
            }
        }

        func currentNTPTimestamp() -> UInt64 {
            let bytes = CarPlayMediaTiming.encodeNTP(nowNTP())
            return bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }

        func currentOffset() -> Double {
            offsetSeconds
        }

        func stop() async {
            guard !stopped else { return }
            stopped = true
            initialProbeTask?.cancel()
            initialProbeTask = nil
            syncTimer?.cancel()
            syncTimer = nil
            readTask?.cancel()
            readTask = nil
            await socket.close()
        }

        private func nowNTP() -> Double {
            let elapsedNanos = clock.now().nanos &- startInstant.nanos
            return originNTPSeconds + Double(elapsedNanos) / 1_000_000_000.0 + offsetSeconds
        }

        private func sendProbeAndReschedule() async {
            guard !stopped, !Task.isCancelled, peer.port != 0 else { return }
            let stamp = CarPlayMediaTiming.encodeNTP(nowNTP())
            pendingProbeStamp = stamp
            var packet = Data([0x80, 210, 0, 7])
            packet.append(Data(count: 20))
            packet.append(stamp)
            try? await socket.send(packet, to: peer)
            guard !stopped, !Task.isCancelled else { return }
            syncTimer?.cancel()
            syncTimer = clock.schedule(after: syncInterval) { [weak self] in
                guard let self else { return }
                Task { await self.sendProbeAndReschedule() }
            }
        }

        private func readLoop(_ incoming: AsyncStream<DatagramPacket>) async {
            for await packet in incoming {
                if stopped || Task.isCancelled { return }
                let hostAdmitted: Bool
                if let peerAdmits {
                    hostAdmitted = peerAdmits(packet.from.host)
                } else {
                    hostAdmitted = peer.host.isEmpty || packet.from.host == peer.host
                }
                if !hostAdmitted { continue }
                if peer.port != 0, packet.from.port != peer.port { continue }
                let data = packet.data
                guard data.count == CarPlayMediaTiming.packetLength, data[data.startIndex] == 0x80 else {
                    continue
                }
                let base = data.startIndex
                let kind = data[base + 1]
                if kind == 210 {
                    let receivedTime = CarPlayMediaTiming.encodeNTP(nowNTP())
                    let sendTime = CarPlayMediaTiming.encodeNTP(nowNTP())
                    var reply = Data([0x80, 211, 0, 7, 0, 0, 0, 0])
                    reply.append(data[(base + 24)..<(base + 32)])
                    reply.append(receivedTime)
                    reply.append(sendTime)
                    try? await socket.send(reply, to: packet.from)
                } else if kind == 211, let pending = pendingProbeStamp {
                    let echoed = Data(data[(base + 8)..<(base + 16)])
                    guard echoed == pending else { continue }
                    let t1 = CarPlayMediaTiming.decodeNTP(pending)
                    let t2 = CarPlayMediaTiming.decodeNTP(Data(data[(base + 16)..<(base + 24)]))
                    let t3 = CarPlayMediaTiming.decodeNTP(Data(data[(base + 24)..<(base + 32)]))
                    let t4 = nowNTP()
                    let rtt = (t4 - t1) - (t3 - t2)
                    if rtt >= 0, rtt < 1.0 {
                        offsetSeconds += ((t2 - t1) + (t3 - t4)) / 2.0
                    }
                    pendingProbeStamp = nil
                }
            }
        }
    }
}
