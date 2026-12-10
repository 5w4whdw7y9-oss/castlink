import CastLinkPorts
import Foundation

/// `easyconn --sim-car` 用的链路模型：把虚拟车机那一头的连接各包一层。
///
/// 模型很简单，知道它**不是**什么同样要紧：
/// - 限速：「手机 → 车机」的视频连接是一条恒定速率的管子，字节按先后排队通过
///   （一帧 N 字节占用 N×8 / 速率 秒）。
/// - 时延：两个方向各固定加这么久，次序不变。
/// - 没有 TCP 的行为：没有慢启动、没有丢包重传、没有乱序。丢包和乱序两种劣化它模拟不了，
///   需在真实网络代理与真实接收端上测量。
struct LinkModel: Sendable {
    /// 「手机 → 车机」视频连接的速率上限（bit/s）；nil 表示不限。
    var bitsPerSecond: Double?
    /// 单向时延（秒）；往返延迟是它的两倍。
    var oneWayDelay: TimeInterval

    var isActive: Bool { bitsPerSecond != nil || oneWayDelay > 0 }

    var summary: String {
        let rate = bitsPerSecond.map { "限速 \(Int(($0 / 1000).rounded())) kbps" } ?? "不限速"
        return "\(rate)，往返 \(Int((oneWayDelay * 2000).rounded())) ms"
    }
}

private func uptimeNanos() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

private func sleep(until deadline: UInt64) async {
    let now = uptimeNanos()
    if deadline > now { try? await Task.sleep(nanoseconds: deadline - now) }
}

/// 给虚拟车机用的传输网络：它连出去的每条连接都套上链路模型（监听不变）。
final class ShapedFabric: TransportFabric, @unchecked Sendable {
    private let base: any TransportFabric
    private let link: LinkModel
    private let onVideoDelivered: @Sendable (Data) -> Void

    /// - Parameter onVideoDelivered: 视频连接上每有一块数据送到车机就回调一次（按送达时刻）。
    init(
        _ base: any TransportFabric, link: LinkModel,
        onVideoDelivered: @escaping @Sendable (Data) -> Void
    ) {
        self.base = base
        self.link = link
        self.onVideoDelivered = onVideoDelivered
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        try base.listen(on: endpoint)
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        let transport = try await base.connect(to: endpoint)
        // 亿连的视频口固定是 10710；限速只加在它上面，别的连接流量很小。
        let isVideo = endpoint.id.hasSuffix(":10710")
        return ShapedTransport(
            transport, bitsPerSecond: isVideo ? link.bitsPerSecond : nil,
            delayNanos: UInt64(link.oneWayDelay * 1_000_000_000),
            onInbound: isVideo ? onVideoDelivered : nil)
    }
}

/// 一条套了链路模型的连接（车机这一头）。
private final class ShapedTransport: Transport, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    var peerAddress: String? { base.peerAddress }
    var establishedOrder: UInt64? { base.establishedOrder }
    private let base: any Transport
    private let delayNanos: UInt64
    private let outbound: AsyncStream<(data: Data, due: UInt64)>.Continuation

    init(
        _ base: any Transport, bitsPerSecond: Double?, delayNanos: UInt64,
        onInbound: (@Sendable (Data) -> Void)?
    ) {
        self.base = base
        self.delayNanos = delayNanos

        // 入站（手机 → 车机）：分两段。第一段一到就盖上到达时刻——第二段在等放行时不能耽误盖戳。
        let (stamped, stamp) = AsyncStream<(chunk: Data, arrivedAt: UInt64)>.makeStream()
        Task {
            for await chunk in base.incoming { stamp.yield((chunk, uptimeNanos())) }
            stamp.finish()
        }
        // 第二段：排队通过限速的管子，再加时延，到点才交给车机。
        let (incoming, deliver) = AsyncStream<Data>.makeStream()
        self.incoming = incoming
        Task {
            var linkFreeAt: UInt64 = 0
            for await (chunk, arrivedAt) in stamped {
                var leftLinkAt = max(linkFreeAt, arrivedAt)
                if let bitsPerSecond {
                    leftLinkAt += UInt64(Double(chunk.count) * 8 / bitsPerSecond * 1_000_000_000)
                }
                linkFreeAt = leftLinkAt
                await sleep(until: leftLinkAt + delayNanos)
                onInbound?(chunk)
                deliver.yield(chunk)
            }
            deliver.finish()
        }

        // 出站（车机 → 手机）：只加时延，保持次序。`send` 立刻返回，像写进 socket 缓冲一样。
        let (queued, enqueue) = AsyncStream<(data: Data, due: UInt64)>.makeStream()
        outbound = enqueue
        Task {
            for await (data, due) in queued {
                await sleep(until: due)
                try? await base.send(data)
            }
        }
    }

    func send(_ data: Data) async throws {
        outbound.yield((data, uptimeNanos() + delayNanos))
    }

    func close() async {
        outbound.finish()
        await base.close()
    }
}

