import CarPlayCrypto
import CastLinkCore
import Foundation
import XCTest

@testable import CarPlayScreenStream

/// 下行音频解密（重排窗口/重放拒绝）与上行麦克风封包的对称验证。
final class AudioStreamTests: XCTestCase {
    private let secret = Data(repeating: 0x33, count: 32)
    private let connectionID: UInt64 = 42

    private func outputKey() -> Data {
        CarPlayCrypto.hkdfSHA512(
            ikm: secret,
            salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8),
            count: 32)
    }

    /// 发送端（手机）视角封一个下行音频 RTP 包。
    private func audioPacket(counter: UInt64, timestamp: UInt32, pcm: Data) throws -> Data {
        var header = Data([0x80, 96, 0, 0])
        for shift in [24, 16, 8, 0] { header.append(UInt8(truncatingIfNeeded: timestamp >> shift)) }
        header += Data([0, 0, 0, 0])  // SSRC
        let shortNonce = Data(
            stride(from: 0, through: 56, by: 8).map { UInt8(truncatingIfNeeded: counter >> $0) })
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: outputKey(), nonce: Data(count: 4) + shortNonce,
            aad: header.subdata(in: 4..<12), plaintext: pcm)
        return header + sealed.ciphertext + sealed.tag + shortNonce
    }

    func testReceiveDecryptsAndReportsTimestamp() throws {
        let stream = CarPlayAudioStream(sharedSecret: secret, connectionID: connectionID)
        let pcm = Data((0..<32).map { UInt8($0) })
        let packet = try stream.receive(try audioPacket(counter: 0, timestamp: 4800, pcm: pcm))
        XCTAssertEqual(packet.samples, pcm)
        XCTAssertEqual(packet.timestamp, 4800)
    }

    func testReorderWithinWindowAccepted() throws {
        let stream = CarPlayAudioStream(sharedSecret: secret, connectionID: connectionID)
        let pcm = Data(repeating: 1, count: 16)
        _ = try stream.receive(try audioPacket(counter: 5, timestamp: 0, pcm: pcm))
        // 乱序但在 64 包窗口内且未见过 → 接受。
        _ = try stream.receive(try audioPacket(counter: 3, timestamp: 0, pcm: pcm))
        // 同一计数器再来 → 重放，拒绝。
        XCTAssertThrowsError(try stream.receive(try audioPacket(counter: 3, timestamp: 0, pcm: pcm)))
        XCTAssertThrowsError(try stream.receive(try audioPacket(counter: 5, timestamp: 0, pcm: pcm)))
    }

    func testFarOldPacketRejected() throws {
        let stream = CarPlayAudioStream(sharedSecret: secret, connectionID: connectionID)
        let pcm = Data(repeating: 2, count: 16)
        _ = try stream.receive(try audioPacket(counter: 100, timestamp: 0, pcm: pcm))
        XCTAssertThrowsError(
            try stream.receive(try audioPacket(counter: 36, timestamp: 0, pcm: pcm)),
            "超出 64 包窗口的旧包应拒绝")
    }

    func testBadHeaderRejected() throws {
        let stream = CarPlayAudioStream(sharedSecret: secret, connectionID: connectionID)
        var packet = try audioPacket(counter: 0, timestamp: 0, pcm: Data(repeating: 3, count: 16))
        packet[0] = 0x81
        XCTAssertThrowsError(try stream.receive(packet))
        XCTAssertThrowsError(try stream.receive(Data(count: 10)), "过短包应拒绝")
    }

    func testTamperRejectedAndCounterNotConsumed() throws {
        let stream = CarPlayAudioStream(sharedSecret: secret, connectionID: connectionID)
        var packet = try audioPacket(counter: 0, timestamp: 0, pcm: Data(repeating: 4, count: 16))
        packet[13] ^= 0xFF
        XCTAssertThrowsError(try stream.receive(packet))
        // 篡改失败不应烧掉计数器——原包仍可收。
        _ = try stream.receive(try audioPacket(counter: 0, timestamp: 0, pcm: Data(repeating: 4, count: 16)))
    }

    func testMicrophoneSealRoundTrip() throws {
        let mic = MicrophonePacketizer(sharedSecret: secret, connectionID: connectionID)
        let inputKey = CarPlayCrypto.hkdfSHA512(
            ikm: secret,
            salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Input-Encryption-Key".utf8),
            count: 32)
        let pcm = Data((0..<64).map { UInt8($0) })
        for counter in UInt64(0)..<3 {
            let packet = try mic.seal(pcm, frames: 320)
            XCTAssertEqual(packet[0], 0x80)
            XCTAssertEqual(packet[1], 100)
            let shortNonce = Data(packet.suffix(8))
            let nonce = (0..<8).reduce(UInt64(0)) {
                $0 | (UInt64(shortNonce[shortNonce.startIndex + $1]) << ($1 * 8))
            }
            XCTAssertEqual(nonce, counter)
            let plain = try CarPlayCrypto.chachaPolyOpen(
                key: inputKey, nonce: Data(count: 4) + shortNonce,
                aad: packet.subdata(in: 4..<12),
                ciphertext: packet.dropFirst(12).dropLast(24), tag: packet.dropLast(8).suffix(16))
            XCTAssertEqual(plain, pcm)
        }
        XCTAssertThrowsError(try mic.seal(Data(), frames: 320), "空载荷拒绝")
        XCTAssertThrowsError(try mic.seal(pcm, frames: 0), "帧数 0 拒绝")
    }

    func testAudioFormatTable() throws {
        XCTAssertEqual(try CarPlayAudioFormat(bits: 0x40_0000).codec, .aacLC)
        XCTAssertEqual(try CarPlayAudioFormat(bits: 0x80_0000).sampleRate, 48000)
        XCTAssertEqual(try CarPlayAudioFormat(bits: 0x2000_0000).codec, .opus)
        let pcm = try CarPlayAudioFormat(bits: 2048)
        XCTAssertEqual(pcm.codec, .pcm)
        XCTAssertEqual(pcm.sampleRate, 44100)
        XCTAssertEqual(pcm.channels, 2)
        XCTAssertThrowsError(try CarPlayAudioFormat(bits: 3))
    }
}
