import CastLinkPorts
import Foundation

/// 转换之后要什么样的声音。默认跟采集到的一样（只换排法）；弱网时可以要得少一些给画面让路。
public struct PCMOutputShape: Sendable, Equatable {
    /// 输出几个声道：1 或 2。nil = 跟输入走（输入多于 2 个声道时只留前两个）。
    /// 2 声道降成 1 声道取左右的平均；1 声道要成 2 声道就左右各放一份。
    public var channels: Int?
    /// 采样率降到输入的几分之一：1（不变）到 4。先低通再抽取。输入的采样率除不尽时不降。
    public var rateDivisor: Int

    public init(channels: Int? = nil, rateDivisor: Int = 1) {
        self.channels = channels.map { min(2, max(1, $0)) }
        self.rateDivisor = min(4, max(1, rateDivisor))
    }

    /// 采集到什么样就出什么样。
    public static let asCaptured = PCMOutputShape()
}

/// 一块转换好的声音：16 位小端有符号整数、各声道交错——`AudioFrame` 的 `.pcm` 就是这种排法。
public struct PCMChunk: Sendable, Equatable {
    public var sampleRate: Int
    public var channels: Int
    /// 第一帧的时间戳（纳秒）。
    public var ptsNanos: Int64
    public var samples: Data

    public init(sampleRate: Int, channels: Int, ptsNanos: Int64, samples: Data) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.ptsNanos = ptsNanos
        self.samples = samples
    }

    public var frameCount: Int { samples.count / (2 * max(1, channels)) }
}

/// 把采集到的任何一种线性 PCM 排法换成 `PCMChunk` 的那一种。纯逻辑，不碰平台。
///
/// 做的事：换字节序；整数取有效位里最高的 16 位；浮点夹到 ±1 再取整；每声道一段的拼成交错；
/// 多于 2 个声道只留前两个；按 `PCMOutputShape` 合并声道、降采样率。
///
/// 不做任意比例的重采样：会收声音的接收端 8–48 kHz 都收（真接收端上量过），没有必要。
/// 只做整数倍的降采样，给弱网时让出码率用。
///
/// 同一个转换器只喂同一路声音，按采集的先后喂。格式中途变了（采样率、声道数）就从头开始：
/// 降采样攒着的那一小段作废。时间戳跳变不作废，照常接着算。
public struct PCMConverter: Sendable {
    public enum Rejection: Error, Sendable, Equatable {
        /// 这一块自相矛盾（段数、字节数和格式、帧数对不上）。
        case inconsistent(String)
        /// 这种排法不认。
        case unsupported(String)
    }

    public let output: PCMOutputShape
    private var decimator: Decimator?

    public init(output: PCMOutputShape = .asCaptured) {
        self.output = output
    }

    /// 这种排法不认的原因；认就是 nil。
    public static func unsupportedReason(_ format: PCMFormat) -> String? {
        let bits = format.bytesPerSample * 8
        switch format.kind {
        case .signedInteger:
            guard (2...4).contains(format.bytesPerSample) else {
                return "整数样本只认 2、3、4 字节，这里是 \(format.bytesPerSample) 字节"
            }
            guard (16...bits).contains(format.validBits) else {
                return "整数样本的有效位数须在 16 到 \(bits) 之间，这里是 \(format.validBits)"
            }
        case .float:
            guard
                (format.validBits == 32 && format.bytesPerSample == 4)
                    || (format.validBits == 64 && format.bytesPerSample == 8)
            else {
                return "浮点样本只认 32 位装 4 字节、64 位装 8 字节，这里是 \(format.validBits) 位装 \(format.bytesPerSample) 字节"
            }
        }
        return nil
    }

