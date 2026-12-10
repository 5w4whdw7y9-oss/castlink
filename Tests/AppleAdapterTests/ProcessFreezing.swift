#if os(macOS)
import Foundation

/// 把测试进程自己真冻一阵：叫一个小脚本给本进程发 `SIGSTOP`，几秒后发 `SIGCONT`。
///
/// 这和手机上 App 被系统挂起是同一种——线程全停，钟（`DispatchTime`）照走，醒来时过期的闹钟和排着的回调
/// 一起涌到。整机睡着的那一种（钟也停）摆不出来。只在 Mac 上有。
enum ProcessFreezing {
    struct ScriptDidNotExit: Error {}

    /// 把本进程冻 `seconds` 秒。返回进程实际停了多久（一条每 10 毫秒看一次钟的线程量到的最大间隔）。
    static func freeze(seconds: Int) async throws -> TimeInterval {
        let gap = LongestGap()
        gap.start()
        defer { gap.stop() }
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/bin/sh")
        let me = ProcessInfo.processInfo.processIdentifier
        // 脚本不理挂断 / 中断：不管外面怎样，都要把 SIGCONT 发出来，不留一个停着的进程。
        script.arguments = [
            "-c", "trap '' HUP INT TERM; kill -STOP \(me); sleep \(seconds); kill -CONT \(me)",
        ]
        try script.run()
        // 脚本一起来本进程就停了；能接着往下走说明已经被放开，脚本随即退出。等它退出有时限。
        for _ in 0..<200 where script.isRunning {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard !script.isRunning else { throw ScriptDidNotExit() }
        // 量间隔的那条线程醒来后要轮到一次才记得下这一段。
        try await Task.sleep(nanoseconds: 50_000_000)
        return gap.longest
    }

    private final class LongestGap: @unchecked Sendable {
        private let lock = NSLock()
        private var running = true
        private var worst: UInt64 = 0
        var longest: TimeInterval { lock.withLock { Double(worst) / 1_000_000_000 } }
        func start() {
            Thread.detachNewThread { [self] in
                var last = DispatchTime.now().uptimeNanoseconds
                while lock.withLock({ running }) {
                    Thread.sleep(forTimeInterval: 0.01)
                    let now = DispatchTime.now().uptimeNanoseconds
                    lock.withLock { worst = max(worst, now - last) }
                    last = now
                }
            }
        }
        func stop() { lock.withLock { running = false } }
    }
}
#endif
