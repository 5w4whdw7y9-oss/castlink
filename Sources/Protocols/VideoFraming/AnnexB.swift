import CastLinkCore
import Foundation

/// H.264/HEVC 字节流分帧（纯函数式，无 I/O）。
/// - Annex-B：NAL 以起始码 `00 00 01` 或 `00 00 00 01` 分隔。
/// - avcC/hvcC：NAL 以定长（通常 4 字节）长度前缀分隔（MP4/ISOBMFF 风格）。
/// 面向互操作的公开比特流格式；防御式解析，坏数据抛 `ProtocolError`，绝不越界。
public enum AnnexB {
    static let startCode = Data([0, 0, 0, 1])
    static let maxUnit = 8 * 1024 * 1024

    /// 把 Annex-B 字节流切成一组 NAL 单元（去掉起始码，仅含 NAL 内容）。
    public static func units(in data: Data) throws -> [Data] {
        try nalRanges(in: data).map { Data(data[$0]) }
    }

    /// 零拷贝版：返回各 NAL 单元在 `data` 中的字节范围（不复制内容）。
    /// 热路径（如 Fubs264 封包）用它避免为每个 NAL 各复制一次。
    public static func nalRanges(in data: Data) throws -> [Range<Data.Index>] {
        var ranges: [Range<Data.Index>] = []
        var i = data.startIndex
        let end = data.endIndex
        guard let first = nextStartCode(data, from: i) else {
            if data.isEmpty { return [] }
            throw ProtocolError.malformed("缺少 Annex-B 起始码")
        }
        i = first.contentStart
        while i < end {
            let next = nextStartCode(data, from: i)
            let unitEnd = next?.codeStart ?? end
            guard unitEnd > i else { throw ProtocolError.malformed("空 NAL 单元") }
            guard unitEnd - i <= maxUnit else { throw ProtocolError.limitExceeded("NAL 单元") }
            ranges.append(i..<unitEnd)
            guard let next else { break }
            i = next.contentStart
        }
        return ranges
    }

    /// 把定长长度前缀（avcC，默认 4 字节大端）字节流转成 Annex-B。
    public static func avccToAnnexB(_ data: Data, lengthSize: Int = 4) throws -> Data {
        guard (1...4).contains(lengthSize) else { throw ProtocolError.malformed("非法长度前缀宽度") }
        // 输出≈输入（起始码 4 与长度前缀 lengthSize 相近），预留一把避免追加时反复重分配。
        var output = Data(capacity: data.count + 8)
        var offset = data.startIndex
        let end = data.endIndex
        while offset < end {
            guard end - offset >= lengthSize else { throw ProtocolError.malformed("avcC 长度前缀截断") }
            var length = 0
            for k in 0..<lengthSize { length = (length << 8) | Int(data[offset + k]) }
            offset += lengthSize
            guard length > 0, length <= end - offset, length <= maxUnit else {
                throw ProtocolError.malformed("avcC NAL 长度非法")
            }
            output.append(contentsOf: startCode)
            output.append(data[offset..<offset + length])
            offset += length
        }
        return output
    }

