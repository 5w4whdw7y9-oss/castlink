import CastLinkCore
import Foundation

/// 给 H.264 的序列参数集（SPS）补上「解码顺序就是显示顺序、不用为重排攒帧」的声明。
///
/// 为什么要它：编码器明明没有 B 帧，参数集里却没有声明这一点时，解码器只能按最保守的情况先攒几帧再出画。
/// 实测（测试台，真接收端的软件解码器）：苹果 VideoToolbox 编出的码流不带这组声明，
/// 解码器攒 5 帧，上屏延迟约 173 ms；补上之后攒 2 帧，约 72 ms，和 x264 的码流一样。
///
/// 做的事只有一件：在 VUI 的末尾把 `bitstream_restriction_flag` 置 1，写上
/// `max_num_reorder_frames = 0`、`max_dec_frame_buffering = max(max_num_ref_frames, 1)`，
/// 同组的其余几项写成「不作任何限制」的值。参数集里别的东西一位都不动——参考帧数、显示顺序的编码方式
/// 都不能改（测试台试过把参考帧数从 4 改成 1，解码直接出错）。
///
/// **这是一句对码流的保证，只有知道码流确实不重排的一方才能替它加**（编码时关掉了帧重排的编码器）。
/// 对一条带 B 帧的码流加这句话，解码器会按解码顺序出画，画面前后跳。
public enum H264ReorderDeclaration {
    public enum Outcome: Equatable, Sendable {
        /// 补上了声明；带着改写后的 SPS（含 NAL 头，不含起始码）。
        case added(Data)
        /// 参数集本来就带这一组声明：原样不动。
        case alreadyPresent
    }

    /// 补声明。解析不了的参数集抛错——调用方应当原样放过，不能因为改写不了就不出画。
    public static func addingNoReordering(toSPS nal: Data) throws -> Outcome {
        guard nal.count >= 4, nal[nal.startIndex] & 0x1F == 7 else {
            throw ProtocolError.malformed("不是 H.264 SPS")
        }
        var reader = RBSPBitReader(nalPayload: nal.dropFirst())
        let layout = try locate(&reader)
        guard !layout.restrictionPresent else { return .alreadyPresent }
        // 只改结尾合规的参数集：标志位之后就该是结束位。不合规的当作解析不了，由调用方原样放过。
        _ = try syntaxEnd(&reader, restrictionPresent: false)

        var writer = BitWriter()
        // 到 VUI 里那个标志位为止（没有 VUI 时到「有没有 VUI」那一位为止），原样照抄。
        writer.copy(bits: layout.insertAt, from: reader.rbsp)
        if !layout.vuiPresent {
            // 原来没有 VUI：加一个，里面除了这组声明什么都没有。
            writer.write(1, bits: 1)  // vui_parameters_present_flag
            // aspect_ratio、overscan、video_signal_type、chroma_loc、timing、nal_hrd、vcl_hrd、pic_struct：都没有。
            writer.write(0, bits: 8)
        }
        writer.write(1, bits: 1)  // bitstream_restriction_flag
        writer.write(1, bits: 1)  // motion_vectors_over_pic_boundaries_flag：运动矢量可以指到画面外（即不作限制）
        writer.writeUE(0)  // max_bytes_per_pic_denom：0 = 不声明每幅画面的字节上限
        writer.writeUE(0)  // max_bits_per_mb_denom：0 = 不声明每个宏块的位数上限
        writer.writeUE(16)  // log2_max_mv_length_horizontal：16 = 取值范围的上限，不作限制
        writer.writeUE(16)  // log2_max_mv_length_vertical
        writer.writeUE(0)  // max_num_reorder_frames：不重排
        writer.writeUE(max(layout.maxNumRefFrames, 1))  // max_dec_frame_buffering：够放全部参考帧
        writer.writeTrailingBits()

        var output = Data([nal[nal.startIndex]])
        output.append(contentsOf: escaped(writer.bytes))
        return .added(output)
    }

    /// 对一段 Annex-B 数据（一个访问单元，或者任意一段码流）：里面的 SPS 补上声明，其余原样。
    /// 没有 SPS、SPS 已经带声明、SPS 解析不了，都原样返回。输出的起始码一律是 4 字节的。
    public static func addingNoReordering(toAnnexB data: Data) -> Data {
        guard let units = try? AnnexB.units(in: data), units.contains(where: { ($0.first ?? 0) & 0x1F == 7 })
        else { return data }
        var changed = false
        var rebuilt: [Data] = []
        for unit in units {
            if (unit.first ?? 0) & 0x1F == 7,
                case .added(let rewritten)? = try? addingNoReordering(toSPS: unit)
            {
                rebuilt.append(rewritten)
                changed = true
            } else {
                rebuilt.append(unit)
            }
        }
        guard changed else { return data }
        var output = Data()
        output.reserveCapacity(data.count + 8)
        for unit in rebuilt {
            output.append(contentsOf: [0, 0, 0, 1])
            output.append(unit)
        }
        return output
    }

