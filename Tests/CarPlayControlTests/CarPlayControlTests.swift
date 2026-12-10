import BinaryPlist
import CastLinkCore
import Foundation
import RTSPMessage
import XCTest

@testable import CarPlayControl

final class CarPlayControlTests: XCTestCase {

    /// 一个 `{"a":1,"b":[2,3]}` 的二进制 plist（Python plistlib 生成，见 BinaryPlistTests）。
    private func bplistBody() -> Data {
        let hex =
            "62706c6973743030d201020304516151621001a2050610021003080d0f11131618000000000000010100000000000000070000000000000000000000000000001a"
        var data = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            data.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        return data
    }

    private func postCommand(body: Data, contentType: String = CarPlayControl.binaryPlistType)
        -> RTSPMessage.Request
    {
        var headers = RTSPHeaders()
        headers.set("CSeq", "7")
        headers.set("Content-Type", contentType)
        return RTSPMessage.Request(method: "POST", uri: "/command", headers: headers, body: body)
    }

    func testExtractCommandFromRequest() throws {
        let command = try CarPlayControl.command(from: postCommand(body: bplistBody()))
        XCTAssertEqual(command.uri, "/command")
        XCTAssertEqual(command.cseq, 7)
        XCTAssertEqual(
            command.body, .dict(["a": .integer(1), "b": .array([.integer(2), .integer(3)])]))
    }

    func testParseFromBytesRoundTrip() throws {
        let request = postCommand(body: bplistBody())
        let encoded = RTSPMessage.encode(request)
        let parsed = try XCTUnwrap(try CarPlayControl.parse(encoded))
        XCTAssertEqual(parsed.0.cseq, 7)
        XCTAssertEqual(parsed.1, encoded.count)
    }

    func testParseIncompleteReturnsNil() throws {
        XCTAssertNil(try CarPlayControl.parse(Data("POST /command RTSP/1.0\r\n".utf8)))
    }

    func testRejectsNonPost() {
        var headers = RTSPHeaders()
        headers.set("Content-Type", CarPlayControl.binaryPlistType)
        let getReq = RTSPMessage.Request(method: "GET", uri: "/command", headers: headers, body: bplistBody())
        XCTAssertThrowsError(try CarPlayControl.command(from: getReq))
    }

    func testRejectsWrongContentType() {
        XCTAssertThrowsError(
            try CarPlayControl.command(from: postCommand(body: bplistBody(), contentType: "text/plain")))
    }

    func testRejectsBadPlistBody() {
        XCTAssertThrowsError(
            try CarPlayControl.command(from: postCommand(body: Data([0x00, 0x01, 0x02]))))
    }

    func testOkResponse() throws {
        let response = CarPlayControl.okResponse(cseq: 7, bodyPlist: bplistBody())
        let parsed = try XCTUnwrap(try RTSPMessage.parseResponse(response))
        XCTAssertEqual(parsed.0.statusCode, 200)
        XCTAssertEqual(parsed.0.headers.cseq, 7)
        XCTAssertEqual(parsed.0.headers["Content-Type"], CarPlayControl.binaryPlistType)
        XCTAssertEqual(try BinaryPlist.parse(parsed.0.body), try BinaryPlist.parse(bplistBody()))
    }

    func testOkResponseEmptyBody() throws {
        let response = CarPlayControl.okResponse(cseq: nil, bodyPlist: Data())
        let parsed = try XCTUnwrap(try RTSPMessage.parseResponse(response))
        XCTAssertEqual(parsed.0.statusCode, 200)
        XCTAssertNil(parsed.0.headers["Content-Type"])
    }
}
