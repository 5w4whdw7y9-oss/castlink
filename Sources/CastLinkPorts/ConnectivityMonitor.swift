import Foundation

/// 链路（L2/L3）连通性。真实=监听 Wi‑Fi/热点接口的 NWPathMonitor；仿真=脚本化通断。
public enum LinkConnectivity: Sendable, Equatable {
    case up
    case down
}

/// 连通性监听端口：主动上报链路通断，让重连不必干等 socket 超时。
/// 内核/插件只依赖它；真实与仿真两套 Adapter 可互换。
public protocol ConnectivityMonitor: Sendable {
    /// 连通性变化事件流。
    ///
    /// **每读一次得到一条独立的订阅**：已经知道当前状态的话先给一条当前状态，随后是之后的每一次变化。
    /// 几个订阅者互不影响——各收各的一份；丢弃其中一条流、或取消消费它的任务，只是那一个退订，
    /// 别的订阅和以后新开的订阅照常。监听器停止时所有订阅一起结束。
    ///
    /// 一个监听器在整个 App 里共用、一次次投屏都要订阅它，所以不能把同一条 `AsyncStream` 交给所有人：
    /// 那样的流只容一个消费者，而且消费它的任务一被取消，流就永久结束，后来的人什么都等不到。
    /// 实现用 `ConnectivityBroadcast` 即可满足这一条。
    var events: AsyncStream<LinkConnectivity> { get }
    /// 当前连通性快照。
    func current() -> LinkConnectivity
    /// 这一次投屏连的是哪个端点上的接收端（形如 `192.168.43.1:10930`）；投完了给 nil。说不出端点的接收端
    /// （车机浏览器这种等别人来连的）也给 nil。
    ///
    /// 按「本机有没有连着本地网络」判通断的实现（`LocalLinkMonitor`）拿它认这一次投屏走的是哪一块网卡，
    /// 之后只看那一块——手机开着个人热点时网桥一直带着地址，不认的话 Wi‑Fi 掉了它看不出来。别的实现不用管：
    /// 默认什么都不做。
    func castUses(_ endpoint: TransportEndpoint?)
    /// 这一次投屏要先等手机连上一个**新的**网络，此刻连着的都不算（蓝牙拿到车机热点的名称密码之后请系统去连
    /// 的那一种）：从这一刻起读数是「断」，等到一块网卡上出现了
    /// 新的地址、或者一块网卡掉过又回来，才是「通」，之后只看那块网卡。投完了照旧用 `castUses(nil)` 放开。
    /// 默认什么都不做。
    func castAwaitsNewNetwork()
    /// 正在等新网络（`castAwaitsNewNetwork()`）的时候，上层在手机**此刻连着的**网络上见到了这一次投屏要找的
    /// 接收端（`endpoint` 是它的地址）：手机本来就在那个网上——系统不会为一个已经连着的网络再连一次，等不来
    /// 「新的」。有一块本地网卡和它同一个网段：不再等了，认定那一块，读数回到「通」，之后只看它；返回 true。
    ///
    /// 没在等新网络、没有哪一块网卡和它同网段（那一条发现多半是别的网络里留下的）、说不出它的地址：什么都
    /// 不做，返回 false。默认返回 false。
    func castFoundItsReceiverOnThePresentNetwork(_ endpoint: TransportEndpoint) -> Bool
    /// 正在等新网络（`castAwaitsNewNetwork()`）的时候，上层从别处知道了手机已经在要等的那个网络上——带着那个
    /// 网络的名称密码请手机来连的内容源说，手机连进来了（`SourceActivity.phoneHasConnected`）：新连上的也好、
    /// 本来就在也好，网络到位了，不等了，读数回到「通」；返回 true。
    ///
    /// 这时还不知道接收端的地址，认不出是哪一块网卡：和没认定时一样，哪一块本地网卡带着地址都算通（这一刻
    /// 一块都读不到的话，等有一块出现——不再要求它是「新的」）；上层在网络上找到接收端之后照常说它的地址
    /// （`castUses`），那时再认定网卡。没在等新网络：什么都不做，返回 false。默认返回 false。
    func castNetworkIsInPlace() -> Bool
    /// **此刻**链路在不在——当场看一眼，不过「没了要持续一阵才报断」那一道。说不出来的实现给 nil。
    ///
    /// `current()` 是稳过的读数：本地网络没了要持续一阵（`LocalLinkMonitor` 是 2.5 秒）才变成断，免得闪一下
    /// 就拆会话。可连接刚失败的那一刻想知道的是「是不是网正断着」——等 2.5 秒才有答案的话，这次失败已经被
    /// 当成普通的失败处理掉了（首连连不成的那一刻就是这样）。这里只读：不改 `current()`、不发
    /// 事件、不动计时。给 false 的时候 `current()` 可能还是通。
    func isPresentNow() -> Bool?
    /// 链路不在了之后，稳过的读数（`current()` / `events`）最慢过多久报断。说不出来的实现给 nil。
    ///
    /// `isPresentNow()` 答「不在」的那一刻读数可能还是通；想等它报出来的人（首连连不成的那一刻）等多久，从
    /// 这里取、再加一点余量，不自己写一个数：两头各写各的时限，一头调了另一头就对不上——写死的 3 秒就比
    /// `LocalLinkMonitor` 在车上最慢的 3.5 秒短了半秒。
    var reportsDownWithin: TimeSpan? { get }
}

extension ConnectivityMonitor {
    public func castUses(_ endpoint: TransportEndpoint?) {}
    public func castAwaitsNewNetwork() {}
    public func castFoundItsReceiverOnThePresentNetwork(_ endpoint: TransportEndpoint) -> Bool { false }
    public func castNetworkIsInPlace() -> Bool { false }
    public func isPresentNow() -> Bool? { nil }
    public var reportsDownWithin: TimeSpan? { nil }
}

/// 连通性状态的广播：`ConnectivityMonitor.events` 那条契约（每读一次一条独立订阅、先给已知的当前状态）
/// 的公共实现，真实与仿真两套适配器共用。实现见 `StateBroadcast`。
public typealias ConnectivityBroadcast = StateBroadcast<LinkConnectivity>
