import CarLifeProtocol
import CastLinkCore
import CastLinkPorts
import Foundation
import VideoFraming

/// 百度 CarLife Sink：手机监听七条通道端口，用 UDP 让车机找到自己（发信标、答查询，见
/// `CarLifeSinkDiscovery.swift`），车机反连后由 `CarLifeSession` 状态机驱动（认证/加密/视频协商/触控按键）。
/// 运行环境没给数据报端口时退回旧做法：向车机发现端口发一字节 TCP “poke”（只有仿真车机认）。
/// 会话建起来之后的事（断线、心跳、定期刷新、参数集、积压）在 `CarLifeSinkSession`。
/// 握手时限（`handshakeTimeoutNanos`）按运行环境的时间源计。
public struct CarLifeSink: ProjectionSink, Sendable {
    public static let channelPorts = [7240, 8240, 9240, 9241, 9242, 9340, 9440]

    public let id = SinkID("carlife")
    public private(set) var capabilities: SinkCapabilities
    let carDiscovery: TransportEndpoint
    /// UDP 8999：设备列表（听谁在找手机）与正在进行的连接（回答查询）合用，见 `SharedDatagramPort`。
    let queryPort = SharedDatagramPort(port: CarLifeDiscovery.queryPort)
    private let phoneHost: String
    private let handshakeTimeoutNanos: UInt64
    private let random: @Sendable (Int) -> Data
    private let route: RouteHint
    /// 投屏期间每隔这么久向内容源要一个关键帧；nil 表示不要。见 `init` 的说明。
    private let keyframeRefreshInterval: TimeSpan?

    /// - Parameter keyframeRefreshInterval: 投屏期间定期向内容源要关键帧的间隔，默认 1.5 秒，照参考实现
    ///   （有的车机解码器重置后只能从关键帧恢复，且重置时不通知手机）。代价是每个间隔一个关键帧的码率；
    ///   真车上确认不需要的话可以调长，或给 nil 关掉。
    public init(
        carDiscovery: TransportEndpoint = TransportEndpoint("carlife-car:7999"),
        phoneHost: String = "phone",
        capabilities: SinkCapabilities = SinkCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30,
            wantsAudio: false, sendsInput: true),
        handshakeTimeoutNanos: UInt64 = 15_000_000_000,
        random: @escaping @Sendable (Int) -> Data = CarLifeSink.systemRandom,
        route: RouteHint = .any,
        keyframeRefreshInterval: TimeSpan? = TimeSpan(nanos: CarLifeKeepAlive.referenceKeyframeIntervalNanos)
    ) {
        self.carDiscovery = carDiscovery
        self.phoneHost = phoneHost
        self.capabilities = capabilities
        self.handshakeTimeoutNanos = handshakeTimeoutNanos
        self.random = random
        self.route = route
        self.keyframeRefreshInterval = keyframeRefreshInterval
    }

    public static func systemRandom(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    public func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let peer = DiscoveredPeer(id: carDiscovery.id, name: "CarLife 车机", sinkID: id)
        return AsyncStream { continuation in
            continuation.yield(peer)
            continuation.finish()
        }
    }

    public func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let fabric = env.fabric
        // 往诊断里记的只有固定的词和数：哪一步、几个、端口号（都是协议里写死的）。车机的地址、车机发来的文字、
        // 握手里的随机数和密钥一样都不记。
        let notes = env.notes
        var listeners: [Int: any TransportListener] = [:]
        let session = CarLifeSinkSession(
            capabilities: capabilities, random: random,
            negotiationTimeoutNanos: handshakeTimeoutNanos,
            keyframeRefreshNanos: keyframeRefreshInterval?.nanos,
            clock: env.clock, notes: notes)
        var started = false
        do {
            for (index, port) in Self.channelPorts.enumerated() {
                do {
                    listeners[index + 1] = try fabric.listen(
                        on: TransportEndpoint("\(phoneHost):\(port)"))
                } catch {
                    notes?.note("carlife.listen_failed", ["port": "\(port)", "error": ErrorDigest.of(error)])
                    throw error
                }
            }
            notes?.note("carlife.listening", ["ports": "\(listeners.count)"])

            var discovery: CarLifeDiscoveryRun?
            if let datagrams = env.datagrams {
                // UDP 发现：七条通道已经在听了，这时才发信标、答查询——车机一收到就会反连。
                let run = try await CarLifeDiscoveryRun.start(
                    peerID: peer.id, datagrams: datagrams, queryPort: queryPort, env: env)
                discovery = run
                notes?.note(
                    "carlife.discovery", ["mode": "udp", "answersQueries": run.answersQueries ? "1" : "0"])
            } else {
                notes?.note("carlife.discovery", ["mode": "poke"])
                // “poke”发现：向车机发现端口发一字节，车机随后反连通道端口（按路由约束绑定网卡）。
                let poke = try await fabric.connect(to: TransportEndpoint(peer.id), route: route)
                do {
                    try await poke.send(Data([0]))
                } catch {
                    // 发不出去也要把这条连接关掉，不能留着。
                    await poke.close()
                    throw error
                }
                await poke.close()
            }

            // 监听器与发现都交给会话持有，由 teardown 统一关闭（否则重连时同端口再 listen 撞 EADDRINUSE）。
            session.adopt(discovery)
            started = true
            try await session.start(listeners: listeners)
            // 车机已连上并协商完：信标停发；查询继续回答到会话结束。
            await discovery?.stopBeacons()
            return session
        } catch {
            // 协商/反连失败：已进 start 的话由 teardown 统一收尾（关监听器+已连通道+取消 accept/超时任务，
            // 否则它们全泄漏）；还没进 start 的话会话没接管监听器，手动关掉已建的那几个。
            if started {
                await session.teardown()
            } else {
                for listener in listeners.values { await listener.close() }
            }
            throw error
        }
    }
}

extension CarLifeSink: ResolutionLimitable {
    /// CarLife 的画面尺寸是手机定的（协商时告诉车机）：按上限等比缩小。返回的副本与原来的共用 8999 端口。
    public func limitingResolution(maxWidth: Int, maxHeight: Int) -> any ProjectionSink {
        var limited = self
        limited.capabilities = capabilities.limitingResolution(maxWidth: maxWidth, maxHeight: maxHeight)
        return limited
    }
}
