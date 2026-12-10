import CastLinkPorts
import Foundation

/// 服务发现端口（`ServiceBrowser` + `ServiceAdvertiser`）的契约。每个函数验一条条款，
/// 对任何一对适配器都能跑：靠被测的 `advertiser` 制造服务，再看被测的 `browser` 报什么。
///
/// 两条条款经这对接口触发不了，不在这里：「没有权限时流以 `permissionDenied` 结束」
/// 和「没解析出地址的实例不上报」。
public enum ServiceDiscoveryContract {
    public struct Setup: Sendable {
        public var browser: any ServiceBrowser
        public var advertiser: any ServiceAdvertiser
        /// 用例广播、浏览用的服务类型。实例名每次随机，重复运行或并行运行互不干扰。
        public var type: ServiceType
        /// 另一个服务类型，用来验证「只报所浏览的类型」。
        public var otherType: ServiceType
        /// 等一个应该发生的事件，最多等多少秒。
        public var patience: Double
        /// 断言「不应该有事件」时，观察多少秒。
        public var quiet: Double

        public init(
            browser: any ServiceBrowser, advertiser: any ServiceAdvertiser,
            type: ServiceType = ServiceType("_castlink-ct._tcp"),
            otherType: ServiceType = ServiceType("_castlink-ct2._tcp"),
            patience: Double = 5, quiet: Double = 0.05
        ) {
            self.browser = browser
            self.advertiser = advertiser
            self.type = type
            self.otherType = otherType
            self.patience = patience
            self.quiet = quiet
        }
    }

    /// 全部条款，带名字；没有测试框架的运行器可以直接遍历。
    public static let clauses: [(name: String, run: @Sendable (Setup) async throws -> Void)] = [
        ("订阅时已在线的实例报一次 appeared", reportsInstancesAlreadyOnline),
        ("订阅后上线的实例带着地址、端口、TXT 报 appeared", reportsInstancesComingOnline),
        ("TXT 变化报 updated", reportsTXTChangeAsUpdated),
        ("没有变化不发事件", staysQuietWhenNothingChanges),
        ("下线报 disappeared，再上线重新报 appeared", reportsDisappearanceAndReappearance),
        ("类型匹配不分大小写", matchesTypeIgnoringCase),
        ("只报所浏览的类型", reportsOnlyTheBrowsedType),
        ("多条浏览流互相独立", browsesAreIndependent),
        ("消费方取消后流结束", cancellingEndsTheStream),
        ("TXT 键转小写、值原样", lowercasesTXTKeys),
    ]

    // MARK: 条款

    public static func reportsInstancesAlreadyOnline(_ setup: Setup) async throws {
        let name = uniqueName("online")
        let registration = try await setup.advertiser.advertise(
            ServiceAdvertisement(name: name, type: setup.type, port: 49201))
        let log = EventLog(setup.browser.browse(setup.type))
        defer { log.cancel() }

        try await log.wait("已在线的实例 \(name) 报 appeared", patience: setup.patience) {
            appearedCount(of: name, in: $0) >= 1
        }
        try await pause(setup.quiet)
        try require(
            appearedCount(of: name, in: log.events) == 1,
            "已在线的实例应只报一次 appeared，实际 \(events(of: name, in: log.events))")
        await registration.cancel()
    }

    public static func reportsInstancesComingOnline(_ setup: Setup) async throws {
        let name = uniqueName("coming")
        let log = EventLog(setup.browser.browse(setup.type))
        defer { log.cancel() }
        try await pause(setup.quiet)
        try require(events(of: name, in: log.events).isEmpty, "实例还没广播就有事件")

        let registration = try await setup.advertiser.advertise(
            ServiceAdvertisement(name: name, type: setup.type, port: 49202, txt: ["model": "lab", "v": "1"]))
        let seen = try await log.wait("上线的实例 \(name) 报 appeared", patience: setup.patience) {
            appearedCount(of: name, in: $0) >= 1
        }
        guard case .appeared(let instance)? = events(of: name, in: seen).first else {
            throw ContractViolation("实例的第一个事件应是 appeared，实际 \(events(of: name, in: seen))")
        }
        try require(instance.id.type == setup.type, "类型应为 \(setup.type)，实际 \(instance.id.type)")
        try require(instance.port == 49202, "端口应为所广播的 49202，实际 \(instance.port)")
        try require(instance.txt["model"] == "lab" && instance.txt["v"] == "1", "TXT 不符：\(instance.txt)")
        try require(!instance.addresses.isEmpty, "appeared 必须带至少一个已解析的地址")
        for address in instance.addresses {
            try require(
                ServiceInstance.isIPv4Literal(address) || address.contains(":"),
                "地址必须是 IP 字面量，实际 \(address)")
        }
        if instance.addresses.contains(where: ServiceInstance.isIPv4Literal) {
            try require(
                ServiceInstance.isIPv4Literal(instance.addresses[0]),
                "有 IPv4 地址时它应排在最前：\(instance.addresses)")
        }
        await registration.cancel()
    }

