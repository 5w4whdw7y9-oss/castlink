import CastLinkCore
import Foundation
import RTSPMessage
import XCTest

/// RTSP 报文解析的乱字节、变异与边界模糊测试。
/// 默认跑轻量一组（约百毫秒）；设环境变量 `CASTLINK_FUZZ_ITERS=30000` 可拉长压测，`CASTLINK_FUZZ_SEED` 固定种子重放。
final class RTSPMessageFuzzTests: XCTestCase {
    private static func iterations(defaultCount: Int) -> Int {
        guard let raw = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_ITERS"],
            let n = Int(raw), n > 0
        else { return defaultCount }
        return n
    }

    private func nonZeroSlice(_ data: Data, prefixLen: Int = 7) -> Data {
        var padded = Data(repeating: 0xAA, count: prefixLen)
        padded.append(data)
        padded.append(Data(repeating: 0x55, count: 5))
        return padded[prefixLen..<(prefixLen + data.count)]
    }

    private func randomBytes(count: Int, rng: inout SeededGenerator) -> Data {
        var out = Data(count: count)
        for i in 0..<count { out[i] = UInt8.random(in: 0...255, using: &rng) }
        return out
    }

    private func mutate(_ seed: Data, rng: inout SeededGenerator) -> Data {
        var bytes = [UInt8](seed)
        let op = Int.random(in: 0..<6, using: &rng)
        switch op {
        case 0 where !bytes.isEmpty:  // 翻位
            let idx = Int.random(in: 0..<bytes.count, using: &rng)
            bytes[idx] ^= UInt8(1 << Int.random(in: 0..<8, using: &rng))
        case 1 where !bytes.isEmpty:  // 截断
            let cut = Int.random(in: 0..<bytes.count, using: &rng)
            bytes = Array(bytes.prefix(cut))
        case 2:  // 拼接/粘包
            bytes.append(contentsOf: seed)
        case 3 where !bytes.isEmpty:  // 插入随机片段
            let idx = Int.random(in: 0...bytes.count, using: &rng)
            let extra = (0..<Int.random(in: 1...16, using: &rng)).map { _ in
                UInt8.random(in: 0...255, using: &rng)
            }
            bytes.insert(contentsOf: extra, at: idx)
        case 4:  // 篡改 Content-Length 数字或改成垃圾
            let replacement =
                Bool.random(using: &rng)
                ? "Content-Length: \(Int64.random(in: -10...99_999_999, using: &rng))\r\n"
                : "Content-Length: 99999999999999999999999\r\n"
            if let text = String(bytes: bytes, encoding: .utf8),
                let range = text.range(of: "Content-Length: ")
            {
                let lineEnd = text[range.lowerBound...].range(of: "\r\n")?.upperBound ?? text.endIndex
                let replaced = text.replacingCharacters(in: range.lowerBound..<lineEnd, with: replacement)
                return Data(replaced.utf8)
            }
        default:  // 覆盖随机字节
            if !bytes.isEmpty {
                let count = Int.random(in: 1...min(8, bytes.count), using: &rng)
                for _ in 0..<count {
                    bytes[Int.random(in: 0..<bytes.count, using: &rng)] = UInt8.random(
                        in: 0...255, using: &rng)
                }
            }
        }
        return Data(bytes)
    }

    // MARK: - 专项回归：修复的两处解析缺陷

    func testOversizedHeaderWithTerminatorIsRejected() {
        // 65 KiB 头部带完整 \r\n\r\n 必须被 maxHeader 拦截，不可绕过。
        let hugeValue = String(repeating: "A", count: 65 * 1024)
        let raw = Data("GET /info RTSP/1.0\r\nCSeq: 1\r\nX-Pad: \(hugeValue)\r\n\r\n".utf8)
        XCTAssertThrowsError(try RTSPMessage.parseRequest(raw)) { error in
            guard case ProtocolError.limitExceeded = error else {
                XCTFail("期望 limitExceeded，实际：\(error)")
                return
            }
        }
        XCTAssertThrowsError(try RTSPMessage.parseRequest(nonZeroSlice(raw))) { error in
            guard case ProtocolError.limitExceeded = error else {
                XCTFail("非零 startIndex 切片期望 limitExceeded，实际：\(error)")
                return
            }
        }
    }

    func testMalformedContentLengthThrowsInsteadOfSilentZero() {
        for bad in ["abc", "", "12 34", "999999999999999999999999999", "+10abc"] {
            let req = Data("POST /command RTSP/1.0\r\nCSeq: 1\r\nContent-Length: \(bad)\r\n\r\n".utf8)
            XCTAssertThrowsError(try RTSPMessage.parseRequest(req), "bad Content-Length=\(bad)") {
                error in
                guard case ProtocolError.malformed = error else {
                    XCTFail("期望 malformed，实际：\(error)")
                    return
                }
            }
            let resp = Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Length: \(bad)\r\n\r\n".utf8)
            XCTAssertThrowsError(try RTSPMessage.parseResponse(resp), "bad Content-Length=\(bad)")
        }
    }

