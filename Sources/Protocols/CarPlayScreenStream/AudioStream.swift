// 本文件的一部分代码改写自开源项目 CarWithin（https://github.com/xmz28/CarWithin，对照的提交 cffbf58）的
// `Sources/TDSCarKitCore/AudioStream.swift`。那个文件的文件头原文（许可标识、出处说明照抄）：
//
//     // SPDX-License-Identifier: GPL-3.0-or-later
//     // AirPlay RTP audio layout adapted from PlayPort AudioStream.kt.
//
// 改写自上游的文件一览见仓库根目录的 `THIRD_PARTY_NOTICES.md`。

import CarPlayCrypto
import CastLinkCore
import Foundation

/// CarPlay/AirPlay 音频格式位标志（SETUP 协商里的 audioFormat 位）。
public struct CarPlayAudioFormat: Equatable, Sendable {
    public enum Codec: Equatable, Sendable { case pcm, aacLC, opus }
    public let sampleRate: Int
    public let channels: Int
    public let codec: Codec

    public init(bits: UInt64) throws {
        if bits == 0x40_0000 || bits == 0x80_0000 {
            sampleRate = bits == 0x40_0000 ? 44100 : 48000
            channels = 2
            codec = .aacLC
            return
        }
        if let rate = [UInt64(0x1000_0000): 16000, 0x2000_0000: 24000, 0x4000_0000: 48000][bits] {
            sampleRate = rate
            channels = 1
            codec = .opus
            return
        }
        let pcm: [UInt64: (Int, Int)] = [
            4: (8000, 1), 8: (8000, 2), 16: (16000, 1), 32: (16000, 2),
            64: (24000, 1), 128: (24000, 2), 256: (32000, 1), 512: (32000, 2),
            1024: (44100, 1), 2048: (44100, 2), 16384: (48000, 1), 32768: (48000, 2),
        ]
        guard let format = pcm[bits] else { throw ProtocolError.malformed("不支持的音频格式位 \(bits)") }
        sampleRate = format.0
        channels = format.1
        codec = .pcm
    }
}

/// 下行音频（手机 → 接收端）RTP 解密，允许 64 包重排窗口、拒绝重放。
///
/// 包布局：`[0]=0x80 [1]载荷类型 [2..4)序号(BE) [4..8)时间戳(BE) [8..12)SSRC |
/// 密文 | tag(16) | nonce 低 8 字节(小端计数器)`；
/// ChaChaPoly nonce = 4 个零 + 尾部 8 字节，AAD = `[4..12)`；
/// 密钥 = HKDF-SHA512(配对密钥, "DataStream-Salt{connID}", "DataStream-Output-Encryption-Key")。
public final class CarPlayAudioStream {
    public struct Packet: Equatable, Sendable {
        public let timestamp: UInt32
        public let samples: Data
    }

    private let key: Data
    private var highestNonce: UInt64?
    private var seen: UInt64 = 0

    public init(sharedSecret: Data, connectionID: UInt64) {
        key = CarPlayCrypto.hkdfSHA512(
            ikm: sharedSecret,
            salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8),
            count: 32)
    }

    public func receive(_ data: Data) throws -> Packet {
        guard (36...65507).contains(data.count), data[data.startIndex] == 0x80 else {
            throw ProtocolError.malformed("音频 RTP 头非法")
        }
        let shortNonce = Data(data.suffix(8))
        let nonce = (0..<8).reduce(UInt64(0)) {
            $0 | (UInt64(shortNonce[shortNonce.startIndex + $1]) << ($1 * 8))
        }
        if let highestNonce, nonce <= highestNonce {
            let distance = highestNonce - nonce
            guard distance < 64, seen & (UInt64(1) << distance) == 0 else {
                throw ProtocolError.malformed("重放的音频包")
            }
        }
        let base = data.startIndex
        // 直接传切片（chachaPolyOpen 泛型接受 DataProtocol），省掉 aad/密文/标签的预拷贝。
        let aad = data[(base + 4)..<(base + 12)]
        let samples = try CarPlayCrypto.chachaPolyOpen(
            key: key, nonce: Data(count: 4) + shortNonce, aad: aad,
            ciphertext: data.dropFirst(12).dropLast(24),
            tag: data.dropLast(8).suffix(16))
        if let highestNonce {
            if nonce > highestNonce {
                let distance = nonce - highestNonce
                seen = distance >= 64 ? 1 : (seen << distance) | 1
                self.highestNonce = nonce
            } else {
                seen |= UInt64(1) << (highestNonce - nonce)
            }
        } else {
            highestNonce = nonce
            seen = 1
        }
        let timestamp = (0..<4).reduce(UInt32(0)) {
            ($0 << 8) | UInt32(data[base + 4 + $1])
        }
        return Packet(timestamp: timestamp, samples: samples)
    }
}

/// 上行麦克风（接收端 → 手机）RTP 封包；与下行用不同的 HKDF 标签与计数器。
public final class MicrophonePacketizer {
    private let key: Data
    private var sequence: UInt16 = 0
    private var timestamp: UInt32 = 0
    private var counter: UInt64 = 0

    public init(sharedSecret: Data, connectionID: UInt64) {
        key = CarPlayCrypto.hkdfSHA512(
            ikm: sharedSecret,
            salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Input-Encryption-Key".utf8),
            count: 32)
    }

    public func seal(_ pcm: Data, frames: UInt32) throws -> Data {
        guard !pcm.isEmpty, pcm.count <= 64000, frames > 0, counter < UInt64.max else {
            throw ProtocolError.malformed("麦克风包尺寸/计数器非法")
        }
        let header = Data([
            0x80, 100,
            UInt8(truncatingIfNeeded: sequence >> 8), UInt8(truncatingIfNeeded: sequence),
            UInt8(truncatingIfNeeded: timestamp >> 24), UInt8(truncatingIfNeeded: timestamp >> 16),
            UInt8(truncatingIfNeeded: timestamp >> 8), UInt8(truncatingIfNeeded: timestamp),
            0, 0, 0, 0,
        ])
        let shortNonce = Data(
            stride(from: 0, through: 56, by: 8).map { UInt8(truncatingIfNeeded: counter >> $0) })
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: Data(count: 4) + shortNonce, aad: header.suffix(8), plaintext: pcm)
        counter += 1
        sequence &+= 1
        timestamp &+= frames
        return header + sealed.ciphertext + sealed.tag + shortNonce
    }
}
