import CastLinkCore
import CastLinkPorts
import Foundation

/// 正在投的这一次此刻的状态，给人看的：画面多大码率、多少帧；送出去多少幅、
/// 我们自己丢了多少、积着多少；声音哪几路在出声。界面订着的时候每秒一份（`CastController.liveStats()`）。
///
/// 只给人看：控制器不拿这些数做任何判断。没有「丢包率」——连接是 TCP，网络上丢的我们看不见；这里的「丢」
/// 是我们自己决定不送的画面。
public struct LiveStats: Sendable, Equatable {
    /// 画面：内容源交出来的最近一小段（两秒）的平均，和谈成的尺寸。
    public struct Video: Sendable, Equatable {
        public var bitsPerSecond: Double
        public var framesPerSecond: Double
        /// 谈成的画面尺寸；还没谈成（正在连、正在重连）为 nil。
        public var width: Int?
        public var height: Int?

        public init(bitsPerSecond: Double, framesPerSecond: Double, width: Int? = nil, height: Int? = nil) {
            self.bitsPerSecond = bitsPerSecond
            self.framesPerSecond = framesPerSecond
            self.width = width
            self.height = height
        }
    }

    /// 传输：接收端那一头说的，这一次投屏到现在的累计（中途重连过也接着数；为换画面格式重新开始的那一趟
    /// 从头数）。
    public struct Transport: Sendable, Equatable {
        public var framesSent: Int
        /// 我们自己丢掉、没有送的画面幅数（排着的整队清掉、跳到下一个关键帧、观众跟不上）。
        public var framesDropped: Int
        public var queueClears: Int
        /// 此刻还没发出去的；接收端说不准为 nil。
        public var backlog: SinkBacklog?
        /// 积到这么多接收端就把排着的清掉（`SinkLiveStats.backlogClearsAt`，原样转过来）；没有这条线为 nil。
        public var backlogClearsAt: SinkBacklog?

        public init(
            framesSent: Int, framesDropped: Int, queueClears: Int, backlog: SinkBacklog? = nil,
            backlogClearsAt: SinkBacklog? = nil
        ) {
            self.framesSent = framesSent
            self.framesDropped = framesDropped
            self.queueClears = queueClears
            self.backlog = backlog
            self.backlogClearsAt = backlogClearsAt
        }
    }

    /// 一路声音：内容源交出来的。`lane` 是协议里的那一路（车载界面：main / alternate / mainHigh），每一路上
    /// 手机实际放什么没有实测过——界面别把它写死成「音乐」「提示音」。
    public struct AudioLane: Sendable, Equatable {
        public var lane: AudioFrame.Lane
        public var encoding: AudioFrame.Encoding
        public var sampleRate: Int
        public var channels: Int
        /// 最近一秒里这一路有没有数据。
        public var flowing: Bool

        public init(
            lane: AudioFrame.Lane, encoding: AudioFrame.Encoding, sampleRate: Int, channels: Int,
            flowing: Bool
        ) {
            self.lane = lane
            self.encoding = encoding
            self.sampleRate = sampleRate
            self.channels = channels
            self.flowing = flowing
        }
    }

    public struct Audio: Sendable, Equatable {
        /// 这一次投屏的声音此刻怎么样（不带 / 没在送 / 在送 / 被接收端别的音源占着），和快照里的是同一个。
        public var state: SessionAudio
        /// 这一次投屏里出过声的每一路，按 main、alternate、mainHigh 的次序；一路都没出过为空。
        public var lanes: [AudioLane]
        /// 接收端那头的麦克风有没有在往手机送；这一次投屏不转麦克风为 nil。
        public var microphone: MicrophoneUplink?

        public init(state: SessionAudio, lanes: [AudioLane] = [], microphone: MicrophoneUplink? = nil) {
            self.state = state
            self.lanes = lanes
            self.microphone = microphone
        }
    }

    public var video: Video
    /// 接收端说不出这些数时为 nil（界面写「—」，不写 0）。
    public var transport: Transport?
    public var audio: Audio
    /// 此刻有几位在看（车机浏览器的接收页）；别的接收端为 nil。
    public var viewers: Int?

    public init(video: Video, transport: Transport? = nil, audio: Audio, viewers: Int? = nil) {
        self.video = video
        self.transport = transport
        self.audio = audio
        self.viewers = viewers
    }
}

/// 内容源交出来的声音，按路记着：什么格式、最后一次来是什么时候。每一包声音经过时记一下（`MeteredSource`），
/// 不留数据。一次投屏一个。
final class AudioLaneMeter: @unchecked Sendable {
    private struct Seen {
        var encoding: AudioFrame.Encoding
        var sampleRate: Int
        var channels: Int
        var at: Instant
    }

    /// 一路声音这么久没有数据就算「没在出声」。
    static let quietAfter: TimeSpan = .seconds(1)

    private let lock = NSLock()
    private let clock: any TimeSource
    private var seen: [AudioFrame.Lane: Seen] = [:]

    init(clock: any TimeSource) {
        self.clock = clock
    }

    func record(_ frame: AudioFrame) {
        let now = clock.now()
        lock.withLock {
            seen[frame.lane] = Seen(
                encoding: frame.encoding, sampleRate: frame.sampleRate, channels: frame.channels, at: now)
        }
    }

    /// 出过声的每一路，按 `AudioFrame.Lane.allCases` 的次序；格式是最近一包的。
    func reading() -> [LiveStats.AudioLane] {
        let now = clock.now()
        return lock.withLock {
            AudioFrame.Lane.allCases.compactMap { lane in
                guard let last = seen[lane] else { return nil }
                return LiveStats.AudioLane(
                    lane: lane, encoding: last.encoding, sampleRate: last.sampleRate, channels: last.channels,
                    flowing: now.nanos - last.at.nanos < Self.quietAfter.nanos)
            }
        }
    }
}

/// 订着实时状态的那几位。订上 = 在看；流被丢弃、取它的任务被取消 = 不看了。每位只留最新的一份。
final class LiveStatsHub: @unchecked Sendable {
    private let lock = NSLock()
    private var watchers: [Int: AsyncStream<LiveStats>.Continuation] = [:]
    private var nextID = 0

    var hasWatchers: Bool { lock.withLock { !watchers.isEmpty } }
    var watcherCount: Int { lock.withLock { watchers.count } }

    /// `onChange` 在有人订上、有人走了之后各叫一次（不在锁里叫）。
    func subscribe(onChange: @escaping @Sendable () -> Void) -> AsyncStream<LiveStats> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = lock.withLock { () -> Int in
                nextID += 1
                watchers[nextID] = continuation
                return nextID
            }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { _ = self?.watchers.removeValue(forKey: id) }
                onChange()
            }
            onChange()
        }
    }

    func publish(_ stats: LiveStats) {
        let all = lock.withLock { Array(watchers.values) }
        for watcher in all { watcher.yield(stats) }
    }
}
