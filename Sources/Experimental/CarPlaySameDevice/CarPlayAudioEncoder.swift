import CarPlayScreenStream
import CastLinkCore
import Foundation

/// 单条 CarPlay 上行麦克风音频流的编码器端口（16-bit 小端交错 PCM → 线上载荷，保持 Opus 跨帧状态）。
public protocol CarPlayAudioStreamEncoder: Sendable {
    /// 编码一段 16-bit 小端交错 PCM（通常为 20 ms 整块），返回 0 或多个可直接交 `MicrophonePacketizer.seal` 的载荷包。
    func encode(_ pcmLE16: Data) throws -> [Data]
}

/// 按协商格式创建单流上行音频编码器的工厂端口。
public protocol CarPlayAudioEncoderFactory: Sendable {
    func makeEncoder(format: CarPlayAudioFormat) throws -> any CarPlayAudioStreamEncoder
}

/// CarPlay 线上 L16 PCM 编码器（纯 Swift，无平台依赖）：16-bit 小端交错 PCM → 16-bit 大端交错 L16（RFC 3551 §4.5.11）。
public struct CarPlayWirePCMEncoder: CarPlayAudioStreamEncoder {
    public let sampleRate: Int
    public let channels: Int

    public init(sampleRate: Int, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
    }

    public func encode(_ pcmLE16: Data) throws -> [Data] {
        guard !pcmLE16.isEmpty else { return [] }
        let frameBytes = channels * 2
        guard frameBytes > 0, pcmLE16.count % frameBytes == 0 else {
            throw ProtocolError.malformed(
                "CarPlay L16 PCM 上行帧长度不对齐：\(pcmLE16.count) 字节，每帧 \(frameBytes) 字节")
        }
        var out = Data(count: pcmLE16.count)
        pcmLE16.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                let s = src.bindMemory(to: UInt8.self)
                let d = dst.bindMemory(to: UInt8.self)
                var i = 0
                while i + 1 < s.count {
                    d[i] = s[i + 1]
                    d[i + 1] = s[i]
                    i += 2
                }
            }
        }
        return [out]
    }
}

/// 纯 Swift 默认编码器工厂：支持 `.pcm`（小端 → 大端 L16）；真机侧由苹果平台的 `AppleCarPlayAudioEncoderFactory` 补齐 Opus。
public struct PassthroughPCMAudioEncoderFactory: CarPlayAudioEncoderFactory {
    public init() {}

    public func makeEncoder(format: CarPlayAudioFormat) throws -> any CarPlayAudioStreamEncoder {
        guard format.codec == .pcm else {
            throw ProtocolError.malformed("未注入压缩音频编码器（需要编码 \(format.codec)）")
        }
        return CarPlayWirePCMEncoder(sampleRate: format.sampleRate, channels: format.channels)
    }
}
