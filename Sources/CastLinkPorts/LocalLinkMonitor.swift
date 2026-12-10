import Foundation

/// 连通性端口的一种实现：按「本机此刻有没有连着一个本地网络」判通断。接收端在局域网里的投屏用它。
///
/// 系统的「默认路径通不通」答的是另一个问题——这台设备上不上得了网。蜂窝在线时 Wi‑Fi 掉了它照样说通
/// （真机上五次 Wi‑Fi 掉线，记录里一次 `link.lost` 都没有）；连着一个没有外网的车机热点、又没有蜂窝时
/// 它可能说不通。车机够不够得着，只看本机有没有一块带着地址的本地网卡：Wi‑Fi，或者手机自己开热点时的网桥。
///
/// 三条规矩：
/// - **读数从创建那一刻起就是准的**（创建时当场看一次网卡）：控制器在点开始的那一刻读它，来定内容源要不要
///   不等网络先起。一开始就没有本地网络，就是断。
/// - **回来立刻报通，没了要持续 `downAfter` 才报断。** 编排器一收到「断」就拆会话；车载界面那一路会自己让
///   Wi‑Fi 重新关联一次（真机上断 0.5–0.9 秒），漫游也会闪一下，这种不该拆——空着的连接挺得过去。
/// - 平台那一层在「网络可能变了」时叫 `recheck()`；另外每隔 `recheckEvery` 自己看一次，因为有的变化
///   （热点网桥起落）不动系统的默认路径，平台不会来叫。
///
/// **正投着的时候只看这一次投屏走的那块网卡**（`castUses(_:)`）。手机开着个人
/// 热点、同时连着车机的热点时，网桥一直带着地址：哪一块都算的话 Wi‑Fi 掉了 47 秒这里一声不吭（实车上
/// 遇到过），编排器不进「等网络回来」，22 秒把重连的次数用完就断了。所以开投时上层说一声接收端在哪个地址，
/// 这里找出和它同一个网段的那块网卡，之后只有它带着地址才算通；车机连在手机热点上的那一种认定的就是网桥，
/// Wi‑Fi 掉不掉与它无关。说不出地址的、此刻哪块网卡都和它不在一个网段的（开投时网络就不在）照旧哪一块都算，
/// 等见到了同网段的那一块再认定。认定之后到投完不换（车机重启热点换了网段，还是那块网卡）。
///
/// 记录：`link.local state=none|present|gone|down`，`present` 带 `via=<网卡名>`，掉了又回来的带
/// `afterMs=`。实车上 Wi‑Fi 闪了多久、有没有被判成掉线，读这几笔就知道。`gone` 和回来的那一笔 `present` 另带
/// `by=path|tick|timer|scope`：这一下是谁叫去看才看到的——系统说路径变了、每秒自己看的那一次、等着报断的
/// 那只闹钟、开投时认网卡（实车上系统的默认路径一直是蜂窝，Wi‑Fi 掉线它变不变、通不通知，记录里
/// 分不出来；有了这一项才知道每秒自己看的那一次能不能放宽）。认定了哪块网卡另记
/// `link.scope via=<网卡名>`，放开记 `link.scope via=any`（另一个主题：读 `link.local` 的工具拿「这一遍之前
/// 最后一笔」当开始时的状态，不能让这两笔插进去）。
public final class LocalLinkMonitor: ConnectivityMonitor, @unchecked Sendable {
    public struct Policy: Sendable, Equatable {
        /// 本地网络没了之后，持续这么久才报「断」。
        ///
        /// 两头夹着它：报断之前，发不出去的会话走的是「算一次失败、退避、再连」，默认的重连办法约 22 秒用完
        /// 次数（`StartWithoutLinkTests` 里 `testAnOutageReportedOnlyAfterADebounce…` 钉着 2.5 秒用 4 次）；
        /// 另一头，真车机应用收不到数据要数满 10 秒才放弃会话（测试台实测）。
        public var downAfter: TimeSpan
        /// 隔多久自己重看一次；`nil` 是只在 `recheck()` 被叫时看。
        public var recheckEvery: TimeSpan?

