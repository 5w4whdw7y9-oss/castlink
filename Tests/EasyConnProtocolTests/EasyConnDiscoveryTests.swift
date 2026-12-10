import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连 mDNS 发现（_EasyConn._tcp TXT 记录）的纯解析测试。
final class EasyConnDiscoveryTests: XCTestCase {

    private func txtWire(_ entries: [String]) -> Data {
        entries.reduce(Data()) { out, entry in
            out + Data([UInt8(entry.utf8.count)]) + Data(entry.utf8)
        }
    }

    func testParseTXTWireFormat() throws {
        let wire = txtWire([
            "ec_name=客厅车机", "huid=HU-123", "huname=HeadUnit", "flavor=demo",
            "channel=cn", "packagename=net.easyconn.example", "port=10930",
        ])
        let txt = try EasyConnDiscovery.parseTXT(wire)
        XCTAssertEqual(txt["ec_name"], "客厅车机")
        XCTAssertEqual(txt["huid"], "HU-123")
        XCTAssertEqual(txt["port"], "10930")
    }

    func testParseTXTEdges() throws {
        // 空条目跳过、仅键条目值为空串、键大小写归一、同键首见生效、带 = 的值保留。
        var wire = Data([0])
        wire += txtWire(["Flag", "KEY=first", "key=second", "data=a=b"])
        let txt = try EasyConnDiscovery.parseTXT(wire)
        XCTAssertEqual(txt["flag"], "")
        XCTAssertEqual(txt["key"], "first")
        XCTAssertEqual(txt["data"], "a=b")
        // 越界抛错。
        XCTAssertThrowsError(try EasyConnDiscovery.parseTXT(Data([5, 0x61])))
        // 空数据 = 空字典。
        XCTAssertEqual(try EasyConnDiscovery.parseTXT(Data()), [:])
    }

    func testHeadUnitMapping() {
        let unit = EasyConnDiscovery.headUnit(
            txt: [
                "ec_name": "客厅车机", "huid": "HU-123", "huname": "HeadUnit",
                "packagename": "net.easyconn.example", "port": "11000",
            ], servicePort: 10930)
        XCTAssertEqual(unit.name, "客厅车机")
        XCTAssertEqual(unit.huid, "HU-123")
        XCTAssertEqual(unit.invitePort, 11000, "TXT port 优先于服务端口")
        XCTAssertNil(unit.flavor)
    }

    /// 车机在局域网上宣告的 `_EasyConn._tcp` TXT 记录样本（照实抓的宣告的样子，值都换成了占位，合成的原始线格式字节）。
    static let sampleEasyConnTXT =
        "08666c61766f723d311468756e616d653d48656164556e69742d303030310a706f72743d31303933300c69703d3139322e30"
        + "2e322e320d6368616e6e656c3d3130303031207061636b6167656e616d653d6e65742e65617379636f6e6e2e6578616d706c"
        + "6525687569643d30313233343536373839616263646566303132333435363738396162636465661665635f6e616d653d4543"
        + "5f4d4952524f525f30303031"

    static func bytes(hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return data
    }

    /// TXT 样本逐项解析，8 项一项不少；`ip` 是车机自己报的地址。
    func testParsesAnAnnouncementShapedLikeARealHeadUnit() throws {
        let txt = try EasyConnDiscovery.parseTXT(Self.bytes(hex: Self.sampleEasyConnTXT))
        XCTAssertEqual(
            txt,
            [
                "flavor": "1", "huname": "HeadUnit-0001", "port": "10930", "ip": "192.0.2.2",
                "channel": "10001",
                "packagename": "net.easyconn.example", "huid": "0123456789abcdef0123456789abcdef",
                "ec_name": "EC_MIRROR_0001",
            ])
        // SRV 端口也是 10930。
        let unit = EasyConnDiscovery.headUnit(txt: txt, servicePort: 10930)
        XCTAssertEqual(unit.name, "EC_MIRROR_0001")
        XCTAssertEqual(unit.huname, "HeadUnit-0001")
        XCTAssertEqual(unit.huid, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(unit.flavor, "1")
        XCTAssertEqual(unit.channel, "10001")
        XCTAssertEqual(unit.packageName, "net.easyconn.example")
        XCTAssertEqual(unit.invitePort, 10930)
        XCTAssertEqual(unit.ip, "192.0.2.2")
    }

    /// TXT 的 `ip` 只认点分十进制的 IPv4；别的写法当没有。
    func testHeadUnitIPAcceptsOnlyIPv4Literals() {
        func ip(_ text: String?) -> String? {
            EasyConnDiscovery.headUnit(txt: text.map { ["ip": $0] } ?? [:], servicePort: nil).ip
        }
        XCTAssertEqual(ip("10.0.0.5"), "10.0.0.5")
        XCTAssertEqual(ip("255.255.255.255"), "255.255.255.255")
        for bad in [
            "", "256.1.1.1", "1.2.3", "1.2.3.4.5", "/192.168.1.2", "car.local", "fe80::1", "1.2.3.x",
            "1..2.3",
        ] {
            XCTAssertNil(ip(bad), "「\(bad)」不该被当成地址")
        }
        XCTAssertNil(ip(nil))
    }

    func testHeadUnitPortFallbacks() {
        XCTAssertEqual(
            EasyConnDiscovery.headUnit(txt: [:], servicePort: 10931).invitePort, 10931,
            "无 TXT port 用服务端口")
        XCTAssertEqual(
            EasyConnDiscovery.headUnit(txt: [:], servicePort: nil).invitePort, 10930,
            "都没有用默认邀请端口")
        XCTAssertEqual(
            EasyConnDiscovery.headUnit(txt: ["port": "99999"], servicePort: nil).invitePort,
            10930, "非法 TXT port 忽略")
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<2000 {
            let n = Int.random(in: 0...64, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            do {
                _ = try EasyConnDiscovery.parseTXT(data)
            } catch is ProtocolError {
                // 预期
            } catch {
                return XCTFail("只应抛 ProtocolError，实际 \(error)")
            }
        }
    }
}