    /// 参数集声明的「最多为重排攒几帧」（`max_num_reorder_frames`）。没有这组声明时返回 nil。
    /// 解析不了的参数集抛错。
    public static func declaredMaxReorderFrames(inSPS nal: Data) throws -> Int? {
        guard nal.count >= 4, nal[nal.startIndex] & 0x1F == 7 else {
            throw ProtocolError.malformed("不是 H.264 SPS")
        }
        var reader = RBSPBitReader(nalPayload: nal.dropFirst())
        guard try locate(&reader).restrictionPresent else { return nil }
        _ = try reader.bit()  // motion_vectors_over_pic_boundaries_flag
        for _ in 0..<4 { _ = try reader.ue() }  // 两个上限、两个运动矢量长度
        return try reader.ue()
    }

    /// 参数集的语法在第几位结束（结束位所在的那一位），并核对结尾合规：那一位是 1，之后只有 0。
    /// 不合规就抛错：改写要照抄「直到结束位之前」的全部内容，结尾对不上时抄出来的东西不可信。
    /// `reader` 须停在 `bitstream_restriction_flag` 之后，也就是 `locate` 返回时的位置。
    static func syntaxEnd(_ reader: inout RBSPBitReader, restrictionPresent: Bool) throws -> Int {
        if restrictionPresent {
            _ = try reader.bit()  // motion_vectors_over_pic_boundaries_flag
            for _ in 0..<6 { _ = try reader.ue() }  // 两个上限、两个运动矢量长度、重排帧数、缓冲帧数
        }
        let endAt = reader.position
        let rbsp = reader.rbsp
        func bit(_ index: Int) -> Int { Int(rbsp[index >> 3] >> (7 - (index & 7))) & 1 }
        guard endAt < rbsp.count * 8, bit(endAt) == 1 else {
            throw ProtocolError.malformed("SPS 结尾没有结束位")
        }
        for index in (endAt + 1)..<(rbsp.count * 8) where bit(index) != 0 {
            throw ProtocolError.malformed("SPS 结束位之后还有数据")
        }
        return endAt
    }

    // MARK: 找到要改的那一位

    struct Layout: Equatable {
        /// 照抄到第几位为止（RBSP 里的位序号）。
        var insertAt: Int
        var vuiPresent: Bool
        var restrictionPresent: Bool
        var maxNumRefFrames: Int
        /// `video_signal_type_present_flag` 在第几位；没有 VUI 时为 nil。
        var videoSignalFlagAt: Int?
        /// 参数集里已有的视频信号说明；没有（标志位为 0 或没有 VUI）时为 nil。
        var videoSignal: VideoSignal?
    }

    struct VideoSignal: Equatable {
        var fullRange: Bool
        /// 原色、传递特性、矩阵系数；`colour_description_present_flag` 为 0 时为 nil。
        var colour: (primaries: UInt8, transfer: UInt8, matrix: UInt8)?

        static func == (lhs: VideoSignal, rhs: VideoSignal) -> Bool {
            lhs.fullRange == rhs.fullRange && lhs.colour?.primaries == rhs.colour?.primaries
                && lhs.colour?.transfer == rhs.colour?.transfer && lhs.colour?.matrix == rhs.colour?.matrix
        }
    }

