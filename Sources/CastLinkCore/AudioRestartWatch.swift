import CastLinkPorts
import Foundation

/// 声音被接收端别的音源占着的时候（`SinkAudioOutput.displaced`），认「内容源的音乐停了一阵又开始了」。
///
/// 接收端把声音让给它自己别的音源之后不会主动还回来，别的音源停了它也不说（亿连真接收端实测）。要把
/// 出声的权拿回来，得手机这一头在播放器重新开始播放——暂停之后再播、切歌重建了那一路——的时候重新向车机
/// 声明声音，不去理会「声音被拿走了」那句通知。这里就这样做：被占着的时候音乐那几路
/// **`quietBeforeRestart` 以上没有响的声音，之后又响了**，编排器就照 `resumeAudio()` 办。
///
/// 本端看不到手机上播放器的状态，只看得到它交来的声音，所以「重新开始」是从声音里
/// 认的——
/// - 「静」「响」看的是包里的样本（`PCMLoudness`），不是来没来包：手机暂停的时候可能照样按满速交全是零的包，
///   也可能把那一路拆了、一包都不来，两种都算静；
/// - 时刻是包到这里的时刻：真手机的音乐 0.4 秒一批地来，两批之间本来就隔着几百毫秒，所以「静」至少要 1 秒；
/// - 一直在响的不算（声音被占的那一刻它多半正响着：从那一刻起算）；一首歌的头尾要是有 1 秒以上的静音，会被
///   当成「切歌」并触发重新声明声音；
/// - 只看音乐那几路。播报（`AudioFrame.Lane.alternate`）是另一回事：它本来就照发，不该顺带把音乐带回来。
///
/// 这一条不靠内容源那一头的配合（车载界面的源让手机暂停、手机来要主声音，见
/// `ProjectionSource.setReceiverHoldsAudio`）：那一头在真手机上不起作用时，这一条照样成立。
///
/// 编排器的发帧循环在自己的任务里叫，别的在编排器里叫，所以自己带锁。没被占着的时候每一包声音只多一次
/// 加锁，不看样本。
final class AudioRestartWatch: @unchecked Sendable {
    /// 音乐这么久没有响的声音，再响才算「重新开始」。
    static let quietBeforeRestart = TimeSpan.seconds(1)

    private let lock = NSLock()
    private var clock: (any TimeSource)?
    /// 从什么时刻起在等（声音被占的那一刻）；nil 是没在等。
    private var armedAt: Instant?
    /// 音乐最近一次有响的声音是什么时刻。开始等的那一刻算一次：那时它多半正响着。
    private var lastSoundAt: Instant?

    /// 一次投屏开始：时刻从这只钟上读。
    func begin(clock: any TimeSource) {
        lock.withLock {
            self.clock = clock
            armedAt = nil
            lastSoundAt = nil
        }
    }

    /// 这一次投屏收场了。
    func end() {
        lock.withLock {
            clock = nil
            armedAt = nil
        }
    }

    /// 声音被接收端别的音源占了：开始等。已经在等的不从头算。
    func arm() {
        lock.withLock {
            guard armedAt == nil, let now = clock?.now() else { return }
            armedAt = now
            lastSoundAt = now
        }
    }

    /// 不等了（声音回来了、上层要求停着）。
    func disarm() {
        lock.withLock { armedAt = nil }
    }

    /// 内容源来了一包声音。它是「音乐停了一阵之后又响」的头一包就返回之前静了多久，并且不再等——叫的人
    /// 接着去恢复声音；别的时候返回 nil。
    func musicRestarts(with frame: AudioFrame) -> TimeSpan? {
        lock.withLock {
            guard let armedAt, let now = clock?.now() else { return nil }
            guard frame.encoding == .pcm, frame.lane != .alternate else { return nil }
            guard PCMLoudness.of(frame.payload) == .audible else { return nil }
            let quiet = now.nanos - (lastSoundAt ?? armedAt).nanos
            lastSoundAt = now
            guard quiet >= Self.quietBeforeRestart.nanos else { return nil }
            self.armedAt = nil
            return TimeSpan(nanos: quiet)
        }
    }
}
