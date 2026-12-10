import CastLinkCore
import Foundation
import XCTest

@testable import RTSPMessage

final class RTSPMessageTests: XCTestCase {

    func testRequestRoundTrip() throws {
        var headers = RTSPHeaders()
        headers.set("CSeq", "3")
        headers.set("Content-Type", "application/x-apple-binary-plist")
        let request = RTSPMessage.Request(
            method: "SETUP", uri: "rtsp://10.0.0.1/stream", headers: headers,
            body: Data([0x01, 0x02, 0x03]))
        let encoded = RTSPMessage.encode(request)
        let parsed = try XCTUnwrap(try RTSPMessage.parseRequest(encoded))
        XCTAssertEqual(parsed.0.method, "SETUP")
        XCTAssertEqual(parsed.0.uri, "rtsp://10.0.0.1/stream")
        XCTAssertEqual(parsed.0.headers.cseq, 3)
        XCTAssertEqual(parsed.0.headers["content-type"], "application/x-apple-binary-plist")
        XCTAssertEqual(parsed.0.body, Data([0x01, 0x02, 0x03]))
        XCTAssertEqual(parsed.1, encoded.count)
    }

    func testResponseRoundTrip() throws {
        var headers = RTSPHeaders()
        headers.set("CSeq", "3")
        headers.set("Public", "OPTIONS, GET, POST, SETUP, RECORD, TEARDOWN")
        let response = RTSPMessage.Response(statusCode: 200, reason: "OK", headers: headers)
        let encoded = RTSPMessage.encode(response)
        let parsed = try XCTUnwrap(try RTSPMessage.parseResponse(encoded))
        XCTAssertEqual(parsed.0.statusCode, 200)
        XCTAssertEqual(parsed.0.reason, "OK")
        XCTAssertEqual(parsed.0.headers["public"], "OPTIONS, GET, POST, SETUP, RECORD, TEARDOWN")
        XCTAssertEqual(parsed.0.body, Data())
    }

    func testParseRealRequestBytes() throws {
        let raw = Data("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\n".utf8)
        let parsed = try XCTUnwrap(try RTSPMessage.parseRequest(raw))
        XCTAssertEqual(parsed.0.method, "OPTIONS")
        XCTAssertEqual(parsed.0.uri, "*")
        XCTAssertEqual(parsed.0.headers.cseq, 1)
    }

    func testIncompleteHeaderReturnsNil() throws {
        let partial = Data("SETUP rtsp://x RTSP/1.0\r\nCSeq: 2\r\n".utf8)  // 无结尾空行
        XCTAssertNil(try RTSPMessage.parseRequest(partial))
    }

    func testIncompleteBodyReturnsNil() throws {
        let raw = Data("RECORD rtsp://x RTSP/1.0\r\nContent-Length: 10\r\n\r\nabc".utf8)
        XCTAssertNil(try RTSPMessage.parseRequest(raw))  // 只有 3 字节正文，需 10
    }

    func testConsumedAllowsPipelining() throws {
        let first = Data("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\n".utf8)
        let second = Data("TEARDOWN rtsp://x RTSP/1.0\r\nCSeq: 2\r\n\r\n".utf8)
        let buffer = first + second
        let parsed = try XCTUnwrap(try RTSPMessage.parseRequest(buffer))
        XCTAssertEqual(parsed.1, first.count)
        let rest = buffer[(buffer.startIndex + parsed.1)...]
        let parsed2 = try XCTUnwrap(try RTSPMessage.parseRequest(Data(rest)))
        XCTAssertEqual(parsed2.0.method, "TEARDOWN")
        XCTAssertEqual(parsed2.0.headers.cseq, 2)
    }

    func testRejectsBadRequestLine() {
        XCTAssertThrowsError(try RTSPMessage.parseRequest(Data("SETUP RTSP/1.0\r\n\r\n".utf8)))
        XCTAssertThrowsError(try RTSPMessage.parseRequest(Data("GET /x\r\n\r\n".utf8)))
    }

    // MARK: - 起始行里的协议名

    func testRequestLinesWithEitherProtocolNameAreAccepted() throws {
        let rtsp = try XCTUnwrap(try RTSPMessage.parseRequest(Data("GET /info RTSP/1.0\r\n\r\n".utf8)))
        XCTAssertEqual(rtsp.0.version, "RTSP/1.0")
        let http = try XCTUnwrap(
            try RTSPMessage.parseRequest(Data("GET /info HTTP/1.1\r\nCSeq: 4\r\n\r\n".utf8)))
        XCTAssertEqual(http.0.version, "HTTP/1.1")
        XCTAssertEqual(http.0.method, "GET")
        XCTAssertEqual(http.0.uri, "/info")
        XCTAssertEqual(http.0.headers.cseq, 4)
    }

