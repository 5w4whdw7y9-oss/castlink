#if canImport(dnssd)
import AppleNetworking
import CastLinkPorts
import Foundation
import PortContracts
import XCTest

/// dnssd 适配器（`DNSSDServiceBrowser` / `DNSSDServiceAdvertiser`）过服务发现契约。
/// 走的是这台机器上真的 mDNSResponder，但两头都限定在本机范围（`localOnly: true`）：
/// 测试不许往本机外发包，不限定的话通告和查询会上局域网。
///
/// 代价有两处，都要在真网络上手动补（走局域网，要两台机器）：
/// - 「TXT 变更报 updated」验不了，见 `testReportsTXTChangeAsUpdated`。
/// - 「同一个实例在每块网卡上各报一次、要按实例去重」这条路走不到：本机范围只有一个「网卡」。
final class DNSSDServiceDiscoveryContractTests: XCTestCase {
    /// 真网络：等待上限放宽到 8 秒；「应当没有动静」的观察窗放宽到 2 秒。
    private func run(_ clause: (ServiceDiscoveryContract.Setup) async throws -> Void) async throws {
        let setup = ServiceDiscoveryContract.Setup(
            browser: DNSSDServiceBrowser(localOnly: true),
            advertiser: DNSSDServiceAdvertiser(localOnly: true), patience: 8, quiet: 2)
        try await runningContractClause { try await clause(setup) }
    }

    func testReportsInstancesAlreadyOnline() async throws {
        try await run(ServiceDiscoveryContract.reportsInstancesAlreadyOnline)
    }

    func testReportsInstancesComingOnline() async throws {
        try await run(ServiceDiscoveryContract.reportsInstancesComingOnline)
    }

    /// 本机范围内验不了：对只在本机注册的服务改 TXT，系统就地改掉，不通知已经挂着的查询，而适配器靠的正是
    /// 那条长期查询。拿系统自带的工具试过（`dns-sd -lo -U` 改、`dns-sd -lo -q … TXT` 盯）：挂着的查询收不到
    /// 变更，之后新发起的查询看得到新值。为了让它过而给适配器加一条只有测试走的轮询，测的就不是产品那条路了。
    func testReportsTXTChangeAsUpdated() async throws {
        throw XCTSkip("本机范围内系统不通知 TXT 变更；这一条要在局域网上验")
    }

    func testStaysQuietWhenNothingChanges() async throws {
        try await run(ServiceDiscoveryContract.staysQuietWhenNothingChanges)
    }

    func testReportsDisappearanceAndReappearance() async throws {
        try await run(ServiceDiscoveryContract.reportsDisappearanceAndReappearance)
    }

    func testMatchesTypeIgnoringCase() async throws {
        try await run(ServiceDiscoveryContract.matchesTypeIgnoringCase)
    }

    func testReportsOnlyTheBrowsedType() async throws {
        try await run(ServiceDiscoveryContract.reportsOnlyTheBrowsedType)
    }

    func testBrowsesAreIndependent() async throws {
        try await run(ServiceDiscoveryContract.browsesAreIndependent)
    }

    func testCancellingEndsTheStream() async throws {
        try await run(ServiceDiscoveryContract.cancellingEndsTheStream)
    }

    func testLowercasesTXTKeys() async throws { try await run(ServiceDiscoveryContract.lowercasesTXTKeys) }

    func testEveryClauseHasATest() {
        XCTAssertEqual(ServiceDiscoveryContract.clauses.count, 10, "契约加了条款，这里要补对应的用例")
    }

    /// 浏览流上报过的名字，按先后记下。
    private actor Seen {
        private(set) var appeared: [String] = []
        private(set) var disappeared: [String] = []

        func record(_ event: ServiceEvent) {
            switch event {
            case .appeared(let instance): appeared.append(instance.id.name)
            case .disappeared(let id): disappeared.append(id.name)
            case .updated: break
            }
        }
    }

    /// 每 50 毫秒看一次，最多等 `seconds` 秒。
    private func eventually(_ seconds: Double, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return await condition()
    }

    /// 同一个网络上有人大量广播假的实例名时，浏览只跟到上限为止（每个实例要长期占两个到系统服务的查询，
    /// 不封顶会把描述符用光）。上限给 2、本机范围里先注册好 3 个：只报出 2 个；跟着的那两个里下线一个，
    /// 腾出位置之后再上线的照收。
    func testInstancesBeyondTheCapAreNotFollowedAndASlotFreedIsReused() async throws {
        let type = ServiceType("_castlink-cap._tcp")
        let advertiser = DNSSDServiceAdvertiser(localOnly: true)
        let tag = String(UUID().uuidString.prefix(6))
        var registrations: [String: any ServiceRegistration] = [:]
        for index in 0..<3 {
            let name = "cap-\(tag)-\(index)"
            registrations[name] = try await advertiser.advertise(
                ServiceAdvertisement(name: name, type: type, port: UInt16(17100 + index)))
        }

        let seen = Seen()
        let browsing = Task {
            for try await event in DNSSDServiceBrowser(localOnly: true, maxInstances: 2).browse(type) {
                await seen.record(event)
            }
        }
        let twoAppeared = await eventually(8) { await seen.appeared.count >= 2 }
        XCTAssertTrue(twoAppeared, "上限以内的两个应当报出来")
        // 第三个要是也在跟，这段时间里早就报出来了（前两个都在一秒内）。
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let followed = await seen.appeared
        XCTAssertEqual(followed.count, 2, "超出上限的那一个不该报：\(followed)")
        XCTAssertTrue(Set(followed).isSubset(of: Set(registrations.keys)))

        // 下线一个跟着的，位置空出来；这之后新上线的一个照收。
        let leaving = try XCTUnwrap(followed.first)
        await registrations.removeValue(forKey: leaving)?.cancel()
        let gone = await eventually(8) { await seen.disappeared.contains(leaving) }
        XCTAssertTrue(gone, "跟着的实例下线要报")
        let late = "cap-\(tag)-late"
        registrations[late] = try await advertiser.advertise(
            ServiceAdvertisement(name: late, type: type, port: 17109))
        let lateAppeared = await eventually(8) { await seen.appeared.contains(late) }
        XCTAssertTrue(lateAppeared, "空出位置之后上线的应当照收")

        browsing.cancel()
        for registration in registrations.values { await registration.cancel() }
    }

