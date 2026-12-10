import Foundation
import XCTest

@testable import WebSocketCodec

/// 握手 + HTTP 请求头解析。
final class WebSocketHandshakeTests: XCTestCase {
    /// Chrome 发的 WebSocket 升级请求的典型形态（字段顺序/取值照浏览器惯例；真 Chrome 的实际请求由
    /// `Tools/browser-e2e` 的端到端脚本覆盖）。
    private let chromeUpgrade = [
        "GET /stream HTTP/1.1",
        "Host: 192.168.1.23:8080",
        "Connection: Upgrade",
        "Pragma: no-cache",
        "Cache-Control: no-cache",
        "User-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/154.0.0.0 Safari/537.36",
        "Upgrade: websocket",
        "Origin: http://192.168.1.23:8080",
        "Sec-WebSocket-Version: 13",
        "Accept-Encoding: gzip, deflate",
        "Accept-Language: zh-CN,zh;q=0.9",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
        "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits",
        "", "",
    ].joined(separator: "\r\n")

    private func head(_ text: String) throws -> HTTPRequestHead {
        try XCTUnwrap(try HTTPRequestHead.parse(Data(text.utf8))).head
    }

    // MARK: - RFC 6455 §1.3 握手向量

    func testRFCAcceptValue() {
        XCTAssertEqual(
            WebSocketHandshake.acceptValue(forKey: "dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        )
    }

    func testAcceptResponseBytes() {
        let response = String(
            decoding: WebSocketHandshake.acceptResponse(forKey: "dGhlIHNhbXBsZSBub25jZQ=="), as: UTF8.self)
        XCTAssertEqual(
            response,
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n")
        XCTAssertFalse(response.contains("Sec-WebSocket-Extensions"), "不协商 permessage-deflate")
    }

    // MARK: - 升级请求校验

    func testAcceptsBrowserUpgrade() throws {
        let request = try head(chromeUpgrade)
        XCTAssertEqual(request.path, "/stream")
        XCTAssertEqual(request.header("origin"), "http://192.168.1.23:8080")
        XCTAssertEqual(try WebSocketHandshake.validateUpgrade(request).get(), "dGhlIHNhbXBsZSBub25jZQ==")
    }

    func testAcceptsFirefoxStyleConnectionHeader() throws {
        // Firefox 发 `Connection: keep-alive, Upgrade`：要按逗号分隔的记号匹配，不能整串比较。
        let request = try head(
            chromeUpgrade.replacingOccurrences(
                of: "Connection: Upgrade", with: "Connection: keep-alive, Upgrade"))
        XCTAssertNoThrow(try WebSocketHandshake.validateUpgrade(request).get())
    }

    func testHeaderNamesAndTokensAreCaseInsensitive() throws {
        let text = chromeUpgrade.replacingOccurrences(of: "Upgrade: websocket", with: "upgrade: WebSocket")
            .replacingOccurrences(of: "Connection: Upgrade", with: "CONNECTION: upgrade")
        XCTAssertNoThrow(try WebSocketHandshake.validateUpgrade(try head(text)).get())
    }

    private func rejection(_ text: String) throws -> WebSocketHandshake.Rejection? {
        if case .failure(let rejection) = WebSocketHandshake.validateUpgrade(try head(text)) {
            return rejection
        }
        return nil
    }

    func testRejections() throws {
        XCTAssertEqual(try rejection("GET /stream HTTP/1.1\r\nHost: a\r\n\r\n"), .notAnUpgrade, "普通 GET")
        XCTAssertEqual(
            try rejection(chromeUpgrade.replacingOccurrences(of: "GET /stream", with: "POST /stream")),
            .methodNotAllowed)
        XCTAssertEqual(
            try rejection(chromeUpgrade.replacingOccurrences(of: "Version: 13", with: "Version: 8")),
            .unsupportedVersion)
        XCTAssertEqual(
            try rejection(chromeUpgrade.replacingOccurrences(of: "Sec-WebSocket-Version: 13\r\n", with: "")),
            .unsupportedVersion)
        XCTAssertEqual(
            try rejection(
                chromeUpgrade.replacingOccurrences(of: "dGhlIHNhbXBsZSBub25jZQ==", with: "c2hvcnQ=")),
            .badKey,
            "key 解码后必须正好 16 字节")
        XCTAssertEqual(
            try rejection(
                chromeUpgrade.replacingOccurrences(of: "dGhlIHNhbXBsZSBub25jZQ==", with: "不是base64")), .badKey
        )
        XCTAssertEqual(
            try rejection(
                chromeUpgrade.replacingOccurrences(
                    of: "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n", with: "")),
            .badKey)
    }

    // MARK: - 客户端侧（仿真浏览器用）

    func testClientRequestIsAcceptedByServerSide() throws {
        let key = "AQIDBAUGBwgJCgsMDQ4PEA=="  // 1...16 的 base64
        let requestBytes = WebSocketHandshake.upgradeRequest(
            host: "phone:8080", path: "/stream", key: key, origin: "http://phone:8080")
        let request = try XCTUnwrap(try HTTPRequestHead.parse(requestBytes)).head
        XCTAssertEqual(try WebSocketHandshake.validateUpgrade(request).get(), key)
        XCTAssertEqual(request.header("Host"), "phone:8080")

        let response = WebSocketHandshake.acceptResponse(forKey: key) + Data([0x81, 0x00])  // 响应后紧跟一帧
        XCTAssertEqual(
            try WebSocketHandshake.validateResponse(response, key: key), response.count - 2, "只吃掉响应头")
        XCTAssertNil(try WebSocketHandshake.validateResponse(response.prefix(20), key: key), "没收全")
        XCTAssertThrowsError(
            try WebSocketHandshake.validateResponse(response, key: "dGhlIHNhbXBsZSBub25jZQ=="), "accept 对不上")
        XCTAssertThrowsError(
            try WebSocketHandshake.validateResponse(Data("HTTP/1.1 403 Forbidden\r\n\r\n".utf8), key: key),
            "被拒")
    }

    /// 握手被拒时的错误只带状态码：对面发来的那一行原文不带（错误会被记进诊断）。
    func testARefusedHandshakeIsReportedByStatusCodeOnly() {
        func refusal(_ statusLine: String) -> WebSocketError? {
            do {
                _ = try WebSocketHandshake.validateResponse(
                    Data("\(statusLine)\r\nX: y\r\n\r\n".utf8), key: "k")
                return nil
            } catch {
                return error as? WebSocketError
            }
        }
        XCTAssertEqual(refusal("HTTP/1.1 403 Forbidden SECRET-REASON"), .protocolViolation("握手被拒（状态 403）"))
        XCTAssertEqual(refusal("HTTP/1.1 426 Upgrade Required"), .protocolViolation("握手被拒（状态 426）"))
        // 不成样子的状态行：状态码认不出来就记问号，原文照样不带。
        for odd in ["SECRET-GARBAGE", "HTTP/1.1 SECRET", "HTTP/1.1 4033 SECRET", "HTTP/1.1 ４０３ SECRET", ""] {
            XCTAssertEqual(refusal(odd), .protocolViolation("握手被拒（状态 ?）"), odd)
        }
    }

    // MARK: - HTTP 请求头解析

    func testParsesSimpleGet() throws {
        let bytes = Data("GET /?decoder=mse HTTP/1.1\r\nHost: 10.0.0.2:8080\r\nAccept: */*\r\n\r\nEXTRA".utf8)
        let parsed = try XCTUnwrap(try HTTPRequestHead.parse(bytes))
        XCTAssertEqual(parsed.head.method, "GET")
        XCTAssertEqual(parsed.head.target, "/?decoder=mse")
        XCTAssertEqual(parsed.head.path, "/")
        XCTAssertEqual(parsed.head.version, "HTTP/1.1")
        XCTAssertEqual(parsed.head.header("HOST"), "10.0.0.2:8080")
        XCTAssertEqual(parsed.consumed, bytes.count - 5, "请求头之后的字节留给后续协议")
    }

    func testIncompleteHeadReturnsNil() throws {
        XCTAssertNil(try HTTPRequestHead.parse(Data("GET / HTTP/1.1\r\nHost: a\r\n".utf8)))
        XCTAssertNil(try HTTPRequestHead.parse(Data()))
    }

    func testAcceptsBareLineFeeds() throws {
        let request = try head("GET /x HTTP/1.0\nHost: a\n\n")
        XCTAssertEqual(request.path, "/x")
        XCTAssertEqual(request.header("host"), "a")
    }

    func testRepeatedHeadersAreJoined() throws {
        let request = try head("GET / HTTP/1.1\r\nConnection: keep-alive\r\nConnection: Upgrade\r\n\r\n")
        XCTAssertEqual(request.header("Connection"), "keep-alive, Upgrade")
        XCTAssertTrue(request.headerContainsToken("connection", "upgrade"))
        XCTAssertFalse(request.headerContainsToken("connection", "close"))
        XCTAssertNil(request.header("X-Missing"))
    }

    func testMalformedRequests() {
        let cases = [
            "GET /\r\n\r\n",  // 缺版本
            "GET  / HTTP/1.1\r\n\r\n",  // 多个空格
            "get / HTTP/1.1\r\n\r\n",  // 方法须大写
            "GET noslash HTTP/1.1\r\n\r\n",
            "GET / HTTP/2\r\n\r\n",
            "GET / HTTP/1.1\r\nNoColonHere\r\n\r\n",
            "GET / HTTP/1.1\r\nBad Name: x\r\n\r\n",
            "GET / HTTP/1.1\r\nA: b\r\n folded\r\n\r\n",  // 折行
            "\r\n\r\n",
        ]
        for text in cases {
            XCTAssertThrowsError(try HTTPRequestHead.parse(Data(text.utf8)), text.debugDescription) { error in
                guard case .malformed = error as? HTTPParseError else {
                    return XCTFail("应为 malformed：\(error)")
                }
            }
        }
    }

    func testOversizedHeadIsRejected() {
        let huge = Data(("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 2000)).utf8)
        XCTAssertThrowsError(try HTTPRequestHead.parse(huge, maxBytes: 1024)) {
            XCTAssertEqual($0 as? HTTPParseError, .tooLarge)
        }
        let manyFields = "GET / HTTP/1.1\r\n" + (0..<200).map { "X-\($0): v\r\n" }.joined() + "\r\n"
        XCTAssertThrowsError(try HTTPRequestHead.parse(Data(manyFields.utf8))) {
            XCTAssertEqual($0 as? HTTPParseError, .tooLarge)
        }
    }

    func testNonUTF8HeaderBytesDoNotBreakParsing() throws {
        var bytes = Data("GET / HTTP/1.1\r\nX-Raw: ".utf8)
        bytes.append(contentsOf: [0xFF, 0xFE, 0x80])
        bytes.append(Data("\r\nHost: a\r\n\r\n".utf8))
        let parsed = try XCTUnwrap(try HTTPRequestHead.parse(bytes))
        XCTAssertEqual(parsed.head.header("Host"), "a")
    }

    func testResponseBuilder() {
        let body = Data("hi".utf8)
        let full = String(
            decoding: HTTPResponse.build(
                status: 200, reason: "OK", headers: [("Content-Type", "text/plain")], body: body),
            as: UTF8.self)
        XCTAssertEqual(
            full,
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi")
        let headOnly = String(
            decoding: HTTPResponse.build(status: 200, reason: "OK", body: body, includeBody: false),
            as: UTF8.self)
        XCTAssertTrue(headOnly.hasSuffix("Content-Length: 2\r\nConnection: close\r\n\r\n"), "HEAD：只发头部但长度照旧")
    }

    func testRandomBytesNeverCrash() {
        var generator = SeededGenerator()
        let alphabet = Array("GET / HTTP/1.1\r\n: abc".utf8) + [0x00, 0xFF]
        for _ in 0..<500 {
            let length = Int.random(in: 0...200, using: &generator)
            let bytes = (0..<length).map { _ in alphabet.randomElement(using: &generator)! }
            _ = try? HTTPRequestHead.parse(Data(bytes))
        }
    }
}
