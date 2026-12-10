import Dispatch
import Foundation

/// 用例卡住时的现场。
///
/// 走虚拟时钟的用例有一种挂法，线程栈什么都看不出来：所有任务都停在某个 `await` 上，等一件没人会来叫醒的事——
/// 没有线程卡在锁上，没有任务在跑，测试进程活着不动，直到外面的时限来杀（有过一次：虚拟车机丢了一个回包，
/// 等回包的那一句没有时限，门禁里的测试进程半小时不动；取到的栈是三条闲着的线程）。这种时候要知道的是
/// 「停在哪一步、在等什么」，只有用例和仿真件自己说得出。这里管三件事：
///
/// - **记**。最近做过的事（`mark`），和此刻开着的、没有时限的等待（`beginWaiting` / `endWaiting`）。
/// - **看**。测试进程里起一个看门的（`arm()`，用例的等待帮手头一次被用到时起）：进程连着 `quietSeconds` 秒
///   既没有新的一笔、CPU 也几乎没走，就是卡住了。在算、在轮询（`touch`）的都不算。
/// - **说**。把现场打到标准错误——开着的等待、最近的几十笔、各只虚拟钟上挂着什么、各条假链路上卡着什么——
///   然后结束进程（`abort`），不等外面的时限。
///
/// 写仿真件和用例台子时的规矩：**没有时限的 `await`（等对端回包、等对端连上来、等一个只有拨钟才会来的结果）
/// 前后用 `beginWaiting` / `endWaiting` 包着**，说清楚在等谁的什么。卡住时现场里列的就是这些。
///
/// 不在测试进程里（实验室工具、预览）`arm()` 什么都不做：它们本来就会长时间闲着。
public final class StallWatch: @unchecked Sendable {
    public static let shared = StallWatch()

    /// 进程连着这么久没有新的一笔、CPU 也几乎没走，就算卡住。环境变量 `CASTLINK_STALL_SECONDS` 可以改
    /// （连跑找挂住时给个小的数）；给 0 是不看。默认比用例里最长的那些带时限的等待（30 秒）长得多。
    public static let defaultQuietSeconds = 120.0
    /// 「几乎没走」：这段时间里用掉的 CPU 不到这段时间的这么多（一个核的 5%）。闲着的测试进程只剩几只周期
    /// 定时器在转，千分之几；有任务在算的至少是它的十几倍。
    static let idleCPUFraction = 0.05

    /// 一处开着的等待，`endWaiting` 时交回来。
    public struct Waiting: Sendable {
        fileprivate let id: Int
    }

    private let lock = NSLock()
    private var book = StallBook()
    private var samples: [StallJudge.Sample] = []
    private var quietSeconds = StallWatch.defaultQuietSeconds
    private var timer: (any DispatchSourceTimer)?
    private var armDecided = false
    private var describers: [(name: String, describe: @Sendable () -> String)] = []
    private var reported = false
    private let queue = DispatchQueue(label: "castlink.simulation.stall-watch")

    // MARK: 记

    /// 记一笔刚做过的事（一步动作、一次等待的开始和结束）。留最近的几百笔。
    public func mark(_ text: @autoclosure () -> String) {
        let now = DispatchTime.now().uptimeNanoseconds
        let line = text()
        lock.withLock { book.mark(line, at: now) }
    }

