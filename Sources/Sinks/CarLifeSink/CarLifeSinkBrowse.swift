import CarLifeProtocol
import CastLinkCore
import CastLinkPorts
import Foundation

extension CarLifeSink {
    /// 设备列表里的 CarLife 条目。
    ///
    /// - 固定有一条「自动查找车机」（`autoDiscoveryPeerID`）：点它就广播并逐个地址找，谁先反连连谁。
    /// - 构造时指定了车机 IP 的话，再有一条那台车机。
    /// - 主动向手机 8999 发查询的车机按地址列出来，10 秒没再问就从列表里拿掉。浏览期间只听不回：
    ///   七条通道还没在听，这时回「准备好了」只会让车机连个空。
    ///
    /// 运行环境没给数据报端口时退回默认做法（只有构造时写死的那一条）。
    public func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        guard let datagrams = env.datagrams else { return PeerEvents.fixed(discover(env: env)) }
        let configuredHost = CarLifeDiscovery.ipv4Host(in: carDiscovery.id)
        var fixed = [DiscoveredPeer(id: Self.autoDiscoveryPeerID, name: "CarLife（自动查找车机）", sinkID: id)]
        if let configuredHost {
            fixed.append(
                DiscoveredPeer(id: carDiscovery.id, name: "CarLife 车机 \(configuredHost)", sinkID: id))
        }
        let browse = CarLifeBrowse(
            sinkID: id, configuredHost: configuredHost, queryPort: queryPort, datagrams: datagrams,
            clock: env.clock, localAddresses: env.localAddresses)
        return AsyncThrowingStream { continuation in
            for peer in fixed { continuation.yield(.appeared(peer)) }
            let task = Task {
                await browse.run { continuation.yield($0) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 按地址列出来的车机在列表里用的标识：`地址:7999`，拿它去连就是只找这一台。
    static func peerID(forHost host: String) -> String { "\(host):\(CarLifeDiscovery.beaconPort)" }
}

/// 听 8999 上的查询，把「谁在找手机」报成接收端的出现与消失。
struct CarLifeBrowse: Sendable {
    let sinkID: SinkID
    /// 构造时指定的那台车机：它已经有固定条目，不再按查询重复列。
    let configuredHost: String?
    let queryPort: SharedDatagramPort
    let datagrams: any DatagramFabric
    let clock: any TimeSource
    let localAddresses: (any LocalAddressProvider)?

    private enum Tick: Sendable {
        case packet(DatagramPacket)
        case expiry
    }

    /// 一直跑到所在的任务被取消；8999 绑不上（被别的 App 占着）时直接返回。
    func run(_ report: @escaping @Sendable (PeerEvent) -> Void) async {
        guard let socket = await queryPort.join(datagrams) else { return }
        let (ticks, input) = AsyncStream<Tick>.makeStream()
        let forwarding = Task {
            for await packet in socket.incoming { input.yield(.packet(packet)) }
            input.finish()
        }
        var tracker = CarLifePeerTracker()
        var timer: (any CancelToken)?
        // 本机地址一秒内只查一次（理由同 CarLifeDiscoveryRun 的应答循环）。
        var addresses: [LocalAddress] = []
        var addressesReadAt: Int64?

        for await tick in ticks {
            let now = clock.now().nanos
            if case .packet(let packet) = tick {
                if addressesReadAt.map({ now - $0 >= 1_000_000_000 || now < $0 }) ?? true {
                    addresses = localAddresses?.currentAddresses() ?? []
                    addressesReadAt = now
                }
                let host = packet.from.host
                if host != configuredHost,
                    CarLifeDiscovery.shouldAnswer(
                        packet.data, from: host, explicitHost: nil, localAddresses: addresses),
                    tracker.sawQuery(from: host, nowNanos: now)
                {
                    report(
                        .appeared(
                            DiscoveredPeer(
                                id: CarLifeSink.peerID(forHost: host), name: "CarLife 车机 \(host)",
                                sinkID: sinkID)))
                }
            }
            for host in tracker.expire(nowNanos: now) {
                report(.disappeared(id: CarLifeSink.peerID(forHost: host)))
            }
            // 名单变了（或刷新了时间）：到期的闹钟重新定。
            timer?.cancel()
            timer = tracker.nextExpiryNanos.map { next in
                clock.schedule(after: TimeSpan(nanos: max(1, next - now))) { input.yield(.expiry) }
            }
        }
        timer?.cancel()
        await socket.close()
        await forwarding.value
    }
}
