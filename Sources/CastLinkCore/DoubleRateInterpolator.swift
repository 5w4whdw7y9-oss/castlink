import Foundation

/// 把单声道 16 位小端 PCM 的采样率翻一倍（16 kHz → 32 kHz）：每两个采样之间补一个，再低通。
///
/// 不能只是把每个采样重复一遍、或者中间补零：那样会在原来一半采样率以上多出一份倒过来的声音（16 kHz 录的
/// 1 kHz，会在 15 kHz 上又响一次）。补完零用低通把那一份压掉。低通和 `HalfRateDecimator` 是同一个，按输出的
/// 采样率算：输出采样率的 0.18 倍以下基本不动（32 kHz 时约 5.8 kHz），0.27 倍（约 8.6 kHz）往上压掉 70 分贝
/// 以上。出来的声音里没有比输入更高的东西——采样率是翻倍了，频宽还是输入的。
/// 延迟 31 个输出采样（32 kHz 时不到 1 毫秒）。
///
/// 一包一包喂进来、长短随意：包和包之间的衔接这里记着，分几包喂和一次喂完得到的字节一模一样。
public struct DoubleRateInterpolator: Sendable {
    /// 补零之后隔一个才有一个真的采样，所以低通的系数按奇偶拆成两组，各管一个输出采样；每一组的和各自归成 1
    /// （恒定的输入出来还是那个值）。`even[j]`、`odd[j]` 乘的都是往回数第 `j` 个输入采样。
    private static let phases: (even: [Float], odd: [Float]) = {
        let all = HalfRateDecimator.coefficients
        func phase(_ start: Int) -> [Float] {
            let picked = stride(from: start, to: all.count, by: 2).map { all[$0] }
            let sum = picked.reduce(0, +)
            return picked.map { $0 / sum }
        }
        return (phase(0), phase(1))
    }()

    /// 上一包末尾的输入采样（滤波要往回看这么多个），开头当作静音。
    private var history = [Int16](repeating: 0, count: DoubleRateInterpolator.phases.even.count - 1)
    /// 上一包多出来的半个采样（奇数个字节的包）。
    private var dangling: UInt8?

    public init() {}

    /// 喂一包输入采样率的 PCM，返回翻倍之后的 PCM（每个输入采样出两个）。
    public mutating func process(_ pcm: Data) -> Data {
        var samples: [Int16] = []
        samples.reserveCapacity(pcm.count / 2 + 1)
        var low = dangling
        dangling = nil
        for byte in pcm {
            if let first = low {
                samples.append(Int16(bitPattern: UInt16(first) | UInt16(byte) << 8))
                low = nil
            } else {
                low = byte
            }
        }
        dangling = low
        guard !samples.isEmpty else { return Data() }

        let (even, odd) = Self.phases
        let reach = history.count
        let work = history + samples
        var output = Data()
        output.reserveCapacity(samples.count * 4)
        func append(_ sum: Float) {
            let bits = UInt16(bitPattern: Int16(max(-32768, min(32767, sum.rounded()))))
            output.append(UInt8(truncatingIfNeeded: bits))
            output.append(UInt8(truncatingIfNeeded: bits >> 8))
        }
        for index in samples.indices {
            // 这一个输入采样在 `work` 里的位置是 `reach + index`。
            let newest = reach + index
            var first: Float = 0
            for tap in even.indices { first += even[tap] * Float(work[newest - tap]) }
            var second: Float = 0
            for tap in odd.indices { second += odd[tap] * Float(work[newest - tap]) }
            append(first)
            append(second)
        }
        history = Array(work.suffix(reach))
        return output
    }
}
