import CastLinkCore
import Foundation
import VideoFraming

/// 亿连有线路径视频帧容器 Fubs264。
///
/// **仅 USB（Lightning QuickTime）路径使用。** Wi-Fi 路径不走它：那条线上是裸 Annex-B，见
/// `EasyConnMirrorVideo.wireFrame`。目前产品代码里没有调用方，留着是为将来做 USB 连接。
///
/// 线级封帧：视频通道里每个 Fubs264 包前面还有一个独立的 **4 字节小端长度前缀**（值等于本容器的 `totalLen`）。
/// 该前缀由 `EasyConnFraming.pullFrame` 加、`ChannelReader.readFubsPacket` 去；本类型只负责前缀之内的容器编解码。
///
/// 线上容器布局（长度均小端；fourcc 以 u32 小端写入，线上字节为逻辑名的倒序，如 'sbuf' 在线上是 "fubs"）：
///
///     [totalLen:4]          == 整包字节数
///     [0x04..0x14) 16 字节   保留区（发送端零填充）
///     'sbuf' 块 @0x14        [len:4][fourcc:4][记录…]
///
/// 块格式统一：`[len:4（含 8 字节块头）][fourcc:4][payload:len-8]`。
/// 'sbuf' 载荷内包含两类顶层块：
/// - 'fdsc'（格式描述，关键帧携带）：payload 为子块序列，内含 'extn'；
///   'extn' payload 为若干键值对块，每个键值对块 payload = ['idxk' 键块][值块]：
///   键首字节为 `'1'` 的值块再嵌一层键值对，其中键首字节为 `'i'` 的值块 payload 即 avcC。
///   解析 avcC 时按 `[6..8)=SPS 长度(大端)`、`[8..)=SPS`、跳过 1 字节（PPS 数）、
///   2 字节 PPS 长度(大端) 与 PPS 取出参数集，并拼成 `00 00 00 01` 起始码的 Annex-B。
/// - 'sdat'（帧数据）：payload 为 AVCC 序列（4 字节大端 NAL 长度 + NAL），
///   解码时逐个转为 Annex-B 并跳过首字节 0x06（SEI）的 NAL。
public enum Fubs264 {
    static let headerSize = 0x14
    static let startCode = Data([0, 0, 0, 1])

    /// 逻辑 fourcc（如 "sbuf"）→ u32 大端 ASCII 数值。
    static func code(_ fourcc: String) -> UInt32 {
        fourcc.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    /// 一个块：[len:4][fourcc:4][payload]。一次分配、按序追加（不再 le()+le()+payload 三段拼接）。
    public static func chunk(_ fourcc: String, _ payload: Data) -> Data {
        var out = Data(capacity: 8 + payload.count)
        EasyConnFraming.appendLE(&out, UInt32(payload.count + 8), 4)
        EasyConnFraming.appendLE(&out, code(fourcc), 4)
        out.append(payload)
        return out
    }

    // MARK: - 编码（手机 → 车机）

    /// 标准 avcC 配置记录（1 SPS + 1 PPS，4 字节 NAL 长度前缀）。
    public static func makeAVCC(sps: Data, pps: Data) throws -> Data {
        guard sps.count >= 4, sps.count <= 0xFFFF, !pps.isEmpty, pps.count <= 0xFFFF else {
            throw ProtocolError.malformed("SPS/PPS 尺寸非法")
        }
        let s = sps.startIndex
        var d = Data(capacity: 11 + sps.count + pps.count)
        d.append(contentsOf: [1, sps[s + 1], sps[s + 2], sps[s + 3], 0xFF, 0xE1])
        d.append(contentsOf: [UInt8(sps.count >> 8), UInt8(sps.count & 0xFF)])
        d.append(sps)
        d.append(contentsOf: [1, UInt8(pps.count >> 8), UInt8(pps.count & 0xFF)])
        d.append(pps)
        return d
    }

    /// 按 NAL 单元 + 可选 avcC 编一帧完整线上包。
    /// 键值对块使用 "pair"/"dict"/"vlue" 与键 "1"/"i"（解析时按首字节 '1'/'i' 匹配；本路径尚未经实车抓包验证）。
    public static func encode(nalUnits: [Data], avcC: Data?) throws -> Data {
        var records = Data()
        if let avcC {
            let inner = chunk("pair", chunk("idxk", Data("i".utf8)) + chunk("vlue", avcC))
            let outer = chunk("pair", chunk("idxk", Data("1".utf8)) + chunk("dict", inner))
            records += chunk("fdsc", chunk("extn", outer))
        }
        var sdat = Data()
        for nal in nalUnits {
            guard !nal.isEmpty, nal.count <= EasyConnFraming.maxPayload else {
                throw ProtocolError.malformed("NAL 单元尺寸非法")
            }
            let n = nal.count
            sdat += Data([UInt8(n >> 24), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)])
            sdat += nal
        }
        records += chunk("sdat", sdat)
        let sbuf = chunk("sbuf", records)
        return EasyConnFraming.le(UInt32(4 + 16 + sbuf.count)) + Data(count: 16) + sbuf
    }