        public init(downAfter: TimeSpan = .milliseconds(2500), recheckEvery: TimeSpan? = .seconds(1)) {
            self.downAfter = downAfter
            self.recheckEvery = recheckEvery
        }
    }

    private let addresses: any LocalAddressProvider
    private let clock: any TimeSource
    private let policy: Policy
    private let notes: (any DiagnosticNotes)?
    private let broadcast: ConnectivityBroadcast

    /// 一次重看从头做到尾（读网卡、改状态、发事件、记一笔）再做下一次，事件的先后才和状态变化的先后一致。
    /// 可重入：时间源可以在 `schedule` 里当场回调。
    private let serial = NSRecursiveLock()
    /// 本地网络从什么时候起没了；回来就清掉。报了「断」之后留着，回来时好算一共没了多久。
    private var goneSince: Instant?
    private var deadline: (any CancelToken)?
    private var tick: (any CancelToken)?
    private var stopped = false
    private var scope = Scope.any

    /// 这一次投屏看哪块网卡。
    private enum Scope: Equatable {
        /// 没有在投的，或者说不出接收端的地址：哪一块本地网卡带着地址都算通。
        case any
        /// 知道接收端的地址，还没见到和它同一个网段的网卡：先照 `any` 判，见到了就认定那一块。
        case seeking(peer: UInt32)
        /// 认定了（`peer` 是当时给的地址）：只看这一块网卡。
        case interface(String, peer: UInt32)
        /// 在等一个新的网络（`castAwaitsNewNetwork()`）：`old` 是开始等的那一刻就有的地址，都不算；`dropped`
        /// 是那之后见过空着的网卡——它们再带上地址（哪怕和原来一样）算新的。等到了就认定那一块（`joined`）。
        case awaitingNew(old: Set<LocalAddress>, dropped: Set<String>)
        /// 等来的新网络在这块网卡上：只看它。
        case joined(String)
    }

    /// 一次重看是谁叫的。
    public enum Cause: String, Sendable {
        /// 平台说网络可能变了（系统的路径更新）。
        case path
        /// 每隔 `recheckEvery` 自己看的那一次。
        case tick
        /// 等着报断的那只闹钟到点。
        case timer
        /// 开投时认网卡、放开。
        case scope
    }

    public var events: AsyncStream<LinkConnectivity> { broadcast.subscribe() }

    public init(
        addresses: any LocalAddressProvider, clock: any TimeSource, policy: Policy = Policy(),
        notes: (any DiagnosticNotes)? = nil
    ) {
        self.addresses = addresses
        self.clock = clock
        self.policy = policy
        self.notes = notes
        let local = Self.localNetworks(in: addresses.currentAddresses())
        broadcast = ConnectivityBroadcast(initial: local.isEmpty ? .down : .up)
        if local.isEmpty {
            notes?.note("link.local", ["state": "none"])
        } else {
            notes?.note("link.local", ["state": "present", "via": Self.names(local)])
        }
        serial.withLock { scheduleTick() }
    }

    public func current() -> LinkConnectivity { broadcast.current ?? .down }