    public static func reportsTXTChangeAsUpdated(_ setup: Setup) async throws {
        let name = uniqueName("update")
        let registration = try await setup.advertiser.advertise(
            ServiceAdvertisement(name: name, type: setup.type, port: 49203, txt: ["v": "1"]))
        let log = EventLog(setup.browser.browse(setup.type))
        defer { log.cancel() }
        try await log.wait("\(name) 报 appeared", patience: setup.patience) {
            appearedCount(of: name, in: $0) >= 1
        }

        try await registration.update(txt: ["v": "2"])
        let seen = try await log.wait("\(name) 的 TXT 变化报 updated", patience: setup.patience) {
            events(of: name, in: $0).contains {
                if case .updated(let instance) = $0 { return instance.txt["v"] == "2" }
                return false
            }
        }
        let mine = events(of: name, in: seen)
        guard case .appeared(let before) = mine[0] else {
            throw ContractViolation("第一个事件应是 appeared，实际 \(mine)")
        }
        try require(before.txt["v"] == "1", "appeared 应带当时的 TXT：\(before.txt)")
        // 真实网络上地址可能分几次到，中间夹着只改了地址的 updated，那是合法的；
        // 但变化不能被报成又一次 appeared，也不能报成消失。
        for event in mine.dropFirst() {
            guard case .updated(let instance) = event else {
                throw ContractViolation("appeared 之后的变化只能报 updated，实际 \(mine)")
            }
            try require(instance.id == before.id && instance.port == before.port, "updated 不应改变身份与端口")
        }
        await registration.cancel()
    }

    public static func staysQuietWhenNothingChanges(_ setup: Setup) async throws {
        let name = uniqueName("quiet")
        let registration = try await setup.advertiser.advertise(
            ServiceAdvertisement(name: name, type: setup.type, port: 49204, txt: ["v": "1"]))
        let log = EventLog(setup.browser.browse(setup.type))
        defer { log.cancel() }
        try await log.wait("\(name) 报 appeared", patience: setup.patience) {
            appearedCount(of: name, in: $0) >= 1
        }
        try await pause(setup.quiet)

        try await registration.update(txt: ["v": "1"])
        try await pause(setup.quiet)
        // 每个事件都得带来点新东西：相邻两个事件里的实例不能一模一样。
        // （地址分几次到而多出的 updated 每条内容都不同，不算违约。）
        var previous: ServiceInstance?
        for event in events(of: name, in: log.events) {
            switch event {
            case .appeared(let instance):
                try require(previous == nil, "同一个实例不应报两次 appeared")
                previous = instance
            case .updated(let instance):
                try require(instance != previous, "updated 里的内容与上一个事件完全相同：\(instance)")
                previous = instance
            case .disappeared:
                throw ContractViolation("实例一直在线，不应报 disappeared")
            }
        }
        await registration.cancel()
    }

    public static func reportsDisappearanceAndReappearance(_ setup: Setup) async throws {
        let name = uniqueName("gone")
        let advertisement = ServiceAdvertisement(name: name, type: setup.type, port: 49205)
        let registration = try await setup.advertiser.advertise(advertisement)
        let log = EventLog(setup.browser.browse(setup.type))
        defer { log.cancel() }
        try await log.wait("\(name) 报 appeared", patience: setup.patience) {
            appearedCount(of: name, in: $0) >= 1
        }

        await registration.cancel()
        try await log.wait("\(name) 撤回后报 disappeared", patience: setup.patience) {
            presence(of: name, in: $0).count >= 2
        }
        await registration.cancel()
        var updateFailed = false
        do { try await registration.update(txt: ["late": "1"]) } catch { updateFailed = true }
        try require(updateFailed, "撤回之后 update(txt:) 应当抛错")

        // 等看到 disappeared 之后才重新广播：紧接着同名重广播时，网络可能把一去一回合并掉。
        let again = try await setup.advertiser.advertise(advertisement)
        let seen = try await log.wait("\(name) 再次上线重新报 appeared", patience: setup.patience) {
            presence(of: name, in: $0).count >= 3
        }
        let mine = presence(of: name, in: seen)
        guard case .appeared = mine[0], case .disappeared(let id) = mine[1], case .appeared = mine[2] else {
            throw ContractViolation("应依次是 appeared、disappeared、appeared，实际 \(mine)")
        }
        try require(id == ServiceInstanceID(name: name, type: setup.type), "disappeared 的身份不符：\(id)")
        await again.cancel()
    }

    public static func matchesTypeIgnoringCase(_ setup: Setup) async throws {
        let name = uniqueName("case")
        let registration = try await setup.advertiser.advertise(
            ServiceAdvertisement(name: name, type: recased(setup.type, uppercase: true), port: 49206))
        let log = EventLog(setup.browser.browse(recased(setup.type, uppercase: false)))
        defer { log.cancel() }
        try await log.wait("小写类型浏览到大写类型注册的 \(name)", patience: setup.patience) {
            appearedCount(of: name, in: $0) >= 1
        }
        await registration.cancel()
    }