    /// 把 SPS 从头走到 VUI 的 `bitstream_restriction_flag`（ITU-T H.264 §7.3.2.1.1 与附录 E.1.1）。
    static func locate(_ reader: inout RBSPBitReader) throws -> Layout {
        let profile = UInt8(try reader.bits(8))
        _ = try reader.bits(8)  // constraint_set 标志与保留位
        _ = try reader.bits(8)  // level_idc
        _ = try reader.ue()  // seq_parameter_set_id
        if H264SPS.extendedProfiles.contains(profile) {
            let chroma = try reader.ue()
            guard chroma <= 3 else { throw ProtocolError.malformed("chroma_format_idc 非法") }
            if chroma == 3 { _ = try reader.bit() }  // separate_colour_plane_flag
            _ = try reader.ue()  // bit_depth_luma_minus8
            _ = try reader.ue()  // bit_depth_chroma_minus8
            _ = try reader.bit()  // qpprime_y_zero_transform_bypass_flag
            if try reader.flag() {  // seq_scaling_matrix_present_flag
                for index in 0..<(chroma != 3 ? 8 : 12) {
                    if try reader.flag() { try skipScalingList(&reader, size: index < 6 ? 16 : 64) }
                }
            }
        }
        _ = try reader.ue()  // log2_max_frame_num_minus4
        let pocType = try reader.ue()
        if pocType == 0 {
            _ = try reader.ue()  // log2_max_pic_order_cnt_lsb_minus4
        } else if pocType == 1 {
            _ = try reader.bit()  // delta_pic_order_always_zero_flag
            _ = try reader.se()  // offset_for_non_ref_pic
            _ = try reader.se()  // offset_for_top_to_bottom_field
            let cycle = try reader.ue()
            guard cycle <= 255 else { throw ProtocolError.malformed("POC 周期非法") }
            for _ in 0..<cycle { _ = try reader.se() }
        } else if pocType != 2 {
            throw ProtocolError.malformed("pic_order_cnt_type 非法")
        }
        let maxNumRefFrames = try reader.ue()
        guard maxNumRefFrames <= 16 else { throw ProtocolError.malformed("max_num_ref_frames 非法") }
        _ = try reader.bit()  // gaps_in_frame_num_value_allowed_flag
        _ = try reader.ue()  // pic_width_in_mbs_minus1
        _ = try reader.ue()  // pic_height_in_map_units_minus1
        if try !reader.flag() { _ = try reader.bit() }  // frame_mbs_only_flag；否则 mb_adaptive_frame_field_flag
        _ = try reader.bit()  // direct_8x8_inference_flag
        if try reader.flag() {  // frame_cropping_flag
            for _ in 0..<4 { _ = try reader.ue() }
        }
        let vuiFlagAt = reader.position
        guard try reader.flag() else {
            return Layout(
                insertAt: vuiFlagAt, vuiPresent: false, restrictionPresent: false,
                maxNumRefFrames: maxNumRefFrames)
        }
        if try reader.flag() {  // aspect_ratio_info_present_flag
            if try reader.bits(8) == 255 { _ = try reader.bits(32) }  // Extended_SAR：sar_width、sar_height
        }
        // overscan_info_present_flag → overscan_appropriate_flag
        if try reader.flag() { _ = try reader.bit() }
        let videoSignalFlagAt = reader.position
        var videoSignal: VideoSignal?
        if try reader.flag() {  // video_signal_type_present_flag
            _ = try reader.bits(3)  // video_format
            var signal = VideoSignal(fullRange: try reader.flag(), colour: nil)
            if try reader.flag() {  // colour_description_present_flag
                signal.colour = (
                    UInt8(try reader.bits(8)), UInt8(try reader.bits(8)), UInt8(try reader.bits(8))
                )
            }
            videoSignal = signal
        }
        if try reader.flag() {  // chroma_loc_info_present_flag
            _ = try reader.ue()
            _ = try reader.ue()
        }
        if try reader.flag() {  // timing_info_present_flag
            _ = try reader.bits(32)  // num_units_in_tick
            _ = try reader.bits(32)  // time_scale
            _ = try reader.bit()  // fixed_frame_rate_flag
        }
        let nalHRD = try reader.flag()
        if nalHRD { try skipHRD(&reader) }
        let vclHRD = try reader.flag()
        if vclHRD { try skipHRD(&reader) }
        if nalHRD || vclHRD { _ = try reader.bit() }  // low_delay_hrd_flag
        _ = try reader.bit()  // pic_struct_present_flag
        let restrictionAt = reader.position
        let present = try reader.flag()
        return Layout(
            insertAt: restrictionAt, vuiPresent: true, restrictionPresent: present,
            maxNumRefFrames: maxNumRefFrames, videoSignalFlagAt: videoSignalFlagAt, videoSignal: videoSignal)
    }

    private static func skipHRD(_ reader: inout RBSPBitReader) throws {
        let count = try reader.ue() + 1  // cpb_cnt_minus1
        guard count <= 32 else { throw ProtocolError.malformed("cpb_cnt 非法") }
        _ = try reader.bits(8)  // bit_rate_scale、cpb_size_scale
        for _ in 0..<count {
            _ = try reader.ue()  // bit_rate_value_minus1
            _ = try reader.ue()  // cpb_size_value_minus1
            _ = try reader.bit()  // cbr_flag
        }
        _ = try reader.bits(20)  // 四个 5 位的长度字段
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

    // MARK: 按位写

    struct BitWriter {
        private(set) var bytes: [UInt8] = []
        private var used = 0

        mutating func write(_ value: Int, bits count: Int) {
            for shift in stride(from: count - 1, through: 0, by: -1) {
                if used & 7 == 0 { bytes.append(0) }
                if (value >> shift) & 1 == 1 { bytes[bytes.count - 1] |= UInt8(0x80 >> (used & 7)) }
                used += 1
            }
        }

        /// 无符号 Exp-Golomb。
        mutating func writeUE(_ value: Int) {
            let coded = value + 1
            let length = Int.bitWidth - coded.leadingZeroBitCount
            write(0, bits: length - 1)
            write(coded, bits: length)
        }

        /// 把 `source` 的前 `count` 位照抄过来。
        mutating func copy(bits count: Int, from source: [UInt8]) {
            copy(bits: 0..<count, from: source)
        }

        /// 把 `source` 里第 `range` 位照抄过来。
        mutating func copy(bits range: Range<Int>, from source: [UInt8]) {
            for index in range {
                write(Int(source[index >> 3] >> (7 - (index & 7))) & 1, bits: 1)
            }
        }

        /// 结尾：一个 1，再补 0 到整字节。
        mutating func writeTrailingBits() {
            write(1, bits: 1)
            while used & 7 != 0 { write(0, bits: 1) }
        }
    }

    /// 加回防竞争字节：连续两个 00 之后跟着 00–03 时，中间插一个 03。
    static func escaped(_ rbsp: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(rbsp.count + 4)
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2, byte <= 3 {
                output.append(3)
                zeros = 0
            }
            output.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return output
    }
}
