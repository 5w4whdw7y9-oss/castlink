import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation

extension EasyConnReverseSink {
    /// 持续发现亿连车机：运行环境里有服务浏览就浏览 `_EasyConn._tcp`，车机上线、换地址、下线都有事件；
    /// 没有就回落到构造时给定的邀请端点。
    ///
    /// 运行环境给了本机地址表时，另应要求找一遍（用户点「扫描整个网段」，`scanForReceivers()`）：一台车机都没有
    /// 浏览到时去扫手机所在网段里的地址，见 `EasyConnProbing.swift`。**不自己找。**
    public func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        guard let browser = env.serviceBrowser else { return PeerEvents.fixed(discover(env: env)) }
        let sinkID = id
        let type = ServiceType(EasyConnDiscovery.serviceType, domain: EasyConnDiscovery.domain)
        let announced = PeerEvents.map(browser.browse(type)) { Self.peer(from: $0, sinkID: sinkID) }
        guard let addresses = env.localAddresses else {
            return Self.notingWhenCarsAreFound(announced, scansWhenAsked: false, env: env)
        }
        return Self.notingWhenCarsAreFound(
            peerEvents(scanningAlongside: announced, addresses: addresses, env: env), scansWhenAsked: true,
            env: env)
    }

    /// 找车机这件事记两笔：开始找（`easyconn.discovery.started`），和每台车机找到的那一刻
    /// （`easyconn.discovery.heard`：是浏览到的还是探测到的、从开始找算起过了多久）。
    ///
    /// 记录这两笔便于区分「车机应用起得晚」与「服务已就绪但 mDNS 广播到达慢」：同一台先被探测到、后被浏览到的，
    /// 两笔 `heard` 之差即端口已就绪到广播到达的耗时（要用户点过「扫描整个网段」才有探测到的那一笔）。
    ///
    /// `started` 带一项 `probing=manual|off`：`manual` 是这一次找得了「扫描整个网段」（不自己探，用户点了才探一遍）；
    /// `off` 是运行环境没给本机地址表，找不了。早先的版本这一项是 `on|off`（实验开关开着就自己一轮一轮探）。
    ///
    /// 同一台、同一种来源只记一次；下线了再上线、探测到的换成浏览到的，各再记一笔。
    static func notingWhenCarsAreFound(
        _ events: AsyncThrowingStream<PeerEvent, any Error>, scansWhenAsked: Bool, env: RuntimeEnv
    ) -> AsyncThrowingStream<PeerEvent, any Error> {
        AsyncThrowingStream { continuation in
            // 「开始找」的时刻在订阅的这一下就取，不等下面的任务排上队：浏览和探测也是这一下开始的。
            let began = env.clock.now()
            env.note("easyconn.discovery.started", ["probing": scansWhenAsked ? "manual" : "off"])
            let task = Task {
                var heard: [String: DiscoveredPeer.Origin] = [:]
                do {
                    for try await event in events {
                        switch event {
                        case .appeared(let peer), .updated(let peer):
                            let before = heard.updateValue(peer.origin, forKey: peer.id)
                            if before != peer.origin {
                                env.note(
                                    "easyconn.discovery.heard",
                                    [
                                        "peer": peer.id,
                                        "origin": peer.origin == .probed ? "probed" : "announced",
                                        "afterMs": "\((env.clock.now().nanos - began.nanos) / 1_000_000)",
                                        "before": before.map { $0 == .probed ? "probed" : "announced" }
                                            ?? "-",
                                    ])
                            }
                        case .disappeared(let id):
                            heard[id] = nil
                        }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 把一个 `_EasyConn._tcp` 服务实例映射成接收端；连不了的实例返回 nil。
    ///
    /// - 地址只取 IPv4：车机的邀请监听只开在 IPv4 上，而且它拿邀请连接的 IPv4 来源地址反连手机。
    ///   解析出来的地址里没有 IPv4 时，用车机自己写在 TXT 里的 `ip` 兜底（真机实抓有这一项）；
    ///   两头都没有，就不是可用的接收端。
    ///   兜底留作防万一，以防带前导斜杠主机名（如 `/192-0-2-2.local`）在个别系统实现下解析失败。
    /// - `id` 是邀请端点 `<IPv4>:<邀请端口>`，`connect(to:)` 直接拿它去连；邀请端口的取法见
    ///   `EasyConnDiscovery.headUnit`（TXT 的 `port` 优先于 SRV 端口）。
    /// - `identity` 取车机的 `huid`，车机换了地址它也不变。TXT 里没有 `huid` 就不给：所有车机广播的
    ///   实例名都是同一个 `EasyConn`，拿它当身份会把两台车认成一台。
    public static func peer(from instance: ServiceInstance, sinkID: SinkID) -> DiscoveredPeer? {
        let unit = EasyConnDiscovery.headUnit(txt: instance.txt, servicePort: Int(instance.port))
        guard let address = instance.addresses.first(where: ServiceInstance.isIPv4Literal) ?? unit.ip
        else { return nil }
        guard let port = UInt16(exactly: unit.invitePort) else { return nil }
        return DiscoveredPeer(
            id: TransportEndpoint(host: address, port: port).id,
            name: unit.name ?? unit.huname ?? instance.id.name,
            sinkID: sinkID,
            identity: unit.huid)
    }
}
