import CastLinkCore
import Foundation

/// H.265 序列参数集（SPS）里与封装有关的字段（ITU-T H.265 §7.3.2.2 序列参数集、§7.3.3 档次/层/级别）：
/// 档次、层、级别、色度格式、位深，以及**裁剪后的真实画面尺寸**。fMP4 的 `hvcC` 配置记录与
/// MSE 的 codecs 串都从这里来。
public struct HEVCSPS: Equatable, Sendable {
    /// `general_profile_space`（0...3）。
    public let profileSpace: UInt8
    /// `general_tier_flag`：false = Main 层，true = High 层。
    public let tierFlag: Bool
    /// `general_profile_idc`（1 = Main，2 = Main 10 …）。
    public let profileIDC: UInt8
    /// `general_profile_compatibility_flag[0...31]`，第 0 个标志在最高位。
    public let compatibilityFlags: UInt32
    /// 档次之后的 48 个约束标志位（低 48 位有效，线上顺序即高位在前）。
    public let constraintFlags: UInt64
    /// `general_level_idc`（级别 × 30，如 4.0 级 = 120）。
    public let levelIDC: UInt8
    /// 0 = 单色，1 = 4:2:0，2 = 4:2:2，3 = 4:4:4。
    public let chromaFormatIDC: Int
    public let bitDepthLuma: Int
    public let bitDepthChroma: Int
    /// 时间子层数（`sps_max_sub_layers_minus1 + 1`）。
    public let maxSubLayers: Int
    public let temporalIDNesting: Bool
    /// 一致性窗口裁剪后的显示宽高（像素）。
    public let width: Int
    public let height: Int

    static let maxDimension = 16384

    /// 解析一个 SPS NAL（含 2 字节 NAL 头，不含起始码）。
    public static func parse(_ nal: Data) throws -> HEVCSPS {
        guard nal.count >= 4, (nal[nal.startIndex] >> 1) & 0x3F == 33 else {
            throw ProtocolError.malformed("不是 H.265 SPS")
        }
        var reader = RBSPBitReader(nalPayload: nal.dropFirst(2))
        _ = try reader.bits(4)  // sps_video_parameter_set_id
        let maxSubLayersMinus1 = try reader.bits(3)
        let nesting = try reader.flag()

        // profile_tier_level( 1, sps_max_sub_layers_minus1 )
        let space = UInt8(try reader.bits(2))
        let tier = try reader.flag()
        let profile = UInt8(try reader.bits(5))
        let compatibility = UInt32(try reader.bits(32))
        let constraints = (UInt64(try reader.bits(24)) << 24) | UInt64(try reader.bits(24))
        let level = UInt8(try reader.bits(8))
        var subLayerProfilePresent: [Bool] = []
        var subLayerLevelPresent: [Bool] = []
        for _ in 0..<maxSubLayersMinus1 {
            subLayerProfilePresent.append(try reader.flag())
            subLayerLevelPresent.append(try reader.flag())
        }
        if maxSubLayersMinus1 > 0 {
            for _ in maxSubLayersMinus1..<8 { _ = try reader.bits(2) }  // reserved_zero_2bits
        }
        for index in 0..<maxSubLayersMinus1 {
            if subLayerProfilePresent[index] {
                // 子层的档次信息：2 + 1 + 5 + 32 + 48 = 88 位，封装用不到。
                _ = try reader.bits(32)
                _ = try reader.bits(32)
                _ = try reader.bits(24)
            }
            if subLayerLevelPresent[index] { _ = try reader.bits(8) }
        }

        guard try reader.ue() <= 15 else { throw ProtocolError.malformed("sps_seq_parameter_set_id 非法") }
        let chroma = try reader.ue()
        guard chroma <= 3 else { throw ProtocolError.malformed("chroma_format_idc 非法") }
        var separatePlanes = false
        if chroma == 3 { separatePlanes = try reader.flag() }
        let codedWidth = try reader.ue()
        let codedHeight = try reader.ue()
        guard (1...maxDimension).contains(codedWidth), (1...maxDimension).contains(codedHeight) else {
            throw ProtocolError.limitExceeded("SPS 画面尺寸")
        }
        var crop = (left: 0, right: 0, top: 0, bottom: 0)
        if try reader.flag() {  // conformance_window_flag
            crop.left = try reader.ue()
            crop.right = try reader.ue()
            crop.top = try reader.ue()
            crop.bottom = try reader.ue()
        }
        let lumaDepth = 8 + (try reader.ue())
        let chromaDepth = 8 + (try reader.ue())
        guard lumaDepth <= 16, chromaDepth <= 16 else { throw ProtocolError.malformed("位深非法") }

        // 裁剪偏移以色度采样为单位（表 6-1）：4:2:0 横竖各 2，4:2:2 横 2 竖 1，其余为 1。
        let chromaArrayType = separatePlanes ? 0 : chroma
        let unitX = (chromaArrayType == 1 || chromaArrayType == 2) ? 2 : 1
        let unitY = chromaArrayType == 1 ? 2 : 1
        guard crop.left <= maxDimension, crop.right <= maxDimension, crop.top <= maxDimension,
            crop.bottom <= maxDimension
        else { throw ProtocolError.malformed("SPS 裁剪偏移非法") }
        let width = codedWidth - unitX * (crop.left + crop.right)
        let height = codedHeight - unitY * (crop.top + crop.bottom)
        guard width > 0, height > 0 else { throw ProtocolError.malformed("SPS 裁剪后尺寸非法") }

        return HEVCSPS(
            profileSpace: space, tierFlag: tier, profileIDC: profile, compatibilityFlags: compatibility,
            constraintFlags: constraints, levelIDC: level, chromaFormatIDC: chroma, bitDepthLuma: lumaDepth,
            bitDepthChroma: chromaDepth, maxSubLayers: maxSubLayersMinus1 + 1, temporalIDNesting: nesting,
            width: width, height: height)
    }

