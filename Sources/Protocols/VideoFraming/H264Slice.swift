import Foundation

/// H.264 片头里最前面的那一项：这一片是哪一种（ITU-T H.264 §7.3.3、表 7-6）。
///
/// 只读片头的头两个字段（`first_mb_in_slice`、`slice_type`），不碰后面的画面数据。用处是回答
/// 「这条码流里有没有 B 片」：有的话解码顺序和显示顺序不一样，解码器必须攒几帧再出画。
public enum H264SliceKind: Equatable, Sendable {
    /// P 片（含切换用的 SP）：只参考前面的画面。
    case predicted
    /// B 片：可以参考后面的画面。
    case bidirectional
    /// I 片（含切换用的 SI）：不参考别的画面。
    case intra

    /// 一个画面单元（类型 1–5，含 1 字节单元头，不含起始码）是哪一种片。不是画面单元、或者短到读不出，
    /// 返回 nil。
    public static func of(_ nal: Data) -> H264SliceKind? {
        guard let header = nal.first, (1...5).contains(header & 0x1F) else { return nil }
        // 两个字段加起来用不了几个字节；只取开头一小截去掉防竞争字节，不动整片。
        var reader = RBSPBitReader(nalPayload: nal.dropFirst().prefix(16))
        guard (try? reader.ue()) != nil, let type = try? reader.ue(), type <= 9 else { return nil }
        switch type % 5 {
        case 0, 3: return .predicted
        case 1: return .bidirectional
        default: return .intra
        }
    }
}