    /// 转一块。降采样时，太小的一块可能还凑不出一个输出样本，那时返回 nil（不是错）。
    public mutating func convert(_ chunk: CapturedAudio) throws -> PCMChunk? {
        if let problem = chunk.inconsistency { throw Rejection.inconsistent(problem) }
        let format = chunk.format
        if let reason = Self.unsupportedReason(format) { throw Rejection.unsupported(reason) }

        let kept = min(2, format.channels)
        var decoded: [[Int16]] = []
        for channel in 0..<kept {
            switch format.layout {
            case .interleaved:
                decoded.append(
                    Self.decode(
                        chunk.buffers[0], offset: channel * format.bytesPerSample,
                        stride: format.channels * format.bytesPerSample, count: chunk.frameCount,
                        format: format))
            case .planar:
                decoded.append(
                    Self.decode(
                        chunk.buffers[channel], offset: 0, stride: format.bytesPerSample,
                        count: chunk.frameCount,
                        format: format))
            }
        }
        let channels = output.channels ?? kept
        let mixed = Self.mix(decoded, into: channels)

        let divisor = format.sampleRate % output.rateDivisor == 0 ? output.rateDivisor : 1
        guard divisor > 1 else {
            decimator = nil
            return PCMChunk(
                sampleRate: format.sampleRate, channels: channels, ptsNanos: chunk.ptsNanos,
                samples: Self.littleEndianBytes(mixed))
        }
        if decimator?.matches(sampleRate: format.sampleRate, channels: channels, divisor: divisor) != true {
            decimator = Decimator(sampleRate: format.sampleRate, channels: channels, divisor: divisor)
        }
        guard let reduced = decimator?.push(mixed, ptsNanos: chunk.ptsNanos) else { return nil }
        return PCMChunk(
            sampleRate: format.sampleRate / divisor, channels: channels, ptsNanos: reduced.ptsNanos,
            samples: Self.littleEndianBytes(reduced.samples))
    }

    /// 从头开始：降采样攒着的那一小段作废。
    public mutating func reset() {
        decimator = nil
    }

    // MARK: 读样本

    /// 从一段内存里每隔 `stride` 字节读一个样本，共 `count` 个，各自换成 16 位整数。
    private static func decode(_ data: Data, offset: Int, stride: Int, count: Int, format: PCMFormat)
        -> [Int16]
    {
        let size = format.bytesPerSample
        let bigEndian = format.byteOrder == .big
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Int16] in
            var samples = [Int16](repeating: 0, count: count)
            for index in 0..<count {
                let start = offset + index * stride
                var bits: UInt64 = 0
                for byte in 0..<size {
                    let value = UInt64(raw[start + (bigEndian ? byte : size - 1 - byte)])
                    bits = (bits << 8) | value
                }
                samples[index] = sample(fromBits: bits, format: format)
            }
            return samples
        }
    }

    /// `bits` 的低 `bytesPerSample × 8` 位是按字节序拼好的一个样本。
    static func sample(fromBits bits: UInt64, format: PCMFormat) -> Int16 {
        let width = format.bytesPerSample * 8
        switch format.kind {
        case .signedInteger:
            let container = Int64(bitPattern: bits << UInt64(64 - width)) >> Int64(64 - width)
            // 取有效位里最高的 16 位。有效位靠高位（或占满容器）时它们在容器的最高处；靠低位时在第
            // `validBits − 16` 位起的 16 位——只取这 16 位，容器高位上是什么都不影响结果。
            let shift = format.validBits == width || format.alignedHigh ? width - 16 : format.validBits - 16
            return Int16(truncatingIfNeeded: container >> Int64(shift))
        case .float:
            let value =
                width == 32
                ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits))) : Double(bitPattern: bits)
            return sample(fromFloat: value)
        }
    }

    /// 满幅 ±1 的浮点 → 16 位整数：超出的夹住，不是数的当作 0。
    static func sample(fromFloat value: Double) -> Int16 {
        guard !value.isNaN else { return 0 }
        return Int16((min(1, max(-1, value)) * 32767).rounded())
    }

    // MARK: 声道

    /// 一到两个声道的样本 → `channels` 个声道交错。
    private static func mix(_ decoded: [[Int16]], into channels: Int) -> [Int16] {
        let left = decoded[0]
        guard channels == 2 else {
            guard decoded.count == 2 else { return left }
            let right = decoded[1]
            // 左右平均；和为奇数时向下取整。
            return left.indices.map { Int16(truncatingIfNeeded: (Int32(left[$0]) + Int32(right[$0])) >> 1) }
        }
        let right = decoded.count == 2 ? decoded[1] : left
        var interleaved = [Int16](repeating: 0, count: left.count * 2)
        for index in left.indices {
            interleaved[index * 2] = left[index]
            interleaved[index * 2 + 1] = right[index]
        }
        return interleaved
    }

    private static func littleEndianBytes(_ samples: [Int16]) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            for (index, sample) in samples.enumerated() {
                let bits = UInt16(bitPattern: sample)
                raw[index * 2] = UInt8(truncatingIfNeeded: bits)
                raw[index * 2 + 1] = UInt8(truncatingIfNeeded: bits >> 8)
            }
        }
        return data
    }
}

