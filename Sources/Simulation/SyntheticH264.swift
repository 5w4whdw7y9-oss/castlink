import CastLinkPorts
import Foundation

/// 合成的**合法** H.264 参数集：给仿真里需要真 SPS 的环节用（比如车机的首帧尺寸校验）。
///
/// 编码器对任意显示尺寸的做法是固定的：编码尺寸向上取到宏块（16 像素）边界，多出的部分
/// 用 `frame_cropping` 声明裁掉。这里照此编出一条 Baseline SPS，不依赖真编码器。
public enum SyntheticH264 {
    public static let startCode = Data([0, 0, 0, 1])
    /// 一条常见的 Baseline PPS（内容与尺寸无关）。
    public static let pps = Data([0x68, 0xCE, 0x3C, 0x80])

    /// 显示尺寸为 `displayWidth × displayHeight` 的 SPS NAL（含 NAL 头 0x67）。
    ///
    /// 写进 SPS 的颜色说明（VUI 的 `video_signal_type`）：数值范围与三项颜色的编号。
    public struct ColourDescription: Sendable, Equatable {
        public var fullRange: Bool
        public var primaries: Int
        public var transfer: Int
        public var matrix: Int

        public init(fullRange: Bool = false, primaries: Int = 1, transfer: Int = 1, matrix: Int) {
            self.fullRange = fullRange
            self.primaries = primaries
            self.transfer = transfer
            self.matrix = matrix
        }

        /// 视频编码端口要求的写法：视频范围，原色与传递特性 1，矩阵 6（BT.601）或 1（BT.709）。
        public static func matching(_ matrix: VideoColorMatrix) -> ColourDescription {
            ColourDescription(matrix: matrix == .bt601 ? 6 : 1)
        }
    }

    /// `maxReorderFrames` 不为 nil 时 VUI 里带上「最多为重排攒几帧」那一组声明
    /// （`max_num_reorder_frames`）；视频编码端口要求编码器声明 0，即不重排。
    /// `colour` 不为 nil 时 VUI 里带上颜色说明。两样都没有就不带 VUI。
    /// `profile` 决定 `profile_idc`（以及高档多出来的那几个字段）；片的内容是占位的，和档次无关。
    public static func sps(
        displayWidth: Int, displayHeight: Int, maxReorderFrames: Int? = nil, colour: ColourDescription? = nil,
        profile: H264Profile = .baseline
    ) -> Data {
        let widthInMacroblocks = (displayWidth + 15) / 16
        let heightInMacroblocks = (displayHeight + 15) / 16
        // 4:2:0 下裁剪单位是 2 个亮度像素。
        let cropRight = (widthInMacroblocks * 16 - displayWidth) / 2
        let cropBottom = (heightInMacroblocks * 16 - displayHeight) / 2

        var bits = BitWriter()
        bits.write(Int(profile.profileIDC), bits: 8)  // profile_idc
        // constraint_set 标志：基线同时满足 0 和 1，主档满足 1，高档都不设。
        bits.write(profile == .baseline ? 0xC0 : profile == .main ? 0x40 : 0x00, bits: 8)
        bits.write(40, bits: 8)  // level_idc
        bits.writeUE(0)  // seq_parameter_set_id
        if profile == .high {
            bits.writeUE(1)  // chroma_format_idc：4:2:0
            bits.writeUE(0)  // bit_depth_luma_minus8
            bits.writeUE(0)  // bit_depth_chroma_minus8
            bits.write(0, bits: 1)  // qpprime_y_zero_transform_bypass_flag
            bits.write(0, bits: 1)  // seq_scaling_matrix_present_flag
        }
        bits.writeUE(0)  // log2_max_frame_num_minus4
        bits.writeUE(2)  // pic_order_cnt_type
        bits.writeUE(1)  // max_num_ref_frames
        bits.write(0, bits: 1)  // gaps_in_frame_num_value_allowed_flag
        bits.writeUE(widthInMacroblocks - 1)
        bits.writeUE(heightInMacroblocks - 1)
        bits.write(1, bits: 1)  // frame_mbs_only_flag
        bits.write(1, bits: 1)  // direct_8x8_inference_flag
        if cropRight > 0 || cropBottom > 0 {
            bits.write(1, bits: 1)
            bits.writeUE(0)
            bits.writeUE(cropRight)
            bits.writeUE(0)
            bits.writeUE(cropBottom)
        } else {
            bits.write(0, bits: 1)
        }
        if maxReorderFrames != nil || colour != nil {
            bits.write(1, bits: 1)  // vui_parameters_present_flag
            bits.write(0, bits: 2)  // 宽高比、过扫描：没有
            if let colour {
                bits.write(1, bits: 1)  // video_signal_type_present_flag
                bits.write(5, bits: 3)  // video_format：未指明
                bits.write(colour.fullRange ? 1 : 0, bits: 1)  // video_full_range_flag
                bits.write(1, bits: 1)  // colour_description_present_flag
                bits.write(colour.primaries, bits: 8)
                bits.write(colour.transfer, bits: 8)
                bits.write(colour.matrix, bits: 8)
            } else {
                bits.write(0, bits: 1)
            }
            bits.write(0, bits: 5)  // 色度位置、时基、两种 HRD、pic_struct：都没有
            if let maxReorderFrames {
                bits.write(1, bits: 1)  // bitstream_restriction_flag
                bits.write(1, bits: 1)  // motion_vectors_over_pic_boundaries_flag
                bits.writeUE(0)  // max_bytes_per_pic_denom
                bits.writeUE(0)  // max_bits_per_mb_denom
                bits.writeUE(16)  // log2_max_mv_length_horizontal
                bits.writeUE(16)  // log2_max_mv_length_vertical
                bits.writeUE(maxReorderFrames)  // max_num_reorder_frames
                bits.writeUE(max(maxReorderFrames, 1))  // max_dec_frame_buffering：不小于参考帧数（1）
            } else {
                bits.write(0, bits: 1)
            }
        } else {
            bits.write(0, bits: 1)  // vui_parameters_present_flag
        }
        bits.write(1, bits: 1)  // rbsp_stop_one_bit
        return Data([0x67]) + escaped(bits.finish())
    }

