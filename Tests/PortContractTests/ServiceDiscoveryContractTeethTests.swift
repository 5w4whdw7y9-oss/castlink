import CastLinkPorts
import PortContracts
import Simulation
import XCTest

/// 契约得抓得住错：把内存服务目录包一层、逐个犯现有 Bonjour 适配器实测犯过的错
/// （三种），对应条款必须判违约。
final class ServiceDiscoveryContractTeethTests: XCTestCase {
    /// 浏览流经过一道改写的浏览器。`rewrite` 对每个事件返回要实际发出的事件（可以是零个或多个）。
    private struct TamperingBrowser: ServiceBrowser {
        let inner: InMemoryServiceDirectory
        var browsedType: (@Sendable (ServiceType) -> ServiceType)?
        let rewrite: @Sendable (ServiceEvent) -> [ServiceEvent]

        func browse(_ type: ServiceType) -> AsyncThrowingStream<ServiceEvent, any Error> {
            let upstream = inner.browse(browsedType?(type) ?? type)
            let rewrite = self.rewrite
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        for try await event in upstream {
                            for out in rewrite(event) { continuation.yield(out) }
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    private func setup(
        browsedType: (@Sendable (ServiceType) -> ServiceType)? = nil,
        _ rewrite: @escaping @Sendable (ServiceEvent) -> [ServiceEvent]
    ) -> ServiceDiscoveryContract.Setup {
        let directory = InMemoryServiceDirectory()
        return ServiceDiscoveryContract.Setup(
            browser: TamperingBrowser(inner: directory, browsedType: browsedType, rewrite: rewrite),
            advertiser: directory, patience: 0.3)
    }

    private func assertViolates(
        _ clause: (ServiceDiscoveryContract.Setup) async throws -> Void,
        _ setup: ServiceDiscoveryContract.Setup, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await clause(setup)
            XCTFail("这个有缺陷的适配器本该被判违约", file: file, line: line)
        } catch is ContractViolation {
        } catch {
            XCTFail("应抛 ContractViolation，实际 \(error)", file: file, line: line)
        }
    }

    /// 车机下线没有任何事件。
    func testSwallowedDisappearanceIsCaught() async {
        let broken = setup { event in
            if case .disappeared = event { return [] }
            return [event]
        }
        await assertViolates(ServiceDiscoveryContract.reportsDisappearanceAndReappearance, broken)
    }

    /// 同一个实例重复上报。
    func testDuplicateAppearanceIsCaught() async {
        let broken = setup { event in
            if case .appeared = event { return [event, event] }
            return [event]
        }
        await assertViolates(ServiceDiscoveryContract.reportsInstancesAlreadyOnline, broken)
    }

    /// 报的是名字，不是能连的 IP。
    func testUnresolvedHostIsCaught() async {
        let broken = setup { event in
            guard case .appeared(let instance) = event else { return [event] }
            return [
                .appeared(
                    ServiceInstance(
                        id: instance.id, addresses: ["EasyConn.local"], port: instance.port, txt: instance.txt
                    ))
            ]
        }
        await assertViolates(ServiceDiscoveryContract.reportsInstancesComingOnline, broken)
    }

    /// 缺少地址。
    func testMissingAddressIsCaught() async {
        let broken = setup { event in
            guard case .appeared(let instance) = event else { return [event] }
            return [
                .appeared(
                    ServiceInstance(id: instance.id, addresses: [], port: instance.port, txt: instance.txt))
            ]
        }
        await assertViolates(ServiceDiscoveryContract.reportsInstancesComingOnline, broken)
    }

    /// 拿不到 SRV 端口，报了别的数。
    func testWrongPortIsCaught() async {
        let broken = setup { event in
            guard case .appeared(let instance) = event else { return [event] }
            return [
                .appeared(
                    ServiceInstance(
                        id: instance.id, addresses: instance.addresses, port: 0, txt: instance.txt))
            ]
        }
        await assertViolates(ServiceDiscoveryContract.reportsInstancesComingOnline, broken)
    }

    /// 变化被当成又一次「出现」。
    func testUpdateReportedAsAppearanceIsCaught() async {
        let broken = setup { event in
            if case .updated(let instance) = event { return [.appeared(instance)] }
            return [event]
        }
        await assertViolates(ServiceDiscoveryContract.reportsTXTChangeAsUpdated, broken)
    }

    /// 变化根本没报。
    func testSwallowedUpdateIsCaught() async {
        let broken = setup { event in
            if case .updated = event { return [] }
            return [event]
        }
        await assertViolates(ServiceDiscoveryContract.reportsTXTChangeAsUpdated, broken)
    }

    /// 类型匹配分了大小写：按小写去浏览，找不到大写注册的服务。
    /// （内存目录本身不分大小写，这里让浏览落到另一个类型上来模拟「找不到」。）
    func testCaseSensitiveTypeMatchingIsCaught() async {
        let broken = setup(browsedType: { ServiceType($0.name + "-case-sensitive", domain: $0.domain) }) {
            [$0]
        }
        await assertViolates(ServiceDiscoveryContract.matchesTypeIgnoringCase, broken)
    }

    /// 报了一条什么都没变的 updated。
    func testUpdateThatChangesNothingIsCaught() async {
        let broken = setup { event in
            if case .appeared(let instance) = event { return [event, .updated(instance)] }
            return [event]
        }
        await assertViolates(ServiceDiscoveryContract.staysQuietWhenNothingChanges, broken)
    }

    /// 反过来，契约不能冤枉合法的行为：真实网络上一个实例的地址常常分几次到，适配器先报
    /// appeared（只有头一个地址）、再报一条补上其余地址的 updated——全部条款都应通过。
    /// （在 Mac 的真 dnssd 上实测到过这种到达方式，契约的早期版本把它误判成违约。）
    func testAddressesArrivingOneByOnePassEveryClause() async {
        let directory = InMemoryServiceDirectory(localAddresses: ["127.0.0.1", "192.0.2.177"])
        let trickling = TamperingBrowser(inner: directory, browsedType: nil) { event in
            guard case .appeared(let instance) = event, instance.addresses.count > 1 else { return [event] }
            let partial = ServiceInstance(
                id: instance.id, addresses: [instance.addresses[0]], port: instance.port, txt: instance.txt)
            return [.appeared(partial), .updated(instance)]
        }
        let setup = ServiceDiscoveryContract.Setup(browser: trickling, advertiser: directory)
        for clause in ServiceDiscoveryContract.clauses {
            do {
                try await clause.run(setup)
            } catch {
                XCTFail("地址分两次到是合法的，条款「\(clause.name)」不应判违约：\(error)")
            }
        }
    }

    /// 撤回广播要过一会儿才在网络上生效；这期间用同名重新广播，一去一回会被合并掉，浏览方什么也看不到。
    /// （模型取自 Mac 上真 dnssd 跑契约时的现象：撤回后立刻同名重广播，8 秒内既没有 disappeared 也没有
    /// 第二次 appeared。合并的机制本身没有单独验证过。）
    ///
    /// 一个名字在这张网上只有三种样子，换样子都在锁里：同名重广播要么赶在撤回生效之前（合并），要么等它撤完
    /// （算新的一次上线），没有「撤回已经生效、这里还当它没生效」的中间态。早先「底下那份撤了」和「这里记下
    /// 撤了」是分开的两步，机器一挤，条款在这两步之间重广播，被当成合并、去改一份已经撤掉的广播——合法的
    /// 网络报了违约（整套用例挤着跑时红过一回）。
    private final class SlowWithdrawalDirectory: ServiceAdvertiser, @unchecked Sendable {
        let inner = InMemoryServiceDirectory(localAddresses: ["127.0.0.1", "192.0.2.177"])

        private enum Standing {
            /// 在线。
            case live(any ServiceRegistration)
            /// 撤回了、还没生效（慢的那半拍）。`round` 认是哪一次撤回。
            case leaving(any ServiceRegistration, round: Int)
            /// 撤回正在生效（底下那份广播正在撤）：来不及合并了。
            case withdrawing
        }
        private enum Rebroadcast {
            case merge(any ServiceRegistration)
            case waitForTheWithdrawal
            case fresh
        }
        private let lock = NSLock()
        private var standing: [ServiceInstanceID: Standing] = [:]
        private var rounds = 0

        func advertise(_ service: ServiceAdvertisement) async throws -> any ServiceRegistration {
            let id = ServiceInstanceID(name: service.name, type: service.type)
            while true {
                let way = lock.withLock { () -> Rebroadcast in
                    switch standing[id] {
                    case .leaving(let existing, _)?:
                        // 上一次撤回还没生效：合并成「一直在线」，只把 TXT 换成新的。那一次撤回到点时认不出
                        // 自己，不撤。
                        standing[id] = .live(existing)
                        return .merge(existing)
                    case .withdrawing?:
                        return .waitForTheWithdrawal
                    case .live?, nil:
                        return .fresh
                    }
                }
                switch way {
                case .merge(let existing):
                    try await existing.update(txt: service.txt)
                    return Handle(owner: self, id: id)
                case .waitForTheWithdrawal:
                    // 底下那份正在撤，撤完（一下子的事）再看。
                    try await Task.sleep(nanoseconds: 1_000_000)
                case .fresh:
                    let registration = try await inner.advertise(service)
                    lock.withLock { standing[id] = .live(registration) }
                    return Handle(owner: self, id: id)
                }
            }
        }

        fileprivate func update(_ id: ServiceInstanceID, txt: [String: String]) async throws {
            let registration = lock.withLock { () -> (any ServiceRegistration)? in
                if case .live(let registration)? = standing[id] { return registration }
                return nil
            }
            guard let registration else { throw ServiceDiscoveryError.unavailable("已撤回") }
            try await registration.update(txt: txt)
        }

        fileprivate func withdraw(_ id: ServiceInstanceID) {
            let round = lock.withLock { () -> Int? in
                guard case .live(let registration)? = standing[id] else { return nil }
                rounds += 1
                standing[id] = .leaving(registration, round: rounds)
                return rounds
            }
            guard let round else { return }
            // 样子先在锁里换好，再起到点去撤的那个任务（握着锁不起任务）。
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                await self?.takeEffect(id, round: round)
            }
        }

        /// 撤回到点。这一次撤回还算不算数（中间有没有被同名重广播合并掉）和「开始撤」在锁里一起定；撤完才把
        /// 名字放掉。
        private func takeEffect(_ id: ServiceInstanceID, round: Int) async {
            let registration = lock.withLock { () -> (any ServiceRegistration)? in
                guard case .leaving(let registration, let mine)? = standing[id], mine == round else {
                    return nil
                }
                standing[id] = .withdrawing
                return registration
            }
            guard let registration else { return }
            await registration.cancel()
            lock.withLock { standing[id] = nil }
        }

        private struct Handle: ServiceRegistration {
            let owner: SlowWithdrawalDirectory
            let id: ServiceInstanceID
            func update(txt: [String: String]) async throws { try await owner.update(id, txt: txt) }
            func cancel() async { owner.withdraw(id) }
        }
    }

