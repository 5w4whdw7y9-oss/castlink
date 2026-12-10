import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

private let sinkID = SinkID("test.sink")
private let carType = ServiceType("_EasyConn._tcp")

private func instance(_ name: String, address: String, label: String? = nil) -> ServiceInstance {
    ServiceInstance(
        id: ServiceInstanceID(name: name, type: carType), addresses: [address], port: 10930,
        txt: label.map { ["label": $0] } ?? [:])
}

/// 测试用的映射：端点取地址，名字取 TXT 的 label，身份取实例名；地址以 0. 开头的实例视为不可用。
private let toPeer: @Sendable (ServiceInstance) -> DiscoveredPeer? = { instance in
    guard let address = instance.addresses.first, !address.hasPrefix("0.") else { return nil }
    return DiscoveredPeer(
        id: "\(address):\(instance.port)", name: instance.txt["label"] ?? instance.id.name, sinkID: sinkID,
        identity: instance.id.name)
}

private func peer(_ name: String, address: String, label: String? = nil) -> DiscoveredPeer {
    DiscoveredPeer(id: "\(address):10930", name: label ?? name, sinkID: sinkID, identity: name)
}

private func take(
    _ stream: AsyncThrowingStream<PeerEvent, any Error>, _ count: Int
) async throws -> [PeerEvent] {
    try await withTimeout("收齐 \(count) 个接收端事件") {
        var events: [PeerEvent] = []
        for try await event in stream {
            events.append(event)
            if events.count == count { break }
        }
        return events
    }
}

final class PeerEventsTests: XCTestCase {
    // MARK: 翻译状态机

    func testAppearUpdateDisappearMapOneToOne() {
        var translator = PeerEventTranslator(toPeer)
        XCTAssertEqual(
            translator.handle(.appeared(instance("car", address: "10.0.0.5"))),
            [.appeared(peer("car", address: "10.0.0.5"))])
        XCTAssertEqual(
            translator.handle(.updated(instance("car", address: "10.0.0.5", label: "我的车"))),
            [.updated(peer("car", address: "10.0.0.5", label: "我的车"))])
        XCTAssertEqual(
            translator.handle(.disappeared(ServiceInstanceID(name: "car", type: carType))),
            [.disappeared(id: "10.0.0.5:10930")])
    }

    /// 实例换了地址：对上层是旧端点消失、新端点出现；身份不变，界面据此认出是同一台车。
    func testAddressChangeBecomesDisappearThenAppear() {
        var translator = PeerEventTranslator(toPeer)
        _ = translator.handle(.appeared(instance("car", address: "10.0.0.5")))
        let events = translator.handle(.updated(instance("car", address: "10.0.0.9")))
        XCTAssertEqual(
            events, [.disappeared(id: "10.0.0.5:10930"), .appeared(peer("car", address: "10.0.0.9"))])
        guard case .appeared(let moved) = events[1] else { return XCTFail("应是 appeared") }
        XCTAssertEqual(moved.identity, "car")
    }

    func testUpdateThatDoesNotChangeThePeerIsSilent() {
        var translator = PeerEventTranslator(toPeer)
        _ = translator.handle(.appeared(instance("car", address: "10.0.0.5")))
        let unrelatedTXT = ServiceInstance(
            id: ServiceInstanceID(name: "car", type: carType), addresses: ["10.0.0.5", "fe80::1%en0"],
            port: 10930)
        XCTAssertEqual(translator.handle(.updated(unrelatedTXT)), [], "多了一个地址，但接收端没变")
    }

    func testInstanceThatMapsToNothingIsIgnoredUntilItBecomesUsable() {
        var translator = PeerEventTranslator(toPeer)
        XCTAssertEqual(translator.handle(.appeared(instance("car", address: "0.0.0.0"))), [])
        XCTAssertEqual(
            translator.handle(.updated(instance("car", address: "10.0.0.5"))),
            [.appeared(peer("car", address: "10.0.0.5"))])
        XCTAssertEqual(
            translator.handle(.updated(instance("car", address: "0.0.0.0"))),
            [.disappeared(id: "10.0.0.5:10930")], "变得不可用等于消失")
        XCTAssertEqual(translator.handle(.disappeared(ServiceInstanceID(name: "car", type: carType))), [])
    }

    func testDisappearanceOfUnknownInstanceIsIgnored() {
        var translator = PeerEventTranslator(toPeer)
        XCTAssertEqual(translator.handle(.disappeared(ServiceInstanceID(name: "ghost", type: carType))), [])
    }

