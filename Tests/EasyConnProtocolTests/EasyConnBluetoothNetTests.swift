import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连「蓝牙建网」的几条报文：手机发的三条怎么写，车机的回答怎么读。车机的回答在实车上没见过，所以读得
/// 从宽：多字段、少字段、数字写成字符串、没见过的状态，都不崩，读到多少算多少。
final class EasyConnBluetoothNetTests: XCTestCase {
    private typealias Link = EasyConnBluetooth

    private func frame(_ command: UInt8, _ json: String) -> Link.Frame {
        Link.Frame(command: command, payload: Data(json.utf8))
    }

    private func fields(_ message: Link.Message) -> [String] {
        message.fields.map { "\($0.name):\($0.bytes)" }
    }

    // MARK: - 手机发的

    /// `0x30`：手机的种类和一个标识，两项，别的不带。
    func testClientInfoCarriesThePhoneTypeAndAnIdentifier() throws {
        let hello = try XCTUnwrap(
            Link.clientInfo(phoneType: 0, phoneID: "2F1C9A6E-0000-4000-8000-1234567890AB"))
        XCTAssertEqual(hello.command, 0x30)
        XCTAssertEqual(
            String(decoding: hello.payload, as: UTF8.self),
            #"{"phoneID":"2F1C9A6E-0000-4000-8000-1234567890AB","phoneType":0}"#)
        // 标识长到一帧放不下：编不了。
        XCTAssertNil(Link.clientInfo(phoneType: 0, phoneID: String(repeating: "x", count: 240)))
    }

    /// `0x50`：建网请求，内容是空的。
    func testTheBuildNetRequestHasNoPayload() {
        XCTAssertEqual(Link.requestBuildNet, Link.Frame(command: 0x50, payload: Data()))
    }

    /// `0x52`：手机热点的名称、密码、加密方式，地址和 MAC 给了才写。斜杠、引号照 JSON 的规矩转义，不多转。
    func testThePhoneAccessPointMessage() throws {
        let full = try XCTUnwrap(
            Link.phoneAccessPoint(
                Link.PhoneAccessPoint(
                    ssid: "My \"iPhone\"/2", password: "p@ss/word", auth: "WPA2", mac: "02:00:00:00:00:01",
                    ip: "172.20.10.1")))
        XCTAssertEqual(full.command, 0x52)
        XCTAssertEqual(
            String(decoding: full.payload, as: UTF8.self),
            #"{"auth":"WPA2","ip":"172.20.10.1","mac":"02:00:00:00:00:01","pwd":"p@ss/word","ssid":"My \"iPhone\"/2"}"#
        )
        let bare = try XCTUnwrap(
            Link.phoneAccessPoint(Link.PhoneAccessPoint(ssid: "热点", password: "12345678", auth: "WPA2")))
        XCTAssertEqual(
            String(decoding: bare.payload, as: UTF8.self), #"{"auth":"WPA2","pwd":"12345678","ssid":"热点"}"#)
    }

    // MARK: - 车机的回答：0x30

    /// 车机的编号、能力位、蓝牙那一层的版本号；能力位里 `0x02` 是建网。`pwd` 那一项只在字段表里留长度。
    func testTheCarsAnswerToClientInfo() {
        let message = Link.read(frame(0x30, #"{"uuid":"HU-77","supportFunction":3,"pwd":"1234","blesdk":2}"#))
        XCTAssertEqual(
            message.content, .carInfo(Link.CarInfo(identifier: "HU-77", supportFunction: 3, sdk: 2)))
        XCTAssertFalse(message.unreadable)
        XCTAssertEqual(fields(message), ["blesdk:1", "pwd:4", "supportFunction:1", "uuid:5"])
        guard case .carInfo(let info) = message.content else { return XCTFail("不是 0x30 的回答") }
        XCTAssertTrue(info.supportsBuildNet)
    }

    /// 能力位里没有 `0x02`、没有这一项、读不出数：都当作不支持建网。
    func testOnlyAnExplicitBuildNetBitCountsAsSupport() {
        func supports(_ json: String) -> Bool? {
            guard case .carInfo(let info) = Link.read(frame(0x30, json)).content else { return nil }
            return info.supportsBuildNet
        }
        XCTAssertEqual(supports(#"{"supportFunction":2}"#), true)
        XCTAssertEqual(supports(#"{"supportFunction":"2"}"#), true, "数字写成字符串也认")
        XCTAssertEqual(supports(#"{"supportFunction":2.0}"#), true)
        XCTAssertEqual(supports(#"{"supportFunction":1}"#), false, "只有导航小图标那一位")
        XCTAssertEqual(supports(#"{"supportFunction":0}"#), false)
        XCTAssertEqual(supports(#"{"uuid":"x"}"#), false, "没有这一项")
        XCTAssertEqual(supports(#"{"supportFunction":true}"#), false, "布尔值不当成数")
        XCTAssertEqual(supports(#"{"supportFunction":"yes"}"#), false)
        XCTAssertEqual(supports(#"{"supportFunction":2.5}"#), false)
        XCTAssertEqual(supports(#"{"supportFunction":null}"#), false)
        XCTAssertEqual(supports(#"{"supportFunction":[2]}"#), false)
    }

    // MARK: - 车机的回答：0x50

    /// 五种认得的状态；没见过的数留着原数；没有这一项两样都是 nil。
    func testTheBuildNetStatuses() {
        func status(_ json: String) -> (Link.BuildNet.Status?, Int?)? {
            guard case .buildNet(let reply) = Link.read(frame(0x50, json)).content else { return nil }
            return (reply.status, reply.rawStatus)
        }
        XCTAssertEqual(status(#"{"status":0}"#)?.0, .succeeded)
        XCTAssertEqual(status(#"{"status":1}"#)?.0, .needsPhoneToJoin)
        XCTAssertEqual(status(#"{"status":2}"#)?.0, .usesPhoneAccessPoint)
        XCTAssertEqual(status(#"{"status":-1}"#)?.0, .authPending)
        XCTAssertEqual(status(#"{"status":-2}"#)?.0, .authFailed)
        XCTAssertEqual(status(#"{"status":"-2"}"#)?.0, .authFailed)
        XCTAssertEqual(status(#"{"status":" 1 "}"#)?.0, .needsPhoneToJoin)
        let unknown = status(#"{"status":7}"#)
        XCTAssertNil(unknown?.0)
        XCTAssertEqual(unknown?.1, 7)
        let missing = status(#"{"phoneApFrequency":5745}"#)
        XCTAssertNil(missing?.0)
        XCTAssertNil(missing?.1)
        // 布尔值不当成数：`false` 要是读成 0，就成了「建好了」；`true` 读成 1 就成了「要手机去连」。
        for json in [#"{"status":false}"#, #"{"status":true}"#] {
            let boolean = status(json)
            XCTAssertNotNil(boolean, json)
            XCTAssertNil(boolean?.0, json)
            XCTAssertNil(boolean?.1, json)
        }
    }

    /// 回答里带了车机的热点就读出来：嵌套的对象、或者写成字符串的一段 JSON 都认；字段表里密码只有长度。
    func testTheCarsHotspotIsReadWhenTheAnswerCarriesIt() {
        let nested = Link.read(
            frame(
                0x50,
                #"{"status":1,"carNetDeviceInfo":{"ssid":"Car-AP","pwd":"secret-99","auth":"WPA2","mac":"aa:bb","name":"HeadUnit","mode":1}}"#
            ))
        let expected = Link.CarNetwork(
            ssid: "Car-AP", password: "secret-99", auth: "WPA2", mac: "aa:bb", name: "HeadUnit", mode: 1)
        XCTAssertEqual(
            nested.content,
            .buildNet(
                Link.BuildNet(
                    status: .needsPhoneToJoin, rawStatus: 1, phoneApFrequency: nil, network: expected)))
        XCTAssertEqual(
            fields(nested),
            [
                "carNetDeviceInfo.auth:4", "carNetDeviceInfo.mac:5", "carNetDeviceInfo.mode:1",
                "carNetDeviceInfo.name:8", "carNetDeviceInfo.pwd:9", "carNetDeviceInfo.ssid:6", "status:1",
            ])

        let asString = Link.read(
            frame(
                0x50,
                #"{"status":"1","carNetDeviceInfo":"{\"ssid\":\"Car-AP\",\"pwd\":\"secret-99\",\"mode\":\"2\"}"}"#
            ))
        guard case .buildNet(let reply) = asString.content else { return XCTFail("不是 0x50 的回答") }
        XCTAssertEqual(reply.network, Link.CarNetwork(ssid: "Car-AP", password: "secret-99", mode: 2))

        // 用手机的热点：带着频率，没有热点。
        let phone = Link.read(frame(0x50, #"{"status":2,"phoneApFrequency":5745}"#))
        XCTAssertEqual(
            phone.content,
            .buildNet(
                Link.BuildNet(
                    status: .usesPhoneAccessPoint, rawStatus: 2, phoneApFrequency: 5745, network: nil)))
    }

    /// 热点打印出来不带密码，只有长度：这个值会进断言失败的消息和调试输出。
    func testPrintingTheCarsHotspotNeverShowsThePassword() {
        let network = Link.CarNetwork(ssid: "Car-AP", password: "secret-99", auth: "WPA2", mode: 1)
        for text in ["\(network)", String(describing: network), String(reflecting: network)] {
            XCTAssertFalse(text.contains("secret-99"), text)
            XCTAssertTrue(text.contains("Car-AP"), text)
            XCTAssertTrue(text.contains("9 字节"), text)
        }
        let reply = Link.BuildNet(
            status: .needsPhoneToJoin, rawStatus: 1, phoneApFrequency: nil, network: network)
        XCTAssertFalse(String(reflecting: Link.Content.buildNet(reply)).contains("secret-99"))
    }

    // MARK: - 车机推来的地址：0x53

    /// 一个或几个地址；是 IPv4 的给得出邀请端点。`data` 写成单个对象、缺项、不是地址的都不崩。
    func testTheCarsAddresses() {
        let message = Link.read(
            frame(0x53, #"{"cnt":1,"data":[{"name":"wlan0","ip":"192.168.43.1","mask":"255.255.255.0"}]}"#))
        guard case .carAddresses(let addresses) = message.content else { return XCTFail("不是 0x53") }
        XCTAssertEqual(addresses, [Link.CarAddress(name: "wlan0", ip: "192.168.43.1", mask: "255.255.255.0")])
        XCTAssertEqual(addresses.first?.inviteEndpoint, "192.168.43.1:10930")
        XCTAssertEqual(fields(message), ["cnt:1", "data[0].ip:12", "data[0].mask:13", "data[0].name:5"])

        func endpoints(_ json: String) -> [String?]? {
            guard case .carAddresses(let addresses) = Link.read(frame(0x53, json)).content else { return nil }
            return addresses.map(\.inviteEndpoint)
        }
        XCTAssertEqual(endpoints(#"{"data":{"ip":"10.0.0.7"}}"#), ["10.0.0.7:10930"], "单个对象")
        XCTAssertEqual(
            endpoints(#"{"data":[{"ip":"10.0.0.7"},{"ip":"fe80::1"},{"name":"p2p0"},7]}"#),
            ["10.0.0.7:10930", nil, nil])
        XCTAssertEqual(
            endpoints(#"{"data":[{"ip":"300.1.1.1"},{"ip":"1.2.3"},{"ip":"1.2.3.4.5"},{"ip":""}]}"#),
            [nil, nil, nil, nil])
        XCTAssertEqual(endpoints(#"{"cnt":0}"#), [])
        XCTAssertEqual(endpoints(#"{"data":"nope"}"#), [])
    }

    // MARK: - 读不懂的、没见过的

    /// 内容不是一个 JSON 对象算读不懂；空内容不算（有的命令本来就是空的）；别的命令号照样给出字段表。
    func testWhatCountsAsUnreadable() {
        for json in ["[1,2]", "\"text\"", "12", "{", "not json", #"{"a":}"#] {
            let message = Link.read(frame(0x50, json))
            XCTAssertTrue(message.unreadable, json)
            XCTAssertEqual(message.content, .other, json)
            XCTAssertEqual(message.fields, [], json)
        }
        let binary = Link.read(Link.Frame(command: 0x30, payload: Data([0xFF, 0xFE, 0x00, 0x24])))
        XCTAssertTrue(binary.unreadable)

        let empty = Link.read(Link.Frame(command: 0x51))
        XCTAssertFalse(empty.unreadable)
        XCTAssertEqual(empty.content, .other)

        let other = Link.read(
            frame(
                0x31, #"{"carType":"x","deep":{"a":{"b":{"c":{"d":{"e":1}}}}},"list":[1,2,3,4,5,6,7,8,9,10]}"#
            ))
        XCTAssertFalse(other.unreadable)
        XCTAssertEqual(other.content, .other)
        XCTAssertEqual(
            fields(other),
            [
                "carType:1", "deep.a.b.c:0", "list[0]:1", "list[1]:1", "list[2]:1", "list[3]:1", "list[4]:1",
                "list[5]:1", "list[6]:1", "list[7]:1",
            ], "嵌套最多 4 层、数组只看头 8 项")
    }

    /// 回答里多带了没见过的字段、类型不对的字段：认得的照读，不崩。
    func testExtraAndOddlyTypedFieldsAreTolerated() {
        let message = Link.read(
            frame(
                0x30,
                #"{"uuid":12345,"supportFunction":"3","blesdk":null,"future":{"x":[true,false]},"pwd":{"odd":1}}"#
            ))
        XCTAssertEqual(
            message.content, .carInfo(Link.CarInfo(identifier: "12345", supportFunction: 3, sdk: nil)))
        let reply = Link.read(frame(0x50, #"{"status":1,"carNetDeviceInfo":["not","an","object"],"more":1}"#))
        XCTAssertEqual(
            reply.content,
            .buildNet(
                Link.BuildNet(status: .needsPhoneToJoin, rawStatus: 1, phoneApFrequency: nil, network: nil)))
    }

    /// 随便什么内容都不崩。
    func testRandomPayloadsNeverCrash() {
        var generator = SeededGenerator()
        let pieces = [
            "{", "}", "[", "]", "\"", ":", ",", "status", "carNetDeviceInfo", "data", "ip", "1", "-2", "1e99",
            "null", "true", "\\", "\u{0}", "ssid", "pwd", " ", "supportFunction", "9999999999999999999999",
        ]
        for _ in 0..<3000 {
            let text = (0..<Int.random(in: 0...24, using: &generator)).map { _ in
                pieces[Int.random(in: 0..<pieces.count, using: &generator)]
            }.joined()
            for command: UInt8 in [0x30, 0x50, 0x53, 0x99] {
                _ = Link.read(Link.Frame(command: command, payload: Data(text.utf8)))
            }
        }
        for _ in 0..<2000 {
            let bytes = (0..<Int.random(in: 0...251, using: &generator)).map { _ in
                UInt8.random(in: 0...255, using: &generator)
            }
            _ = Link.read(
                Link.Frame(command: UInt8.random(in: 0...255, using: &generator), payload: Data(bytes)))
        }
    }
}
