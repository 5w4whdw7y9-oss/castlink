import CastLinkPorts
import XCTest

/// 服务发现端口里几个值类型自带的整理规则。
final class ServiceDiscoveryTypesTests: XCTestCase {
    func testServiceTypeIgnoresCaseAndTrailingDot() {
        let reference = ServiceType("_EasyConn._tcp")
        XCTAssertEqual(reference, ServiceType("_easyconn._tcp"))
        XCTAssertEqual(reference, ServiceType("_EASYCONN._TCP", domain: "LOCAL"))
        XCTAssertEqual(reference, ServiceType("_EasyConn._tcp", domain: "local"))
        XCTAssertEqual(reference.hashValue, ServiceType("_easyconn._tcp", domain: "local").hashValue)
        XCTAssertNotEqual(reference, ServiceType("_EasyConn._udp"))
        XCTAssertNotEqual(reference, ServiceType("_EasyConn._tcp", domain: "example.com."))
        XCTAssertEqual(reference.name, "_EasyConn._tcp", "原样保留，适配器按它去注册")
        XCTAssertEqual(reference.description, "_EasyConn._tcp.local.")
    }

    func testInstanceIdentityIsNameAndType() {
        let type = ServiceType("_EasyConn._tcp")
        XCTAssertEqual(
            ServiceInstanceID(name: "EasyConn", type: type),
            ServiceInstanceID(name: "EasyConn", type: ServiceType("_easyconn._tcp")))
        XCTAssertNotEqual(
            ServiceInstanceID(name: "EasyConn", type: type),
            ServiceInstanceID(name: "EasyConn (2)", type: type))
        XCTAssertEqual(
            ServiceInstanceID(name: "EasyConn", type: type).description, "EasyConn._EasyConn._tcp.local.")
    }

    func testAddressesAreDeduplicatedWithIPv4First() {
        let instance = ServiceInstance(
            id: ServiceInstanceID(name: "car", type: ServiceType("_x._tcp")),
            addresses: ["fe80::1%en0", "192.168.43.77", "fe80::1%en0", "10.0.0.5", "192.168.43.77"],
            port: 1)
        XCTAssertEqual(instance.addresses, ["192.168.43.77", "10.0.0.5", "fe80::1%en0"])
    }

    func testTXTKeysAreLowercasedDeterministically() {
        let instance = ServiceInstance(
            id: ServiceInstanceID(name: "car", type: ServiceType("_x._tcp")), addresses: ["10.0.0.5"],
            port: 1, txt: ["Port": "10930", "port": "10931", "HUID": "abc", "Value": "MiXed"])
        XCTAssertEqual(instance.txt, ["port": "10930", "huid": "abc", "value": "MiXed"])
    }

    func testIPv4LiteralRecognition() {
        for valid in ["0.0.0.0", "192.168.43.1", "255.255.255.255", "10.0.2.2"] {
            XCTAssertTrue(ServiceInstance.isIPv4Literal(valid), valid)
        }
        let invalid = [
            "", "EasyConn", "car.local", "192.168.43", "192.168.43.1.5", "256.1.1.1", "1.2.3.-4", "1..2.3",
            "1.2.3.4 ", "fe80::1", "::ffff:1.2.3.4", "1234.1.1.1", "１.2.3.4",
        ]
        for text in invalid {
            XCTAssertFalse(ServiceInstance.isIPv4Literal(text), text)
        }
    }

    func testEndpointFormattingBracketsIPv6() {
        XCTAssertEqual(TransportEndpoint(host: "192.168.43.77", port: 10930).id, "192.168.43.77:10930")
        XCTAssertEqual(TransportEndpoint(host: "fe80::1%en0", port: 10930).id, "[fe80::1%en0]:10930")
        XCTAssertEqual(TransportEndpoint(host: "[::1]", port: 7000).id, "[::1]:7000")
        XCTAssertEqual(TransportEndpoint(host: "car.local", port: 80).id, "car.local:80")
    }
}
