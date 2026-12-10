import Foundation

/// 送到接收端的一幅画面，和接收端回头来要下一幅的那一刻。
struct PictureTurnaround: Sendable, Equatable {
    /// 接收端回头来要下一幅的时刻。
    var at: Int64
    /// 这一幅多少字节。
    var bytes: Int
    /// 是不是关键帧。
    var keyframe = false
    /// 从接收端能动手处理这一幅（上一幅它用完了，这一幅我们也交出去了）到它回头来要下一幅，隔了多久。
    var nanos: Int64
}

/// 画面跟不上时慢在哪一头的线索：把每一幅折成速率（字节数 ÷ 接收端隔多久回头来要下一幅），看这些速率
/// 是不是同一个数。
///
/// **链路带不走时，每一幅都贴着同一个速率——那就是链路的带宽**：一幅有多少字节，就要在那条窄路上走多久，
/// 大的小的、关键帧增量帧都一样。**接收端自己慢时不是这样**：车机解码跟不上时是一口气取几幅（各隔
/// 零点几毫秒）再卡一百多毫秒，各幅折出来差一千多倍（测试台各量过一遍：限速链路下各幅速率贴近带宽上限、
/// 误差在两成以内；接收端软件解码跟不上时大部分帧偏离整体速率）。
///
/// **相邻两幅并成一份来折**，不是一幅一幅地折。接收端取画面的时刻有抖动：它卡一下，后面那幅这时已经到它
/// 手里了，卡完紧跟着就来要——单看是一幅慢、一幅快，两幅并起来还是链路的那个速率；链路上的数据也是一小阵
/// 一小阵到的。真手机的码流过 2 Mbps 的限速转发：一幅一幅地折只有 61% 的时间贴着，两幅一份是 93%。
/// 接收端慢的那几遍并不并都贴不上（2%–21%）。
///
/// **光是整齐还不够说是链路**：解得很稳的慢接收端（每幅都花一样久）碰上一般大的画面，折出来也整整齐齐。
/// 只有**大小不同的画面也贴着同一个速率**才算数，所以要求贴着的画面里至少有几幅和别的差着大小。画面
/// 都一般大又整齐的，照实说比不出来。
///
/// **不能拿「往线上写花了多久」来分**：系统的发送缓冲比路上那几幅加起来大得多，写总是立刻返回，链路限到
/// 500 kbps 写占的时间仍是 0。仿真里的限速是让写等着，和真的不一样——只在仿真里验过的「链路窄」不算数。
///
/// 已知分不开的两种：
/// - 往返延迟很大（不是带宽窄）：每幅隔多久取决于往返一趟要多久，折出来不整齐，算在接收端慢里。
/// - 解码时间几乎完全跟着比特数走的软件解码接收端（每幅固定的花销很小）：它折出来和窄链路一个样。
struct PaceEvidence: Sendable, Equatable {
    enum Verdict: String, Sendable, Equatable {
        /// 不是带宽卡着：各幅折出来的速率散得很开（接收端取得慢，或者往返延迟大）。
        case receiver
        /// 链路带不走：大小不同的画面都贴着同一个速率。
        case link
        /// 比不出来：送到的画面太少，或者整齐但都一般大，或者两头都不像。
        case unclear
    }

    /// 相邻这么多幅并成一份来折速率。
    static let picturesPerShare = 2
    /// 一份的速率在合计速率的这么多倍之内（往上往下都算），就算「贴着同一个速率」。
    static let sameRateWithin = 1.25
    /// 这段时间里至少这么多（百分数）花在贴着的画面上，才可能是链路带不走；不超过下面那个数，就不是带宽卡着。
    static let linkAtLeastPercent = 80
    static let receiverAtMostPercent = 50
    /// 贴着的那些份里的画面，和其中中间那一幅的大小差到这么多倍的，算「大小不同」；至少要有这么多幅。
    /// （两幅而不是一幅：一幅碰巧贴上不算。）
    static let otherSizeRatio = 1.5
    static let minimumOtherSizes = 2
    /// 送到的画面不到这么多幅不下结论。
    static let minimumPictures = 8
    /// 留着比的画面最多这么多幅（最近的）。每秒 40 幅时是 3 秒多，够把上一次清队之后的关键帧留在里面。
    static let kept = 128

    /// 比了多少幅。
    var pictures: Int
    /// 这些画面合计的速率（千比特每秒）。是链路带不走的话，这就是链路的带宽。一幅都没有时没有。
    var kilobitsPerSecond: Int?
    /// 这段时间里百分之几花在贴着合计速率的那些份上。
    var atOneRatePercent: Int?
    /// 贴着的那些份里有几幅画面和别的差着大小。
    var otherSizes = 0

    var verdict: Verdict {
        guard pictures >= Self.minimumPictures, let atOneRatePercent else { return .unclear }
        if atOneRatePercent >= Self.linkAtLeastPercent, otherSizes >= Self.minimumOtherSizes { return .link }
        if atOneRatePercent <= Self.receiverAtMostPercent { return .receiver }
        return .unclear
    }

    /// 间隔短于这个数的按这个数算（两次请求挤在一起到的时候间隔是 0，折不出速率）。
    private static let shortest: Int64 = 100_000
}

extension PaceEvidence {
    /// 这些画面折出来的线索。
    init(_ all: [PictureTurnaround]) {
        let seen = all.filter { $0.bytes > 0 }
        let spent = seen.map { Double(max($0.nanos, Self.shortest)) }
        let (total, bytes) = (spent.reduce(0, +), seen.reduce(0) { $0 + $1.bytes })
        guard total > 0 else {
            self.init(pictures: seen.count)
            return
        }
        let rate = Double(bytes) / total
        var (together, sizes) = (0.0, [Int]())
        for start in stride(from: 0, to: seen.count, by: Self.picturesPerShare) {
            let share = start..<min(start + Self.picturesPerShare, seen.count)
            let took = spent[share].reduce(0, +)
            let own = Double(seen[share].reduce(0) { $0 + $1.bytes }) / took
            guard own * Self.sameRateWithin >= rate, own <= rate * Self.sameRateWithin else { continue }
            together += took
            sizes += seen[share].map(\.bytes)
        }
        sizes.sort()
        let middle = sizes.isEmpty ? 0 : Double(sizes[sizes.count / 2])
        self.init(
            pictures: seen.count, kilobitsPerSecond: Int((rate * 8_000_000).rounded()),
            atOneRatePercent: Int((together * 100 / total).rounded()),
            otherSizes: sizes.count {
                Double($0) >= middle * Self.otherSizeRatio || Double($0) * Self.otherSizeRatio <= middle
            })
    }

    /// 记录里列原始数最多用这么多个字符：落盘时一个值超过 2000 个字符会被截断，截断了的整串就读不了了。
    static let listedCharacters = 1800

    /// 记录里的原始数：每幅 `字节数:隔了多少毫秒来要下一幅`，关键帧的字节数后面带 `k`，按先后、空格隔开。
    /// 只有大小和时刻。太长时只留最近的那些。
    static func listed(_ pictures: [PictureTurnaround]) -> String {
        var (words, length) = ([String](), 0)
        for picture in pictures.reversed() {
            let word =
                "\(picture.bytes)\(picture.keyframe ? "k" : ""):"
                + String(format: "%.1f", Double(picture.nanos) / 1_000_000)
            guard length + word.count + 1 <= listedCharacters else { break }
            words.append(word)
            length += word.count + 1
        }
        return words.reversed().joined(separator: " ")
    }
}