    /// 两个实例映射到同一个端点：只算一个接收端，其中一个下线不算消失。
    func testTwoInstancesOnOneEndpointCountOnce() {
        var translator = PeerEventTranslator(toPeer)
        XCTAssertEqual(
            translator.handle(.appeared(instance("b", address: "10.0.0.5"))),
            [.appeared(peer("b", address: "10.0.0.5"))])
        XCTAssertEqual(
            translator.handle(.appeared(instance("a", address: "10.0.0.5"))),
            [.updated(peer("a", address: "10.0.0.5"))], "取实例名最小的那个，名字跟着变")
        XCTAssertEqual(
            translator.handle(.disappeared(ServiceInstanceID(name: "a", type: carType))),
            [.updated(peer("b", address: "10.0.0.5"))], "还有一个实例在，端点没消失")
        XCTAssertEqual(
            translator.handle(.disappeared(ServiceInstanceID(name: "b", type: carType))),
            [.disappeared(id: "10.0.0.5:10930")])
    }

    func testIndependentInstancesDoNotInterfere() {
        var translator = PeerEventTranslator(toPeer)
        _ = translator.handle(.appeared(instance("a", address: "10.0.0.5")))
        XCTAssertEqual(
            translator.handle(.appeared(instance("b", address: "10.0.0.6"))),
            [.appeared(peer("b", address: "10.0.0.6"))])
        XCTAssertEqual(
            translator.handle(.disappeared(ServiceInstanceID(name: "a", type: carType))),
            [.disappeared(id: "10.0.0.5:10930")])
    }

    // MARK: 流的组装

    func testMappedStreamFollowsTheDirectory() async throws {
        let directory = InMemoryServiceDirectory()
        directory.publish(instance("car", address: "10.0.0.5"))
        let consumer = Task { try await take(PeerEvents.map(directory.browse(carType), toPeer), 4) }
        try await waitUntil("浏览已开始") { directory.activeBrowseCount == 1 }

        directory.publish(instance("car", address: "10.0.0.9"))
        directory.withdraw(ServiceInstanceID(name: "car", type: carType))
        let events = try await consumer.value
        XCTAssertEqual(
            events,
            [
                .appeared(peer("car", address: "10.0.0.5")),
                .disappeared(id: "10.0.0.5:10930"),
                .appeared(peer("car", address: "10.0.0.9")),
                .disappeared(id: "10.0.0.9:10930"),
            ])
        // 消费方收够就走、不再持有这条流：上游的浏览随之停止。
        try await waitUntil("上游的浏览停止") { directory.activeBrowseCount == 0 }
    }

    func testCancellingTheMappedStreamStopsTheBrowse() async throws {
        let directory = InMemoryServiceDirectory()
        let stream = PeerEvents.map(directory.browse(carType), toPeer)
        let consumer = Task {
            for try await _ in stream {}
        }
        try await waitUntil("浏览已开始") { directory.activeBrowseCount == 1 }
        consumer.cancel()
        try await waitUntil("浏览已停止") { directory.activeBrowseCount == 0 }
    }

    func testMappedStreamPassesDiscoveryErrorsThrough() async throws {
        let directory = InMemoryServiceDirectory()
        let log = StreamLog(PeerEvents.map(directory.browse(carType), toPeer))
        try await waitUntil("浏览已开始") { directory.activeBrowseCount == 1 }
        directory.denyPermission()
        try await waitUntil("没有权限后流结束") { log.isFinished }
        XCTAssertEqual(log.error as? ServiceDiscoveryError, .permissionDenied)
    }

    /// 没有覆盖 `peerEvents` 的 Sink：把 `discover` 的结果报成 appeared 然后结束。
    func testDefaultPeerEventsReportsTheFixedPeersThenEnds() async throws {
        let sink = VirtualRecordingSink()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        let log = StreamLog(sink.peerEvents(env: env))
        try await waitUntil("报完固定的接收端后流结束") { log.isFinished }
        XCTAssertNil(log.error)
        XCTAssertEqual(
            log.elements,
            [.appeared(DiscoveredPeer(id: "virtual-headunit-1", name: "虚拟车机", sinkID: sink.id))])
    }

    func testIdentityTakesPartInPeerEquality() {
        let plain = DiscoveredPeer(id: "a", name: "n", sinkID: sinkID)
        XCTAssertNil(plain.identity)
        XCTAssertEqual(plain, DiscoveredPeer(id: "a", name: "n", sinkID: sinkID, identity: nil))
        XCTAssertNotEqual(plain, DiscoveredPeer(id: "a", name: "n", sinkID: sinkID, identity: "huid-1"))
    }

    func testRuntimeEnvCarriesTheNewPortsAndDefaultsThemToNil() {
        let bare = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        XCTAssertNil(bare.serviceBrowser)
        XCTAssertNil(bare.serviceAdvertiser)
        XCTAssertNil(bare.videoEncoders)

        let directory = InMemoryServiceDirectory()
        let full = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(),
            serviceBrowser: directory, serviceAdvertiser: directory,
            videoEncoders: SyntheticVideoEncoderFactory())
        XCTAssertNotNil(full.serviceBrowser)
        XCTAssertNotNil(full.serviceAdvertiser)
        XCTAssertEqual(full.videoEncoders?.supportedCodecs, [.h264, .h265])
    }
}
