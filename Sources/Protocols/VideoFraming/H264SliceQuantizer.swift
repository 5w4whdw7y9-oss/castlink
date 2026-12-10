import Foundation

/// 读 H.264 每一片起始的量化参数（QP）：`26 + pic_init_qp_minus26 + slice_qp_delta`
/// （ITU-T H.264 §7.3.2.2、§7.3.3、§7.4.3）。
///
/// QP 说的是编码器把这一片压得多狠：数越小压得越轻（20 上下看不出压缩的痕迹，30 往上字的边开始发虚）。它是
/// 编码器给这一片定的起点，宏块里还能微调（要把整帧解开才知道），当「这一帧大概多细」用足够。
///
/// 读切片头要对着它用的那份参数集，所以这个读法带记性：把码流里的单元按先后喂进来，参数集记下，画面单元
/// 答出 QP。带切片组的参数集不认（用它的片答 nil）。读不下去一律答 nil，不抛错、不越界。
public struct H264SliceQuantizer: Sendable {
    /// 序列参数集里读切片头用得着的那几项。
    private struct Sequence: Sendable {
        var separatePlanes = false
        var chromaFormat = 1
        var frameNumBits = 4
        var pocType = 0
        var pocBits = 4
        var deltaPocAlwaysZero = false
        var frameMBsOnly = true
    }

    /// 图像参数集里读切片头用得着的那几项。
    private struct Picture: Sendable {
        var sequence = 0
        var cabac = false
        var bottomFieldPocPresent = false
        var defaultRefs0 = 1
        var defaultRefs1 = 1
        var weightedPrediction = false
        var weightedBipredIDC = 0
        var initQP = 26
        var redundantCountPresent = false
    }

    private var sequences: [Int: Sequence] = [:]
    private var pictures: [Int: Picture] = [:]

    public init() {}

    /// 喂一个单元（含 1 字节单元头，不含起始码）。
    ///
    /// - 参数集（类型 7、8）：记下来，返回 nil。
    /// - 画面单元（类型 1、5）：返回这一片起始的 QP；它用的参数集没见过、带切片组、片头读不下去，返回 nil。
    /// - 别的单元：返回 nil。
    public mutating func quantizer(of nal: Data) -> Int? {
        guard let header = nal.first else { return nil }
        switch header & 0x1F {
        case 7:
            if let (id, sequence) = try? Self.sequence(nal) {
                sequences[id] = sequence
            } else if let id = try? Self.sequenceID(nal) {
                // 这一份读不了：早先同一个号的那一份也不能再用（拿旧的位宽去读新的片，会读出一个像样的错数）。
                sequences[id] = nil
            }
            return nil
        case 8:
            if let (id, picture) = try? Self.picture(nal) {
                pictures[id] = picture
            } else if let id = try? Self.pictureID(nal) {
                // 这一份读不了（比如带切片组）：早先同一个号的那一份也不能再用。
                pictures[id] = nil
            }
            return nil
        case 1, 5:
            return try? sliceQuantizer(nal)
        default:
            return nil
        }
    }

    // MARK: - 参数集

    private static func sequenceID(_ nal: Data) throws -> Int {
        var reader = RBSPBitReader(nalPayload: nal.dropFirst().prefix(8))
        _ = try reader.bits(24)  // 档次、约束位、级别
        let id = try reader.ue()
        guard id <= 31 else { throw Unreadable() }
        return id
    }

