import CastLinkCore
import Foundation

/// H.264 Annex-B 基本流（`.h264` 文件 / 编码器管道）→ 访问单元（一帧）切分，可增量喂入。
///
/// 访问单元边界按 §7.4.1.2.3/7.4.1.2.4 的常用判据：当前单元已含切片后，遇到 AUD/SPS/PPS/SEI
/// 或 `first_mb_in_slice == 0` 的新切片即开新单元（不处理 ASO/FMO 这类乱序切片，实时编码器不用）。
///
/// 基本流没有长度前缀，一帧要等到**下一帧的第一个 NAL 出现**才能确认结束，所以对实时管道有
/// 一帧的固有滞后；文件结束时调 `finish()` 取出最后一帧。
public struct H264AccessUnitSplitter: Sendable {
    public struct AccessUnit: Equatable, Sendable {
        /// 本帧的 Annex-B 字节（统一 4 字节起始码）。
        public let annexB: Data
        /// 含 IDR 切片。
        public let isKeyframe: Bool
        /// 含 B 切片：说明码流有帧重排，解码序 ≠ 显示序（低延迟投屏不该出现）。
        public let hasBSlice: Bool
    }

    private var buffer: [UInt8] = []
    private var scanFrom = 0
    /// 当前 NAL 内容在 `buffer` 里的起点；nil 表示还没见到第一个起始码。
    private var nalStart: Int?
    private var current: [Data] = []
    private var currentHasVCL = false
    private var currentIsKey = false
    private var currentHasB = false

    public init() {}

    /// 喂入一段字节，返回已能确认结束的访问单元。
    public mutating func append(_ bytes: Data) -> [AccessUnit] {
        buffer.append(contentsOf: bytes)
        var out: [AccessUnit] = []
        var i = scanFrom
        let count = buffer.count
        while i + 3 <= count {
            // 起始码 `00 00 01` 的第三字节是 1、前两字节是 0：第三字节非 0 时，
            // 起始码不可能从 i、i+1、i+2 任何一处开始，可一次跳 3 字节。
            let third = buffer[i + 2]
            if third == 0 {
                i += 1
            } else if third == 1, buffer[i] == 0, buffer[i + 1] == 0 {
                if let start = nalStart { accept(start: start, end: i, into: &out) }
                nalStart = i + 3
                i += 3
            } else {
                i += 3
            }
        }
        scanFrom = min(i, count)
        if let start = nalStart, start > 0 {
            buffer.removeFirst(start)
            scanFrom = max(0, scanFrom - start)
            nalStart = 0
        } else if nalStart == nil, count > 3 {
            // 还没见到起始码：只留可能跨边界的末 2 字节，避免垃圾前缀无限堆积。
            buffer.removeFirst(count - 2)
            scanFrom = 0
        }
        return out
    }

    /// 流结束：把最后一个 NAL 与未闭合的访问单元取出。
    public mutating func finish() -> [AccessUnit] {
        var out: [AccessUnit] = []
        if let start = nalStart { accept(start: start, end: buffer.count, into: &out) }
        if currentHasVCL { out.append(takeCurrent()) }
        buffer = []
        scanFrom = 0
        nalStart = nil
        current = []
        return out
    }

    private mutating func accept(start: Int, end: Int, into out: inout [AccessUnit]) {
        var stop = end
        while stop > start, buffer[stop - 1] == 0 { stop -= 1 }  // 起始码前的补零不属于 NAL
        guard stop > start else { return }
        let nal = Data(buffer[start..<stop])
        let type = nal[nal.startIndex] & 0x1F
        let isVCL = (1...5).contains(type)

        let startsNewUnit: Bool
        if isVCL {
            // first_mb_in_slice 是切片头第一个 ue(v)：值 0 编码为单个比特 1。
            let firstMBIsZero = nal.count >= 2 && nal[nal.startIndex + 1] & 0x80 != 0
            startsNewUnit = currentHasVCL && firstMBIsZero
        } else {
            startsNewUnit =
                currentHasVCL
                && (type == 6 || type == 7 || type == 8 || type == 9 || (14...18).contains(type))
        }
        if startsNewUnit { out.append(takeCurrent()) }

        current.append(nal)
        if isVCL {
            currentHasVCL = true
            if type == 5 { currentIsKey = true }
            if Self.isBSlice(nal) { currentHasB = true }
        }
    }

    private mutating func takeCurrent() -> AccessUnit {
        let unit = AccessUnit(
            annexB: NALInspector.annexB(current), isKeyframe: currentIsKey, hasBSlice: currentHasB)
        current = []
        currentHasVCL = false
        currentIsKey = false
        currentHasB = false
        return unit
    }

    /// 切片头：`first_mb_in_slice` ue(v)、`slice_type` ue(v)；`slice_type % 5 == 1` 为 B。
    private static func isBSlice(_ nal: Data) -> Bool {
        var reader = RBSPBitReader(nalPayload: nal.dropFirst().prefix(12))
        guard (try? reader.ue()) != nil, let sliceType = try? reader.ue() else { return false }
        return sliceType % 5 == 1
    }
}