    /// 便捷编码：输入 Annex-B 一帧。关键帧时把其中的 SPS(7)/PPS(8) 抽进 avcC，
    /// 其余 NAL 进 'sdat'（与车机解出顺序一致：参数集在前、帧数据在后）。
    ///
    /// 这是**每帧必经的热路径**（手机→车机每一帧视频都在这里封包），刻意做成少拷贝：
    /// 先零拷贝扫出各 NAL 的字节范围、算好总长，再把整包写进一块预留好容量的缓冲——
    /// 每个 NAL 的字节只往输出里**复制一次**（而不是旧写法里 Data 反复 `+` 拼接、每个 NAL
    /// 被复制四五次）。输出与旧的 `encode(nalUnits:avcC:)` 组合逐字节一致（有回归用例守着）。
    public static func encode(annexB: Data, keyframe: Bool) throws -> Data {
        let ranges = try AnnexB.nalRanges(in: annexB)
        var spsRange: Range<Data.Index>?
        var ppsRange: Range<Data.Index>?
        var pictureRanges: [Range<Data.Index>] = []
        pictureRanges.reserveCapacity(ranges.count)
        for range in ranges {
            let type = annexB[range.lowerBound] & 0x1F
            if keyframe, type == 7, spsRange == nil {
                spsRange = range
            } else if keyframe, type == 8, ppsRange == nil {
                ppsRange = range
            } else {
                guard range.count <= EasyConnFraming.maxPayload else {
                    throw ProtocolError.malformed("NAL 单元尺寸非法")
                }
                pictureRanges.append(range)
            }
        }

        // fdsc（格式描述，仅关键帧携带）很小，沿用拼接式构造即可。
        var fdsc = Data()
        if keyframe, let spsRange, let ppsRange {
            let avcC = try makeAVCC(
                sps: Data(annexB[spsRange]), pps: Data(annexB[ppsRange]))
            let inner = chunk("pair", chunk("idxk", Data("i".utf8)) + chunk("vlue", avcC))
            let outer = chunk("pair", chunk("idxk", Data("1".utf8)) + chunk("dict", inner))
            fdsc = chunk("fdsc", chunk("extn", outer))
        }

        // 自底向上算长度，自顶向下一次写完（块头 8 字节：len(4) + fourcc(4)）。
        // 外层布局：totalLen(4) + 16 零字节（合计 headerSize=0x14）+ sbuf 块（8 + records）。
        let sdatPayload = pictureRanges.reduce(0) { $0 + 4 + $1.count }
        let records = fdsc.count + (sdatPayload + 8)
        let total = headerSize + 8 + records

        var out = Data(capacity: total)
        appendLE(&out, UInt32(total))
        out.append(contentsOf: repeatElement(UInt8(0), count: 16))
        appendLE(&out, UInt32(records + 8))  // sbuf 块长（含块头）
        appendLE(&out, code("sbuf"))
        out.append(fdsc)
        appendLE(&out, UInt32(sdatPayload + 8))  // sdat 块长（含块头）
        appendLE(&out, code("sdat"))
        for range in pictureRanges {
            let n = range.count
            out.append(UInt8(n >> 24))
            out.append(UInt8((n >> 16) & 0xFF))
            out.append(UInt8((n >> 8) & 0xFF))
            out.append(UInt8(n & 0xFF))
            out.append(annexB[range])  // 每个 NAL 只复制这一次
        }
        return out
    }