    /// 一帧带参数集的关键帧（Annex-B）：SPS + PPS + 一个 IDR 片（`payload` 为片内容占位）。
    public static func keyframe(
        displayWidth: Int, displayHeight: Int, payload: Data = Data([0x88, 0x84, 0x21]),
        maxReorderFrames: Int? = nil, colour: ColourDescription? = nil, profile: H264Profile = .baseline
    ) -> Data {
        startCode
            + sps(
                displayWidth: displayWidth, displayHeight: displayHeight, maxReorderFrames: maxReorderFrames,
                colour: colour, profile: profile)
            + startCode + pps + startCode + Data([0x65]) + payload
    }

    /// 加防竞争字节：载荷里出现 `00 00` 后跟 ≤ 3 的字节时插入 `03`。
    private static func escaped(_ payload: [UInt8]) -> Data {
        var out = Data(capacity: payload.count + 4)
        var zeros = 0
        for byte in payload {
            if zeros >= 2, byte <= 3 {
                out.append(3)
                zeros = 0
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    private struct BitWriter {
        private var bytes: [UInt8] = []
        private var current: UInt8 = 0
        private var filled = 0

        mutating func write(_ value: Int, bits: Int) {
            for shift in stride(from: bits - 1, through: 0, by: -1) {
                current = (current << 1) | UInt8((value >> shift) & 1)
                filled += 1
                if filled == 8 {
                    bytes.append(current)
                    current = 0
                    filled = 0
                }
            }
        }

        mutating func writeUE(_ value: Int) {
            let code = value + 1
            let length = Int.bitWidth - code.leadingZeroBitCount
            write(0, bits: length - 1)
            write(code, bits: length)
        }

        mutating func finish() -> [UInt8] {
            if filled > 0 { bytes.append(current << UInt8(8 - filled)) }
            return bytes
        }
    }
}
