import Foundation

// 给系统 AAC 解码器的配置。纯 Swift，Linux 上照样编、照样测；用到系统解码器的在 `AppleCarPlayAudioDecoder.swift`。

enum CarPlayAACConfiguration {
    /// MPEG-4 的采样率序号表（ISO/IEC 14496-3 的 `samplingFrequencyIndex`），下标就是序号。
    private static let sampleRates = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350,
    ]

    /// AAC-LC 的解码器配置（MPEG-4 AudioSpecificConfig，2 字节）：对象类型 5 位（AAC-LC = 2）、采样率序号 4 位、
    /// 声道配置 4 位、其余 3 位为 0。线上的 AAC 是裸的帧（没有 ADTS 头），采样率和声道数不在帧里，
    /// 解码器要靠这两个字节知道。表里没有的采样率、表示不了的声道数返回 nil。
    static func audioSpecificConfig(sampleRate: Int, channels: Int) -> Data? {
        guard let index = sampleRates.firstIndex(of: sampleRate), (1...7).contains(channels) else {
            return nil
        }
        let bits = UInt16(2) << 11 | UInt16(index) << 7 | UInt16(channels) << 3
        return Data([UInt8(bits >> 8), UInt8(bits & 0xff)])
    }
}