    /// 往缓冲追加 4 字节小端（避免 `le()` 的中间数组+Data 分配）。
    private static func appendLE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    // MARK: - 解码（含边界检查）

    public struct Decoded: Equatable, Sendable {
        /// 解码得到的 Annex-B：关键帧时为「参数集 + 帧数据」。
        public let annexB: Data
        /// Annex-B 参数集（来自 fdsc/avcC；仅关键帧有）。
        public let config: Data?
        /// 是否关键帧（以是否携带 avcC 为判据）。
        public let keyframe: Bool
    }

    public static func decode(_ packet: Data) throws -> Decoded {
        let base = packet.startIndex
        guard packet.count >= headerSize + 8 else { throw ProtocolError.malformed("Fubs264 包过短") }
        guard Int(EasyConnFraming.readLE(packet, 0)) == packet.count else {
            throw ProtocolError.malformed("totalLen 与包长不符")
        }
        guard EasyConnFraming.readLE(packet, headerSize + 4) == code("sbuf") else {
            throw ProtocolError.malformed("缺少 sbuf 魔数")
        }
        let sbufLen = Int(EasyConnFraming.readLE(packet, headerSize))
        guard sbufLen >= 8, headerSize + sbufLen <= packet.count else {
            throw ProtocolError.malformed("sbuf 长度非法")
        }
        let records = try chunks(
            packet.subdata(in: (base + headerSize + 8)..<(base + headerSize + sbufLen)))

        var config: Data?
        if let fdsc = records.first(where: { $0.fourcc == code("fdsc") }),
            let extn = try chunks(fdsc.payload).first(where: { $0.fourcc == code("extn") })
        {
            config = try configFromExtensions(extn.payload)
        }
        var frame = Data()
        if let sdat = records.first(where: { $0.fourcc == code("sdat") }) {
            frame = try sdatToAnnexB(sdat.payload)
        }
        return Decoded(annexB: (config ?? Data()) + frame, config: config, keyframe: config != nil)
    }

    // MARK: - 音频
    // 与视频共用容器外层校验，'sdat' 载荷为**原始音频字节**直接交付，无 AVCC 转换、无 fdsc。

    /// 音频帧编码：外层头 + 'sbuf'['sdat'[payload]]。
    public static func encodeAudio(_ payload: Data) -> Data {
        let sbuf = chunk("sbuf", chunk("sdat", payload))
        return EasyConnFraming.le(UInt32(4 + 16 + sbuf.count)) + Data(count: 16) + sbuf
    }

    /// 音频帧解码：返回 'sdat' 原始载荷；无 sdat 返回空。
    public static func decodeAudio(_ packet: Data) throws -> Data {
        let base = packet.startIndex
        guard packet.count >= headerSize + 8 else { throw ProtocolError.malformed("Fubs 音频包过短") }
        guard Int(EasyConnFraming.readLE(packet, 0)) == packet.count else {
            throw ProtocolError.malformed("totalLen 与包长不符")
        }
        guard EasyConnFraming.readLE(packet, headerSize + 4) == code("sbuf") else {
            throw ProtocolError.malformed("缺少 sbuf 魔数")
        }
        let sbufLen = Int(EasyConnFraming.readLE(packet, headerSize))
        guard sbufLen >= 8, headerSize + sbufLen <= packet.count else {
            throw ProtocolError.malformed("sbuf 长度非法")
        }
        let records = try chunks(
            packet.subdata(in: (base + headerSize + 8)..<(base + headerSize + sbufLen)))
        return records.first(where: { $0.fourcc == code("sdat") })?.payload ?? Data()
    }

