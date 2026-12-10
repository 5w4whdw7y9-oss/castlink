import CarPlayCrypto
import CastLinkCore
import Foundation
import VideoFraming
import XCTest

@testable import CarPlayScreenStream

/// 画面口包头与解密前切分（`ScreenStream` / `AnnexB`）以及声音 UDP 包（`CarPlayAudioStream` /
/// `MicrophonePacketizer` / `CarPlayAudioFormat`）的乱字节与变异模糊测试。
final class CarPlayMediaFuzzTests: XCTestCase {
    private static func iterations(defaultCount: Int) -> Int {
        guard let raw = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_ITERS"],
            let n = Int(raw), n > 0
        else { return defaultCount }
        return n
    }

    private func nonZeroSlice(_ data: Data, prefixLen: Int = 9) -> Data {
        var padded = Data(repeating: 0xD1, count: prefixLen)
        padded.append(data)
        padded.append(Data(repeating: 0xE2, count: 6))
        return padded[prefixLen..<(prefixLen + data.count)]
    }

    private func makeScreenHeader(length: UInt32, kind: UInt8) -> Data {
        var h = Data(count: ScreenStream.headerSize)
        h[0] = UInt8(truncatingIfNeeded: length)
        h[1] = UInt8(truncatingIfNeeded: length >> 8)
        h[2] = UInt8(truncatingIfNeeded: length >> 16)
        h[3] = UInt8(truncatingIfNeeded: length >> 24)
        h[4] = kind
        return h
    }

    private func sealVideoRecord(
        secret: Data, connID: UInt64, counter: UInt64, plaintext: Data
    ) throws -> Data {
        let key = CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("DataStream-Salt\(connID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8), count: 32)
        let header = makeScreenHeader(length: UInt32(plaintext.count + 16), kind: 0)
        var nonce = Data(count: 4)
        var v = counter
        for _ in 0..<8 {
            nonce.append(UInt8(truncatingIfNeeded: v))
            v >>= 8
        }
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: nonce, aad: header, plaintext: plaintext)
        return header + sealed.ciphertext + sealed.tag
    }

    private func sealAudioPacket(
        secret: Data, connID: UInt64, nonceCounter: UInt64, timestamp: UInt32, plaintext: Data
    ) throws -> Data {
        let key = CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("DataStream-Salt\(connID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8), count: 32)
        let header = Data([
            0x80, 0x60, 0x00, 0x01,
            UInt8(truncatingIfNeeded: timestamp >> 24),
            UInt8(truncatingIfNeeded: timestamp >> 16),
            UInt8(truncatingIfNeeded: timestamp >> 8),
            UInt8(truncatingIfNeeded: timestamp),
            0x11, 0x22, 0x33, 0x44,
        ])
        let shortNonce = Data(
            stride(from: 0, through: 56, by: 8).map { UInt8(truncatingIfNeeded: nonceCounter >> $0) })
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: Data(count: 4) + shortNonce, aad: header.suffix(8), plaintext: plaintext)
        return header + sealed.ciphertext + sealed.tag + shortNonce
    }

    // MARK: - 1. 画面口 128B 包头切分、解密与 Annex-B / avcC / hvcC Fuzz