    public func castUses(_ endpoint: TransportEndpoint?) {
        let peer = endpoint.flatMap { Self.ipv4(ofHostIn: $0) }
        let changed = serial.withLock { () -> Bool in
            guard !stopped else { return false }
            switch (scope, peer) {
            case (.any, nil):
                return false
            case (.seeking(let known), let peer?) where known == peer:
                return false
            case (.interface(_, let known), let peer?) where known == peer:
                // 还是那一台：认定的网卡留着。重新找的话，Wi‑Fi 正掉着的那一刻会被网桥顶上去。
                return false
            case (.awaitingNew, _?):
                // 还在等新网络的时候说了接收端的地址：不认——那个地址多半是旧网络里的，认了就把旧网络当成了通。
                return false
            case (.joined(let name), let peer?):
                // 新网络等到了、现在知道接收端在哪了：还是那块网卡（它就是为这一次投屏连上的）。
                scope = .interface(name, peer: peer)
                return false
            case (_, let peer?):
                if case .interface = scope { notes?.note("link.scope", ["via": "any"]) }
                scope = .seeking(peer: peer)
            case (_, nil):
                switch scope {
                case .interface, .joined, .awaitingNew: notes?.note("link.scope", ["via": "any"])
                case .any, .seeking: break
                }
                scope = .any
            }
            return true
        }
        if changed { recheck(by: .scope) }
    }

    public func castAwaitsNewNetwork() {
        var settled: (any CancelToken)?
        defer { settled?.cancel() }
        serial.withLock {
            guard !stopped else { return }
            let now = clock.now()
            let old = Set(Self.localNetworks(in: addresses.currentAddresses()))
            scope = .awaitingNew(old: old, dropped: [])
            notes?.note("link.scope", ["via": "new"])
            // 要等的那个网络此刻当然不在：当场就是断，不过「没了要持续一阵才报」那一道——那是给闪一下的网络留的，
            // 这里不是闪，是还没连上。
            settled = deadline
            deadline = nil
            if goneSince == nil { goneSince = now }
            if current() == .up {
                notes?.note("link.local", ["state": "down", "afterMs": "0"])
                report(.down)
            }
        }
    }

    public func castFoundItsReceiverOnThePresentNetwork(_ endpoint: TransportEndpoint) -> Bool {
        guard let peer = Self.ipv4(ofHostIn: endpoint) else { return false }
        let found = serial.withLock { () -> Bool in
            guard !stopped, case .awaitingNew = scope else { return false }
            let local = Self.localNetworks(in: addresses.currentAddresses())
            guard let card = local.first(where: { Self.subnet(of: $0, contains: peer) }) else { return false }
            // 认定和它同网段的那一块。`why=present`：不是等来的，是本来就连着的。
            scope = .interface(card.interfaceName, peer: peer)
            notes?.note("link.scope", ["via": card.interfaceName, "why": "present"])
            return true
        }
        // 读数从「断」回到「通」由平常那一次重看来报（`link.local state=present … by=scope`）。
        if found { recheck(by: .scope) }
        return found
    }

    public func castNetworkIsInPlace() -> Bool {
        let inPlace = serial.withLock { () -> Bool in
            guard !stopped, case .awaitingNew = scope else { return false }
            // 还认不出是哪一块：先照「哪一块都算」判，上层说了接收端的地址再认定。`why=phone`：不是这一次
            // 投屏结束放开的那一种 `via=any`，是手机连进来了、网络到位。
            scope = .any
            notes?.note("link.scope", ["via": "any", "why": "phone"])
            return true
        }
        // 读数从「断」回到「通」由平常那一次重看来报（`link.local state=present … by=scope`）。这一刻一块带
        // 地址的本地网卡都读不到的话（系统刚连上、地址还没下来）读数还是「断」，等它出现的那一次重看报「通」
        // ——不再要求它是「新的」。
        if inPlace { recheck(by: .scope) }
        return inPlace
    }

    /// 此刻这次投屏看的那块网卡（没认定时是任何一块本地网卡）带不带地址：当场读一次网卡。只读——不认定
    /// 网卡、不动计时、不记、不发事件；`current()` 这时可能还是通（没了要持续 `downAfter` 才报断）。
    public func isPresentNow() -> Bool? {
        serial.withLock { stopped ? nil : !glance(at: addresses.currentAddresses()).isEmpty }
    }

