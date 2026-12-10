import CastLinkPorts
import Foundation
import VideoFraming

/// 一条画面连接上「手机实际发来的码流长什么样」，只记数。
///
/// 用于在诊断中观测实际发来码流的关键特征：是否与 `/info` 声明尺寸一致、使用的档次和级别、每帧切片数，
/// 以及是否带有下游需额外处理的单元（分隔符、补充信息）。
///
/// 写进诊断的只有数：参数集里的档次 / 级别 / 尺寸这些字段，各种单元各来了多少个，最大的一个单元多大。
/// 不记任何画面内容，也不记参数集的字节。
///
/// 开销：每个单元记大小是白来的；数单元种类要把整个单元扫一遍找起始码，所以只数开头 `sampledUnits` 个
/// （两秒左右的量，够看出这条流的样子），之后不再扫。
struct PictureStreamTally {
    /// 数单元种类只数开头这么多个单元。
    static let sampledUnits = 120
    /// 一条连接上参数集最多记几回（换了才记；手机反复换的话不让它把记录占满）。
    static let parameterSetNotes = 4

    /// 单元的种类号（H.264 是 `nal_unit_type`，H.265 是 `nal_unit_type`）→ 开头那一段里来了多少个。
    private(set) var kinds: [UInt8: Int] = [:]
    /// 开头那一段里，一个单元里最多有几个片。
    private(set) var mostSlices = 0
    /// 到现在为止最大的一个单元有多少字节（参数集补在关键帧前面之前的大小）。
    private(set) var largest = 0
    /// 第一个单元、最近一个单元各是什么时候到的（给了钟才有）。
    private var firstAt: Instant?
    private var lastAt: Instant?
    private var sampled = 0
    private var lastSets: Data?
    private var setsNoted = 0

    /// 记一个单元。返回 true：数种类的那一段刚好数满（该把到这里为止的数写一条进诊断了）。
    ///
    /// - Parameter now: 这个单元到的时刻（单调钟）；没有钟给 nil，那就没有 `spanMs`。
    mutating func count(_ unit: Data, codec: VideoCodec, at now: Instant? = nil) -> Bool {
        if firstAt == nil { firstAt = now }
        lastAt = now ?? lastAt
        largest = max(largest, unit.count)
        guard sampled < Self.sampledUnits else { return false }
        sampled += 1
        // 扫不出单元的（不该有：解包那一步已经核过结构）就只算个数，不记种类。
        var slices = 0
        for range in (try? AnnexB.nalRanges(in: unit)) ?? [] {
            let kind = Self.kind(of: unit[range.lowerBound], codec: codec)
            kinds[kind, default: 0] += 1
            if Self.isSlice(kind, codec: codec) { slices += 1 }
        }
        mostSlices = max(mostSlices, slices)
        return sampled == Self.sampledUnits
    }

    /// 来了一份参数集（`sets`：Annex-B，只有参数集）。和上一份不一样、名额也还有，就给出要写进诊断的那几项；
    /// 一样的（每个关键帧都自带同一份的那种手机）不重复记。
    mutating func parameterSetsArrived(_ sets: Data, codec: VideoCodec) -> [(String, String)]? {
        guard sets != lastSets, setsNoted < Self.parameterSetNotes else { return nil }
        lastSets = sets
        setsNoted += 1
        return Self.describe(sets, codec: codec)
    }

    /// 从第一个单元到最近一个单元隔了多少毫秒。和画面帧数放在一起就是手机实际每秒出几帧：
    /// `(画面帧数 − 1) × 1000 / spanMs`。没有钟、一个单元都没来过时为 nil。
    var spanMs: Int64? {
        guard let firstAt, let lastAt else { return nil }
        return max(0, (lastAt.nanos - firstAt.nanos) / 1_000_000)
    }

    /// 种类和个数，按种类号从小到大：`1:118,5:1,7:1,8:1`。一个都没数到是 `none`。
    var histogram: String {
        guard !kinds.isEmpty else { return "none" }
        return kinds.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }

    static func kind(of header: UInt8, codec: VideoCodec) -> UInt8 {
        codec == .h264 ? header & 0x1F : (header >> 1) & 0x3F
    }

    /// 是不是片（画面数据）：H.264 的 1…5，H.265 的 0…31。
    static func isSlice(_ kind: UInt8, codec: VideoCodec) -> Bool {
        codec == .h264 ? (1...5).contains(kind) : kind < 32
    }

    /// 参数集里写了什么：档次、约束标志（H.264，那一个字节记成数）、级别、尺寸、最多参考几帧、显示顺序的编法
    /// （H.264），外加这一份里参数集有几个、一共多少字节。读不出来的写 `parse=failed`（连同读到的个数和
    /// 字节数）——读不出来本身就是要知道的事。
    static func describe(_ sets: Data, codec: VideoCodec) -> [(String, String)] {
        let ranges = (try? AnnexB.nalRanges(in: sets)) ?? []
        var fields: [(String, String)] = [("sets", "\(ranges.count)"), ("bytes", "\(sets.count)")]
        let wanted: UInt8 = codec == .h264 ? 7 : 33
        guard let range = ranges.first(where: { kind(of: sets[$0.lowerBound], codec: codec) == wanted })
        else {
            return fields + [("parse", "missing")]
        }
        let nal = Data(sets[range])
        if codec == .h264 {
            guard let parsed = try? H264SPS.parse(nal) else { return fields + [("parse", "failed")] }
            fields += [
                ("profile", "\(parsed.profileIDC)"), ("constraints", "\(parsed.constraintFlags)"),
                ("level", "\(parsed.levelIDC)"), ("size", "\(parsed.width)x\(parsed.height)"),
                ("refs", "\(parsed.maxReferenceFrames)"),
                ("pocType", "\(parsed.pictureOrderCountType)"),
            ]
        } else {
            guard let parsed = try? HEVCSPS.parse(nal) else { return fields + [("parse", "failed")] }
            fields += [
                ("profile", "\(parsed.profileIDC)"), ("level", "\(parsed.levelIDC)"),
                ("size", "\(parsed.width)x\(parsed.height)"), ("tier", parsed.tierFlag ? "high" : "main"),
                ("bitDepth", "\(parsed.bitDepthLuma)"),
            ]
        }
        return fields
    }
}
