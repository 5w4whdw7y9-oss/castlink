import Foundation
import XCTest

@testable import CableHost

final class CableHostCommandTests: XCTestCase {
    private typealias Invocation = CableHostInvocation

    private func usageError(_ arguments: [String], file: StaticString = #filePath, line: UInt = #line)
        -> String
    {
        do {
            let parsed = try Invocation.parse(arguments)
            XCTFail("\(arguments) 应该被拒绝，却解析成了 \(parsed)", file: file, line: line)
            return ""
        } catch {
            XCTAssertTrue(error is Invocation.UsageError, "\(error)", file: file, line: line)
            return "\(error)"
        }
    }

    func testCommands() throws {
        XCTAssertEqual(try Invocation.parse(["list"]), Invocation(command: .list))
        XCTAssertEqual(
            try Invocation.parse(["probe", "10922", "10711", "10710"]),
            Invocation(command: .probe(ports: [10922, 10711, 10710])))
        XCTAssertEqual(
            try Invocation.parse(["forward", "10922", "20711:10711"]),
            Invocation(
                command: .forward([
                    .init(localPort: 10922, devicePort: 10922), .init(localPort: 20711, devicePort: 10711),
                ])))
    }

    func testOptionsCanGoAnywhere() throws {
        let parsed = try Invocation.parse([
            "--socket", "/tmp/mux", "forward", "--device", "3", "10922", "--bind", "0.0.0.0",
        ])
        XCTAssertEqual(
            parsed,
            Invocation(
                command: .forward([.init(localPort: 10922, devicePort: 10922)]), device: .id(3),
                socketPath: "/tmp/mux",
                bindHost: "0.0.0.0"))
    }

    func testDefaultsKeepTheForwardedPortOnThisMachineOnly() throws {
        let parsed = try Invocation.parse(["forward", "10922"])
        XCTAssertEqual(parsed.bindHost, "127.0.0.1")
        XCTAssertEqual(parsed.socketPath, "/var/run/usbmuxd")
        XCTAssertEqual(parsed.device, .onlyOne)
    }

    func testDeviceIsANumberOrASerial() throws {
        XCTAssertEqual(try Invocation.parse(["list", "--device", "12"]).device, .id(12))
        XCTAssertEqual(
            try Invocation.parse(["list", "--device", "00008030-001C2D3E4F5A002E"]).device,
            .serial("00008030-001C2D3E4F5A002E"))
        // 四十位的老式序列号可能全是数字：太长的数字串不当编号。
        XCTAssertEqual(
            try Invocation.parse(["list", "--device", "1234567890123456789012345678901234567890"]).device,
            .serial("1234567890123456789012345678901234567890"))
    }

    func testMistakesAreRejectedWithAReason() {
        XCTAssertTrue(usageError([]).contains("list"))
        XCTAssertTrue(usageError(["connect", "1"]).contains("connect"))
        XCTAssertTrue(usageError(["list", "extra"]).contains("list"))
        XCTAssertTrue(usageError(["probe"]).contains("端口"))
        XCTAssertTrue(usageError(["probe", "0"]).contains("0"))
        XCTAssertTrue(usageError(["probe", "65536"]).contains("65536"))
        XCTAssertTrue(usageError(["probe", "http"]).contains("http"))
        XCTAssertTrue(usageError(["forward"]).contains("forward"))
        XCTAssertTrue(usageError(["forward", "1:2:3"]).contains("1:2:3"))
        XCTAssertTrue(usageError(["forward", ":10922"]).contains("端口"))
        XCTAssertTrue(usageError(["forward", "10922", "10922:10711"]).contains("两次"))
        XCTAssertTrue(usageError(["list", "--device"]).contains("--device"))
        XCTAssertTrue(usageError(["list", "--verbose"]).contains("--verbose"))
    }

    func testUsageNamesEveryCommandAndOption() {
        for word in [
            "list", "probe", "forward", "--device", "--bind", "--socket",
        ] {
            XCTAssertTrue(Invocation.usage.contains(word), word)
        }
    }

    func testProbeLinesTellTheThreeOutcomesApart() {
        let reached = CableHostReport.probeLine(port: 10922, failure: nil)
        let refused = CableHostReport.probeLine(port: 10922, failure: .refused(code: 3))
        let unplugged = CableHostReport.probeLine(port: 10922, failure: .refused(code: 2))
        let noService = CableHostReport.probeLine(port: 10922, failure: .serviceUnavailable("connect 失败"))
        XCTAssertEqual(Set([reached, refused, unplugged, noService]).count, 4)
        XCTAssertTrue(reached.contains("连上了"))
        XCTAssertTrue(refused.contains("被拒绝") && refused.contains("监听"))
        XCTAssertFalse(unplugged.contains("被拒绝"), "设备拔了不是「端口被拒绝」：\(unplugged)")
        XCTAssertTrue(noService.contains("复用服务") && !noService.contains("被拒绝"))
        for line in [reached, refused, unplugged, noService] { XCTAssertTrue(line.hasPrefix("10922：")) }
    }

    func testForwardLines() {
        let mapping = Invocation.Mapping(localPort: 20922, devicePort: 10922)
        let opened = CableHostReport.line(.opened(connection: 2), mapping: mapping)
        XCTAssertTrue(opened.contains("20922") && opened.contains("10922") && opened.contains("#2"))
        let closed = CableHostReport.line(
            .closed(connection: 2, toDevice: 15, fromDevice: 2048, endedBy: .device), mapping: mapping)
        XCTAssertTrue(closed.contains("15") && closed.contains("2048") && closed.contains("设备那头先关"), closed)
        let byLocal = CableHostReport.line(
            .closed(connection: 2, toDevice: 15, fromDevice: 2048, endedBy: .local), mapping: mapping)
        XCTAssertNotEqual(closed, byLocal)
        let failed = CableHostReport.line(.notOpened(connection: 3, reason: "原因在这"), mapping: mapping)
        XCTAssertTrue(failed.contains("没通") && failed.contains("原因在这"))
    }

    func testDeviceLinesSayWhichOnesAreOnTheCable() {
        let cable = CableHostReport.deviceLine(.init(id: 3, serialNumber: "abc", connectionType: "USB"))
        let network = CableHostReport.deviceLine(.init(id: 4, serialNumber: "abc", connectionType: "Network"))
        XCTAssertTrue(cable.contains("3") && cable.contains("abc") && cable.contains("数据线"))
        XCTAssertTrue(network.contains("网络") && !network.contains("数据线　"))
    }
}