    /// 给了 `notes`：开始浏览记一笔；一台实例从「听到」到「报出去」四步各记一笔（头一次），按这个先后、
    /// 离开始的毫秒数不往回走；下线记一笔。记的只有第几台和毫秒数——实例的名字不进记录。
    func testEachStageOfFindingAnInstanceIsNotedWithoutItsName() async throws {
        let type = ServiceType("_castlink-stages._tcp")
        let name = "stages-\(UUID().uuidString.prefix(6))"
        let notes = NoteLog()
        let seen = Seen()
        let browsing = Task {
            for try await event in DNSSDServiceBrowser(localOnly: true, notes: notes).browse(type) {
                await seen.record(event)
            }
        }
        let started = await eventually(8) { notes.all.contains { $0.topic == "dnssd.browse" } }
        XCTAssertTrue(started, "开始浏览要记一笔")
        XCTAssertEqual(notes.all.first { $0.topic == "dnssd.browse" }?["state"], "started")
        XCTAssertEqual(notes.all.first { $0.topic == "dnssd.browse" }?["type"], type.name)

        let registration = try await DNSSDServiceAdvertiser(localOnly: true).advertise(
            ServiceAdvertisement(name: name, type: type, port: 17120))
        let appeared = await eventually(8) { await seen.appeared.contains(name) }
        XCTAssertTrue(appeared, "这一台应当报出来")
        let reported = await eventually(8) { notes.stages.contains("reported") }
        XCTAssertTrue(reported)
        XCTAssertEqual(notes.stages, ["heard", "resolved", "addressed", "reported"], "四步各一笔，按这个先后")
        let afters = notes.instance.compactMap { $0["afterMs"].flatMap(Int.init) }
        XCTAssertEqual(afters.count, 4)
        XCTAssertEqual(afters, afters.sorted(), "离开始浏览的毫秒数不往回走")
        XCTAssertEqual(Set(notes.instance.map { $0["n"] }), ["1"], "头一个冒出来的名字是第 1 台")

        await registration.cancel()
        let gone = await eventually(8) { notes.stages.last == "gone" }
        XCTAssertTrue(gone, "下线记一笔")
        browsing.cancel()

        for note in notes.all {
            for field in note.fields {
                XCTAssertFalse(field.value.contains(name), "实例的名字不进记录：\(note.topic) \(field.name)")
            }
        }
    }

    /// 记下适配器记的每一笔。
    private final class NoteLog: DiagnosticNotes, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [DiagnosticNote] = []
        func record(_ note: DiagnosticNote) { lock.withLock { recorded.append(note) } }
        var all: [DiagnosticNote] { lock.withLock { recorded } }
        /// `dnssd.instance` 那几笔。
        var instance: [DiagnosticNote] { all.filter { $0.topic == "dnssd.instance" } }
        /// 那几笔的 `stage`，按记的先后。
        var stages: [String] { instance.compactMap { $0["stage"] } }
    }

    /// 广播的注册不先取消就放掉（在随便哪条线程上）：系统的回调在自己的队列上，不该踩到已经放掉的对象；
    /// 放掉之后这个名字也就不再广播了，同一个名字能马上重新注册。
    func testDroppingARegistrationWithoutCancellingIsSafe() async throws {
        let advertiser = DNSSDServiceAdvertiser(localOnly: true)
        let type = ServiceType("_castlink-test._tcp")
        let name = "castlink-drop-\(UUID().uuidString.prefix(8))"
        for round in 0..<20 {
            var registration: (any ServiceRegistration)? = try await advertiser.advertise(
                ServiceAdvertisement(name: name, type: type, port: 17300, txt: ["round": "\(round)"]))
            XCTAssertNotNil(registration)
            if round % 2 == 0 {
                registration = nil
            } else {
                let dropped = registration
                registration = nil
                await Task.detached { _ = dropped }.value
            }
        }
        let last = try await advertiser.advertise(ServiceAdvertisement(name: name, type: type, port: 17300))
        await last.cancel()
    }

    func testCancellingInFlightAdvertiseReturnsPromptly() async {
        let advertiser = DNSSDServiceAdvertiser(localOnly: true)
        let service = ServiceAdvertisement(
            name: "castlink-cancel-\(UUID().uuidString.prefix(8))",
            type: ServiceType("_castlink-test._tcp"),
            port: 17000,
            txt: ["k": "v"])
        let task = Task { () -> (any ServiceRegistration)? in
            try? await advertiser.advertise(service)
        }
        task.cancel()
        if let registration = await task.value {
            await registration.cancel()
        }
    }
}
#endif
