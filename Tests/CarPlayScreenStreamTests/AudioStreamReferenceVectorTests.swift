import CarPlayCrypto
import CastLinkCore
import Foundation
import XCTest

@testable import CarPlayScreenStream

/// 独立 Python 实现（`Tools/reference-vectors/audio_timing_vectors.py`，纯标准库 RFC 5869 + RFC 8439）
/// 算出的音频按流派生密钥、下行/上行 UDP RTP 完整线字节与 17 项格式位表逐字节对照用例。
final class AudioStreamReferenceVectorTests: XCTestCase {
    private let secret = hex("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")

    func testPerStreamHKDFKeysMatchIndependentRFC5869Vectors() {
        let cases: [(connID: UInt64, output: String, input: String)] = [
            (
                0,
                "650842161fd72f7127627403b641a0780aed42d7ae707075bab716794070215f",
                "e1a2724ef4501ccbff8d2549df2da37598339ed38728b17cf822a90c6aa8e719"
            ),
            (
                1234,
                "8ebf73abc7255b4a47cf8d6332c5ae9ff872b076d8067f43a366ca39c2e79899",
                "745741a526d711b02594a7afeb3542aff391083f12e6b185f4c38ddfd9c9287e"
            ),
            (
                0x8000_0000_0000_0001,
                "e63eda70ad4b94212a3832a8100116e1759d30a48d367552cdaad08639415943",
                "684ce5bf962635454f23248c29589aad66e3efa3ea8a2170f96decf085bdf947"
            ),
            (
                UInt64.max,
                "e77b37ef6054c0d1ffc2ec5ad848331632327daf9b412c5e2ebfe3f8fe1957ff",
                "3c874ea519cfe32b1c74eafceaaeb8880c1d05e5de97f7def386949a678b8876"
            ),
        ]
        for entry in cases {
            let salt = Data("DataStream-Salt\(entry.connID)".utf8)
            let outKey = CarPlayCrypto.hkdfSHA512(
                ikm: secret, salt: salt, info: Data("DataStream-Output-Encryption-Key".utf8), count: 32)
            let inKey = CarPlayCrypto.hkdfSHA512(
                ikm: secret, salt: salt, info: Data("DataStream-Input-Encryption-Key".utf8), count: 32)
            XCTAssertEqual(outKey, Self.hex(entry.output), "downlink key mismatch for connID=\(entry.connID)")
            XCTAssertEqual(inKey, Self.hex(entry.input), "uplink key mismatch for connID=\(entry.connID)")
        }
    }

    func testDownlinkAudioDecryptsIndependentRFC8439WirePackets() throws {
        // 1. 常规立体声 BE L16 PCM（connID=1234, pt=96, seq=1, ts=1024, ssrc=0x11223344, nonce=2）。
        let s1 = CarPlayAudioStream(sharedSecret: secret, connectionID: 1234)
        let wire1 = Self.hex(
            "806000010000040011223344374b146082b98f2a2e80f6affd8dfb0c496dbe01b52c2edb0200000000000000")
        let pkt1 = try s1.receive(wire1)
        XCTAssertEqual(pkt1.timestamp, 1024)
        XCTAssertEqual(pkt1.samples, Self.hex("1234ffff80007fff"))
        // 原包重放必须被拒。
        XCTAssertThrowsError(try s1.receive(wire1))

        // 2. 高位流号（>= 2^63）+ 高位随机数 + 奇数长度压缩音频载荷。
        let s2 = CarPlayAudioStream(sharedSecret: secret, connectionID: 0x8000_0000_0000_0001)
        let wire2 = Self.hex(
            "8060abcddeadbeefcafebabef65896f26988acbb021ed62be57a119976d68680d637c1f6e40807060504030201")
        // 篡改 AAD（时间戳/SSRC 区间 4..<12）必须验签失败且不推进重放窗口。
        var badAAD = wire2
        badAAD[11] ^= 0x01
        XCTAssertThrowsError(try s2.receive(badAAD))
        let pkt2 = try s2.receive(wire2)
        XCTAssertEqual(pkt2.timestamp, 0xDEAD_BEEF)
        XCTAssertEqual(pkt2.samples, Self.hex("210a00112233445566"))

        // 3. 最短 36 字节合法包（0 字节密文 + 16 字节标签 + 8 字节随机数）。
        let s3 = CarPlayAudioStream(sharedSecret: secret, connectionID: 42)
        let wire3 = Self.hex(
            "8060000000000000000000006e9faa3ba7b60c667983a406d91da7850000000000000000")
        XCTAssertEqual(wire3.count, 36)
        let pkt3 = try s3.receive(wire3)
        XCTAssertEqual(pkt3.timestamp, 0)
        XCTAssertTrue(pkt3.samples.isEmpty)
    }

