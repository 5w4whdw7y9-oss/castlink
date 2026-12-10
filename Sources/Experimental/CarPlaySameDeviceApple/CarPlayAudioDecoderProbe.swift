import CarPlaySameDevice
import CarPlayScreenStream
import CastLinkPorts
import Foundation

/// 开始之前把压缩声音的解码器各试建一次，结果记一笔（参考实现 CarWithin 在启动时也这样试）。
///
/// 每一路声音的解码器是在流的那一段 SETUP 里建的：建不出来，那一路就不进应答。
/// 系统上到底建不建得出，不试的话要等手机连进来、要到那一路声音时才知道。这里提前试：按接收端报给手机的
/// 那几种压缩格式各建一个解码器，记 `carplay.audio.decoders`，每种格式一项，建得出是 1、建不出是 0。
///
/// 只记不挡：建不出也照常投（画面不受影响，那一路声音到时候照旧被略过）。只有 0 和 1，系统给的错误文字不记。
/// 纯 Swift：用哪个工厂由调用方给，Linux 上拿假的工厂也测得到。PCM 不用解码器，不试。
public enum CarPlayAudioDecoderProbe {
    public struct Format: Sendable, Equatable {
        /// 记录里这一项的名字。
        public let name: String
        /// SETUP 里 `audioFormat` 的值（`CarPlayAudioFormat(bits:)` 认的那一个）。
        public let bits: UInt64
    }

    public static let topic = "carplay.audio.decoders"

    /// 要试的：格式表里全部的压缩格式（AAC‑LC 两种采样率、Opus 三种）。次序就是记录里字段的次序。
    public static let formats: [Format] = [
        Format(name: "aacLC44", bits: 0x40_0000), Format(name: "aacLC48", bits: 0x80_0000),
        Format(name: "opus16", bits: 0x1000_0000), Format(name: "opus24", bits: 0x2000_0000),
        Format(name: "opus48", bits: 0x4000_0000),
    ]

    /// 每种格式建一次解码器。建出来的随手就放掉。
    public static func run(_ factory: any CarPlayAudioDecoderFactory) -> [(format: Format, built: Bool)] {
        formats.map { format in
            guard let parsed = try? CarPlayAudioFormat(bits: format.bits) else { return (format, false) }
            return (format, (try? factory.makeDecoder(format: parsed)) != nil)
        }
    }

    /// 试一遍并记一笔。返回是不是全都建得出。
    @discardableResult
    public static func note(_ factory: any CarPlayAudioDecoderFactory, to notes: (any DiagnosticNotes)?)
        -> Bool
    {
        let results = run(factory)
        notes?.record(
            DiagnosticNote(
                topic: topic,
                fields: results.map { DiagnosticNote.Field($0.format.name, $0.built ? "1" : "0") }))
        return !results.contains { !$0.built }
    }
}
