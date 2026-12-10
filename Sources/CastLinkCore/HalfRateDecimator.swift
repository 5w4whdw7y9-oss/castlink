import Foundation

/// 把单声道 16 位小端 PCM 的采样率减半（48 kHz → 24 kHz）：先低通，再两个取一个。
///
/// 不能直接隔一个丢一个：原来一半采样率以上的声音（48 kHz 时是 12 kHz 以上）会折回到下面的频段里，车里的
/// 风噪、路噪正好在那儿。所以先用一个低通把那一段压下去再抽。
///
/// 低通是 63 个系数的加窗理想低通（布莱克曼窗）：通带到输入采样率的 0.18 倍（48 kHz 时约 8.6 kHz，语音够用）
/// 基本不动，0.27 倍（约 13 kHz）往上压掉 70 分贝以上；中间那一段是过渡带，折回来落在输出的最高处。
/// 延迟 31 个输入采样（48 kHz 时 0.65 毫秒）。
///
/// 一包一包喂进来、长短随意：包和包之间的衔接这里记着，分几包喂和一次喂完得到的字节一模一样。
public struct HalfRateDecimator: Sendable {
    /// 系数个数（奇数）。
    static let taps = 63
    /// 截止频率，按输入采样率的倍数。
    static let cutoff = 0.225

    /// 低通的系数（直流增益是 1）。`DoubleRateInterpolator` 用的是同一个。
    static let coefficients: [Float] = {
        let middle = Double(taps - 1) / 2
        var values = (0..<taps).map { index -> Double in
            let offset = Double(index) - middle
            let ideal = offset == 0 ? 2 * cutoff : sin(2 * Double.pi * cutoff * offset) / (Double.pi * offset)
            let phase = 2 * Double.pi * Double(index) / Double(taps - 1)
            let window = 0.42 - 0.5 * cos(phase) + 0.08 * cos(2 * phase)
            return ideal * window
        }
        // 直流增益归一：恒定的输入出来还是那个值。
        let sum = values.reduce(0, +)
        values = values.map { $0 / sum }
        return values.map(Float.init)
    }()

    /// 上一包末尾的输入采样（滤波要往回看这么多个），开头当作静音。
    private var history = [Int16](repeating: 0, count: HalfRateDecimator.taps - 1)
    /// 到目前为止喂进来的采样数是不是奇数：决定下一包里从第几个采样开始取。
    private var consumedOdd = false
    /// 上一包多出来的半个采样（奇数个字节的包）。
    private var dangling: UInt8?

    public init() {}

    /// 喂一包输入采样率的 PCM，返回减半之后的 PCM（可能是空的：这一包里没有轮到取的采样）。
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

        let coefficients = Self.coefficients
        let reach = Self.taps - 1
        let work = history + samples
        var output = Data()
        output.reserveCapacity(samples.count + 2)
        var index = consumedOdd ? 1 : 0
        while index < samples.count {
            // 这一个采样在 `work` 里的位置是 `reach + index`，往回看 `reach` 个。
            let newest = reach + index
            var sum: Float = 0
            for tap in 0..<Self.taps {
                sum += coefficients[tap] * Float(work[newest - tap])
            }
            let clipped = Int16(max(-32768, min(32767, sum.rounded())))
            let bits = UInt16(bitPattern: clipped)
            output.append(UInt8(truncatingIfNeeded: bits))
            output.append(UInt8(truncatingIfNeeded: bits >> 8))
            index += 2
        }
        history = Array(work.suffix(reach))
        if samples.count % 2 == 1 { consumedOdd.toggle() }
        return output
    }
}