    private static func sequence(_ nal: Data) throws -> (Int, Sequence) {
        var reader = RBSPBitReader(nalPayload: nal.dropFirst())
        let profile = UInt8(try reader.bits(8))
        _ = try reader.bits(16)  // 约束位、级别
        let id = try reader.ue()
        guard id <= 31 else { throw Unreadable() }
        var sequence = Sequence()
        if H264SPS.extendedProfiles.contains(profile) {
            sequence.chromaFormat = try reader.ue()
            guard sequence.chromaFormat <= 3 else { throw Unreadable() }
            if sequence.chromaFormat == 3 { sequence.separatePlanes = try reader.flag() }
            _ = try reader.ue()  // bit_depth_luma_minus8
            _ = try reader.ue()  // bit_depth_chroma_minus8
            _ = try reader.bit()  // qpprime_y_zero_transform_bypass_flag
            if try reader.flag() {  // seq_scaling_matrix_present_flag
                for index in 0..<(sequence.chromaFormat != 3 ? 8 : 12) {
                    if try reader.flag() { try skipScalingList(&reader, size: index < 6 ? 16 : 64) }
                }
            }
        }
        sequence.frameNumBits = try reader.ue() + 4
        sequence.pocType = try reader.ue()
        if sequence.pocType == 0 {
            sequence.pocBits = try reader.ue() + 4
        } else if sequence.pocType == 1 {
            sequence.deltaPocAlwaysZero = try reader.flag()
            _ = try reader.se()  // offset_for_non_ref_pic
            _ = try reader.se()  // offset_for_top_to_bottom_field
            let cycle = try reader.ue()
            guard cycle <= 255 else { throw Unreadable() }
            for _ in 0..<cycle { _ = try reader.se() }
        } else if sequence.pocType != 2 {
            throw Unreadable()
        }
        guard sequence.frameNumBits <= 16, sequence.pocBits <= 16 else { throw Unreadable() }
        _ = try reader.ue()  // max_num_ref_frames
        _ = try reader.bit()  // gaps_in_frame_num_value_allowed_flag
        _ = try reader.ue()  // pic_width_in_mbs_minus1
        _ = try reader.ue()  // pic_height_in_map_units_minus1
        sequence.frameMBsOnly = try reader.flag()
        return (id, sequence)
    }

    private static func skipScalingList(_ reader: inout RBSPBitReader, size: Int) throws {
        var last = 8
        var next = 8
        for _ in 0..<size {
            if next != 0 {
                let delta = try reader.se()
                next = ((last + delta) % 256 + 256) % 256
            }
            last = next == 0 ? last : next
        }
    }

    private static func pictureID(_ nal: Data) throws -> Int {
        var reader = RBSPBitReader(nalPayload: nal.dropFirst().prefix(8))
        let id = try reader.ue()
        guard id <= 255 else { throw Unreadable() }
        return id
    }

    private static func picture(_ nal: Data) throws -> (Int, Picture) {
        var reader = RBSPBitReader(nalPayload: nal.dropFirst())
        let id = try reader.ue()
        var picture = Picture()
        picture.sequence = try reader.ue()
        guard id <= 255, picture.sequence <= 31 else { throw Unreadable() }
        picture.cabac = try reader.flag()
        picture.bottomFieldPocPresent = try reader.flag()
        guard try reader.ue() == 0 else { throw Unreadable() }  // num_slice_groups_minus1：带切片组的不认
        picture.defaultRefs0 = try reader.ue() + 1
        picture.defaultRefs1 = try reader.ue() + 1
        guard picture.defaultRefs0 <= 32, picture.defaultRefs1 <= 32 else { throw Unreadable() }
        picture.weightedPrediction = try reader.flag()
        picture.weightedBipredIDC = try reader.bits(2)
        picture.initQP = 26 + (try reader.se())
        _ = try reader.se()  // pic_init_qs_minus26
        _ = try reader.se()  // chroma_qp_index_offset
        _ = try reader.bit()  // deblocking_filter_control_present_flag
        _ = try reader.bit()  // constrained_intra_pred_flag
        picture.redundantCountPresent = try reader.flag()
        return (id, picture)
    }

    // MARK: - 切片头

    private struct Unreadable: Error {}

    /// 切片头最长也就几十个字节；只取开头一截去掉防竞争字节，不动整片。
    private static let headerPrefix = 96

