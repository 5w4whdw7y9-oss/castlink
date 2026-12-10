import Foundation

/// 同一个页面编号，隔多久才再为「刚连上」向内容源要一次关键帧（纯状态；多观众会话拿着自己的锁用）。
///
/// 观众连上来、手里又没有留着的那一段可以接（见 `BrowserJoinBacklog`）时，要向内容源要一个关键帧。内容源是
/// 车载界面时每要一次手机就把编码器拆了重建，所有观众的画面都跟着糊一下。一个不停掉线重连的页面（网络
/// 一闪一闪、它的解码器起不来）每连一回都是一位新观众、每回都要一次。页面那头自己会退避（接收页的
/// `recover`），但页面是对端，这头不能指望它：同一个页面编号 `minGapMicros` 之内只为它要一次，没到点的先
/// 欠着、到点再要——其间要是别的缘故来了关键帧，它就接上了，不用再要（见 `BrowserReceiverSession`）。
///
/// 页面编号是页面自己起的（存在浏览器的本地存储里，同一个浏览器的几个标签页是同一个）。没报编号的不管。
/// 页面可以每回换一个编号，那样这一条拦不住它，但不能让它把这张表撑大：只记 `remembered` 个，满了先忘掉
/// 已经过了点的，还满就忘掉最早的那个。
struct BrowserJoinAskSpacing: Sendable {
    static let minGapMicros: Double = 5_000_000
    static let remembered = 64

    /// 各个页面编号上一次为「刚连上」要关键帧的时刻。
    private var asked: [String: Double] = [:]

    /// 这个页面现在能不能为「刚连上」要一个关键帧。能的话当场记下这一次。
    mutating func take(viewer: String, nowMicros: Double) -> Bool {
        guard !viewer.isEmpty else { return true }
        if let last = asked[viewer] {
            // 钟往回走了（不该有）就当到点了，不让它一直欠着。
            if nowMicros >= last, nowMicros - last < Self.minGapMicros { return false }
        } else if asked.count >= Self.remembered {
            asked = asked.filter { nowMicros >= $0.value && nowMicros - $0.value < Self.minGapMicros }
            if asked.count >= Self.remembered, let oldest = asked.min(by: { $0.value < $1.value })?.key {
                asked[oldest] = nil
            }
        }
        asked[viewer] = nowMicros
        return true
    }

    /// 记着几个页面编号（测试用）。
    var rememberedCount: Int { asked.count }
}
