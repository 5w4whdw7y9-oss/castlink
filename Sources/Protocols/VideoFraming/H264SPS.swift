import CastLinkCore
import Foundation

/// RBSP 位读取器：先去掉防竞争字节（`00 00 03` → `00 00`），再按位读，含 Exp-Golomb。
/// 越界一律抛 `ProtocolError`，绝不读出界。
struct RBSPBitReader {
    private let bytes: [UInt8]
    private var bitOffset = 0

    /// `nalPayload` 为去掉 NAL 头之后的字节。
    init(nalPayload: Data) {
        var out: [UInt8] = []
        out.reserveCapacity(nalPayload.count)
        var zeros = 0
        for byte in nalPayload {
            if zeros >= 2, byte == 3 {
                zeros = 0
                continue
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        bytes = out
    }

    /// 已经读到第几位（从 RBSP 的第 0 位数起）。
    var position: Int { bitOffset }

    /// 去掉防竞争字节之后的全部字节。
    var rbsp: [UInt8] { bytes }

    mutating func bit() throws -> Int {
        let index = bitOffset >> 3
        guard index < bytes.count else { throw ProtocolError.malformed("RBSP 读越界") }
        let value = (Int(bytes[index]) >> (7 - (bitOffset & 7))) & 1
        bitOffset += 1
        return value
    }

    mutating func flag() throws -> Bool { try bit() == 1 }

    mutating func bits(_ count: Int) throws -> Int {
        var value = 0
        for _ in 0..<count { value = (value << 1) | (try bit()) }
        return value
    }

    /// 无符号 Exp-Golomb `ue(v)`。
    mutating func ue() throws -> Int {
        var zeros = 0
        while try bit() == 0 {
            zeros += 1
            guard zeros <= 31 else { throw ProtocolError.malformed("Exp-Golomb 前导零过长") }
        }
        return (1 << zeros) - 1 + (try bits(zeros))
    }

    /// 有符号 Exp-Golomb `se(v)`。
    mutating func se() throws -> Int {
        let code = try ue()
        return code & 1 == 1 ? (code + 1) / 2 : -(code / 2)
    }
}

/// H.264 序列参数集（SPS）解析（ITU-T H.264 §7.3.2.1.1）：取档次/级别、色度格式、位深与
/// **裁剪后的真实画面尺寸**。容器里声明的宽高（协商值）可能与码流不符，以码流为准。
public struct H264SPS: Equatable, Sendable {
    public let profileIDC: UInt8
    /// `constraint_set0..5_flag` + 2 个保留位，原样一个字节。
    public let constraintFlags: UInt8
    public let levelIDC: UInt8
    /// 0=单色 1=4:2:0 2=4:2:2 3=4:4:4。
    public let chromaFormatIDC: Int
    public let bitDepthLuma: Int
    public let bitDepthChroma: Int
    /// 显示顺序的编码方式（`pic_order_cnt_type`）：0、1、2。是 2 时显示顺序就是解码顺序，码流不可能重排。
    public let pictureOrderCountType: Int
    /// 最多用几帧做参考（`max_num_ref_frames`）。
    public let maxReferenceFrames: Int
    /// 逐行编码为 true；false 表示场/MBAFF（高度按两场计）。
    public let frameMBsOnly: Bool
    /// 裁剪后的显示宽高（像素）。
    public let width: Int
    public let height: Int

    /// 这些档次的 SPS 带色度格式/位深/缩放矩阵字段（§7.3.2.1.1）。
    static let extendedProfiles: Set<UInt8> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]

    static let maxMacroblocksPerSide = 4096

    /// 解析一个 SPS NAL（含 1 字节 NAL 头，不含起始码）。
    public static func parse(_ nal: Data) throws -> H264SPS {
        guard nal.count >= 4, nal[nal.startIndex] & 0x1F == 7 else {
            throw ProtocolError.malformed("不是 H.264 SPS")
        }
        var reader = RBSPBitReader(nalPayload: nal.dropFirst())
        let profile = UInt8(try reader.bits(8))
        let flags = UInt8(try reader.bits(8))
        let level = UInt8(try reader.bits(8))
        _ = try reader.ue()  // seq_parameter_set_id

        var chroma = 1
        var separatePlanes = false
        var lumaDepth = 8
        var chromaDepth = 8
        if extendedProfiles.contains(profile) {
            chroma = try reader.ue()
            guard chroma <= 3 else { throw ProtocolError.malformed("chroma_format_idc 非法") }
            if chroma == 3 { separatePlanes = try reader.flag() }
            lumaDepth = 8 + (try reader.ue())
            chromaDepth = 8 + (try reader.ue())
            guard lumaDepth <= 14, chromaDepth <= 14 else { throw ProtocolError.malformed("位深非法") }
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
        let maxReferenceFrames = try reader.ue()
        _ = try reader.bit()  // gaps_in_frame_num_value_allowed_flag
        let widthMBs = try reader.ue() + 1
        let heightMapUnits = try reader.ue() + 1
        let frameMBsOnly = try reader.flag()
        if !frameMBsOnly { _ = try reader.bit() }  // mb_adaptive_frame_field_flag
        _ = try reader.bit()  // direct_8x8_inference_flag
        var crop = (left: 0, right: 0, top: 0, bottom: 0)
        if try reader.flag() {  // frame_cropping_flag
            crop.left = try reader.ue()
            crop.right = try reader.ue()
            crop.top = try reader.ue()
            crop.bottom = try reader.ue()
        }
        guard widthMBs <= maxMacroblocksPerSide, heightMapUnits <= maxMacroblocksPerSide else {
            throw ProtocolError.limitExceeded("SPS 画面尺寸")
        }

        // 裁剪单位（§7.4.2.1.1）：单色/分离色面按亮度采样；否则按色度下采样比。
        let chromaArrayType = separatePlanes ? 0 : chroma
        let fieldFactor = frameMBsOnly ? 1 : 2
        let cropUnitX = (chromaArrayType == 1 || chromaArrayType == 2) ? 2 : 1
        let cropUnitY = (chromaArrayType == 1 ? 2 : 1) * fieldFactor
        let width = widthMBs * 16 - (crop.left + crop.right) * cropUnitX
        let height = heightMapUnits * 16 * fieldFactor - (crop.top + crop.bottom) * cropUnitY
        guard width > 0, height > 0 else { throw ProtocolError.malformed("SPS 裁剪后尺寸非法") }

        return H264SPS(
            profileIDC: profile, constraintFlags: flags, levelIDC: level,
            chromaFormatIDC: chroma, bitDepthLuma: lumaDepth, bitDepthChroma: chromaDepth,
            pictureOrderCountType: pocType, maxReferenceFrames: maxReferenceFrames,
            frameMBsOnly: frameMBsOnly, width: width, height: height)
    }

    /// 跳过一张缩放表（§7.3.2.1.1.1）：`delta_scale` 递推到 `nextScale == 0` 后不再读。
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
}
