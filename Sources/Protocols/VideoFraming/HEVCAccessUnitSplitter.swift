import CastLinkCore
import Foundation

/// H.265 Annex-B 基本流（`.h265` / `.hevc` 文件）→ 访问单元（一帧）切分。给离线工具与测试用，一次切完。
///
/// 边界判据（ITU-T H.265 §7.4.2.4.4 的常用部分）：当前单元已含切片后，遇到 VPS/SPS/PPS/AUD、前缀 SEI
/// 等「只能出现在一帧开头」的 NAL，或 `first_slice_segment_in_pic_flag == 1` 的新切片，即开新单元。
public enum HEVCAccessUnitSplitter {
    public struct AccessUnit: Equatable, Sendable {
        /// 本帧的 Annex-B 字节（统一 4 字节起始码）。
        public let annexB: Data
        /// 含随机接入点切片（IRAP，NAL 类型 16...21）。
        public let isKeyframe: Bool
    }

    public static func split(_ stream: Data) -> [AccessUnit] {
        guard let units = try? AnnexB.units(in: stream) else { return [] }
        var out: [AccessUnit] = []
        var current: [Data] = []
        var hasVCL = false
        var isKey = false
        func flush() {
            if hasVCL { out.append(AccessUnit(annexB: NALInspector.annexB(current), isKeyframe: isKey)) }
            current = []
            hasVCL = false
            isKey = false
        }
        for unit in units {
            guard unit.count >= 2 else { continue }
            let type = (unit[unit.startIndex] >> 1) & 0x3F
            let isVCL = type <= 31
            let startsNewUnit: Bool
            if isVCL {
                // 切片头的第一个比特就是 first_slice_segment_in_pic_flag（紧跟 2 字节 NAL 头）。
                startsNewUnit = unit.count >= 3 && unit[unit.startIndex + 2] & 0x80 != 0
            } else {
                // VPS/SPS/PPS/AUD(32...35)、前缀 SEI(39)、保留与未指定的前导类型(41...44、48...55)。
                startsNewUnit =
                    (32...35).contains(type) || type == 39 || (41...44).contains(type)
                    || (48...55).contains(type)
            }
            if hasVCL && startsNewUnit { flush() }
            current.append(unit)
            if isVCL {
                hasVCL = true
                if (16...21).contains(type) { isKey = true }
            }
        }
        flush()
        return out
    }
}
