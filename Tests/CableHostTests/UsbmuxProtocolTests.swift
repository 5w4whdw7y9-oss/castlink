import Foundation
import XCTest

@testable import CableHost

final class UsbmuxProtocolTests: XCTestCase {
    private func fields(of frame: Data) throws -> (header: [UInt32], body: [String: Any]) {
        XCTAssertGreaterThanOrEqual(frame.count, 16)
        let bytes = [UInt8](frame)
        let header = (0..<4).map { index in
            UInt32(bytes[index * 4]) | UInt32(bytes[index * 4 + 1]) << 8 | UInt32(bytes[index * 4 + 2]) << 16
                | UInt32(bytes[index * 4 + 3]) << 24
        }
        let body = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(bytes[16...]), options: [], format: nil)
                as? [String: Any])
        return (header, body)
    }

    private func integer(_ value: Any?) -> Int? { (value as? Int) ?? (value as? NSNumber)?.intValue }

    func testListDevicesRequestOnTheWire() throws {
        let frame = try Usbmux.encode(.listDevices, tag: 0x0102_0304)
        let (header, body) = try fields(of: frame)
        XCTAssertEqual(header, [UInt32(frame.count), 1, 8, 0x0102_0304], "头：总长度、版本 1、类型 8、标签，都是小端")
        XCTAssertEqual([UInt8](frame[12..<16]), [0x04, 0x03, 0x02, 0x01])
        XCTAssertEqual(body["MessageType"] as? String, "ListDevices")
        XCTAssertNotNil(body["ProgName"] as? String)
        XCTAssertTrue(
            String(decoding: frame.dropFirst(16).prefix(5), as: UTF8.self) == "<?xml", "内容是 XML 属性列表")
    }

    func testConnectRequestCarriesThePortInNetworkByteOrder() throws {
        // 「网络字节序的 16 位数按本机整数写」：10922 = 0x2AAA → 0xAA2A = 43562。
        for (port, onTheWire) in [
            (UInt16(10922), 43562), (10711, 55081), (10710, 54825), (80, 20480), (62078, 32498),
        ] {
            let (_, body) = try fields(of: Usbmux.encode(.connect(deviceID: 7, port: port), tag: 1))
            XCTAssertEqual(body["MessageType"] as? String, "Connect")
            XCTAssertEqual(integer(body["DeviceID"]), 7)
            XCTAssertEqual(integer(body["PortNumber"]), onTheWire, "端口 \(port)")
        }
    }

    func testDecodesADeviceListAsTheServiceSendsIt() throws {
        let cable = Usbmux.Device(
            id: 3, serialNumber: "00008030-001C2D3E4F5A002E", connectionType: "USB", productID: 4776)
        let network = Usbmux.Device(
            id: 4, serialNumber: "00008030-001C2D3E4F5A002E", connectionType: "Network", productID: 4776)
        let reply = try Usbmux.decodeReply(Data(FakeMuxService.deviceList([cable, network]).utf8))
        XCTAssertEqual(reply, .devices([cable, network]))
        XCTAssertEqual(try Usbmux.decodeReply(Data(FakeMuxService.deviceList([]).utf8)), .devices([]))
    }

    func testDecodesResults() throws {
        XCTAssertEqual(try Usbmux.decodeReply(Data(FakeMuxService.result(0).utf8)), .result(0))
        XCTAssertEqual(try Usbmux.decodeReply(Data(FakeMuxService.result(3).utf8)), .result(3))
        let meanings = [0, 1, 2, 3, 6, 99].map(Usbmux.meaning(ofResult:))
        XCTAssertEqual(Set(meanings).count, meanings.count, "每个结果码的说法各不相同")
        XCTAssertTrue(Usbmux.meaning(ofResult: 3).contains("监听"))
        XCTAssertTrue(Usbmux.meaning(ofResult: 2).contains("设备"))
    }

    func testRepliesThatAreNotWhatTheServiceSends() {
        XCTAssertThrowsError(try Usbmux.decodeReply(Data("这不是属性列表".utf8))) {
            XCTAssertEqual($0 as? Usbmux.ProtocolError, .notAPropertyList)
        }
        XCTAssertThrowsError(try Usbmux.decodeReply(Data())) {
            XCTAssertEqual($0 as? Usbmux.ProtocolError, .notAPropertyList)
        }
        let attached = FakeMuxService.result(0).replacingOccurrences(of: "Result", with: "Attached")
        XCTAssertThrowsError(try Usbmux.decodeReply(Data(attached.utf8))) {
            XCTAssertEqual($0 as? Usbmux.ProtocolError, .unexpectedReply("Attached"))
        }
        let numberless = FakeMuxService.result(0).replacingOccurrences(
            of: "<integer>0</integer>", with: "<string>零</string>")
        XCTAssertThrowsError(try Usbmux.decodeReply(Data(numberless.utf8)))
    }

    func testFrameDecoderAcceptsAnyChunking() throws {
        let first = FakeMuxService.frame(tag: 11, body: FakeMuxService.result(0))
        let second = FakeMuxService.frame(tag: 12, body: FakeMuxService.deviceList([FakeMuxService.phone]))
        let tail = Data([0xde, 0xad, 0xbe])
        let stream = first + second + tail
        for chunk in [1, 2, 7, 15, 16, 17, 100, stream.count] {
            var decoder = Usbmux.FrameDecoder()
            var frames: [Usbmux.Frame] = []
            var offset = 0
            while offset < stream.count {
                decoder.append(stream.subdata(in: offset..<min(offset + chunk, stream.count)))
                offset += chunk
                while frames.count < 2, let frame = try decoder.next() { frames.append(frame) }
            }
            XCTAssertEqual(frames.map(\.tag), [11, 12], "每次 \(chunk) 字节")
            XCTAssertEqual(
                try frames.map { try Usbmux.decodeReply($0.body) },
                [.result(0), .devices([FakeMuxService.phone])])
            XCTAssertEqual(decoder.leftover, tail, "两条消息之后多出来的字节原样留着（每次 \(chunk) 字节）")
        }
    }

    func testFrameDecoderWaitsForAWholeFrame() throws {
        let frame = FakeMuxService.frame(tag: 5, body: FakeMuxService.result(0))
        var decoder = Usbmux.FrameDecoder()
        decoder.append(frame.dropLast())
        XCTAssertNil(try decoder.next())
        decoder.append(frame.suffix(1))
        XCTAssertEqual(try decoder.next()?.tag, 5)
        XCTAssertNil(try decoder.next())
        XCTAssertTrue(decoder.leftover.isEmpty)
    }

    func testFrameDecoderRejectsHeadersThatBreakTheRules() {
        func header(_ length: UInt32, _ version: UInt32, _ type: UInt32) -> Data {
            var out = Data()
            for value in [length, version, type, 9] {
                withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
            }
            return out
        }
        let cases: [(Data, Usbmux.ProtocolError)] = [
            (header(15, 1, 8), .frameTooShort(15)),
            (header(0, 1, 8), .frameTooShort(0)),
            (
                header(UInt32(Usbmux.maximumFrameLength) + 1, 1, 8),
                .frameTooLarge(Usbmux.maximumFrameLength + 1)
            ),
            (header(0xffff_ffff, 1, 8), .frameTooLarge(0xffff_ffff)),
            (header(40, 0, 8), .unsupportedVersion(0)),
            (header(40, 1, 3), .unsupportedMessageType(3)),
        ]
        for (bytes, expected) in cases {
            var decoder = Usbmux.FrameDecoder()
            decoder.append(bytes)
            XCTAssertThrowsError(try decoder.next(), "\(expected)：只有头的时候就该拒绝，不等内容") {
                XCTAssertEqual($0 as? Usbmux.ProtocolError, expected)
            }
        }
        var empty = Usbmux.FrameDecoder()
        empty.append(header(16, 1, 8))
        XCTAssertEqual(try? empty.next()?.body, Data(), "只有头、没有内容的一条消息是合规矩的")
    }
}
