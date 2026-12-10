import CarLifeProtocol
import CastLinkCore
import CastLinkPorts
import Foundation

extension CarLifeSink {
    /// 「让手机自己去找车机」的对端：不指定车机地址，连接时向本网段广播并逐个地址发信标，
    /// 同时回答车机发来的查询，谁先反连就连谁。
    public static let autoDiscoveryPeerID = "carlife:auto"
}

/// 一次 CarLife 连接期间的 UDP 发现（报文与规则见 `CarLifeDiscovery`）。
///
/// - 信标：立刻发一轮，之后每 2 秒一轮，直到车机连上并协商完成（`stopBeacons`）；没人叫停的话
///   发满 `CarLifeDiscovery.maxBeaconRounds` 轮自己停。每轮发给谁见 `CarLifeDiscovery.beaconTargets`；
/// - 查询：在 UDP 8999 上回答车机的查询，直到会话结束（`stop`）。
///
/// 七条 TCP 通道的监听必须先于它启动：车机一收到信标或「准备好了」就会反连。
final class CarLifeDiscoveryRun: @unchecked Sendable {
    /// 计数，供诊断与测试用。
    struct Stats: Sendable, Equatable {
        var beaconRounds = 0
        var beaconsSent = 0
        var beaconsFailed = 0
        /// 8999 上收到的报文数（不管该不该回）。
        var queriesReceived = 0
        var queriesAnswered = 0
    }

    private let beaconSocket: any DatagramSocket
    private let querySocket: (any DatagramSocket)?
    private let explicitHost: String?
    private let clock: any TimeSource
    private let localAddresses: (any LocalAddressProvider)?
    private let lock = NSLock()
    private var beaconing = true
    private var timer: (any CancelToken)?
    private var round: Task<Void, Never>?
    private var responder: Task<Void, Never>?
    private var counters = Stats()

    var stats: Stats { lock.withLock { counters } }
    /// 8999 有没有绑上（别的 App 占着时绑不上，只靠信标）。
    var answersQueries: Bool { querySocket != nil }

    /// 开始发现。`peerID` 是点分十进制地址（可带 `:端口`）时只找这一台，否则在本网段里找。
    static func start(
        peerID: String, datagrams: any DatagramFabric, queryPort: SharedDatagramPort, env: RuntimeEnv
    ) async throws -> CarLifeDiscoveryRun {
        let beaconSocket = try datagrams.bind(port: 0, options: DatagramOptions(allowBroadcast: true))
        // 8999 与设备列表合用。被别的 App 占着时照常进行：只是回答不了查询，信标不受影响。
        let querySocket = await queryPort.join(datagrams)
        let run = CarLifeDiscoveryRun(
            beaconSocket: beaconSocket, querySocket: querySocket,
            explicitHost: CarLifeDiscovery.ipv4Host(in: peerID), clock: env.clock,
            localAddresses: env.localAddresses)
        run.startResponder()
        run.beginRound()
        return run
    }

    private init(
        beaconSocket: any DatagramSocket, querySocket: (any DatagramSocket)?, explicitHost: String?,
        clock: any TimeSource, localAddresses: (any LocalAddressProvider)?
    ) {
        self.beaconSocket = beaconSocket
        self.querySocket = querySocket
        self.explicitHost = explicitHost
        self.clock = clock
        self.localAddresses = localAddresses
    }

    /// 停发信标并放掉发信标的端口（车机已经连上并协商完）。查询照常回答。
    func stopBeacons() async {
        let (pending, round) = lock.withLock { () -> ((any CancelToken)?, Task<Void, Never>?) in
            beaconing = false
            defer { timer = nil }
            return (timer, self.round)
        }
        pending?.cancel()
        await beaconSocket.close()
        await round?.value
    }

    /// 全部停下并放掉两个端口。返回时端口已释放，可以立刻重新开始。
    func stop() async {
        await stopBeacons()
        await querySocket?.close()
        await lock.withLock { responder }?.value
    }

    // MARK: 信标

    private func beginRound() {
        lock.withLock {
            guard beaconing else { return }
            round = Task { [weak self] in await self?.sendRound() }
        }
    }

    private func sendRound() async {
        let round = lock.withLock { counters.beaconRounds }
        let targets = CarLifeDiscovery.beaconTargets(
            explicitHost: explicitHost, localAddresses: localAddresses?.currentAddresses() ?? [], round: round
        )
        var sent = 0
        var failed = 0
        for target in targets {
            guard lock.withLock({ beaconing }) else { break }
            do {
                try await beaconSocket.send(
                    CarLifeDiscovery.beaconPayload,
                    to: DatagramEndpoint(host: target, port: CarLifeDiscovery.beaconPort))
                sent += 1
            } catch {
                // 发到一半被叫停、端口跟着关掉的那一下不是「发不出去」，不计：这个数是拿来看出「没有广播权限」的，
                // 收尾造成的也算进去，网络好好的记录里就会冒出一个失败。叫停在先、关端口在后（见 `stopBeacons`）。
                guard lock.withLock({ beaconing }) else { break }
                // 单个地址发不出去（没有广播权限、没有路由）不影响其余地址。
                failed += 1
            }
        }
        let goOn = lock.withLock { () -> Bool in
            counters.beaconRounds += 1
            counters.beaconsSent += sent
            counters.beaconsFailed += failed
            // 发满上限就不再排下一轮：没人叫停也不会一直发下去。
            return beaconing && counters.beaconRounds < CarLifeDiscovery.maxBeaconRounds
        }
        guard goOn else { return }
        // 排下一轮。不在自己的锁里调时钟：时钟到点回调时会回来拿这把锁。
        let next = clock.schedule(after: TimeSpan(nanos: CarLifeDiscovery.beaconIntervalNanos)) {
            [weak self] in
            self?.beginRound()
        }
        let stoppedMeanwhile = lock.withLock { () -> Bool in
            guard beaconing else { return true }
            timer = next
            return false
        }
        if stoppedMeanwhile { next.cancel() }
    }

    // MARK: 查询

    private func startResponder() {
        guard let querySocket else { return }
        let explicitHost = explicitHost
        let clock = clock
        let provider = localAddresses
        responder = Task { [weak self] in
            var budget = CarLifeDiscovery.ReplyBudget()
            // 本机地址一秒内只查一次：被别的设备往 8999 灌报文时，不至于每个报都去问一遍系统。
            var addresses: [LocalAddress] = []
            var addressesReadAt: Int64?
            for await packet in querySocket.incoming {
                let now = clock.now().nanos
                if addressesReadAt.map({ now - $0 >= 1_000_000_000 || now < $0 }) ?? true {
                    addresses = provider?.currentAddresses() ?? []
                    addressesReadAt = now
                }
                var answered = false
                if CarLifeDiscovery.shouldAnswer(
                    packet.data, from: packet.from.host, explicitHost: explicitHost, localAddresses: addresses
                ),
                    budget.take(nowNanos: now)
                {
                    answered =
                        (try? await querySocket.send(CarLifeDiscovery.readyPayload, to: packet.from)) != nil
                }
                // 这个报处理完了才记数：计数到 N，就是前 N 个报该回的都已经回出去了。
                self?.lock.withLock {
                    self?.counters.queriesReceived += 1
                    if answered { self?.counters.queriesAnswered += 1 }
                }
            }
        }
    }
}
