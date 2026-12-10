import Foundation
import XCTest

@testable import CableHost

final class UsbmuxClientTests: XCTestCase {
    private var service: FakeMuxService!

    override func setUpWithError() throws {
        service = try FakeMuxService(ports: [10922: .echo])
    }

    override func tearDown() {
        service.stop()
        service = nil
    }

    private var client: UsbmuxClient { UsbmuxClient(socketPath: service.path, replyTimeout: 2) }

    private func failure(_ body: () throws -> Void, file: StaticString = #filePath, line: UInt = #line)
        -> UsbmuxClient.Failure?
    {
        do {
            try body()
            XCTFail("应该失败", file: file, line: line)
            return nil
        } catch let failure as UsbmuxClient.Failure {
            return failure
        } catch {
            XCTFail("失败的类型不对：\(error)", file: file, line: line)
            return nil
        }
    }

    func testListsTheDevicesTheServiceSees() throws {
        XCTAssertEqual(try client.listDevices(), [FakeMuxService.phone])
        XCTAssertEqual(service.requests, [.init(type: "ListDevices", deviceID: nil, portField: nil)])
    }

    func testOpensATunnelAndBytesGoBothWays() throws {
        let tunnel = try client.openTunnel(deviceID: 7, port: 10922)
        defer { HostSocket.closeDescriptor(tunnel.descriptor) }
        XCTAssertEqual(service.requests, [.init(type: "Connect", deviceID: 7, portField: 43562)])
        XCTAssertTrue(tunnel.early.isEmpty)
        let payload = Wire.pattern(200_000, seed: 3)
        let descriptor = tunnel.descriptor
        Thread.detachNewThread { try? HostSocket.writeAll(descriptor, payload) }
        XCTAssertEqual(Wire.read(tunnel.descriptor, count: payload.count), payload)
    }

    func testAPortNobodyListensOnIsReportedAsRefused() {
        XCTAssertEqual(failure { _ = try client.openTunnel(deviceID: 7, port: 10711) }, .refused(code: 3))
    }

    func testADeviceThatIsGoneIsReportedAsSuch() {
        XCTAssertEqual(failure { _ = try client.openTunnel(deviceID: 8, port: 10922) }, .refused(code: 2))
    }

    func testServiceNotRunningIsNotMistakenForARefusedPort() {
        let nowhere = UsbmuxClient(socketPath: NSTemporaryDirectory() + "clmux-none.sock", replyTimeout: 1)
        for attempt in [
            { _ = try nowhere.listDevices() }, { _ = try nowhere.openTunnel(deviceID: 7, port: 10922) },
        ] {
            guard case .serviceUnavailable(let detail)? = failure(attempt) else {
                XCTFail("应该报「连不上复用服务」")
                continue
            }
            XCTAssertTrue(detail.contains("clmux-none.sock"), detail)
        }
    }

    func testAServiceThatNeverAnswersDoesNotHangTheTool() {
        service.manner = .silent
        let impatient = UsbmuxClient(socketPath: service.path, replyTimeout: 0.3)
        let started = Date()
        XCTAssertEqual(
            failure { _ = try impatient.openTunnel(deviceID: 7, port: 10922) }, .noReply(seconds: 0.3))
        XCTAssertEqual(failure { _ = try impatient.listDevices() }, .noReply(seconds: 0.3))
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testAServiceThatHangsUpWithoutAnswering() {
        service.manner = .hangsUp
        XCTAssertEqual(failure { _ = try client.listDevices() }, .closedBeforeReply)
        XCTAssertEqual(failure { _ = try client.openTunnel(deviceID: 7, port: 10922) }, .closedBeforeReply)
    }

    func testAnAnswerThatIsNotAPropertyList() {
        service.manner = .garbage
        XCTAssertEqual(failure { _ = try client.listDevices() }, .malformed(.notAPropertyList))
    }

    func testAnAnswerThatClaimsAnAbsurdLengthIsRejectedAtOnce() {
        service.manner = .hugeLength
        let started = Date()
        XCTAssertEqual(
            failure { _ = try client.openTunnel(deviceID: 7, port: 10922) },
            .malformed(.frameTooLarge(0x7fff_ffff)))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "看到头就该拒绝，不等那么多字节到齐")
    }

    func testAnAnswerToSomeOtherRequestIsNotTakenAsOurs() {
        service.manner = .wrongTag
        guard case .wrongReply? = failure({ _ = try client.openTunnel(deviceID: 7, port: 10922) }) else {
            return XCTFail("标签对不上的应答不能当成「连上了」")
        }
    }

    func testAnAnswerToADifferentQuestion() {
        service.manner = .swapsAnswers
        // 问列表、回的是「成功」：不能当成「没有设备」。问连端口、回的是列表：不能当成「连上了」。
        guard case .wrongReply? = failure({ _ = try client.listDevices() }) else {
            return XCTFail("问列表得到「成功」，应该报应答对不上")
        }
        guard case .wrongReply? = failure({ _ = try client.openTunnel(deviceID: 7, port: 10922) }) else {
            return XCTFail("问连端口得到列表，应该报应答对不上")
        }
    }

    func testAnAnswerArrivingOneByteAtATime() throws {
        service.manner = .dribbles
        XCTAssertEqual(try client.listDevices(), [FakeMuxService.phone])
    }

    func testBytesThatArriveTogetherWithTheAnswerAreNotLost() throws {
        service.stop()
        let greeting = Wire.pattern(3000, seed: 9)
        service = try FakeMuxService(ports: [10922: .greetsInTheSameWrite(greeting)])
        let tunnel = try client.openTunnel(deviceID: 7, port: 10922)
        defer { HostSocket.closeDescriptor(tunnel.descriptor) }
        let rest = Wire.read(tunnel.descriptor, count: greeting.count - tunnel.early.count)
        XCTAssertEqual(tunnel.early + rest, greeting)
        try HostSocket.writeAll(tunnel.descriptor, Data("之后照常".utf8))
        XCTAssertEqual(Wire.read(tunnel.descriptor, count: 12), Data("之后照常".utf8))
    }

    func testTheReplyTimeoutDoesNotApplyToTheTunnel() throws {
        let impatient = UsbmuxClient(socketPath: service.path, replyTimeout: 0.2)
        let tunnel = try impatient.openTunnel(deviceID: 7, port: 10922)
        defer { HostSocket.closeDescriptor(tunnel.descriptor) }
        let descriptor = tunnel.descriptor
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.6)
            try? HostSocket.writeAll(descriptor, Data([42]))
        }
        // 隧道上很久没数据是正常的（等车机连进来可以等很久），读不能因为应答的时限而失败。
        XCTAssertEqual(try HostSocket.read(tunnel.descriptor), Data([42]))
    }
}

