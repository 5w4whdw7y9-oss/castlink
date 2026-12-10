import Foundation

// 基准共用的量法：处理器时间、墙钟、分配次数。各条基准（`bench-carplay`、`bench-easyconn`）都用这一份，
// 报出来的数才是一个口径。

/// 一段活干下来花的墙钟、进程的处理器时间，以及（垫了分配计数的话）分配了几次、要了多少字节。
struct BenchTiming {
    var wall: Double = 0
    var cpu: Double = 0
    var allocations: BenchAllocations.Count?

    /// 量一段同步的活。
    static func measure(_ work: () -> Void) -> BenchTiming {
        var timing = BenchTiming()
        let before = BenchAllocations.now()
        let cpuStart = processCPUSeconds()
        let wallStart = ProcessInfo.processInfo.systemUptime
        work()
        timing.wall = ProcessInfo.processInfo.systemUptime - wallStart
        timing.cpu = processCPUSeconds() - cpuStart
        timing.allocations = BenchAllocations.since(before)
        return timing
    }

    /// 这个进程到现在一共用了多少处理器时间（所有线程加起来）。
    static func processCPUSeconds() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }
}

/// 小数点后留几位。
func benchFixed(_ value: Double, _ digits: Int) -> String {
    String(format: "%.\(digits)f", value)
}

/// 分配计数（垫了 `Tools/bench/malloc-count.so` 才有）。
enum BenchAllocations {
    /// 分配了几次、一共要了多少字节；`big` 是其中一次 4 KiB 以上的（垫片旧的话没有这一项）。
    struct Count {
        var calls: UInt64
        var bytes: UInt64
        var big: (calls: UInt64, bytes: UInt64)?
    }

    private typealias Reader =
        @convention(c) (UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>) -> Void

    private static func symbol(_ name: String) -> Reader? {
        #if canImport(Glibc)
        let everywhere: UnsafeMutableRawPointer? = nil  // RTLD_DEFAULT
        #else
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        #endif
        guard let symbol = dlsym(everywhere, name) else { return nil }
        return unsafeBitCast(symbol, to: Reader.self)
    }

    private static let reader = symbol("castlink_alloc_counters")
    private static let bigReader = symbol("castlink_big_alloc_counters")

    static var isCounting: Bool { reader != nil }

    private static func read(_ reader: Reader) -> (calls: UInt64, bytes: UInt64) {
        var calls: UInt64 = 0
        var bytes: UInt64 = 0
        reader(&calls, &bytes)
        return (calls, bytes)
    }

    static func now() -> Count? {
        guard let reader else { return nil }
        let all = read(reader)
        return Count(calls: all.calls, bytes: all.bytes, big: bigReader.map(read))
    }

    static func since(_ before: Count?) -> Count? {
        guard let before, let after = now() else { return nil }
        var big: (calls: UInt64, bytes: UInt64)?
        if let now = after.big, let then = before.big {
            big = (now.calls - then.calls, now.bytes - then.bytes)
        }
        return Count(calls: after.calls - before.calls, bytes: after.bytes - before.bytes, big: big)
    }
}