    private func sliceQuantizer(_ nal: Data) throws -> Int {
        let header = nal[nal.startIndex]
        let isIDR = header & 0x1F == 5
        let isReference = (header >> 5) & 3 != 0
        var reader = RBSPBitReader(nalPayload: nal.dropFirst().prefix(Self.headerPrefix))
        _ = try reader.ue()  // first_mb_in_slice
        let type = try reader.ue()
        guard type <= 9 else { throw Unreadable() }
        let kind = type % 5  // 0 P、1 B、2 I、3 SP、4 SI
        let isP = kind == 0 || kind == 3
        let isB = kind == 1
        guard let picture = pictures[try reader.ue()], let sequence = sequences[picture.sequence] else {
            throw Unreadable()
        }
        if sequence.separatePlanes { _ = try reader.bits(2) }  // colour_plane_id
        _ = try reader.bits(sequence.frameNumBits)  // frame_num
        var isField = false
        if !sequence.frameMBsOnly {
            isField = try reader.flag()
            if isField { _ = try reader.bit() }  // bottom_field_flag
        }
        if isIDR { _ = try reader.ue() }  // idr_pic_id
        if sequence.pocType == 0 {
            _ = try reader.bits(sequence.pocBits)  // pic_order_cnt_lsb
            if picture.bottomFieldPocPresent, !isField { _ = try reader.se() }
        } else if sequence.pocType == 1, !sequence.deltaPocAlwaysZero {
            _ = try reader.se()
            if picture.bottomFieldPocPresent, !isField { _ = try reader.se() }
        }
        if picture.redundantCountPresent { _ = try reader.ue() }
        var refs0 = picture.defaultRefs0
        var refs1 = picture.defaultRefs1
        if isB { _ = try reader.bit() }  // direct_spatial_mv_pred_flag
        if isP || isB, try reader.flag() {  // num_ref_idx_active_override_flag
            refs0 = try reader.ue() + 1
            if isB { refs1 = try reader.ue() + 1 }
            guard refs0 <= 32, refs1 <= 32 else { throw Unreadable() }
        }
        if isP || isB {
            try skipReferenceListModification(&reader)
            if isB { try skipReferenceListModification(&reader) }
        }
        if (picture.weightedPrediction && isP) || (picture.weightedBipredIDC == 1 && isB) {
            let hasChroma = sequence.chromaFormat != 0 && !sequence.separatePlanes
            _ = try reader.ue()  // luma_log2_weight_denom
            if hasChroma { _ = try reader.ue() }  // chroma_log2_weight_denom
            try skipWeights(&reader, count: refs0, hasChroma: hasChroma)
            if isB { try skipWeights(&reader, count: refs1, hasChroma: hasChroma) }
        }
        if isReference {
            if isIDR {
                _ = try reader.bits(2)  // no_output_of_prior_pics_flag、long_term_reference_flag
            } else if try reader.flag() {  // adaptive_ref_pic_marking_mode_flag
                var operations = 0
                while true {
                    let operation = try reader.ue()
                    if operation == 0 { break }
                    operations += 1
                    guard operation <= 6, operations <= 66 else { throw Unreadable() }
                    if operation == 1 || operation == 3 { _ = try reader.ue() }
                    if operation == 2 { _ = try reader.ue() }
                    if operation == 3 || operation == 6 { _ = try reader.ue() }
                    if operation == 4 { _ = try reader.ue() }
                }
            }
        }
        if picture.cabac, isP || isB { _ = try reader.ue() }  // cabac_init_idc
        let quantizer = picture.initQP + (try reader.se())
        // 8 位是 0–51；位深更高时下限往负里走（每多一位低 6），再宽就是读歪了。
        guard (-48...51).contains(quantizer) else { throw Unreadable() }
        return quantizer
    }

    private func skipReferenceListModification(_ reader: inout RBSPBitReader) throws {
        guard try reader.flag() else { return }
        var entries = 0
        while true {
            let operation = try reader.ue()
            if operation == 3 { return }
            entries += 1
            guard operation <= 5, entries <= 66 else { throw Unreadable() }
            _ = try reader.ue()
        }
    }

    private func skipWeights(_ reader: inout RBSPBitReader, count: Int, hasChroma: Bool) throws {
        for _ in 0..<count {
            if try reader.flag() {
                _ = try reader.se()
                _ = try reader.se()
            }
            if hasChroma, try reader.flag() {
                for _ in 0..<4 { _ = try reader.se() }
            }
        }
    }
}