    func testUplinkMicrophoneWireBytesMatchIndependentRFC8439Vectors() throws {
        let mic = MicrophonePacketizer(sharedSecret: secret, connectionID: 42)
        let pcm = Self.hex("7fff80000001fffe")
        let wire0 = try mic.seal(pcm, frames: 960)
        let wire1 = try mic.seal(pcm, frames: 960)
        XCTAssertEqual(
            wire0,
            Self.hex(
                "806400000000000000000000eb74b6e3a198c842f197b393768844eebde6d80054b4d2ad0000000000000000"))
        XCTAssertEqual(
            wire1,
            Self.hex(
                "80640001000003c0000000004a8493db15af3eac5baf194e6c121a7b6d830e01a625ec1e0100000000000000"))
    }

    func testAllSeventeenAudioFormatBitsAndInfoProfilesMatchReference() throws {
        let table: [(UInt64, CarPlayAudioFormat.Codec, Int, Int)] = [
            (4, .pcm, 8000, 1), (8, .pcm, 8000, 2),
            (16, .pcm, 16000, 1), (32, .pcm, 16000, 2),
            (64, .pcm, 24000, 1), (128, .pcm, 24000, 2),
            (256, .pcm, 32000, 1), (512, .pcm, 32000, 2),
            (1024, .pcm, 44100, 1), (2048, .pcm, 44100, 2),
            (16384, .pcm, 48000, 1), (32768, .pcm, 48000, 2),
            (0x40_0000, .aacLC, 44100, 2), (0x80_0000, .aacLC, 48000, 2),
            (0x1000_0000, .opus, 16000, 1), (0x2000_0000, .opus, 24000, 1),
            (0x4000_0000, .opus, 48000, 1),
        ]
        for (bits, codec, rate, ch) in table {
            let parsed = try CarPlayAudioFormat(bits: bits)
            XCTAssertEqual(parsed.codec, codec, "bits=0x\(String(bits, radix: 16))")
            XCTAssertEqual(parsed.sampleRate, rate, "bits=0x\(String(bits, radix: 16))")
            XCTAssertEqual(parsed.channels, ch, "bits=0x\(String(bits, radix: 16))")
        }
        // /info 里宣告的 9 组掩码中每一个置位都必须能解成有效格式；组合多位的本身拒绝。
        let infoMasks: [UInt64] = [
            0x8854, 0x54, 0x8800, 0x3000_0050, 0x4000_8800, 0x7000_0150, 0x2000_0040, 0xC0_0000,
        ]
        for mask in infoMasks {
            XCTAssertThrowsError(try CarPlayAudioFormat(bits: mask), "组合掩码不应直接过：0x\(String(mask, radix: 16))")
            var bit: UInt64 = 1
            while bit <= mask {
                if mask & bit != 0 { _ = try CarPlayAudioFormat(bits: bit) }
                bit <<= 1
            }
        }
        XCTAssertThrowsError(try CarPlayAudioFormat(bits: 0))
    }

    private static func hex(_ text: String) -> Data {
        var out = Data()
        out.reserveCapacity(text.count / 2)
        var i = text.startIndex
        while i < text.endIndex {
            let next = text.index(i, offsetBy: 2)
            out.append(UInt8(text[i..<next], radix: 16)!)
            i = next
        }
        return out
    }
}