    func testEmptyAndNonZeroStartIndexSlices() throws {
        XCTAssertNil(try RTSPMessage.parseRequest(Data()))
        XCTAssertNil(try RTSPMessage.parseResponse(Data()))
        XCTAssertNil(try RTSPMessage.parseRequest(nonZeroSlice(Data())))
        XCTAssertNil(try RTSPMessage.parseResponse(nonZeroSlice(Data())))

        let req = RTSPMessage.Request(
            method: "SETUP", uri: "rtsp://127.0.0.1/1",
            headers: RTSPHeaders([("CSeq", "3"), ("Content-Type", "application/x-apple-binary-plist")]),
            body: Data([1, 2, 3, 4]))
        let encodedReq = RTSPMessage.encode(req)
        let parsedReq = try RTSPMessage.parseRequest(nonZeroSlice(encodedReq, prefixLen: 13))
        XCTAssertEqual(parsedReq?.0.method, "SETUP")
        XCTAssertEqual(parsedReq?.0.body, Data([1, 2, 3, 4]))
        XCTAssertEqual(parsedReq?.1, encodedReq.count)

        let resp = RTSPMessage.Response(
            statusCode: 200, reason: "OK", headers: RTSPHeaders([("CSeq", "3")]),
            body: Data([9, 8, 7]))
        let encodedResp = RTSPMessage.encode(resp)
        let parsedResp = try RTSPMessage.parseResponse(nonZeroSlice(encodedResp, prefixLen: 19))
        XCTAssertEqual(parsedResp?.0.statusCode, 200)
        XCTAssertEqual(parsedResp?.0.body, Data([9, 8, 7]))
        XCTAssertEqual(parsedResp?.1, encodedResp.count)
    }

    // MARK: - 乱字节与合法报文变异 Fuzz

    func testFuzzRandomAndMutatedRTSPMessagesNeverCrash() {
        var rng = SeededGenerator()
        let iters = Self.iterations(defaultCount: 800)

        let seedRequests: [Data] = [
            RTSPMessage.encode(
                RTSPMessage.Request(
                    method: "OPTIONS", uri: "*", headers: RTSPHeaders([("CSeq", "1")]))),
            RTSPMessage.encode(
                RTSPMessage.Request(
                    method: "SETUP", uri: "rtsp://10.0.0.1/session",
                    headers: RTSPHeaders([
                        ("CSeq", "2"), ("Content-Type", "application/x-apple-binary-plist"),
                    ]),
                    body: Data("bplist00hello".utf8), version: "HTTP/1.1")),
            RTSPMessage.encode(
                RTSPMessage.Request(
                    method: "POST", uri: "/command?x=1",
                    headers: RTSPHeaders([("CSeq", "9")]), body: Data(repeating: 0x42, count: 64))),
        ]
        let seedResponses: [Data] = [
            RTSPMessage.encode(
                RTSPMessage.Response(
                    statusCode: 200, reason: "OK", headers: RTSPHeaders([("CSeq", "1")]))),
            RTSPMessage.encode(
                RTSPMessage.Response(
                    statusCode: 453, reason: "Not Enough Bandwidth",
                    headers: RTSPHeaders([("CSeq", "7")]), body: Data([0x01, 0x02]),
                    version: "HTTP/1.1")),
        ]

        for i in 0..<iters {
            let candidate: Data
            if i % 3 == 0 {
                let len = Int.random(in: 0...384, using: &rng)
                candidate = randomBytes(count: len, rng: &rng)
            } else if i % 3 == 1 {
                let base = seedRequests[i % seedRequests.count]
                candidate = mutate(base, rng: &rng)
            } else {
                let base = seedResponses[i % seedResponses.count]
                candidate = mutate(base, rng: &rng)
            }

            let input = (i % 2 == 0) ? candidate : nonZeroSlice(candidate, prefixLen: (i % 15) + 1)
            if let (_, consumed) = try? RTSPMessage.parseRequest(input) {
                XCTAssertGreaterThan(consumed, 0)
                XCTAssertLessThanOrEqual(consumed, input.count)
            }
            if let (_, consumed) = try? RTSPMessage.parseResponse(input) {
                XCTAssertGreaterThan(consumed, 0)
                XCTAssertLessThanOrEqual(consumed, input.count)
            }
        }
    }
}
