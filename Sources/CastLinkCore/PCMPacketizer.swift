import CastLinkPorts
import Foundation

/// 把来多少算多少的声音切成固定时长的包。纯逻辑。
///
/// - 每包 `packetDuration` 那么长（默认 20 ms；44.1 kHz 时 882 帧）。采样率乘时长不是整数帧时向下取整。
///   真接收端上 10–100 ms 都量过能放。
/// - 每个包的时间戳是它第一帧的时间戳，按那一帧所在的那一块来算——不假定相邻两块首尾相接。
///   时间戳跳变（中间缺了一段、或往回跳）时声音照常接着切，只是记一次数。
/// - 格式变了（采样率、声道数）：攒着的不满一包的余数丢掉，从新格式的第一帧重新切。
///   两种格式的样本不能拼进同一个包。
/// - 结束时不满一包的余数丢掉（`reset()`）。
public struct PCMPacketizer: Sendable {
    public struct Stats: Sendable, Equatable {
        /// 切出去的包数。
        public var packets = 0
        /// 因为格式变化或 `reset()` 被丢掉的余数，按帧计。
        public var discardedFrames = 0
        /// 格式中途变了几次。
        public var formatChanges = 0
        /// 时间戳和上一块对不上（差出半包以上）的次数。
        public var timestampJumps = 0
        public init() {}
    }

    public let packetDuration: TimeSpan
    public private(set) var stats = Stats()

    private var sampleRate = 0
    private var channels = 0
    /// 攒着的不满一包的样本。
    private var remainder = Data()
    /// `remainder` 第一帧的时间戳。
    private var remainderPtsNanos: Int64 = 0
    /// 照上一块推算，下一块第一帧该有的时间戳。
    private var expectedPtsNanos: Int64?

    public init(packetDuration: TimeSpan = .milliseconds(20)) {
        self.packetDuration = TimeSpan(nanos: max(1_000_000, packetDuration.nanos))
    }

    /// 这个采样率下一包多少帧。
    public func framesPerPacket(sampleRate: Int) -> Int {
        max(1, Int(Int64(sampleRate) * packetDuration.nanos / 1_000_000_000))
    }

    /// 攒着还没切出去的帧数。
    public var pendingFrames: Int { channels == 0 ? 0 : remainder.count / (2 * channels) }

    /// 喂一块，取出切好的整包（可能一个都没有）。
    public mutating func append(_ chunk: PCMChunk) -> [AudioFrame] {
        guard chunk.sampleRate > 0, chunk.channels > 0, !chunk.samples.isEmpty else { return [] }
        if chunk.sampleRate != sampleRate || chunk.channels != channels {
            if sampleRate != 0 {
                stats.formatChanges += 1
                stats.discardedFrames += pendingFrames
            }
            sampleRate = chunk.sampleRate
            channels = chunk.channels
            remainder.removeAll(keepingCapacity: true)
            expectedPtsNanos = nil
        }
        let bytesPerFrame = 2 * channels
        if let expected = expectedPtsNanos, abs(chunk.ptsNanos - expected) > packetDuration.nanos / 2 {
            stats.timestampJumps += 1
        }
        expectedPtsNanos = chunk.ptsNanos + duration(ofFrames: chunk.frameCount)

        let carried = remainder.count / bytesPerFrame
        if carried == 0 { remainderPtsNanos = chunk.ptsNanos }
        // 时间戳：落在余数里的帧按余数的算，其余按这一块的算。
        let carriedPts = remainderPtsNanos
        // 这一块末尾要是带着不满一帧的零头字节，它排在缓冲的最后，下面按整帧取包、取余数时自然落在外面。
        var buffer = Data(capacity: remainder.count + chunk.samples.count)
        buffer.append(remainder)
        buffer.append(chunk.samples)

        let perPacket = framesPerPacket(sampleRate: sampleRate)
        let total = buffer.count / bytesPerFrame
        var packets: [AudioFrame] = []
        var start = 0
        while start + perPacket <= total {
            let range = (start * bytesPerFrame)..<((start + perPacket) * bytesPerFrame)
            packets.append(
                AudioFrame(
                    encoding: .pcm, payload: buffer.subdata(in: range),
                    ptsNanos: pts(
                        ofFrame: start, carried: carried, carriedPts: carriedPts, chunkPts: chunk.ptsNanos),
                    sampleRate: sampleRate, channels: channels))
            start += perPacket
        }
        stats.packets += packets.count
        remainderPtsNanos = pts(
            ofFrame: start, carried: carried, carriedPts: carriedPts, chunkPts: chunk.ptsNanos)
        remainder = buffer.subdata(in: (start * bytesPerFrame)..<(total * bytesPerFrame))
        return packets
    }

    /// 丢掉攒着的余数（声音这一路停了，或要从头开始）。
    public mutating func reset() {
        stats.discardedFrames += pendingFrames
        remainder.removeAll(keepingCapacity: true)
        expectedPtsNanos = nil
    }

    /// 拼起来的缓冲里第 `frame` 帧的时间戳：前 `carried` 帧来自余数，其余来自这一块。
    private func pts(ofFrame frame: Int, carried: Int, carriedPts: Int64, chunkPts: Int64) -> Int64 {
        frame < carried
            ? carriedPts + duration(ofFrames: frame) : chunkPts + duration(ofFrames: frame - carried)
    }

    private func duration(ofFrames frames: Int) -> Int64 {
        Int64(frames) * 1_000_000_000 / Int64(sampleRate)
    }
}