    func testFuzzScreenStreamFramingAndVideoConfigsNeverCrash() throws {
        var rng = SeededGenerator()
        let iters = Self.iterations(defaultCount: 800)
        let secret = Data(repeating: 0x3C, count: 32)
        let connID: UInt64 = 0xCAFE_BABE_0000_0001

        // 合法种子：1 条 avcC 配置记录 + 1 条加密 H.264 帧。
        let avcConfig = Data([
            1, 0x42, 0x00, 0x1F, 0xFF, 0xE1,
            0x00, 0x05, 0x67, 0x42, 0x00, 0x1F, 0xAB,
            0x01, 0x00, 0x04, 0x68, 0xCE, 0x3C, 0x80,
        ])
        let configRecord = makeScreenHeader(length: UInt32(avcConfig.count), kind: 1) + avcConfig
        let avccFrame = Data([0, 0, 0, 4, 0x65, 0x88, 0x84, 0x01])
        let videoRecord = try sealVideoRecord(
            secret: secret, connID: connID, counter: 0, plaintext: avccFrame)

        // 空输入 + 非零 startIndex 切片先验正常往返。
        let okStream = ScreenStream(sharedSecret: secret, connectionID: connID)
        XCTAssertEqual(try okStream.append(Data()), [])
        XCTAssertEqual(try okStream.append(nonZeroSlice(configRecord, prefixLen: 5)).count, 1)
        XCTAssertEqual(try okStream.append(nonZeroSlice(videoRecord, prefixLen: 13)).count, 1)

        // 边界包头：length = 0 / 15 / maxUnit+1 / UInt32.max。
        for (len, kind) in [
            (UInt32(0), UInt8(0)), (15, 0), (8 * 1024 * 1024 + 1, 0), (UInt32.max, 0),
            (0, 1), (0, 2), (16, 255),
        ] {
            let s = ScreenStream(sharedSecret: secret, connectionID: connID)
            let hdr = makeScreenHeader(length: len, kind: kind)
            _ = try? s.append(nonZeroSlice(hdr + Data(count: min(Int(len), 32))))
        }

        for i in 0..<iters {
            let stream = ScreenStream(sharedSecret: secret, connectionID: connID)
            let raw: Data
            switch i % 5 {
            case 0:  // 完全随机字节
                let len = Int.random(in: 0...320, using: &rng)
                var d = Data(count: len)
                for j in 0..<len { d[j] = UInt8.random(in: 0...255, using: &rng) }
                raw = d
            case 1:  // 合法记录翻位 / 篡改头部长度或类型
                var bytes = [UInt8]((i % 2 == 0) ? videoRecord : configRecord)
                if i % 3 == 0 {
                    // 专门篡改 [0..4) 载荷长度与 [4] 类型
                    for b in 0..<5 { bytes[b] = UInt8.random(in: 0...255, using: &rng) }
                } else {
                    let idx = Int.random(in: 0..<bytes.count, using: &rng)
                    bytes[idx] ^= UInt8(1 << Int.random(in: 0..<8, using: &rng))
                }
                raw = Data(bytes)
            case 2:  // 截断
                let base = (i % 2 == 0) ? videoRecord : configRecord
                raw = Data(base.prefix(Int.random(in: 0..<base.count, using: &rng)))
            case 3:  // 拼接多条并按随机碎片喂入（测缓冲粘包与半包）
                let combined =
                    configRecord + videoRecord + makeScreenHeader(length: 4, kind: 9) + Data([1, 2, 3, 4])
                var pos = 0
                while pos < combined.count {
                    let step = Int.random(in: 1...64, using: &rng)
                    let end = min(combined.count, pos + step)
                    let chunk = nonZeroSlice(Data(combined[pos..<end]), prefixLen: (pos % 11) + 1)
                    _ = try? stream.append(chunk)
                    pos = end
                }
                continue
            default:  // 直接模糊 configuration / accessUnitToAnnexB / AnnexB 全入口
                let len = Int.random(in: 0...128, using: &rng)
                var d = Data(count: len)
                for j in 0..<len { d[j] = UInt8.random(in: 0...255, using: &rng) }
                if i % 10 == 4 { d = Data("avcC".utf8) + d }
                if i % 10 == 9 { d = Data("hvcC".utf8) + d }
                let sliced = nonZeroSlice(d, prefixLen: (i % 9) + 1)
                _ = try? ScreenStream.configuration(sliced)
                _ = try? ScreenStream.accessUnitToAnnexB(sliced)
                _ = try? AnnexB.units(in: sliced)
                _ = try? AnnexB.avccToAnnexB(sliced, lengthSize: Int.random(in: 0...5, using: &rng))
                _ = try? AnnexB.annexBToAvcc(sliced, lengthSize: Int.random(in: 0...5, using: &rng))
                _ = try? AnnexB.avcConfigToAnnexB(sliced)
                _ = try? AnnexB.hvcConfigToAnnexB(sliced)
                continue
            }

            let input = (i % 2 == 0) ? raw : nonZeroSlice(raw, prefixLen: (i % 13) + 1)
            _ = try? stream.append(input)
        }
    }

    // MARK: - 2. 声音 UDP 包（RTP 解密、重放窗口边界、麦克风封包与格式表）Fuzz