    /// 把 4 字节大端长度前缀的 NAL（avcC）**就地**换成 Annex-B。
    ///
    /// 长度前缀和起始码一样是 4 字节，逐个改写即可：不另开一块内存，画面数据一个字节都不拷
    /// （`avccToAnnexB` 要整帧拷一遍）。给每一帧画面都要过的接收路径用；结果和 `avccToAnnexB(_:lengthSize: 4)`
    /// 逐字节相同，收不下的输入也相同、报的错也相同。结构不对时抛错，`data` 不动（先整个验一遍再改）。
    public static func convertAvccToAnnexBInPlace(_ data: inout Data) throws {
        let count = data.count
        // 先验：只读各个长度前缀，不碰画面数据。
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < count {
                guard count - offset >= 4 else { throw ProtocolError.malformed("avcC 长度前缀截断") }
                let length =
                    (Int(raw[offset]) << 24) | (Int(raw[offset + 1]) << 16) | (Int(raw[offset + 2]) << 8)
                    | Int(raw[offset + 3])
                offset += 4
                guard length > 0, length <= count - offset, length <= maxUnit else {
                    throw ProtocolError.malformed("avcC NAL 长度非法")
                }
                offset += length
            }
        }
        // 再改：每个长度前缀换成 00 00 00 01。
        data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < count {
                let length =
                    (Int(raw[offset]) << 24) | (Int(raw[offset + 1]) << 16) | (Int(raw[offset + 2]) << 8)
                    | Int(raw[offset + 3])
                raw[offset] = 0
                raw[offset + 1] = 0
                raw[offset + 2] = 0
                raw[offset + 3] = 1
                offset += 4 + length
            }
        }
    }

    /// 把 Annex-B 字节流转成定长长度前缀（avcC，默认 4 字节大端）格式。
    /// WebCodecs 配 avcC `description` 时需要长度前缀分块（见 BrowserReceiver）。
    public static func annexBToAvcc(_ data: Data, lengthSize: Int = 4) throws -> Data {
        guard (1...4).contains(lengthSize) else { throw ProtocolError.malformed("非法长度前缀宽度") }
        let maxLength = (1 << (8 * lengthSize)) - 1
        var output = Data()
        for unit in try units(in: data) {
            guard unit.count <= maxLength else {
                throw ProtocolError.malformed("NAL 长度超出 \(lengthSize) 字节前缀可表示范围")
            }
            var length = unit.count
            var prefix = Data(count: lengthSize)
            for i in 0..<lengthSize {
                prefix[lengthSize - 1 - i] = UInt8(length & 0xFF)
                length >>= 8
            }
            output.append(prefix)
            output.append(unit)
        }
        return output
    }

    /// 解析 avcC 配置记录（含 SPS/PPS）转成 Annex-B 参数集。
    public static func avcConfigToAnnexB(_ data: Data) throws -> Data {
        guard data.count >= 7, data[data.startIndex] == 1, data[data.startIndex + 4] & 0x3 == 0x3 else {
            throw ProtocolError.malformed("不支持的 AVC 配置记录")
        }
        var output = Data(capacity: data.count + 8)
        // [5] 低 5 位 = SPS 数量；SPS 条目从 [6] 开始。
        let spsCount = Int(data[data.startIndex + 5] & 0x1F)
        var offset = data.startIndex + 6

        func readSets(_ count: Int) throws {
            for _ in 0..<count {
                guard data.endIndex - offset >= 2 else { throw ProtocolError.malformed("参数集长度截断") }
                let length = (Int(data[offset]) << 8) | Int(data[offset + 1])
                offset += 2
                guard length > 0, length <= data.endIndex - offset, length <= maxUnit else {
                    throw ProtocolError.malformed("参数集内容非法")
                }
                output.append(contentsOf: startCode)
                output.append(data[offset..<offset + length])
                offset += length
            }
        }

        try readSets(spsCount)
        guard offset < data.endIndex else { throw ProtocolError.malformed("缺少 PPS 数量") }
        let ppsCount = Int(data[offset])
        offset += 1
        try readSets(ppsCount)
        return output
    }

    /// 解析 hvcC 配置记录（H.265/HEVC，ISO 14496-15）转成 Annex-B 参数集。
    /// 固定头 22 字节，`[22]` = numOfArrays；每个数组：1 字节类型 + 2 字节 NALU 数 + 若干
    /// (2 字节长度 + NALU) 条目。
    public static func hvcConfigToAnnexB(_ data: Data) throws -> Data {
        guard data.count >= 23, data[data.startIndex] == 1 else {
            throw ProtocolError.malformed("不支持的 HEVC 配置记录")
        }
        var output = Data(capacity: data.count + 8)
        var offset = data.startIndex + 22
        let numArrays = Int(data[offset])
        offset += 1
        for _ in 0..<numArrays {
            guard data.endIndex - offset >= 3 else { throw ProtocolError.malformed("HEVC 数组头截断") }
            offset += 1  // array_completeness + NAL_unit_type，分帧不需要
            let naluCount = (Int(data[offset]) << 8) | Int(data[offset + 1])
            offset += 2
            for _ in 0..<naluCount {
                guard data.endIndex - offset >= 2 else { throw ProtocolError.malformed("HEVC NALU 长度截断") }
                let length = (Int(data[offset]) << 8) | Int(data[offset + 1])
                offset += 2
                guard length > 0, length <= data.endIndex - offset, length <= maxUnit else {
                    throw ProtocolError.malformed("HEVC NALU 内容非法")
                }
                output.append(contentsOf: startCode)
                output.append(data[offset..<offset + length])
                offset += length
            }
        }
        return output
    }

    // MARK: - 私有

    private struct Marker { let codeStart: Data.Index; let contentStart: Data.Index }

    /// 从 `from` 起找下一个起始码，返回起始码位置与其后内容位置。
    ///
    /// 每帧都要从头到尾扫一遍，是视频路径上最热的循环，所以直接在原始字节上扫，并且不逐字节看：
    /// 起始码以 `00 00 01` 结尾，盯着「可能是那个 01」的位置 j——该字节大于 1 时，01 不可能落在
    /// j、j+1、j+2（后两处要求它前面的这个字节是 0），一次跳 3 字节；等于 1 而前两字节不全为 0 时同理。
    /// 结果与逐字节扫描完全一致（`AnnexBScanEquivalenceTests` 用随机数据对拍）。
    private static func nextStartCode(_ data: Data, from: Data.Index) -> Marker? {
        let base = data.startIndex
        let start = from - base
        let count = data.count
        guard start >= 0, start + 3 <= count else { return nil }
        let found = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int? in
            guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            var j = start + 2
            while j < count {
                let byte = bytes[j]
                if byte == 0 {
                    j += 1
                } else if byte == 1, bytes[j - 1] == 0, bytes[j - 2] == 0 {
                    // 前面还有一个 0（且没越过 from）就是 4 字节起始码。
                    return j - 3 >= start && bytes[j - 3] == 0 ? -(j - 3) - 1 : j - 2
                } else {
                    j += 3
                }
            }
            return nil
        }
        guard let found else { return nil }
        // 负数编码「4 字节起始码」的起点。
        if found < 0 {
            let codeStart = -(found + 1)
            return Marker(codeStart: base + codeStart, contentStart: base + codeStart + 4)
        }
        return Marker(codeStart: base + found, contentStart: base + found + 3)
    }
}
