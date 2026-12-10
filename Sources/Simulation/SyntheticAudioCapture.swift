import CastLinkPorts
import Foundation

/// 脚本化的合成声音采集：测试调 `emit` 送一块「系统采到的声音」，调 `finish` 结束采集。
///
/// 样本值是算出来的：第 n 帧、第 c 声道的值由 `sample(frame:channel:)` 给出，随便哪种排法装进去、
/// 转出来都该是这个 16 位的值——所以整条链路上的每一个样本都能逐个核对。
public final class SyntheticAudioCapture: AudioCapture, @unchecked Sendable {
    public let chunks: AsyncStream<CapturedAudio>
    private let continuation: AsyncStream<CapturedAudio>.Continuation
    private let lock = NSLock()
    private var nextFrame = 0

    public init() {
        var made: AsyncStream<CapturedAudio>.Continuation!
        chunks = AsyncStream { made = $0 }
        continuation = made
    }

    /// 第 `frame` 帧、第 `channel` 声道的样本值。帧号一路走遍 16 位的全部取值（含正负两端）。
    public static func sample(frame: Int, channel: Int) -> Int16 {
        Int16(truncatingIfNeeded: frame &* 257 &+ channel &* 12345 &+ 1)
    }

    /// 按 `format` 造一块声音送出去，帧号接着上一块往下走。返回这一块第一帧的帧号。
    @discardableResult
    public func emit(frames: Int, ptsNanos: Int64, format: PCMFormat) -> Int {
        let first = lock.withLock {
            defer { nextFrame += frames }
            return nextFrame
        }
        continuation.yield(Self.chunk(firstFrame: first, frames: frames, ptsNanos: ptsNanos, format: format))
        return first
    }

    /// 原样送出一块（造畸形的、排法不认的块时用）。
    public func emit(_ chunk: CapturedAudio) {
        continuation.yield(chunk)
    }

    public func finish() {
        continuation.finish()
    }

    /// 造一块：帧号从 `firstFrame` 起共 `frames` 帧，按 `format` 的排法装好。
    public static func chunk(firstFrame: Int, frames: Int, ptsNanos: Int64, format: PCMFormat)
        -> CapturedAudio
    {
        var buffers: [Data]
        switch format.layout {
        case .interleaved:
            var data = Data(capacity: frames * format.channels * format.bytesPerSample)
            for frame in firstFrame..<(firstFrame + frames) {
                for channel in 0..<format.channels {
                    data.append(contentsOf: bytes(of: sample(frame: frame, channel: channel), format: format))
                }
            }
            buffers = [data]
        case .planar:
            buffers = []
            for channel in 0..<format.channels {
                var data = Data(capacity: frames * format.bytesPerSample)
                for frame in firstFrame..<(firstFrame + frames) {
                    data.append(contentsOf: bytes(of: sample(frame: frame, channel: channel), format: format))
                }
                buffers.append(data)
            }
        }
        return CapturedAudio(format: format, ptsNanos: ptsNanos, frameCount: frames, buffers: buffers)
    }

    /// 帧号 `[firstFrame, firstFrame + frames)`、前 `channels` 个声道，按 16 位小端交错排好的字节：
    /// 转换正确时接收端该收到的就是它。
    public static func expectedPCM(firstFrame: Int, frames: Int, channels: Int) -> Data {
        var data = Data(capacity: frames * channels * 2)
        for frame in firstFrame..<(firstFrame + frames) {
            for channel in 0..<channels {
                let bits = UInt16(bitPattern: sample(frame: frame, channel: channel))
                data.append(UInt8(truncatingIfNeeded: bits))
                data.append(UInt8(truncatingIfNeeded: bits >> 8))
            }
        }
        return data
    }

    /// 把一个 16 位的样本值按 `format` 装成一个样本的字节。
    /// 整数：值放在有效位的最高 16 位，其余低位补零；有效位靠低位时容器的高位做符号扩展。
    /// 浮点：值除以 32767。
    public static func bytes(of value: Int16, format: PCMFormat) -> [UInt8] {
        let size = format.bytesPerSample
        var bits: UInt64
        switch format.kind {
        case .signedInteger:
            let widened = Int64(value) << Int64(format.validBits - 16)
            let placed = format.alignedHigh ? widened << Int64(size * 8 - format.validBits) : widened
            bits = UInt64(bitPattern: placed)
        case .float:
            bits =
                size == 4
                ? UInt64((Float(value) / 32767).bitPattern) : (Double(value) / 32767).bitPattern
        }
        var littleEndian: [UInt8] = []
        for _ in 0..<size {
            littleEndian.append(UInt8(truncatingIfNeeded: bits))
            bits >>= 8
        }
        return format.byteOrder == .little ? littleEndian : littleEndian.reversed()
    }
}
