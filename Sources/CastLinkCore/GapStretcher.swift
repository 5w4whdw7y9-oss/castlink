import Foundation

#if DEBUG
/// 「定下来」和「去办」两步之间留的有名字的空当——各模块公用的那一半。
///
/// 「在锁里（或者 actor 里）定下来、出来之后再去办」的两步之间，别的任务插进来时次序对不对，平时靠调度凑巧
/// 才撞得到，撞到了也难重放。办法是在这些地方各留一处有名字的空当：
/// - 平时什么都不做。这个文件和各模块的调用都包在 `#if DEBUG` 里，发布构建里整个编译掉。它只让先后次序
///   **能被撑开**，不改次序本身。
/// - 设了环境变量 `CASTLINK_INTERLEAVE=种子[:最多停几微秒]`（默认 300）：每走到一处，按种子随机停 0 到
///   那么多微秒（一半的时候不停）。拿现成的用例按不同种子连跑，次序有毛病的地方就现形
///   （多轮随机种子连跑由 `Tools/ci/stretch-gaps.sh` 驱动）。
/// - 用例可以装自己的（`install`）：在指定的一处停住、等放行，把某一种先后次序做成确定的。
///
/// 哪些地方留空当、叫什么名字，各模块自己定（一个枚举）；这里管的是走到一处时做什么。这个办法出自亿连会话
/// 那一套（`EasyConnSink` 里的 `Interleaving`），环境变量、停法都和它一样，所以一条命令两边一起撑开。
public final class GapStretcher<Gap: Hashable & Sendable>: @unchecked Sendable {
    /// 走到一处空当时叫的东西。在被测代码的线程上同步叫：要撑开就在里面停。
    public typealias Visitor = @Sendable (Gap) -> Void

    private let lock = NSLock()
    private var visitor: Visitor?
    private let order: [Gap: UInt64]
    private let perItem: Set<Gap>

    /// - Parameters:
    ///   - gaps: 全部空当，次序固定（停多久要用到「第几处」）。
    ///   - perItem: 每来一份数据（一帧画面、一条命令）都要过的那几处。它们最多只停
    ///     `GapStretching.perItemMostMicros`：数据是一份接一份来的，这几处停得久，后面的全跟着晚，成了整条路
    ///     慢下来，而不是「某一份正好卡在某件事的前后」——要撑开的是后者。
    ///   - environment: 环境变量。带着 `CASTLINK_INTERLEAVE` 的话，一建好就装上按种子随机停的那一个。
    public init(
        gaps: [Gap], perItem: Set<Gap> = [],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        var order: [Gap: UInt64] = [:]
        for (index, gap) in gaps.enumerated() { order[gap] = UInt64(index) }
        self.order = order
        self.perItem = perItem
        if let setting = GapStretching.setting(from: environment) {
            visitor = noise(seed: setting.seed, mostMicros: setting.mostMicros)
        }
    }

    /// 换一个（nil 是不要了），返回之前装着的。一个模块里只有一个：用例用完要把之前的装回去。
    @discardableResult
    public func install(_ new: Visitor?) -> Visitor? {
        lock.withLock {
            let old = visitor
            visitor = new
            return old
        }
    }

    /// 走到了一处空当。没装东西时只是拿一把锁看一眼。
    public func visit(_ gap: Gap) {
        if let visitor = lock.withLock({ visitor }) { visitor(gap) }
    }

    /// 每走到一处，按种子随机停一会儿（见 `pauseMicros`）。
    public func noise(seed: UInt64, mostMicros: UInt64) -> Visitor {
        let visits = Visits()
        // 不拿着自己：装上去之后是自己拿着它。
        let (order, perItem) = (self.order, self.perItem)
        return { gap in
            let micros = Self.pauseMicros(
                order: order, perItem: perItem, seed: seed, gap: gap, visit: visits.next(gap),
                mostMicros: mostMicros)
            if micros > 0 { usleep(UInt32(clamping: micros)) }
        }
    }

    /// 第 `visit` 次走到 `gap` 时停多少微秒：一半的时候不停，另一半停 0 到 `mostMicros` 之间。只看
    /// 「种子、哪一处、第几次走到这一处」——同样的种子，同一处的第 N 次停得一样久，和别的线程走得快慢无关。
    /// （线程怎么调度仍然不归它管，所以同一个种子不保证每次都撞出同一种先后；要确定的先后，用例自己装一个
    /// 在指定的空当上停住的。）
    public func pauseMicros(seed: UInt64, gap: Gap, visit: UInt64, mostMicros: UInt64) -> UInt64 {
        Self.pauseMicros(
            order: order, perItem: perItem, seed: seed, gap: gap, visit: visit, mostMicros: mostMicros)
    }

    private static func pauseMicros(
        order: [Gap: UInt64], perItem: Set<Gap>, seed: UInt64, gap: Gap, visit: UInt64, mostMicros: UInt64
    ) -> UInt64 {
        let most = perItem.contains(gap) ? min(mostMicros, GapStretching.perItemMostMicros) : mostMicros
        return GapStretching.pauseMicros(seed: seed, index: order[gap] ?? 0, visit: visit, mostMicros: most)
    }

    /// 每一处各走到过几次。
    private final class Visits: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [Gap: UInt64] = [:]

        func next(_ gap: Gap) -> UInt64 {
            lock.withLock {
                counts[gap, default: 0] += 1
                return counts[gap] ?? 0
            }
        }
    }
}

/// `GapStretcher` 里和「是哪个模块的空当」无关的那几样。
public enum GapStretching {
    /// 每来一份数据都要过的那几处最多停多久。
    public static let perItemMostMicros: UInt64 = 300
    /// 环境变量里没写「最多停几微秒」时用的数。
    public static let defaultMostMicros: UInt64 = 300

    /// 读 `CASTLINK_INTERLEAVE=种子[:最多停几微秒]`。没设、或者种子不是数：nil。
    public static func setting(from environment: [String: String]) -> (seed: UInt64, mostMicros: UInt64)? {
        guard let text = environment["CASTLINK_INTERLEAVE"] else { return nil }
        let parts = text.split(separator: ":")
        guard let seed = parts.first.flatMap({ UInt64($0) }) else { return nil }
        let most = parts.count > 1 ? UInt64(parts[1]) ?? defaultMostMicros : defaultMostMicros
        return (seed, most)
    }

    /// 第 `index` 处空当第 `visit` 次走到时停多少微秒：一半的时候是 0，另一半在 0 到 `mostMicros` 之间。
    public static func pauseMicros(seed: UInt64, index: UInt64, visit: UInt64, mostMicros: UInt64) -> UInt64 {
        // 一个够用的散列（SplitMix64 的搅拌步）。
        var value = seed &+ (index &+ 1) &* 0xD6E8_FEB8_6659_FD93 &+ visit &* 0x9E37_79B9_7F4A_7C15
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        value ^= value >> 31
        guard value & 1 == 1 else { return 0 }
        return (value >> 1) % (mostMicros + 1)
    }
}
#endif