final class DeviceChoiceTests: XCTestCase {
    private let cable = Usbmux.Device(id: 3, serialNumber: "00008030-001C2D3E4F5A002E", connectionType: "USB")
    private let sameOverNetwork = Usbmux.Device(
        id: 4, serialNumber: "00008030-001C2D3E4F5A002E", connectionType: "Network")
    private let other = Usbmux.Device(
        id: 9, serialNumber: "aabbccddeeff00112233445566778899aabbccdd", connectionType: "USB")

    func testTheOnlyDeviceOnTheCableIsTheDefault() throws {
        XCTAssertEqual(try DeviceChoice.onlyOne.pick(from: [cable]), cable)
        XCTAssertEqual(try DeviceChoice.onlyOne.pick(from: [sameOverNetwork, cable]), cable, "经网络配对的那一项不算")
    }

    func testNothingOnTheCable() {
        XCTAssertThrowsError(try DeviceChoice.onlyOne.pick(from: [])) {
            XCTAssertEqual($0 as? DeviceChoice.Failure, .nothingOnTheCable(pairedOverNetwork: 0))
        }
        XCTAssertThrowsError(try DeviceChoice.onlyOne.pick(from: [sameOverNetwork])) {
            XCTAssertEqual($0 as? DeviceChoice.Failure, .nothingOnTheCable(pairedOverNetwork: 1))
            XCTAssertTrue("\($0)".contains("网络"), "要说清楚：看到了设备，但不是经数据线")
        }
    }

    func testTwoOnTheCableMustBeToldApart() {
        XCTAssertThrowsError(try DeviceChoice.onlyOne.pick(from: [cable, other])) {
            XCTAssertEqual($0 as? DeviceChoice.Failure, .ambiguous([cable, other]))
            XCTAssertTrue("\($0)".contains("--device"))
        }
        XCTAssertEqual(try DeviceChoice.id(9).pick(from: [cable, other]), other)
        XCTAssertEqual(
            try DeviceChoice.id(4).pick(from: [cable, sameOverNetwork]), sameOverNetwork, "按编号点名时照点的来")
    }

    func testBySerialNumber() throws {
        XCTAssertEqual(
            try DeviceChoice.serial("00008030001c2d3e4f5a002e").pick(from: [other, sameOverNetwork, cable]),
            cable)
        XCTAssertEqual(
            try DeviceChoice.serial("AABBCCDDEEFF00112233445566778899AABBCCDD").pick(from: [cable, other]),
            other)
        XCTAssertThrowsError(try DeviceChoice.serial("0000").pick(from: [cable])) {
            XCTAssertEqual($0 as? DeviceChoice.Failure, .notFound("序列号 0000"))
        }
        XCTAssertThrowsError(try DeviceChoice.id(5).pick(from: [cable])) {
            XCTAssertEqual($0 as? DeviceChoice.Failure, .notFound("编号 5"))
        }
    }
}