    public static func reportsOnlyTheBrowsedType(_ setup: Setup) async throws {
        let wanted = uniqueName("wanted")
        let other = uniqueName("other")
        let otherRegistration = try await setup.advertiser.advertise(
            ServiceAdvertisement(name: other, type: setup.otherType, port: 49207))
        let log = EventLog(setup.browser.browse(setup.type))
        defer { log.cancel() }
        let registration = try await setup.advertiser.advertise(
            ServiceAdvertisement(name: wanted, type: setup.type, port: 49208))
        try await log.wait("\(wanted) 报 appeared", patience: setup.patience) {
            appearedCount(of: wanted, in: $0) >= 1
        }
        try await pause(setup.quiet)
        try require(
            events(of: other, in: log.events).isEmpty,
            "别的类型的实例不应上报，实际 \(events(of: other, in: log.events))")
        await registration.cancel()
        await otherRegistration.cancel()
    }

    public static func browsesAreIndependent(_ setup: Setup) async throws {
        let first = uniqueName("both")
        let second = uniqueName("survivor")
        let logA = EventLog(setup.browser.browse(setup.type))
        let logB = EventLog(setup.browser.browse(setup.type))
        defer {
            logA.cancel()
            logB.cancel()
        }
        let firstRegistration = try await setup.advertiser.advertise(
            ServiceAdvertisement(name: first, type: setup.type, port: 49209))
        for log in [logA, logB] {
            try await log.wait("两条浏览流都报 \(first)", patience: setup.patience) {
                appearedCount(of: first, in: $0) >= 1
            }
        }

        logA.cancel()
        try await logA.waitUntilFinished("被取消的浏览流", patience: setup.patience)
        let secondRegistration = try await setup.advertiser.advertise(
            ServiceAdvertisement(name: second, type: setup.type, port: 49210))
        try await logB.wait("另一条流被取消后，这条流仍报 \(second)", patience: setup.patience) {
            appearedCount(of: second, in: $0) >= 1
        }
        try require(events(of: second, in: logA.events).isEmpty, "已取消的浏览流不应再收到事件")
        await firstRegistration.cancel()
        await secondRegistration.cancel()
    }

    public static func cancellingEndsTheStream(_ setup: Setup) async throws {
        let log = EventLog(setup.browser.browse(setup.type))
        try await pause(setup.quiet)
        log.cancel()
        try await log.waitUntilFinished("取消后的浏览流", patience: setup.patience)
        try require(log.error == nil, "消费方取消不是错误，流应正常结束，实际 \(String(describing: log.error))")
    }

    public static func lowercasesTXTKeys(_ setup: Setup) async throws {
        let name = uniqueName("txt")
        let registration = try await setup.advertiser.advertise(
            ServiceAdvertisement(
                name: name, type: setup.type, port: 49211, txt: ["MixedKey": "MixedValue", "flag": ""]))
        let log = EventLog(setup.browser.browse(setup.type))
        defer { log.cancel() }
        let seen = try await log.wait("\(name) 报 appeared", patience: setup.patience) {
            appearedCount(of: name, in: $0) >= 1
        }
        guard case .appeared(let instance)? = events(of: name, in: seen).first else {
            throw ContractViolation("应有 appeared")
        }
        try require(instance.txt["mixedkey"] == "MixedValue", "键应转小写、值原样：\(instance.txt)")
        try require(instance.txt["MixedKey"] == nil, "不应保留原大小写的键：\(instance.txt)")
        try require(instance.txt["flag"] == "", "空值的键应在、值为空串：\(instance.txt)")
        await registration.cancel()
    }

    // MARK: 辅助

    private static func uniqueName(_ tag: String) -> String {
        "ct-\(tag)-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
    }

    private static func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func name(of event: ServiceEvent) -> String {
        switch event {
        case .appeared(let instance), .updated(let instance): return instance.id.name
        case .disappeared(let id): return id.name
        }
    }

    private static func events(of name: String, in all: [ServiceEvent]) -> [ServiceEvent] {
        all.filter { self.name(of: $0) == name }
    }

    /// 某个实例的「出现 / 消失」事件，略去中间的 updated。
    private static func presence(of name: String, in all: [ServiceEvent]) -> [ServiceEvent] {
        events(of: name, in: all).filter {
            if case .updated = $0 { return false }
            return true
        }
    }

    private static func appearedCount(of name: String, in all: [ServiceEvent]) -> Int {
        events(of: name, in: all).filter {
            if case .appeared = $0 { return true }
            return false
        }.count
    }

    /// 只改类型名第一段（`_easyconn` 那一段）的大小写，协议段 `_tcp` 不动。
    private static func recased(_ type: ServiceType, uppercase: Bool) -> ServiceType {
        var labels = type.name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if !labels.isEmpty { labels[0] = uppercase ? labels[0].uppercased() : labels[0].lowercased() }
        return ServiceType(labels.joined(separator: "."), domain: type.domain)
    }
}
