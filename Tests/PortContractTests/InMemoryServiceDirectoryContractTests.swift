import CastLinkPorts
import PortContracts
import Simulation
import XCTest

private let carType = ServiceType("_EasyConn._tcp")

private func car(_ name: String = "EasyConn", address: String = "192.168.43.77") -> ServiceInstance {
    ServiceInstance(
        id: ServiceInstanceID(name: name, type: carType), addresses: [address], port: 49850,
        txt: ["port": "10930"])
}

private func collect(
    _ stream: AsyncThrowingStream<ServiceEvent, any Error>, count: Int
) async throws -> [ServiceEvent] {
    try await withTimeout("收齐 \(count) 个事件") {
        var events: [ServiceEvent] = []
        for try await event in stream {
            events.append(event)
            if events.count == count { break }
        }
        return events
    }
}

/// 内存服务目录过服务发现契约：每条条款一个用例，外加仿真专属的行为。
final class InMemoryServiceDirectoryContractTests: XCTestCase {
    private func setup(_ directory: InMemoryServiceDirectory = InMemoryServiceDirectory())
        -> ServiceDiscoveryContract.Setup
    {
        ServiceDiscoveryContract.Setup(browser: directory, advertiser: directory)
    }

    func testReportsInstancesAlreadyOnline() async throws {
        try await ServiceDiscoveryContract.reportsInstancesAlreadyOnline(setup())
    }

    func testReportsInstancesComingOnline() async throws {
        try await ServiceDiscoveryContract.reportsInstancesComingOnline(setup())
    }

    func testReportsTXTChangeAsUpdated() async throws {
        try await ServiceDiscoveryContract.reportsTXTChangeAsUpdated(setup())
    }

    func testStaysQuietWhenNothingChanges() async throws {
        try await ServiceDiscoveryContract.staysQuietWhenNothingChanges(setup())
    }

    func testReportsDisappearanceAndReappearance() async throws {
        try await ServiceDiscoveryContract.reportsDisappearanceAndReappearance(setup())
    }

    func testMatchesTypeIgnoringCase() async throws {
        try await ServiceDiscoveryContract.matchesTypeIgnoringCase(setup())
    }

    func testReportsOnlyTheBrowsedType() async throws {
        try await ServiceDiscoveryContract.reportsOnlyTheBrowsedType(setup())
    }

    func testBrowsesAreIndependent() async throws {
        try await ServiceDiscoveryContract.browsesAreIndependent(setup())
    }

    func testCancellingEndsTheStream() async throws {
        try await ServiceDiscoveryContract.cancellingEndsTheStream(setup())
    }

    func testLowercasesTXTKeys() async throws {
        try await ServiceDiscoveryContract.lowercasesTXTKeys(setup())
    }

    /// 条款表（给没有测试框架的运行器用的）与上面逐条的用例是同一批：整表跑一遍也全过。
    func testClauseTableRunsEveryClause() async throws {
        XCTAssertEqual(ServiceDiscoveryContract.clauses.count, 10)
        for clause in ServiceDiscoveryContract.clauses {
            do {
                try await clause.run(setup())
            } catch {
                XCTFail("条款「\(clause.name)」：\(error)")
            }
        }
    }

    // MARK: 契约覆盖不到、仿真专属的行为

    func testPermissionDeniedEndsRunningBrowseWithError() async throws {
        let directory = InMemoryServiceDirectory()
        directory.publish(car())
        let log = StreamLog(directory.browse(carType))
        try await waitUntil("浏览已开始") { directory.activeBrowseCount == 1 }

        directory.denyPermission()
        try await waitUntil("没有权限后浏览流结束") { log.isFinished }
        XCTAssertEqual(log.error as? ServiceDiscoveryError, .permissionDenied)
        XCTAssertEqual(log.elements, [.appeared(car())])
        XCTAssertEqual(directory.activeBrowseCount, 0)
    }

    func testBrowseAndAdvertiseFailWhileDeniedAndWorkAgainOnceGranted() async throws {
        let directory = InMemoryServiceDirectory()
        directory.publish(car())
        directory.denyPermission()

        let refused = StreamLog(directory.browse(carType))
        try await waitUntil("没有权限时浏览流立刻结束") { refused.isFinished }
        XCTAssertEqual(refused.error as? ServiceDiscoveryError, .permissionDenied)
        XCTAssertEqual(refused.elements, [], "没有权限不应有事件")
        do {
            _ = try await directory.advertise(ServiceAdvertisement(name: "x", type: carType, port: 1))
            XCTFail("没有权限时广播应失败")
        } catch let error as ServiceDiscoveryError {
            XCTAssertEqual(error, .permissionDenied)
        }

        directory.grantPermission()
        let events = try await collect(directory.browse(carType), count: 1)
        XCTAssertEqual(events, [.appeared(car())])
    }

    func testCancellingTheConsumerReleasesTheSubscription() async throws {
        let directory = InMemoryServiceDirectory()
        let stream = directory.browse(carType)
        let consumer = Task {
            for try await _ in stream {}
        }
        try await waitUntil("浏览已开始") { directory.activeBrowseCount == 1 }
        consumer.cancel()
        try await waitUntil("订阅已释放") { directory.activeBrowseCount == 0 }
    }

    func testAddressChangeIsReportedAsUpdated() async throws {
        let directory = InMemoryServiceDirectory()
        directory.publish(car(address: "192.168.43.77"))
        let stream = directory.browse(carType)
        let consumer = Task { try await collect(stream, count: 2) }
        try await waitUntil("浏览已开始") { directory.activeBrowseCount == 1 }
        directory.publish(car(address: "192.168.43.80"))
        let events = try await consumer.value
        XCTAssertEqual(
            events, [.appeared(car(address: "192.168.43.77")), .updated(car(address: "192.168.43.80"))])
    }

    func testWithdrawingAnUnknownInstanceDoesNothing() async throws {
        let directory = InMemoryServiceDirectory()
        let stream = directory.browse(carType)
        let consumer = Task { try await collect(stream, count: 1) }
        try await waitUntil("浏览已开始") { directory.activeBrowseCount == 1 }
        directory.withdraw(ServiceInstanceID(name: "从未上线", type: carType))
        directory.publish(car())
        let events = try await consumer.value
        XCTAssertEqual(events, [.appeared(car())], "撤回不存在的实例不应产生事件")
    }

    func testAdvertisingATakenNameFails() async throws {
        let directory = InMemoryServiceDirectory()
        let advertisement = ServiceAdvertisement(name: "CastLink", type: carType, port: 7000)
        let first = try await directory.advertise(advertisement)
        do {
            _ = try await directory.advertise(advertisement)
            XCTFail("同名实例已在线时广播应失败")
        } catch let error as ServiceDiscoveryError {
            guard case .unavailable = error else { return XCTFail("应是 unavailable，实际 \(error)") }
        }
        await first.cancel()
        let second = try await directory.advertise(advertisement)
        await second.cancel()
    }

    func testAdvertisedInstanceUsesTheLocalAddresses() async throws {
        let directory = InMemoryServiceDirectory(localAddresses: ["fe80::1%en0", "172.20.10.1"])
        let registration = try await directory.advertise(
            ServiceAdvertisement(name: "CastLink", type: carType, port: 7000))
        let events = try await collect(directory.browse(carType), count: 1)
        guard case .appeared(let instance) = events[0] else { return XCTFail("应是 appeared") }
        XCTAssertEqual(instance.addresses, ["172.20.10.1", "fe80::1%en0"], "IPv4 排在前面")
        XCTAssertEqual(instance.port, 7000)
        await registration.cancel()
    }
}