    /// 地址分两次到，加上撤回慢半拍：「下线再上线」这条条款得先等到 disappeared 再重新广播，
    /// 不能看见「已经有两个事件了」就往下走。
    func testReappearanceClauseWaitsForTheActualDisappearance() async {
        let network = SlowWithdrawalDirectory()
        let trickling = TamperingBrowser(inner: network.inner, browsedType: nil) { event in
            guard case .appeared(let instance) = event, instance.addresses.count > 1 else { return [event] }
            let partial = ServiceInstance(
                id: instance.id, addresses: [instance.addresses[0]], port: instance.port, txt: instance.txt)
            return [.appeared(partial), .updated(instance)]
        }
        let setup = ServiceDiscoveryContract.Setup(browser: trickling, advertiser: network, patience: 2)
        do {
            try await ServiceDiscoveryContract.reportsDisappearanceAndReappearance(setup)
        } catch {
            XCTFail("这样的网络是合法的，条款不应判违约：\(error)")
        }
    }

    /// 不管浏览的是哪个类型，把别的类型的实例也报上来。
    func testReportingOtherTypesIsCaught() async {
        struct PromiscuousBrowser: ServiceBrowser {
            let inner: InMemoryServiceDirectory
            let alsoReports: ServiceType

            func browse(_ type: ServiceType) -> AsyncThrowingStream<ServiceEvent, any Error> {
                let upstreams = [inner.browse(type), inner.browse(alsoReports)]
                return AsyncThrowingStream { continuation in
                    let tasks = upstreams.map { upstream in
                        Task {
                            do {
                                for try await event in upstream { continuation.yield(event) }
                            } catch {}
                        }
                    }
                    continuation.onTermination = { _ in tasks.forEach { $0.cancel() } }
                }
            }
        }
        let directory = InMemoryServiceDirectory()
        var broken = ServiceDiscoveryContract.Setup(browser: directory, advertiser: directory, patience: 0.3)
        broken.browser = PromiscuousBrowser(inner: directory, alsoReports: broken.otherType)
        await assertViolates(ServiceDiscoveryContract.reportsOnlyTheBrowsedType, broken)
    }
}
