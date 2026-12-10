import Foundation
import WebSocketCodec
import XCTest

/// 帧解码/组装的线性代价与升级要求 HTTP/1.1。
final class WebSocketReviewRegressionTests: XCTestCase {
    /// 这个线程到现在用掉的处理器时间（秒）。下面两条「线性」用例量的是干了多少活，不是墙上的钟走了多久：
    /// 机器忙、这个线程被换下去干等的那些时间不该算进去。按墙上的钟量的时候，挤着跑会把小的那一遍量短、
    /// 大的那一遍量长（三遍都被换下去过），比值就超了（高负载压测下曾出现过 0.024 秒 → 0.277 秒，
    /// 超过 0.264 秒上限）。
    private func threadSeconds() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }

    /// 解码挤在同一块数据里的 `count` 个空 pong 帧，返回用掉的处理器时间（秒）；跑 3 次取最快的一次，压掉偶然抖动。
    private func secondsToDecode(frames count: Int) throws -> Double {
        let frame = WebSocketFrame(opcode: .pong).encoded(maskKey: [1, 2, 3, 4])
        var chunk = Data(capacity: frame.count * count)
        for _ in 0..<count { chunk.append(frame) }

        var best = Double.infinity
        for _ in 0..<3 {
            var decoder = WebSocketFrameDecoder(role: .server, maxPayload: 1 << 16)
            let started = threadSeconds()
            decoder.append(chunk)
            var decoded = 0
            while try decoder.next() != nil { decoded += 1 }
            best = min(best, threadSeconds() - started)
            XCTAssertEqual(decoded, count)
        }
        return best
    }

    /// 一块数据里塞满小帧时，解码代价必须随帧数线性增长。
    ///
    /// 旧实现每取一帧就把剩余缓冲整体拷贝一次：帧数 ×4，耗时约 ×16。对端只用很小的流量就能占满一个核。
    /// 这里比的是两个规模的耗时之比（线性约 ×4），不依赖机器快慢。
    func testDecodingManyFramesFromOneChunkIsLinear() throws {
        let small = try secondsToDecode(frames: 20_000)
        let large = try secondsToDecode(frames: 80_000)
        XCTAssertLessThan(
            large, small * 9 + 0.05,
            "帧数 ×4 后耗时从 \(small) 秒涨到 \(large) 秒：超过线性该有的幅度，像是每帧都在搬整个缓冲")
    }

    /// 把 `size` 字节的消息拆成 1 字节一帧的分片喂给组装器，返回用掉的处理器时间（秒），3 次取最快。
    private func secondsToAssemble(bytes size: Int) throws -> Double {
        var best = Double.infinity
        for _ in 0..<3 {
            var assembler = WebSocketMessageAssembler(maxMessage: size)
            var result: WebSocketMessageAssembler.Event?
            let started = threadSeconds()
            for index in 0..<size {
                let frame = WebSocketFrame(
                    fin: index == size - 1, opcode: index == 0 ? .binary : .continuation,
                    payload: Data([UInt8(truncatingIfNeeded: index)]))
                result = try assembler.accept(frame)
            }
            best = min(best, threadSeconds() - started)
            guard case .binary(let data)? = result else {
                XCTFail("应组装出一条二进制消息")
                return .infinity
            }
            XCTAssertEqual(data.count, size)
            XCTAssertEqual(data.last, UInt8(truncatingIfNeeded: size - 1))
        }
        return best
    }

    /// 分片消息的组装同样必须线性——旧实现每来一个续帧就把已收的部分整体拷一遍。
    func testAssemblingAFragmentedMessageIsLinear() throws {
        let small = try secondsToAssemble(bytes: 64 * 1024)
        let large = try secondsToAssemble(bytes: 256 * 1024)
        XCTAssertLessThan(
            large, small * 9 + 0.05,
            "消息大小 ×4 后耗时从 \(small) 秒涨到 \(large) 秒：超过线性该有的幅度")
    }

    /// 取走的帧不能再被取到，也不能丢：分多块喂入、每块里有完整帧和半截帧。
    func testFramesSplitAcrossChunksAreAllDecodedOnce() throws {
        var stream = Data()
        for index in 0..<500 {
            let payload = Data(repeating: UInt8(truncatingIfNeeded: index), count: index % 7)
            stream.append(WebSocketFrame(opcode: .binary, payload: payload).encoded(maskKey: [9, 8, 7, 6]))
        }
        var decoder = WebSocketFrameDecoder(role: .server, maxPayload: 1 << 16)
        var decoded: [WebSocketFrame] = []
        var offset = 0
        var step = 1
        while offset < stream.count {
            let end = min(stream.count, offset + step)
            decoder.append(stream.subdata(in: offset..<end))
            while let frame = try decoder.next() { decoded.append(frame) }
            offset = end
            step = step % 13 + 1
        }
        XCTAssertEqual(decoded.count, 500)
        for (index, frame) in decoded.enumerated() {
            XCTAssertEqual(frame.payload, Data(repeating: UInt8(truncatingIfNeeded: index), count: index % 7))
        }
    }

    /// WebSocket 升级是 HTTP/1.1 才有的机制（RFC 6455 §4.2.1），HTTP/1.0 的升级请求要拒掉。
    func testUpgradeRequiresHTTP11() throws {
        func request(_ version: String) throws -> HTTPRequestHead {
            let raw =
                "GET /stream \(version)\r\nHost: 192.168.1.5:8080\r\nUpgrade: websocket\r\n"
                + "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
                + "Sec-WebSocket-Version: 13\r\n\r\n"
            return try XCTUnwrap(try HTTPRequestHead.parse(Data(raw.utf8))).head
        }
        XCTAssertEqual(
            WebSocketHandshake.validateUpgrade(try request("HTTP/1.1")), .success("dGhlIHNhbXBsZSBub25jZQ=="))
        XCTAssertEqual(
            WebSocketHandshake.validateUpgrade(try request("HTTP/1.0")), .failure(.httpVersionTooOld))
    }
}
