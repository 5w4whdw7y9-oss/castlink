import CastLinkPorts
import Foundation

/// 虚拟车机的声音滞后量模型：按排队模型估算「声音滞后量」。
///
/// 这是虚拟车机的排队模型，不是量出来的（照我们对真接收端的了解摆的）：声音数据包进一条队列，按实时放音；
/// 无预缓冲（来一包就放）、不跳过（积压多少就晚多少）；队列满 200 包（20 毫秒一包约 4 秒；
/// 200 包上限未在真接收端上验证）时丢弃新包；队空记断音、新包一到接着放；新的 AudioStart 清空队列残包。
///
/// 在该模型下，手机这一侧发送卡顿或重连补发积压的旧声音会直接体现在声音滞后量上。
/// 这里把它记成一个数：**滞后量 = 已经收下、还没放出来的声音有多长**。手机按实时节奏发的时候它在一个包长上下；
/// 性质用例据此断言「任何卡顿、重连之后，滞后量几秒内回到余量附近」。
///
/// 纯计算，时间由调用方给（`VirtualEasyConnCar` 用它的时钟喂）。模型未细化的部分：播放器自身的短缓冲
/// （常数级）、失去声音焦点期间的队列处理（虚拟车机在该期间直接丢包）以及按音频类型分队列
/// （这里仅建模单条音乐队列）。
public struct CarAudioPlayout: Sendable {
    /// 虚拟车机音乐队列模型的默认上限（包数；200 包上限未在真接收端上验证）。
    public static let defaultQueueLimit = 200
    /// 断音不到这么久的不计次数（只累计时长）：按实时发的时候，上一包刚放完、下一包同时到，差出来的零头不算断音。
    public static let audibleGap = TimeSpan.milliseconds(5)

    public struct Report: Sendable, Equatable {
        /// 声音滞后量：已经收下、还没放出来的声音有多长。
        public var lag: TimeSpan
        /// 滞后量到过的最大值（从上一次 `resetPeak` 起）。
        public var peakLag: TimeSpan
        /// 队列里等着的包数（正在放的那一包也算）。
        public var queuedPackets: Int
        /// 收下的包数（被丢掉的不算）。
        public var acceptedPackets: Int
        /// 队列满了被丢掉的包数。
        public var droppedByFullQueue: Int
        /// 已经放出来的声音总时长。
        public var played: TimeSpan
        /// 断音的次数（队列放空之后又来了包，中间空了不少于 `audibleGap`）。
        public var underruns: Int
        /// 断音的总时长（含不计次数的零头）。
        public var silence: TimeSpan
        /// 最长的一次断音。
        public var longestGap: TimeSpan
    }

    private let queueLimit: Int
    /// 每秒多少字节（采样率 × 声道数 × 每个采样的字节数）。
    private var bytesPerSecond = 48000 * 2 * 2
    /// 等着放的各包的时长（纳秒）；`head` 之前的已经放完。
    private var queue: [Int64] = []
    private var head = 0
    /// 正在放的那一包已经放了多少。
    private var headPlayed: Int64 = 0
    private var queuedNanos: Int64 = 0
    private var lastAdvance: Int64?
    /// 队列是什么时候放空的；没空、或者还没放过声音时为 nil。
    private var emptySince: Int64?
    private var playedNanos: Int64 = 0
    private var peakNanos: Int64 = 0
    private var accepted = 0
    private var dropped = 0
    private var underruns = 0
    private var silenceNanos: Int64 = 0
    private var longestGapNanos: Int64 = 0

    public init(queueLimit: Int = CarAudioPlayout.defaultQueueLimit) {
        self.queueLimit = max(1, queueLimit)
    }

    /// 收到 AudioStart：播放器按这个格式（重新）起来，队列里的残包清掉。这之后的第一包不算断音之后来的。
    ///
    /// - Parameter bytesPerSample: 每个采样几个字节（16 位是 2）。
    public mutating func start(sampleRate: Int, channels: Int, bytesPerSample: Int = 2, at now: Instant) {
        advance(to: now)
        bytesPerSecond = max(1, sampleRate * channels * bytesPerSample)
        clearQueue()
    }

    /// 会话断了：播放器停掉、清空（真车在整条连接断开时才释放播放器）。
    public mutating func flush(at now: Instant) {
        advance(to: now)
        clearQueue()
    }

    private mutating func clearQueue() {
        queue.removeAll(keepingCapacity: true)
        head = 0
        headPlayed = 0
        queuedNanos = 0
        emptySince = nil
    }

    /// 来了一包声音数据。返回收没收下：队列满了的丢掉，返回 false。
    public mutating func accept(bytes: Int, at now: Instant) -> Bool {
        advance(to: now)
        if let since = emptySince {
            let gap = now.nanos - since
            silenceNanos += gap
            longestGapNanos = max(longestGapNanos, gap)
            if gap >= Self.audibleGap.nanos { underruns += 1 }
            emptySince = nil
        }
        guard queue.count - head < queueLimit else {
            dropped += 1
            return false
        }
        let duration = Int64(max(0, bytes)) &* 1_000_000_000 / Int64(bytesPerSecond)
        queue.append(duration)
        queuedNanos += duration
        accepted += 1
        peakNanos = max(peakNanos, queuedNanos)
        return true
    }

    /// 从这一刻起重新记滞后量的最大值（比如一次卡顿过去之后，看它之后还回不回得来）。
    public mutating func resetPeak(at now: Instant) {
        advance(to: now)
        peakNanos = queuedNanos
    }

    /// 此刻的读数。
    public func report(at now: Instant) -> Report {
        var copy = self
        copy.advance(to: now)
        return Report(
            lag: TimeSpan(nanos: copy.queuedNanos), peakLag: TimeSpan(nanos: copy.peakNanos),
            queuedPackets: copy.queue.count - copy.head, acceptedPackets: copy.accepted,
            droppedByFullQueue: copy.dropped, played: TimeSpan(nanos: copy.playedNanos),
            underruns: copy.underruns, silence: TimeSpan(nanos: copy.silenceNanos),
            longestGap: TimeSpan(nanos: copy.longestGapNanos))
    }

    /// 播放器按实时往前放到 `now`。
    private mutating func advance(to now: Instant) {
        guard let last = lastAdvance else {
            lastAdvance = now.nanos
            return
        }
        var budget = now.nanos - last
        guard budget > 0 else { return }
        lastAdvance = now.nanos
        while budget > 0, head < queue.count {
            let left = queue[head] - headPlayed
            if left <= budget {
                budget -= left
                playedNanos += left
                queuedNanos -= left
                head += 1
                headPlayed = 0
            } else {
                headPlayed += budget
                playedNanos += budget
                queuedNanos -= budget
                budget = 0
            }
        }
        if head == queue.count {
            // 放空了：记下是哪一刻空的（还没放过声音的不算）。
            if head > 0, emptySince == nil { emptySince = now.nanos - budget }
            queue.removeAll(keepingCapacity: true)
            head = 0
        } else if head > 256 {
            queue.removeFirst(head)
            head = 0
        }
    }
}