    /// MSE / `MediaSource.isTypeSupported` 用的 codecs 串（ISO/IEC 14496-15 附录 E），
    /// 如 Main 档 2.0 级 = `hvc1.1.6.L60.90`，Main 10 档 4.0 级 = `hvc1.2.4.L120.90`。
    public func codecString(sampleEntry: String = "hvc1") -> String {
        let space = ["", "A", "B", "C"][Int(profileSpace & 0x3)]
        // 兼容标志要按位倒序写成十六进制（标准如此规定），不带前导零。
        var reversed: UInt32 = 0
        for bit in 0..<32 where compatibilityFlags & (1 << UInt32(bit)) != 0 {
            reversed |= 1 << UInt32(31 - bit)
        }
        var constraintBytes = (0..<6).map { UInt8((constraintFlags >> UInt64(8 * (5 - $0))) & 0xFF) }
        while let last = constraintBytes.last, last == 0 { constraintBytes.removeLast() }
        var out = "\(sampleEntry).\(space)\(profileIDC).\(String(reversed, radix: 16, uppercase: true))"
        out += ".\(tierFlag ? "H" : "L")\(levelIDC)"
        for byte in constraintBytes { out += "." + String(byte, radix: 16, uppercase: true) }
        return out
    }
}

/// H.265 解码器配置记录（`hvcC` 盒的负载，ISO/IEC 14496-15 §8.3.3.1）。
public enum HEVCConfigurationRecord {
    /// 由一组参数集 NAL（VPS / SPS / PPS，不含起始码，顺序随意）构造。缺任一种、或 SPS 解析不了，返回 nil。
    ///
    /// 写法与 ffmpeg 对齐（逐字节核对过）：参数集按 VPS、SPS、PPS 各成一个数组、标记为「完整」
    /// （样本里不再带参数集，对应 `hvc1` 采样项）；没有码流分段信息时并行度类型填 0。
    public static func build(parameterSets units: [Data]) -> (record: Data, sps: HEVCSPS)? {
        var byType: [UInt8: [Data]] = [32: [], 33: [], 34: []]
        for unit in units {
            guard let first = unit.first else { continue }
            let type = (first >> 1) & 0x3F
            guard byType[type] != nil, unit.count <= 0xFFFF else { continue }
            if !(byType[type] ?? []).contains(unit) { byType[type]?.append(unit) }
        }
        guard let vps = byType[32], let spsList = byType[33], let pps = byType[34], !vps.isEmpty,
            let firstSPS = spsList.first, !pps.isEmpty, let sps = try? HEVCSPS.parse(firstSPS)
        else { return nil }

        var record = Data([1])
        record.append((sps.profileSpace & 0x3) << 6 | (sps.tierFlag ? 0x20 : 0) | (sps.profileIDC & 0x1F))
        for shift in stride(from: 24, through: 0, by: -8) {
            record.append(UInt8((sps.compatibilityFlags >> UInt32(shift)) & 0xFF))
        }
        for shift in stride(from: 40, through: 0, by: -8) {
            record.append(UInt8((sps.constraintFlags >> UInt64(shift)) & 0xFF))
        }
        record.append(sps.levelIDC)
        record.append(contentsOf: [0xF0, 0x00])  // 保留位 + min_spatial_segmentation_idc = 0
        record.append(0xFC)  // 保留位 + parallelismType = 0（未知）
        record.append(0xFC | UInt8(sps.chromaFormatIDC & 0x3))
        record.append(0xF8 | UInt8((sps.bitDepthLuma - 8) & 0x7))
        record.append(0xF8 | UInt8((sps.bitDepthChroma - 8) & 0x7))
        record.append(contentsOf: [0, 0])  // avgFrameRate：未指定
        // constantFrameRate(2) = 0 | numTemporalLayers(3) | temporalIdNested(1) | lengthSizeMinusOne(2) = 3
        record.append(UInt8((sps.maxSubLayers & 0x7) << 3) | (sps.temporalIDNesting ? 0x04 : 0) | 0x03)
        record.append(3)
        for (type, list) in [(UInt8(32), vps), (UInt8(33), spsList), (UInt8(34), pps)] {
            record.append(0x80 | type)  // array_completeness = 1
            record.append(contentsOf: [UInt8(list.count >> 8), UInt8(list.count & 0xFF)])
            for unit in list {
                record.append(contentsOf: [UInt8(unit.count >> 8), UInt8(unit.count & 0xFF)])
                record.append(unit)
            }
        }
        return (record, sps)
    }
}