    func testFuzzAudioStreamAndFormatTableNeverCrash() throws {
        var rng = SeededGenerator()
        let iters = Self.iterations(defaultCount: 1000)
        let secret = Data(repeating: 0x7E, count: 32)
        let connID: UInt64 = 0x8000_0000_0000_0042

        let validPacket = try sealAudioPacket(
            secret: secret, connID: connID, nonceCounter: 10, timestamp: 4800,
            plaintext: Data([0x12, 0x34, 0x56, 0x78]))

        // 空输入 / 过短 / 超长 / 非零 startIndex 切片 / 重放窗口极值（UInt64.max 与 distance = 63/64）。
        let edgeStream = CarPlayAudioStream(sharedSecret: secret, connectionID: connID)
        XCTAssertThrowsError(try edgeStream.receive(Data()))
        XCTAssertThrowsError(try edgeStream.receive(Data(count: 35)))
        XCTAssertThrowsError(try edgeStream.receive(Data(count: 65508)))
        let decoded = try edgeStream.receive(nonZeroSlice(validPacket, prefixLen: 15))
        XCTAssertEqual(decoded.timestamp, 4800)
        XCTAssertThrowsError(try edgeStream.receive(validPacket), "同序号重放必须拒绝")

        let highNoncePkt = try sealAudioPacket(
            secret: secret, connID: connID, nonceCounter: UInt64.max, timestamp: 9600,
            plaintext: Data([0xAA, 0xBB]))
        XCTAssertEqual(try edgeStream.receive(highNoncePkt).timestamp, 9600)
        let edgeInWindow = try sealAudioPacket(
            secret: secret, connID: connID, nonceCounter: UInt64.max - 63, timestamp: 9601,
            plaintext: Data([0xCC, 0xDD]))
        XCTAssertEqual(try edgeStream.receive(edgeInWindow).timestamp, 9601)
        let edgeOutWindow = try sealAudioPacket(
            secret: secret, connID: connID, nonceCounter: UInt64.max - 64, timestamp: 9602,
            plaintext: Data([0xEE, 0xFF]))
        XCTAssertThrowsError(try edgeStream.receive(edgeOutWindow), "超过 64 窗口必须拒绝")

        // 麦克风封包边界。
        let mic = MicrophonePacketizer(sharedSecret: secret, connectionID: connID)
        XCTAssertThrowsError(try mic.seal(Data(), frames: 160))
        XCTAssertThrowsError(try mic.seal(Data([1, 2]), frames: 0))
        XCTAssertThrowsError(try mic.seal(Data(count: 64001), frames: 160))
        XCTAssertFalse(try mic.seal(Data([1, 2, 3, 4]), frames: 1).isEmpty)

        let stream = CarPlayAudioStream(sharedSecret: secret, connectionID: connID)
        for i in 0..<iters {
            // 顺手覆盖音频格式表任意 64 位位图。
            _ = try? CarPlayAudioFormat(bits: rng.next())

            let candidate: Data
            switch i % 4 {
            case 0:  // 任意长度乱字节（含 0x80 伪装合法首字节）
                let len = Int.random(in: 0...160, using: &rng)
                var d = Data(count: len)
                for j in 0..<len { d[j] = UInt8.random(in: 0...255, using: &rng) }
                if !d.isEmpty && i % 8 == 0 { d[0] = 0x80 }
                candidate = d
            case 1:  // 合法加密包翻位
                var bytes = [UInt8](validPacket)
                let idx = Int.random(in: 0..<bytes.count, using: &rng)
                bytes[idx] ^= UInt8(1 << Int.random(in: 0..<8, using: &rng))
                candidate = Data(bytes)
            case 2:  // 截断或尾部追加垃圾
                if i % 8 == 2 {
                    candidate = Data(validPacket.prefix(Int.random(in: 0..<validPacket.count, using: &rng)))
                } else {
                    candidate =
                        validPacket + Data(repeating: 0x99, count: Int.random(in: 1...32, using: &rng))
                }
            default:  // 合法新包（随机乱序 nonce 覆盖滑窗）
                let n = UInt64(100 + Int.random(in: 0...96, using: &rng))
                candidate = try sealAudioPacket(
                    secret: secret, connID: connID, nonceCounter: n,
                    timestamp: UInt32(truncatingIfNeeded: i), plaintext: Data([1, 2, 3, 4]))
            }

            let input = (i % 2 == 0) ? candidate : nonZeroSlice(candidate, prefixLen: (i % 17) + 1)
            _ = try? stream.receive(input)
        }
    }
}