/// 一次运行的统计：发送端产出了什么、（`--sim-car` 时）车机那头什么时候收到。
final class HarnessStats: @unchecked Sendable {
    private let lock = NSLock()
    private var producedAt: [Data: UInt64] = [:]
    private var producedFrames = 0
    private var producedKeyframes = 0
    private var producedBytes = 0
    private var firstProducedAt: UInt64?
    private var lastProducedAt: UInt64?
    private var keyframeRequests = 0
    private var encoderRestarts = 0
    private var deliveredFrames = 0
    private var deliveredBytes = 0
    private var latenciesNanos: [UInt64] = []

    /// 一帧的指纹：访问单元的最后 16 字节。宿上线前会去掉开头的 AUD/SEI、重排起始码，
    /// 但最后一个片的结尾不动，所以两头算出来一样。
    private static func fingerprint(_ accessUnit: Data) -> Data { Data(accessUnit.suffix(16)) }

    func produced(_ accessUnit: Data, keyframe: Bool) {
        let now = uptimeNanos()
        lock.withLock {
            producedFrames += 1
            producedBytes += accessUnit.count
            if keyframe { producedKeyframes += 1 }
            if firstProducedAt == nil { firstProducedAt = now }
            lastProducedAt = now
            producedAt[Self.fingerprint(accessUnit)] = now
        }
    }

    func keyframeRequested() { lock.withLock { keyframeRequests += 1 } }
    func encoderRestarted() { lock.withLock { encoderRestarts += 1 } }

    /// 视频连接上送到车机的一块数据：`[4 字节长度][访问单元]`；长度为 0 的是保活空帧，不算。
    func delivered(_ chunk: Data) {
        guard chunk.count > 4 else { return }
        let now = uptimeNanos()
        lock.withLock {
            deliveredFrames += 1
            deliveredBytes += chunk.count - 4
            if let sentAt = producedAt[Self.fingerprint(chunk)], now >= sentAt {
                latenciesNanos.append(now - sentAt)
            }
        }
    }

    /// 发送端一侧的小结（任何模式都有）。
    var producerSummary: String {
        lock.withLock {
            let seconds = Self.seconds(from: firstProducedAt, to: lastProducedAt)
            let megabits =
                seconds > 0 ? String(format: "%.2f", Double(producedBytes) * 8 / seconds / 1_000_000) : "—"
            return "产出 \(producedFrames) 帧（\(String(format: "%.1f", seconds)) 秒，\(megabits) Mbps，"
                + "关键帧 \(producedKeyframes) 个）；收到关键帧请求 \(keyframeRequests) 次，"
                + "为补关键帧重启编码器 \(encoderRestarts) 次"
        }
    }

    /// 车机一侧的小结（只有 `--sim-car` 有）。帧率按源的出帧时长算：
    /// 源出了 N 秒的帧，这段时间里车机收到多少。
    var deliverySummary: String {
        lock.withLock {
            let seconds = Self.seconds(from: firstProducedAt, to: lastProducedAt)
            let fps = seconds > 0 ? String(format: "%.2f", Double(deliveredFrames) / seconds) : "—"
            let megabits =
                seconds > 0 ? String(format: "%.2f", Double(deliveredBytes) * 8 / seconds / 1_000_000) : "—"
            let sorted = latenciesNanos.sorted()
            func percentile(_ fraction: Double) -> String {
                guard !sorted.isEmpty else { return "—" }
                let index = min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded()))
                return String(format: "%.0f", Double(sorted[index]) / 1_000_000)
            }
            return "送达 \(deliveredFrames)/\(producedFrames) 帧 = \(fps) fps（\(megabits) Mbps）；"
                + "从出帧到送达：中位 \(percentile(0.5)) ms，95 分位 \(percentile(0.95)) ms，"
                + "最大 \(percentile(1)) ms（对上号的 \(sorted.count) 帧）"
        }
    }

    private static func seconds(from start: UInt64?, to end: UInt64?) -> Double {
        guard let start, let end, end > start else { return 0 }
        return Double(end - start) / 1_000_000_000
    }
}