    /// 网卡真没了到报断，最慢这么久：先得**看见**它没了——系统说路径变了的时候当场看（`recheck()`），不然等
    /// 每隔 `recheckEvery` 自己看的那一次；看见之后再持续 `downAfter`。实车的热点没有外网，系统的默认路径一直
    /// 是蜂窝，Wi‑Fi 掉了它不说路径变了，靠的正是自己看的那一次，所以车上是最慢的这一种（默认 1 + 2.5 = 3.5 秒）。
    /// 不自己重看的（`recheckEvery` 是 nil）说不出最慢多久，给 nil。只算这两段；闹钟晚到的那一点不在里面，
    /// 拿它当时限的人自己留余量。
    public var reportsDownWithin: TimeSpan? {
        guard let every = policy.recheckEvery else { return nil }
        return TimeSpan(nanos: every.nanos + policy.downAfter.nanos)
    }

    /// 网络可能变了：现在就重看一次。平台那一层在系统说路径变了的时候叫。
    public func recheck() {
        recheck(by: .path)
    }

    func recheck(by cause: Cause) {
        var settled: (any CancelToken)?
        defer { settled?.cancel() }
        serial.withLock {
            guard !stopped else { return }
            let local = watched(in: addresses.currentAddresses())
            let now = clock.now()
            guard local.isEmpty else {
                if goneSince != nil || current() == .down {
                    var fields = [DiagnosticNote.Field("state", "present"), .init("via", Self.names(local))]
                    if let goneSince {
                        fields.append(.init("afterMs", "\((now.nanos &- goneSince.nanos) / 1_000_000)"))
                    }
                    fields.append(.init("by", cause.rawValue))
                    notes?.record(DiagnosticNote(topic: "link.local", fields: fields))
                }
                goneSince = nil
                settled = deadline
                deadline = nil
                report(.up)
                return
            }
            guard current() == .up else { return }
            guard let since = goneSince else {
                goneSince = now
                notes?.note("link.local", ["state": "gone", "by": cause.rawValue])
                deadline = clock.schedule(after: policy.downAfter) { [weak self] in
                    self?.recheck(by: .timer)
                }
                return
            }
            let gone = now.nanos &- since.nanos
            guard gone >= policy.downAfter.nanos else { return }
            settled = deadline
            deadline = nil
            notes?.note("link.local", ["state": "down", "afterMs": "\(gone / 1_000_000)"])
            report(.down)
        }
    }

    /// 停止重看并结束所有订阅。
    public func stop() {
        let timers = serial.withLock { () -> [(any CancelToken)?] in
            guard !stopped else { return [] }
            stopped = true
            defer {
                deadline = nil
                tick = nil
            }
            return [deadline, tick]
        }
        for timer in timers { timer?.cancel() }
        broadcast.finish()
    }

    deinit {
        deadline?.cancel()
        tick?.cancel()
        broadcast.finish()
    }

    /// 车机够得着的那几种地址：局域网的私有地址段，以及本地网卡上不在私有段里的地址（有的车机热点分的是
    /// `100.64/10` 这类）。蜂窝、VPN、回环、没拿到地址时系统自配的链路本地地址都不算。
    public static func localNetworks(in addresses: [LocalAddress]) -> [LocalAddress] {
        addresses.filter {
            switch $0.kind {
            case .lan, .publicAddress: return true
            case .linkLocal, .loopback, .cellular, .vpn: return false
            }
        }
    }

