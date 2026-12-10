import Foundation
import VideoFraming

/// Wi-Fi AppMirror（视频通道 10710）的线上视频格式。
///
/// Wi-Fi 投屏的视频帧是 `[4 字节小端长度][裸 Annex-B 访问单元]`，**不是** Fubs264 容器
/// （Fubs264 容器只用于有线 QuickTime 路径）。发送 Fubs264 会让车机把容器头里的零字节当 SPS 解析成错误尺寸，
/// 导致首帧尺寸校验失败、全程黑屏。
///
/// 车机解码器对首帧从载荷**第 5 字节**直接解 SPS，所以关键帧的 AU 必须让 SPS 打头
/// （`00 00 00 01 67`）——不能前置 AUD(9) 或 SEI(6)。这里把一个 Annex-B AU 规整成线上帧体：
/// 去掉 AUD / SEI，其余 NAL（SPS/PPS/IDR/非 IDR slice…）按原序用 4 字节起始码重新连接，
/// 多 slice 合成一个完整 AU。长度前缀由 `EasyConnFraming.pullFrame` 在发送时加。
public enum EasyConnMirrorVideo {
    /// 规整成 Wi-Fi AppMirror 线上帧体（裸 Annex-B，SPS 打头，去 AUD/SEI）。
    /// 解不出 NAL（非 Annex-B）时原样返回，交由上层/车机去判。
    public static func wireFrame(annexB: Data) -> Data {
        guard let units = try? AnnexB.units(in: annexB) else { return annexB }
        var out = Data()
        for unit in units {
            guard let first = unit.first else { continue }
            let type = first & 0x1F
            // 前置 AUD(9) 或 SEI(6) 会占据首帧开头的 SPS 位置，导致车机首帧解析失败。
            if type == 9 || type == 6 { continue }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(unit)
        }
        return out
    }

    // MARK: - 关键帧：整理成车机肯当「第一帧」的样子

    /// 一组参数集（序列参数集、图像参数集），每个单元不带起始码。
    public struct ParameterSets: Equatable, Sendable {
        public var sequence: [Data]
        public var picture: [Data]

        public init(sequence: [Data], picture: [Data]) {
            self.sequence = sequence
            self.picture = picture
        }
    }

    /// 关键帧整理不成车机要的样子：照发（和以前一样），但车机不会认——它丢掉这一帧、接着拿下一帧当
    /// 第一帧，屏幕一直是黑的。报出来是为了让调用方记一笔。
    public enum KeyframeProblem: Equatable, Sendable {
        /// 帧里没有序列参数集，以前也没见过可以补的。
        case noParameterSets
        /// 档次（`profile_idc`）车机不认：它按基线档的布局去读，读出来的尺寸是错的。
        case unsupportedProfile(Int)
    }

    /// 车机首帧 SPS 解析支持的 H.264 档次：基线、主、高，以及高 10、高 4:2:2、高 4:4:4。
    public static let acceptedProfiles: Set<Int> = [66, 77, 100, 110, 122, 144]

    /// 一片是哪一种（P / B / I）。类型在 VideoFraming 里，起这个别名是让只引了本模块的人也写得出来。
    public typealias SliceKind = H264SliceKind

    /// 一帧画面整理之后。
    public struct Prepared: Equatable, Sendable {
        /// 线上帧体。
        public var frame: Data
        /// 到这一帧为止见过的参数集（这一帧带了就是它的，没带的那一种沿用以前的），供调用方记住。
        public var parameterSets: ParameterSets?
        public var problem: KeyframeProblem?
        /// 这一帧的第一个画面单元是哪一种片（没有画面单元、或者片头读不出，是 nil）。只给诊断用。
        public var slice: H264SliceKind?
        /// 这一帧里只有参数集、没有画面（去掉定界符和增强信息之后）。车载界面的手机除了开头，流中途也会
        /// 单独交这么一个单元（个数是记录里读到的：74 条流里 72 条不带画面的单元数为 `2 × 关键帧数 − 1`，
        /// 开流一份、之后每多一个关键帧多两份；先后怎么排没有记录能证），源还把它标成关键帧。它不是能起解的一帧：
        /// 参数集记下就够了（之后每个关键帧前面都会补上），不能拿它当关键帧办。认不出是什么的单元不算这一种。
        public var parameterSetsOnly: Bool