/// 整数倍降采样：先低通（加窗 sinc 的 FIR），再每 `divisor` 帧取一帧。
///
/// 滤波器：`32 × divisor + 1` 个系数，汉明窗，截止在输出奈奎斯特频率的 92%，直流增益 1。
/// 48 kHz 降到 24 kHz 时大约 9.8 kHz 以下不衰减，12 kHz 以上压到 −50 dB 上下。
///
/// 输出与输入对齐：第 m 个输出对应第 `m × divisor` 个输入帧（滤波器向后多看半个窗，所以每次喂进来的
/// 最后半个窗——降一半时是 16 帧——要等下一块到了才出得来）。
struct Decimator: Sendable {
    let sampleRate: Int
    let channels: Int
    let divisor: Int
    private let taps: [Double]
    /// 还用得着的输入帧（交错）。开头垫了半个窗的零，让第 0 个输出对准第 0 个输入帧。
    private var window: [Int16]
    /// `window` 的第一帧是垫零之后的第几帧。
    private var windowStart = 0
    /// 下一个要出的输出帧的序号。
    private var nextOutput = 0
    /// 至今收到的输入帧数。
    private var received = 0

    init(sampleRate: Int, channels: Int, divisor: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.divisor = divisor
        taps = Self.lowPass(divisor: divisor)
        window = [Int16](repeating: 0, count: (taps.count - 1) / 2 * channels)
    }

    func matches(sampleRate: Int, channels: Int, divisor: Int) -> Bool {
        self.sampleRate == sampleRate && self.channels == channels && self.divisor == divisor
    }

    static func lowPass(divisor: Int) -> [Double] {
        let count = 32 * divisor + 1
        let center = Double(count - 1) / 2
        let cutoff = 0.46 / Double(divisor)
        var taps = (0..<count).map { index -> Double in
            let x = Double(index) - center
            let sinc = x == 0 ? 2 * cutoff : sin(2 * Double.pi * cutoff * x) / (Double.pi * x)
            let hamming = 0.54 - 0.46 * cos(2 * Double.pi * Double(index) / Double(count - 1))
            return sinc * hamming
        }
        let sum = taps.reduce(0, +)
        taps = taps.map { $0 / sum }
        return taps
    }

    /// 喂一块交错的样本，取出这一块让它出得来的输出。一个都出不来返回 nil。
    /// - Parameter ptsNanos: 这一块第一帧的时间戳。
    mutating func push(_ samples: [Int16], ptsNanos: Int64) -> (samples: [Int16], ptsNanos: Int64)? {
        let firstInput = received
        received += samples.count / channels
        window.append(contentsOf: samples)

        let available = windowStart + window.count / channels
        let firstOutput = nextOutput
        var produced: [Int16] = []
        while nextOutput * divisor + taps.count <= available {
            let base = (nextOutput * divisor - windowStart) * channels
            for channel in 0..<channels {
                var sum = 0.0
                for (index, tap) in taps.enumerated() {
                    sum += tap * Double(window[base + index * channels + channel])
                }
                produced.append(Int16(min(32767, max(-32768, sum.rounded()))))
            }
            nextOutput += 1
        }
        // 下一个输出用不着的旧帧丢掉。
        let obsolete = nextOutput * divisor - windowStart
        if obsolete > 0 {
            window.removeFirst(min(window.count, obsolete * channels))
            windowStart += obsolete
        }
        guard !produced.isEmpty else { return nil }
        // 第 m 个输出对准第 m × divisor 个输入帧；它可能落在上一块里，时间戳按这一块的往回推。
        let offsetFrames = Int64(firstOutput * divisor - firstInput)
        return (produced, ptsNanos + offsetFrames * 1_000_000_000 / Int64(sampleRate))
    }
}