    /// 此刻算数的那几个地址：没认定网卡时是所有本地网络的；认定了就只有那一块网卡上的。还在找的时候见到了
    /// 和接收端同一个网段的网卡，当场认定。只在 `serial` 里调。
    private func watched(in addresses: [LocalAddress]) -> [LocalAddress] {
        let local = Self.localNetworks(in: addresses)
        switch scope {
        case .any:
            return local
        case .seeking(let peer):
            guard let found = local.first(where: { Self.subnet(of: $0, contains: peer) }) else {
                return local
            }
            scope = .interface(found.interfaceName, peer: peer)
            notes?.note("link.scope", ["via": found.interfaceName])
            return local.filter { $0.interfaceName == found.interfaceName }
        case .interface(let name, _):
            return local.filter { $0.interfaceName == name }
        case .awaitingNew(let old, var dropped):
            // 开始等的时候带着地址、现在空了的网卡：记下「掉过」。
            let present = Set(local.map(\.interfaceName))
            for name in Set(old.map(\.interfaceName)) where !present.contains(name) { dropped.insert(name) }
            guard let found = local.first(where: { !old.contains($0) || dropped.contains($0.interfaceName) })
            else {
                scope = .awaitingNew(old: old, dropped: dropped)
                return []
            }
            scope = .joined(found.interfaceName)
            notes?.note("link.scope", ["via": found.interfaceName])
            return local.filter { $0.interfaceName == found.interfaceName }
        case .joined(let name):
            return local.filter { $0.interfaceName == name }
        }
    }

    /// 和 `watched(in:)` 同一个算法，只是什么都不改（不认定网卡、不记「掉过」、不记录）。只在 `serial` 里调。
    private func glance(at addresses: [LocalAddress]) -> [LocalAddress] {
        let local = Self.localNetworks(in: addresses)
        switch scope {
        case .any:
            return local
        case .seeking(let peer):
            guard let found = local.first(where: { Self.subnet(of: $0, contains: peer) }) else {
                return local
            }
            return local.filter { $0.interfaceName == found.interfaceName }
        case .interface(let name, _), .joined(let name):
            return local.filter { $0.interfaceName == name }
        case .awaitingNew(let old, let dropped):
            let present = Set(local.map(\.interfaceName))
            let gone = Set(old.map(\.interfaceName)).subtracting(present).union(dropped)
            guard let found = local.first(where: { !old.contains($0) || gone.contains($0.interfaceName) })
            else { return [] }
            return local.filter { $0.interfaceName == found.interfaceName }
        }
    }

    private static func subnet(of local: LocalAddress, contains peer: UInt32) -> Bool {
        guard (1...32).contains(local.prefixLength), let own = ipv4(local.address) else { return false }
        let mask = UInt32.max << UInt32(32 - local.prefixLength)
        return own & mask == peer & mask
    }

    /// 端点里的主机要是点分十进制的 IPv4 地址，写成一个数；主机名、IPv6、不是「主机:端口」的都是 nil。
    private static func ipv4(ofHostIn endpoint: TransportEndpoint) -> UInt32? {
        guard let colon = endpoint.id.lastIndex(of: ":") else { return nil }
        return ipv4(String(endpoint.id[..<colon]))
    }

    /// 四段、每段是 0…255 的十进制数，除了单独一个 0 之外不以 0 开头（`010` 有的地方当八进制读）。别的写法
    /// 不认——认不出的照旧哪一块网卡都算，不会更糟。
    private static func ipv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bits: UInt32 = 0
        for part in parts {
            guard (1...3).contains(part.count), part.utf8.allSatisfy({ (48...57).contains($0) }),
                part.count == 1 || part.first != "0", let octet = UInt8(part)
            else { return nil }
            bits = bits << 8 | UInt32(octet)
        }
        return bits
    }

    private static func names(_ addresses: [LocalAddress]) -> String {
        var seen: [String] = []
        for address in addresses where !seen.contains(address.interfaceName) {
            seen.append(address.interfaceName)
        }
        return seen.joined(separator: ",")
    }

    private func report(_ next: LinkConnectivity) {
        if broadcast.current != next { broadcast.send(next) }
    }

    private func scheduleTick() {
        guard let every = policy.recheckEvery, !stopped else { return }
        tick = clock.schedule(after: every) { [weak self] in
            guard let self else { return }
            self.recheck(by: .tick)
            self.serial.withLock { self.scheduleTick() }
        }
    }
}