    func testOtherProtocolNamesAreStillRefused() {
        for name in ["HTTP/1.0", "HTTP/2", "RTSP/2.0", "http/1.1", "rtsp/1.0", "RTSP/1.0x", ""] {
            XCTAssertThrowsError(
                try RTSPMessage.parseRequest(Data("GET /info \(name)\r\n\r\n".utf8)), "协议名「\(name)」")
        }
    }

    func testARequestKeepsItsProtocolNameWhenEncoded() throws {
        let request = RTSPMessage.Request(method: "POST", uri: "/command", version: "HTTP/1.1")
        let encoded = RTSPMessage.encode(request)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "POST /command HTTP/1.1\r\n\r\n")
        XCTAssertEqual(try XCTUnwrap(try RTSPMessage.parseRequest(encoded)).0, request)
        // 不指定就是 RTSP/1.0。
        XCTAssertEqual(
            String(
                decoding: RTSPMessage.encode(RTSPMessage.Request(method: "OPTIONS", uri: "*")), as: UTF8.self),
            "OPTIONS * RTSP/1.0\r\n\r\n")
    }

    func testAResponseAnswersInTheProtocolNameOfItsRequest() throws {
        let http = try XCTUnwrap(try RTSPMessage.parseRequest(Data("GET /info HTTP/1.1\r\n\r\n".utf8))).0
        let rtsp = try XCTUnwrap(try RTSPMessage.parseRequest(Data("GET /info RTSP/1.0\r\n\r\n".utf8))).0
        let response = RTSPMessage.Response(statusCode: 200, reason: "OK")
        XCTAssertTrue(
            String(decoding: RTSPMessage.encode(response.replying(to: http)), as: UTF8.self)
                .hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(
            String(decoding: RTSPMessage.encode(response.replying(to: rtsp)), as: UTF8.self)
                .hasPrefix("RTSP/1.0 200 OK\r\n"))
        XCTAssertTrue(
            String(decoding: RTSPMessage.encode(response), as: UTF8.self).hasPrefix("RTSP/1.0 200 OK\r\n"),
            "不指定就是 RTSP/1.0")
    }

    func testStatusLinesWithEitherProtocolNameAreAccepted() throws {
        let http = try XCTUnwrap(
            try RTSPMessage.parseResponse(Data("HTTP/1.1 200 OK\r\nCSeq: 9\r\n\r\n".utf8)))
        XCTAssertEqual(http.0.statusCode, 200)
        XCTAssertEqual(http.0.version, "HTTP/1.1")
        XCTAssertEqual(http.0.headers.cseq, 9)
        let rtsp = try XCTUnwrap(try RTSPMessage.parseResponse(Data("RTSP/1.0 453 Busy\r\n\r\n".utf8)))
        XCTAssertEqual(rtsp.0.version, "RTSP/1.0")
        XCTAssertThrowsError(try RTSPMessage.parseResponse(Data("HTTP/1.0 200 OK\r\n\r\n".utf8)))
    }

    // MARK: - 应答的长度头

    func testAResponseWithoutABodyStillStatesItsLength() {
        var headers = RTSPHeaders()
        headers.set("CSeq", "5")
        let encoded = RTSPMessage.encode(
            RTSPMessage.Response(statusCode: 200, reason: "OK", headers: headers))
        XCTAssertEqual(
            String(decoding: encoded, as: UTF8.self),
            "RTSP/1.0 200 OK\r\nCSeq: 5\r\nContent-Length: 0\r\n\r\n")
        let refused = RTSPMessage.encode(
            RTSPMessage.Response(statusCode: 501, reason: "Not Implemented", headers: headers))
        XCTAssertEqual(
            String(decoding: refused, as: UTF8.self),
            "RTSP/1.0 501 Not Implemented\r\nCSeq: 5\r\nContent-Length: 0\r\n\r\n")
    }

    func testAResponseDoesNotRepeatALengthHeaderItWasGiven() throws {
        var headers = RTSPHeaders()
        headers.set("Content-Length", "0")
        headers.set("CSeq", "5")
        let text = String(
            decoding: RTSPMessage.encode(
                RTSPMessage.Response(statusCode: 200, reason: "OK", headers: headers)),
            as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "Content-Length").count - 1, 1)
        // 给错了长度也按正文的实际长度写。
        headers.set("Content-Length", "99")
        let fixed = try XCTUnwrap(
            try RTSPMessage.parseResponse(
                RTSPMessage.encode(
                    RTSPMessage.Response(statusCode: 200, reason: "OK", headers: headers, body: Data([1, 2])))
            ))
        XCTAssertEqual(fixed.0.headers.contentLength, 2)
        XCTAssertEqual(fixed.0.body, Data([1, 2]))
    }

    /// 调用方排好了头部的次序（接收端的应答照参考实现的次序排）：长度头留在给它的位置上，按正文的实际长度写，
    /// 多出来的同名头去掉。
    func testTheLengthHeaderKeepsItsPlaceAndIsWrittenOnce() {
        var headers = RTSPHeaders()
        headers.add("Server", "x")
        headers.add("Content-Length", "99")
        headers.add("Content-Type", "application/octet-stream")
        headers.add("content-length", "7")
        headers.add("CSeq", "5")
        let encoded = RTSPMessage.encode(
            RTSPMessage.Response(statusCode: 200, reason: "OK", headers: headers, body: Data([1, 2])))
        XCTAssertEqual(
            String(decoding: encoded.dropLast(2), as: UTF8.self),
            "RTSP/1.0 200 OK\r\nServer: x\r\nContent-Length: 2\r\n"
                + "Content-Type: application/octet-stream\r\nCSeq: 5\r\n\r\n")
        XCTAssertEqual(Data(encoded.suffix(2)), Data([1, 2]))
    }

    func testARequestWithoutABodyCarriesNoLengthHeader() {
        var headers = RTSPHeaders()
        headers.set("CSeq", "1")
        let encoded = RTSPMessage.encode(
            RTSPMessage.Request(method: "RECORD", uri: "rtsp://x", headers: headers))
        XCTAssertEqual(
            String(decoding: encoded, as: UTF8.self), "RECORD rtsp://x RTSP/1.0\r\nCSeq: 1\r\n\r\n")
    }

    // MARK: - 报错里不带对端的原文

    func testErrorsDoNotQuoteWhatThePeerSent() {
        let marker = "s3cr3t-m4rk3r"
        let inputs = [
            "GET /\(marker) BOGUS/\(marker)\r\n\r\n",
            "OPTIONS * RTSP/1.0\r\nNoColon\(marker)\r\n\r\n",
            "\(marker)\r\n\r\n",
        ]
        for input in inputs {
            XCTAssertThrowsError(try RTSPMessage.parseRequest(Data(input.utf8))) { error in
                XCTAssertFalse("\(error)".contains(marker), "请求的报错带了原文：\(error)")
            }
        }
        for input in ["BOGUS/\(marker) 200 OK\r\n\r\n", "RTSP/1.0 \(marker) OK\r\n\r\n"] {
            XCTAssertThrowsError(try RTSPMessage.parseResponse(Data(input.utf8))) { error in
                XCTAssertFalse("\(error)".contains(marker), "应答的报错带了原文：\(error)")
            }
        }
    }

    func testRejectsBadStatusLine() {
        XCTAssertThrowsError(try RTSPMessage.parseResponse(Data("RTSP/1.0\r\n\r\n".utf8)))
        XCTAssertThrowsError(try RTSPMessage.parseResponse(Data("RTSP/1.0 NaN OK\r\n\r\n".utf8)))
    }

    func testRejectsBadHeaderLine() {
        XCTAssertThrowsError(
            try RTSPMessage.parseRequest(Data("OPTIONS * RTSP/1.0\r\nBadHeader\r\n\r\n".utf8)))
    }

    /// 头部的一行里单独出现回车或者换行的不收。头部的值会被原样带回应答（`CSeq`）：留着它，对面就能往我们的
    /// 应答里塞进一行自己写的头。行与行之间只认连着的回车换行。
    func testALoneCarriageReturnOrLineFeedInsideTheHeadIsRefused() {
        let heads = [
            "OPTIONS * RTSP/1.0\r\nCSeq: 1\nInjected: yes\r\n\r\n",
            "OPTIONS * RTSP/1.0\r\nCSeq: 1\rInjected: yes\r\n\r\n",
            "OPTIONS * RTSP/1.0\r\nCSeq: 1\r\r\nOther: x\r\n\r\n",
            "OPTIONS * RTSP/1.0\r\nCSeq: 1\n\r\nOther: x\r\n\r\n",
            "OPTIONS * RTSP/1.0\nCSeq: 1\r\n\r\n",
            "OPTIONS\r * RTSP/1.0\r\nCSeq: 1\r\n\r\n",
            "OPTIONS * RTSP/1.0\r\nX-Other: a\nb\r\nCSeq: 1\r\n\r\n",
        ]
        for head in heads {
            XCTAssertThrowsError(try RTSPMessage.parseRequest(Data(head.utf8)), head.debugDescription) {
                XCTAssertEqual($0 as? ProtocolError, .malformed("RTSP 头部里有单独的回车或换行"))
            }
        }
        let statuses = [
            "RTSP/1.0 200 OK\r\nCSeq: 1\nInjected: yes\r\n\r\n", "RTSP/1.0 200 OK\rX\r\nCSeq: 1\r\n\r\n",
        ]
        for status in statuses {
            XCTAssertThrowsError(try RTSPMessage.parseResponse(Data(status.utf8)), status.debugDescription)
        }
    }

    /// 正文里的回车、换行不归这条管：正文是按长度取的字节。
    func testLoneLineBreaksInTheBodyAreJustBytes() throws {
        let body = Data("a\nb\rc\r\n\r\nd".utf8)
        var raw = Data("POST /command RTSP/1.0\r\nCSeq: 9\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        raw.append(body)
        let parsed = try XCTUnwrap(try RTSPMessage.parseRequest(raw))
        XCTAssertEqual(parsed.0.body, body)
        XCTAssertEqual(parsed.0.headers["CSeq"], "9")
        XCTAssertEqual(parsed.1, raw.count)
    }

    func testHeaderOverwriteAndLookup() {
        var h = RTSPHeaders([("A", "1"), ("b", "2")])
        XCTAssertEqual(h["a"], "1")
        h.set("A", "9")
        XCTAssertEqual(h["A"], "9")
        XCTAssertEqual(h.fields.count, 2)
    }

    func testResponseWithoutReason() throws {
        let parsed = try XCTUnwrap(try RTSPMessage.parseResponse(Data("RTSP/1.0 200\r\n\r\n".utf8)))
        XCTAssertEqual(parsed.0.statusCode, 200)
        XCTAssertEqual(parsed.0.reason, "")
    }

    func testResponseWithBodyRoundTrip() throws {
        let response = RTSPMessage.Response(
            statusCode: 200, reason: "OK", body: Data([0xDE, 0xAD]))
        let encoded = RTSPMessage.encode(response)
        let parsed = try XCTUnwrap(try RTSPMessage.parseResponse(encoded))
        XCTAssertEqual(parsed.0.headers.contentLength, 2)
        XCTAssertEqual(parsed.0.body, Data([0xDE, 0xAD]))
    }

    func testRejectsEmptyStartLine() {
        XCTAssertThrowsError(try RTSPMessage.parseRequest(Data("\r\n\r\n".utf8)))
    }

    func testRejectsEmptyHeaderName() {
        XCTAssertThrowsError(
            try RTSPMessage.parseRequest(Data("OPTIONS * RTSP/1.0\r\n: value\r\n\r\n".utf8)))
    }

    func testRejectsNonUTF8Header() {
        var raw = Data("OPTIONS * RTSP/1.0\r\nX".utf8)
        raw.append(0xFF)  // 非法 UTF-8 续字节
        raw.append(contentsOf: Data("\r\n\r\n".utf8))
        XCTAssertThrowsError(try RTSPMessage.parseRequest(raw))
    }

    func testRejectsOversizeContentLength() {
        let raw = Data("RECORD rtsp://x RTSP/1.0\r\nContent-Length: 99999999\r\n\r\n".utf8)
        XCTAssertThrowsError(try RTSPMessage.parseRequest(raw))
    }

    func testOversizeHeaderWithoutTerminator() {
        let huge = Data(repeating: UInt8(ascii: "A"), count: 70_000)  // 无 \r\n\r\n 且超 64KB 上限
        XCTAssertThrowsError(try RTSPMessage.parseRequest(huge))
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        let alphabet = Array("ABCDEFG :/\r\n0123456789".utf8)
        for _ in 0..<3000 {
            let n = Int.random(in: 0...80, using: &rng)
            let data = Data((0..<n).map { _ in alphabet.randomElement(using: &rng)! })
            _ = try? RTSPMessage.parseRequest(data)
            _ = try? RTSPMessage.parseResponse(data)
        }
    }
}
