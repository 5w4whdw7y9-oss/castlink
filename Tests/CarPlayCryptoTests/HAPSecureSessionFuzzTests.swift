import CarPlayCrypto
import CastLinkCore
import Foundation
import XCTest

/// HAP 控制面加密分帧（`HAPSecureSession`）的乱字节、变异与上限模糊测试。
final class HAPSecureSessionFuzzTests: XCTestCase {
    private static func iterations(defaultCount: Int) -> Int {
        guard let raw = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_ITERS"],
            let n = Int(raw), n > 0
        else { return defaultCount }
        return n
    }

    private func nonZeroSlice(_ data: Data, prefixLen: Int = 9) -> Data {
        var padded = Data(repeating: 0xCC, count: prefixLen)
        padded.append(data)
        padded.append(Data(repeating: 0x33, count: 4))
        return padded[prefixLen..<(prefixLen + data.count)]
    }

    func testInboundBufferLimitRejectsOversizedChunk() {
        let key = Data(repeating: 0x11, count: 32)
        let session = HAPSecureSession(sendKey: key, recvKey: key)
        let oversized = Data(count: 4 * 1024 * 1024 + 1)
        XCTAssertThrowsError(try session.pushInbound(oversized)) { error in
            guard case ProtocolError.limitExceeded = error else {
                XCTFail("期望 limitExceeded，实际：\(error)")
                return
            }
        }
    }

    func testFuzzRandomAndMutatedHAPFramesNeverCrash() throws {
        var state: UInt64 = {
            if let raw = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"],
                let s = UInt64(raw)
            {
                return s
            }
            return 20_261_205
        }()
        func nextU64() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        let k1 = Data((0..<32).map { UInt8($0) })
        let k2 = Data((0..<32).map { UInt8(255 - $0) })
        let sender = HAPSecureSession(sendKey: k1, recvKey: k2)
        let validFrame = try sender.encrypt(Data("GET /info RTSP/1.0\r\nCSeq: 1\r\n\r\n".utf8))

        // 空输入 + 非零 startIndex 切片先走一遍。
        let cleanRecv = HAPSecureSession(sendKey: k2, recvKey: k1)
        XCTAssertEqual(try cleanRecv.pushInbound(Data()), [])
        let decoded = try cleanRecv.pushInbound(nonZeroSlice(validFrame, prefixLen: 11))
        XCTAssertEqual(decoded.count, 1)

        let iters = Self.iterations(defaultCount: 600)
        for i in 0..<iters {
            let recv = HAPSecureSession(sendKey: k2, recvKey: k1)
            let payload: Data
            switch i % 4 {
            case 0:  // 纯乱字节
                let len = Int(nextU64() % 256)
                var d = Data(count: len)
                for j in 0..<len { d[j] = UInt8(truncatingIfNeeded: nextU64()) }
                payload = d
            case 1:  // 合法密文帧翻位
                var bytes = [UInt8](validFrame)
                let idx = Int(nextU64() % UInt64(bytes.count))
                bytes[idx] ^= UInt8(1 << Int(nextU64() % 8))
                payload = Data(bytes)
            case 2:  // 截断或篡改 2 字节长度头
                var bytes = [UInt8](validFrame)
                if i % 8 == 2 {
                    bytes[0] = UInt8(truncatingIfNeeded: nextU64())
                    bytes[1] = UInt8(truncatingIfNeeded: nextU64())
                } else {
                    let cut = Int(nextU64() % UInt64(bytes.count))
                    bytes = Array(bytes.prefix(cut))
                }
                payload = Data(bytes)
            default:  // 粘包拼接 + 随机半包拆喂
                let combined = validFrame + validFrame
                let split = Int(nextU64() % UInt64(combined.count + 1))
                let partA = nonZeroSlice(Data(combined.prefix(split)), prefixLen: 5)
                let partB = nonZeroSlice(Data(combined.dropFirst(split)), prefixLen: 7)
                _ = try? recv.pushInbound(partA)
                _ = try? recv.pushInbound(partB)
                continue
            }
            let sliced = (i % 2 == 0) ? payload : nonZeroSlice(payload, prefixLen: (i % 13) + 1)
            _ = try? recv.pushInbound(sliced)
        }
    }
}