        public init(
            frame: Data, parameterSets: ParameterSets?, problem: KeyframeProblem?,
            slice: H264SliceKind? = nil,
            parameterSetsOnly: Bool = false
        ) {
            self.frame = frame
            self.parameterSets = parameterSets
            self.problem = problem
            self.slice = slice
            self.parameterSetsOnly = parameterSetsOnly
        }
    }

    /// 码流自己说的、和「解码器要不要先攒几帧再出画」有关的几样，给诊断记一笔用：档次、级别、编码尺寸、
    /// 显示顺序的编码方式（`pocType`，是 2 就不可能重排）、参考帧数、参数集里有没有声明「最多为重排攒
    /// 几帧」（`reorder`：声明了写帧数，没声明写 `undeclared`——那样解码器只能按最保守的情况攒）。
    /// 只读序列参数集，不碰画面。解析不了的写 `parse=failed` 和档次那个字节。
    public static func streamFacts(sequenceParameterSet nal: Data) -> KeyValuePairs<String, String> {
        guard let parsed = try? H264SPS.parse(nal) else {
            let profile = nal.count > 1 ? "\(nal[nal.startIndex + 1])" : "none"
            return ["parse": "failed", "profile": profile]
        }
        let declared = (try? H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: nal)) ?? nil
        return [
            "profile": "\(parsed.profileIDC)", "level": "\(parsed.levelIDC)",
            "size": "\(parsed.width)x\(parsed.height)", "pocType": "\(parsed.pictureOrderCountType)",
            "refFrames": "\(parsed.maxReferenceFrames)", "reorder": declared.map { "\($0)" } ?? "undeclared",
        ]
    }

    /// 把源交来的一帧整理成线上帧体（同 `wireFrame`），关键帧另外保证**序列参数集打头**：
    ///
    /// - 车机把一条视频连接上的第一帧固定跳过 5 个字节当序列参数集读，读不对就丢掉、接着拿下一帧当
    ///   第一帧——参数集不在最前面的关键帧，在车机那里等于没有。所以参数集挪到最前面（序列的在前、
    ///   图像的在后，其余单元先后不变）。
    /// - 关键帧自己没带参数集（有的源只在开头单独交一次参数集，之后的关键帧不带）：用以前见过的补上。
    ///   不补的话，车机重建解码器之后（切走再回来、只重建画面、重连）拿到的第一帧它不认，一直黑屏。
    ///   没有可补的：帧照原样，报 `noParameterSets`。
    /// - 档次车机不认的：帧照常整理，报 `unsupportedProfile`。
    ///
    /// 参数集本来就在最前面的关键帧，整理前后一字节不差。只有参数集、没有画面的帧（源单独交的那些）
    /// 各单元照原来的先后，参数集记下，并标出 `parameterSetsOnly`——发不发由调用方定（亿连宿不发，见
    /// `EasyConnReverseSession.send`）。增量帧只做 `wireFrame` 做的事。解不出单元的数据（不是 Annex-B）原样返回。
    ///
    /// - Parameters:
    ///   - keyframe: 源说这一帧是不是关键帧。只有它说是的帧才按关键帧整理。
    ///   - remembered: 以前见过的参数集。
    public static func prepare(annexB: Data, keyframe: Bool, remembered: ParameterSets?) -> Prepared {
        // 只记各单元在 `annexB` 里的位置，不把内容复制出来：一帧里绝大部分字节在那一个画面单元里，
        // 复制它就是把整帧多拷一遍。
        guard let all = try? AnnexB.nalRanges(in: annexB) else {
            return Prepared(frame: annexB, parameterSets: remembered, problem: nil)
        }
        var kept: [Range<Data.Index>] = []  // 去掉定界符、增强信息之后的全部单元，原来的先后
        var sequence: [Range<Data.Index>] = []
        var picture: [Range<Data.Index>] = []
        var rest: [Range<Data.Index>] = []  // 参数集以外的
        var hasPicture = false
        var slice: H264SliceKind?
        // 这一帧是不是已经是线上的样子——没有要去掉的单元，每个起始码都是四字节、紧挨着上一个单元
        // （开头没有多余的字节）。是的话，单元的先后也不用动时，出来的和进去的一字节不差，原样交出去，
        // 一遍都不拷。（下标不从 0 起的切片不走这条路：后面的代码按从 0 起的数据写的。）
        var alreadyWire = annexB.startIndex == 0 && annexB.starts(with: [0, 0, 0, 1])
        var previousEnd = annexB.startIndex
        for range in all {
            if range.lowerBound - previousEnd != 4 { alreadyWire = false }
            previousEnd = range.upperBound
            let type = annexB[range.lowerBound] & 0x1F
            if type == 9 || type == 6 {  // 见 `wireFrame`
                alreadyWire = false
                continue
            }
            switch type {
            case 7: sequence.append(range)
            case 8: picture.append(range)
            default:
                if (1...5).contains(type) {
                    if !hasPicture { slice = H264SliceKind.of(annexB[range]) }
                    hasPicture = true
                }
                rest.append(range)
            }
            kept.append(range)
        }
        // 最后一个单元后面还有东西（数据以一个孤零零的起始码结尾）：重排出来的没有那一截，不能原样交。
        if previousEnd != annexB.endIndex { alreadyWire = false }
        // 参数集要留到以后的帧用，各复制一份（只有几十个字节）；别的单元一直只是 `annexB` 的一段。
        var known = remembered ?? ParameterSets(sequence: [], picture: [])
        if !sequence.isEmpty { known.sequence = sequence.map { Data(annexB[$0]) } }
        if !picture.isEmpty { known.picture = picture.map { Data(annexB[$0]) } }
        let parameterSets = known.sequence.isEmpty && known.picture.isEmpty ? nil : known
        func result(_ frame: Data, problem: KeyframeProblem? = nil) -> Prepared {
            Prepared(
                frame: frame, parameterSets: parameterSets, problem: problem, slice: slice,
                parameterSetsOnly: rest.isEmpty && !kept.isEmpty)
        }
        /// 各单元前面各加一个四字节起始码，连成一帧。只在这里拷一遍。
        func joined(_ units: [Data]) -> Data {
            var frame = Data(capacity: units.reduce(0) { $0 + $1.count + 4 })
            for unit in units {
                frame.append(contentsOf: [0, 0, 0, 1])
                frame.append(unit)
            }
            return frame
        }
        func here(_ ranges: [Range<Data.Index>]) -> [Data] { ranges.map { annexB[$0] } }

        // 增量帧，或者里面没有画面（只有参数集，或者认不出是什么）：各单元照原来的先后。
        guard keyframe, hasPicture else { return result(alreadyWire ? annexB : joined(here(kept))) }

        guard let lead = known.sequence.first else {
            return result(alreadyWire ? annexB : joined(here(kept)), problem: .noParameterSets)
        }
        let profile = lead.count > 1 ? Int(lead[lead.startIndex + 1]) : -1
        let problem: KeyframeProblem? =
            acceptedProfiles.contains(profile) ? nil : .unsupportedProfile(profile)
        // 序列参数集、图像参数集、其余单元（先后不变）。本来就是这个次序、两种参数集又都是这一帧自己带的
        // （不用拿以前记下的来补），出来的和进去的一字节不差。
        let ownsItsSets =
            (!sequence.isEmpty || known.sequence.isEmpty) && (!picture.isEmpty || known.picture.isEmpty)
        if alreadyWire, ownsItsSets, kept == sequence + picture + rest {
            return result(annexB, problem: problem)
        }
        return result(
            joined(
                (sequence.isEmpty ? known.sequence : here(sequence))
                    + (picture.isEmpty ? known.picture : here(picture)) + here(rest)),
            problem: problem)
    }
}
