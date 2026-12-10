import Foundation

/// 进程被冻过没有、冻了多久：**全 App 只这一处记**（`process.frozen`）。
///
/// 为什么要有：锁屏接电话、切去别的 App 时，保活要是断了，系统会把我们的进程挂起；醒来之后「投屏断了一下」
/// 「车机说我们没动静」到底是不是因为我们自己睡着了，记录里以前完全看不出（这一笔比修
/// 那几只误判的闹钟更值钱）。
///
/// 两种「睡着」分开记：
/// - `kind=suspended ms=`：设备醒着、只有我们的进程被冻住。组合根给的那只钟这时照常走，所以每秒一次的这只
///   闹钟会**晚到**；晚了 `Overslept.slack` 以上就记，`ms` 是晚了多久（比真正冻住的时长最多少一秒）。
/// - `kind=asleep ms=`：整机深睡。那只钟是停的，闹钟不会晚；拿墙上的钟对一下——两次之间墙钟比那只钟多走的
///   那一段就是睡着的时长。墙钟被人往后拨、被对时修正了几秒，会记成一笔假的 `asleep`（往前拨不记）。
/// 一次醒来各记一笔（先 `suspended` 后 `asleep`，两样都有的话）；时刻就是这条记录自己的时刻——醒来的那一下。
///
/// 只记，不判任何东西。各层自己的闹钟认「我是不是睡过头了」用 `Overslept`，为此放过一次判死的自己另记一笔。
public final class FreezeWatch: @unchecked Sendable {
    public static let topic = "process.frozen"
    /// 隔多久看一次。
    public static let every = TimeSpan.seconds(1)

    private let clock: any TimeSource
    private let wallClock: @Sendable () -> Date
    private let notes: any DiagnosticNotes
    private let lock = NSLock()
    private var running = false
    private var round = 0
    private var timer: (any CancelToken)?
    /// 上一次看的时候两只钟各是几点。
    private var lastLook: (clock: Instant, wall: Date)?

    public init(clock: any TimeSource, wallClock: @escaping @Sendable () -> Date, notes: any DiagnosticNotes)
    {
        self.clock = clock
        self.wallClock = wallClock
        self.notes = notes
    }

    deinit { timer?.cancel() }

    /// 开始看。已经在看就什么都不做。
    public func start() {
        let look = (clock.now(), wallClock())
        let round = lock.withLock { () -> Int? in
            guard !running else { return nil }
            running = true
            self.round += 1
            lastLook = look
            return self.round
        }
        if let round { arm(round) }
    }

    /// 不看了。
    public func stop() {
        let timer = lock.withLock { () -> (any CancelToken)? in
            running = false
            round += 1
            lastLook = nil
            defer { self.timer = nil }
            return self.timer
        }
        timer?.cancel()
    }

    private func arm(_ round: Int) {
        let due = clock.now().adding(Self.every)
        let token = clock.schedule(after: Self.every) { [weak self] in self?.looked(round, due: due) }
        let stale = lock.withLock { () -> Bool in
            guard running, self.round == round else { return true }
            timer = token
            return false
        }
        if stale { token.cancel() }
    }

    private func looked(_ round: Int, due: Instant) {
        let now = clock.now()
        let wall = wallClock()
        let last = lock.withLock { () -> (clock: Instant, wall: Date)? in
            guard running, self.round == round else { return nil }
            defer { lastLook = (now, wall) }
            return lastLook
        }
        guard let last else { return }
        if let late = Overslept.lateness(due: due, now: now) {
            notes.note(Self.topic, ["kind": "suspended", "ms": "\(late.nanos / 1_000_000)"])
        }
        // 墙钟比那只钟多走的那一段。毫秒以下不要；不到门槛的（对时的小修正、调度上的迟到）不记。
        let onTheWall = Int64((wall.timeIntervalSince(last.wall) * 1000).rounded())
        let onTheClock = (now.nanos &- last.clock.nanos) / 1_000_000
        let asleep = onTheWall - onTheClock
        if asleep >= Overslept.slack.nanos / 1_000_000 {
            notes.note(Self.topic, ["kind": "asleep", "ms": "\(asleep)"])
        }
        arm(round)
    }
}