    /// 还在动：不记笔，只说明没卡住（轮询的每一轮叫一次）。
    public func touch() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { book.touch(at: now) }
    }

    /// 一处没有时限的等待开始了。`what` 说清楚在等谁的什么。等完（不管怎么完的）调 `endWaiting`。
    public func beginWaiting(_ what: @autoclosure () -> String) -> Waiting {
        let now = DispatchTime.now().uptimeNanoseconds
        let text = what()
        return Waiting(id: lock.withLock { book.begin(text, at: now) })
    }

    public func endWaiting(_ waiting: Waiting) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { book.end(waiting.id, at: now) }
    }

    /// 此刻开着的等待，一处一条，最早的在前（用例核对登记用）。
    var openWaits: [String] { lock.withLock { book.openWaits } }

    /// 包着一处没有时限的等待跑 `wait`：进去时登记，出来时（返回也好、抛错也好）销掉。
    public func waiting<T>(_ what: @autoclosure () -> String, _ wait: () async throws -> T) async rethrows
        -> T
    {
        let open = beginWaiting(what())
        defer { endWaiting(open) }
        return try await wait()
    }

    /// 现场里多说一段（比如用例那头数任务片段的设施此刻的读数）。同一个名字后登记的换掉先登记的。
    public func setDescriber(_ name: String, _ describe: @escaping @Sendable () -> String) {
        lock.withLock {
            describers.removeAll { $0.name == name }
            describers.append((name, describe))
        }
    }

    // MARK: 说

    /// 此刻的现场：开着的等待、最近的几十笔、各只虚拟钟、各条假链路、登记过的那几段。
    /// 用例的等待超时也可以把它带在失败信息里。
    public func scene() -> String {
        let now = DispatchTime.now().uptimeNanoseconds
        let (text, extra) = lock.withLock { (book.scene(at: now), describers) }
        var parts = [text, VirtualClock.describeLiveClocks()]
        if let fabrics = FaultInjectingFabric.describeLiveFabrics() { parts.append(fabrics) }
        for item in extra { parts.append("\(item.name)：\(item.describe())") }
        return parts.joined(separator: "\n")
    }

    /// 现场的短版，一行：开着的等待（有的话）和各只虚拟钟。用例里带时限的等待到点时带在失败信息后面——
    /// 是慢还是卡住了、卡的话是谁在等谁，多半看这一行就够。
    public func brief() -> String {
        let waits = lock.withLock { book.openWaits }
        let clocks = VirtualClock.describeLiveClocks()
        guard !waits.isEmpty else { return clocks }
        let listed = waits.prefix(6).joined(separator: "、") + (waits.count > 6 ? " 等 \(waits.count) 处" : "")
        return "开着的没有时限的等待：\(listed)。\(clocks)"
    }

    // MARK: 看

    /// 在测试进程里起看门的（只起一次）。不在测试进程里、或者 `CASTLINK_STALL_SECONDS=0`，什么都不做。
    public func arm() {
        // 起不起只定一次，定的那一个是头一个进来的；同时进来的别的几路直接回去。定时器源因此只造一只、造了就
        // `resume`：造出来没 `resume` 就放掉的源，libdispatch 当成用错了，进程当场结束（SIGILL）。
        let first = lock.withLock { () -> Bool in
            if armDecided { return false }
            armDecided = true
            return true
        }
        guard first else { return }
        let environment = ProcessInfo.processInfo.environment
        let asked = environment["CASTLINK_STALL_SECONDS"].flatMap { Double($0) }
        guard asked != nil || Self.isTestProcess(name: ProcessInfo.processInfo.processName, environment)
        else {
            return
        }
        let quiet = asked ?? Self.defaultQuietSeconds
        guard quiet > 0 else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        // 一秒看 4 眼就够认出几秒级的卡住；时限短的（连跑时给的）也只晚四分之一秒。
        source.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        source.setEventHandler { [weak self] in self?.look() }
        lock.withLock {
            timer = source
            quietSeconds = quiet
            book.touch(at: DispatchTime.now().uptimeNanoseconds)
        }
        source.resume()
    }

    /// 是不是在跑用例的进程里：Linux 上各测试包自己的测试程序、SwiftPM 的测试包、Mac 上的 `xctest`。
    static func isTestProcess(name: String, _ environment: [String: String]) -> Bool {
        name.hasSuffix("-test-runner") || name.hasSuffix(".xctest") || name == "xctest"
            || environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
    }

    private func look() {
        let now = DispatchTime.now().uptimeNanoseconds
        let cpu = Self.processCPUNanos()
        let stalled = lock.withLock { () -> StallJudge.Stall? in
            guard !reported else { return nil }
            samples.append(StallJudge.Sample(at: now, cpuNanos: cpu))
            let keep = UInt64((quietSeconds + 2) * 1e9)
            samples.removeAll { now > $0.at && now - $0.at > keep }
            let verdict = StallJudge.judge(
                samples: samples, lastActivity: book.lastActivity, quietSeconds: quietSeconds,
                idleCPUFraction: Self.idleCPUFraction)
            if verdict != nil { reported = true }
            return verdict
        }
        guard let stalled else { return }
        var text = "\n【卡住现场】测试进程连着 \(String(format: "%.1f", stalled.quietSeconds)) 秒没有新的一笔，"
        text += "这段时间 CPU 只走了 \(stalled.cpuMillis) 毫秒：所有任务都停着，在等一件没人来叫醒的事。\n"
        text += scene() + "\n【卡住现场完】这就结束进程（不等外面的时限）。\n"
        FileHandle.standardError.write(Data(text.utf8))
        abort()
    }

    private static func processCPUNanos() -> UInt64 {
        var spec = timespec()
        guard clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &spec) == 0 else { return 0 }
        return UInt64(spec.tv_sec) * 1_000_000_000 + UInt64(spec.tv_nsec)
    }
}