    // MARK: - 私有

    struct Chunk {
        let fourcc: UInt32
        let payload: Data
    }

    /// 顺序解块；要求每个块的 len ≥ 8 且不超出剩余字节范围。
    static func chunks(_ data: Data) throws -> [Chunk] {
        var out: [Chunk] = []
        var offset = 0
        while offset < data.count {
            guard data.count - offset >= 8 else { throw ProtocolError.malformed("块头截断") }
            let length = Int(EasyConnFraming.readLE(data, offset))
            guard length >= 8, length <= data.count - offset else {
                throw ProtocolError.malformed("块长度非法")
            }
            let start = data.startIndex + offset
            out.append(
                Chunk(
                    fourcc: EasyConnFraming.readLE(data, offset + 4),
                    payload: data.subdata(in: (start + 8)..<(start + length))))
            offset += length
        }
        return out
    }

    /// 键值对块：payload = ['idxk' 键块][值块]；键首字节匹配则返回值块 payload。
    private static func pairValue(_ pairs: [Chunk], keyFirstByte: UInt8) throws -> Data? {
        for pair in pairs {
            let inner = try chunks(pair.payload)
            guard inner.count >= 2, inner[0].fourcc == code("idxk"),
                inner[0].payload.first == keyFirstByte
            else { continue }
            return inner[1].payload
        }
        return nil
    }

    /// extn → 键首 '1' → 键首 'i' → avcC → Annex-B 参数集。
    private static func configFromExtensions(_ extnPayload: Data) throws -> Data? {
        guard let level1 = try pairValue(try chunks(extnPayload), keyFirstByte: UInt8(ascii: "1")),
            let avcC = try pairValue(try chunks(level1), keyFirstByte: UInt8(ascii: "i"))
        else { return nil }
        return try avcCToAnnexB(avcC)
    }

    /// 解析 avcC 配置记录：SPS 长度(大端)@6、SPS@8、跳 1 字节、PPS 长度(大端)、PPS。
    static func avcCToAnnexB(_ avcC: Data) throws -> Data {
        let base = avcC.startIndex
        guard avcC.count >= 8 else { throw ProtocolError.malformed("avcC 过短") }
        let spsLength = Int(avcC[base + 6]) << 8 | Int(avcC[base + 7])
        guard spsLength > 0, 8 + spsLength + 3 <= avcC.count else {
            throw ProtocolError.malformed("avcC SPS 越界")
        }
        let sps = avcC.subdata(in: (base + 8)..<(base + 8 + spsLength))
        let ppsLengthAt = 8 + spsLength + 1
        let ppsLength = Int(avcC[base + ppsLengthAt]) << 8 | Int(avcC[base + ppsLengthAt + 1])
        guard ppsLength > 0, ppsLengthAt + 2 + ppsLength <= avcC.count else {
            throw ProtocolError.malformed("avcC PPS 越界")
        }
        let ppsStart = base + ppsLengthAt + 2
        let pps = avcC.subdata(in: ppsStart..<(ppsStart + ppsLength))
        return startCode + sps + startCode + pps
    }

    /// 'sdat'（AVCC）→ Annex-B；跳过首字节 0x06（SEI）的 NAL。
    static func sdatToAnnexB(_ payload: Data) throws -> Data {
        var out = Data()
        var offset = 0
        while offset < payload.count {
            guard payload.count - offset >= 4 else { throw ProtocolError.malformed("NAL 长度截断") }
            let length =
                Int(payload[payload.startIndex + offset]) << 24
                | Int(payload[payload.startIndex + offset + 1]) << 16
                | Int(payload[payload.startIndex + offset + 2]) << 8
                | Int(payload[payload.startIndex + offset + 3])
            guard length > 0, length <= payload.count - offset - 4 else {
                throw ProtocolError.malformed("NAL 长度非法")
            }
            let start = payload.startIndex + offset + 4
            let nal = payload.subdata(in: start..<(start + length))
            if nal.first != 0x06 {
                out += startCode + nal
            }
            offset += 4 + length
        }
        return out
    }
}