/// 现场里记的两样：最近的几百笔，和开着的等待。纯状态，拿着 `StallWatch` 的锁用。
struct StallBook {
    static let capacity = 300
    static let shownMarks = 40
    static let shownWaits = 40

    private var marks: [(at: UInt64, text: String)] = []
    private var waits: [(id: Int, since: UInt64, what: String)] = []
    private var serial = 0
    private(set) var lastActivity: UInt64 = 0

    mutating func mark(_ text: String, at now: UInt64) {
        marks.append((now, text))
        if marks.count > Self.capacity { marks.removeFirst(marks.count - Self.capacity) }
        lastActivity = max(lastActivity, now)
    }

    mutating func touch(at now: UInt64) { lastActivity = max(lastActivity, now) }

    mutating func begin(_ what: String, at now: UInt64) -> Int {
        serial += 1
        waits.append((serial, now, what))
        lastActivity = max(lastActivity, now)
        return serial
    }

    mutating func end(_ id: Int, at now: UInt64) {
        waits.removeAll { $0.id == id }
        lastActivity = max(lastActivity, now)
    }

    var openWaits: [String] { waits.map(\.what) }

    func scene(at now: UInt64) -> String {
        func ago(_ at: UInt64) -> String { String(format: "%.3f 秒前", Double(now &- at) / 1e9) }
        var lines: [String] = []
        if waits.isEmpty {
            lines.append("开着的等待：没有登记着的（卡在一处没登记的 await 上，看下面最近的几笔停在哪）")
        } else {
            lines.append("开着的等待（没有时限的，最早的在前）：")
            // 「秒前起：」这几个字门禁拿来认在等什么（Tools/ci/gate_summary.py），改了要一起改。
            for wait in waits.prefix(Self.shownWaits) {
                let seconds = String(format: "%.3f", Double(now &- wait.since) / 1e9)
                lines.append("  " + seconds + " 秒前起：" + wait.what)
            }
            if waits.count > Self.shownWaits { lines.append("  ……一共 \(waits.count) 处") }
        }
        if marks.isEmpty {
            lines.append("最近的几笔：一笔都没有")
        } else {
            let shown = marks.suffix(Self.shownMarks)
            lines.append("最近的 \(shown.count) 笔（最后一笔在最下面）：")
            for mark in shown { lines.append("  \(ago(mark.at))  \(mark.text)") }
        }
        return lines.joined(separator: "\n")
    }
}

/// 看门的那一眼怎么判。纯计算。
enum StallJudge {
    struct Sample: Equatable {
        let at: UInt64
        let cpuNanos: UInt64
    }

    struct Stall: Equatable {
        let quietSeconds: Double
        let cpuMillis: Int
    }

    /// 卡住了没有。`samples` 是每一眼记下的（时刻、进程到那时用掉的 CPU），最后一个是此刻。
    ///
    /// 两样都要成立：最后一笔（或者一次「还在动」）离此刻满了 `quietSeconds`；而且从「满 `quietSeconds` 之前」
    /// 最近的那一眼到此刻，用掉的 CPU 不到 `quietSeconds` 的 `idleCPUFraction`。看门的自己还没看满这么久
    /// （没有那么早的一眼）就不判——进程刚起来、看门的刚上岗时不会误判。
    static func judge(
        samples: [Sample], lastActivity: UInt64, quietSeconds: Double, idleCPUFraction: Double
    ) -> Stall? {
        guard quietSeconds > 0, let latest = samples.last else { return nil }
        let window = UInt64(quietSeconds * 1e9)
        guard latest.at >= lastActivity, latest.at - lastActivity >= window, latest.at >= window else {
            return nil
        }
        guard let earlier = samples.last(where: { $0.at <= latest.at - window }) else { return nil }
        let used = latest.cpuNanos >= earlier.cpuNanos ? latest.cpuNanos - earlier.cpuNanos : 0
        let span = Double(latest.at - earlier.at)
        guard Double(used) <= span * idleCPUFraction else { return nil }
        return Stall(quietSeconds: Double(latest.at - lastActivity) / 1e9, cpuMillis: Int(used / 1_000_000))
    }
}
