import CastLinkCore
import CastLinkPorts
import Foundation
import VideoFraming

/// Annex-B（H.264 = avc1，H.265 = hvc1）→ fragmented MP4 复用器：给 MSE 路径用（没有 WebCodecs 的浏览器，
/// 包括**非安全上下文**——WebCodecs 只在 HTTPS/localhost 暴露，局域网 `http://IP` 打开只能走 MSE）。
///
/// 产出 ISO BMFF（ISO/IEC 14496-12 / -15）：`initSegment()` = `ftyp + moov`（含 avcC），
/// `fragment()` = `moof + mdat`（每帧一片：`tfdt` 基准解码时间 + `trun` 时长/大小/同步标志）。
/// 浏览器侧 `MediaSource` 先 `appendBuffer(init)` 再逐片 `appendBuffer(fragment)`。
///
/// 独立验证（见 `Tools/browser-e2e`）：产物经 ffprobe/ffmpeg 解复用+解码、真 Chrome MSE 播放核对过。
public struct Fmp4Muxer: Sendable {
    public let codec: VideoCodec
    public let timescale: UInt32
    /// 画面宽高：以 SPS 解析出的真实值为准；SPS 解析不了才退回调用方给的协商值。
    public let width: Int
    public let height: Int
    /// 本 init 段对应的参数集。码流换了参数集（如分辨率切换）必须重建复用器、重发 init 段。
    public let sequenceParameterSets: [Data]
    public let pictureParameterSets: [Data]
    /// H.265 的 VPS（H.264 没有，恒为空）。
    public let videoParameterSets: [Data]

    /// H.265：预先构造好的 hvcC 配置记录与 codecs 串（H.264 为 nil，按下面的字段现拼 avcC）。
    private let hevcRecord: Data?
    private let hevcCodecString: String?
    private let profile: UInt8
    private let compat: UInt8
    private let level: UInt8
    /// 非 Baseline/Main/Extended 档的 avcC 扩展字段（色度格式、亮度/色度位深减 8）。
    private let highProfileFields: [UInt8]?

    /// 从一帧含 SPS/PPS 的 Annex-B 关键帧构造；抽不到参数集返回 nil。
    public init?(
        annexBKeyframe: Data, codec: VideoCodec = .h264, width: Int, height: Int, timescale: UInt32 = 90000
    ) {
        guard let units = try? AnnexB.units(in: annexBKeyframe) else { return nil }
        self.init(parameterSets: units, codec: codec, width: width, height: height, timescale: timescale)
    }

    /// 从一组 NAL 里挑出参数集构造（H.264：SPS/PPS；H.265：VPS/SPS/PPS）；缺任一种返回 nil。
    public init?(
        parameterSets units: [Data], codec: VideoCodec = .h264, width: Int, height: Int,
        timescale: UInt32 = 90000
    ) {
        self.codec = codec
        if codec == .h265 {
            guard timescale > 0, let built = HEVCConfigurationRecord.build(parameterSets: units) else {
                return nil
            }
            func sets(_ type: UInt8) -> [Data] {
                var out: [Data] = []
                for unit in units where ((unit.first ?? 0) >> 1) & 0x3F == type && !out.contains(unit) {
                    out.append(unit)
                }
                return out
            }
            self.videoParameterSets = sets(32)
            self.sequenceParameterSets = sets(33)
            self.pictureParameterSets = sets(34)
            self.timescale = timescale
            self.width = min(0xFFFF, max(1, built.sps.width))
            self.height = min(0xFFFF, max(1, built.sps.height))
            self.hevcRecord = built.record
            self.hevcCodecString = built.sps.codecString()
            self.profile = 0
            self.compat = 0
            self.level = 0
            self.highProfileFields = nil
            return
        }
        self.videoParameterSets = []
        self.hevcRecord = nil
        self.hevcCodecString = nil
        var spsList: [Data] = []
        var ppsList: [Data] = []
        for unit in units {
            switch (unit.first ?? 0) & 0x1F {
            case 7 where !spsList.contains(unit): spsList.append(unit)
            case 8 where !ppsList.contains(unit): ppsList.append(unit)
            default: break
            }
        }
        guard let sps = spsList.first, sps.count >= 4, !ppsList.isEmpty,
            spsList.count <= 31, ppsList.count <= 255,
            (spsList + ppsList).allSatisfy({ $0.count <= 0xFFFF }), timescale > 0
        else { return nil }

        self.sequenceParameterSets = spsList
        self.pictureParameterSets = ppsList
        self.timescale = timescale
        self.profile = sps[sps.startIndex + 1]
        self.compat = sps[sps.startIndex + 2]
        self.level = sps[sps.startIndex + 3]

        let parsed = try? H264SPS.parse(sps)
        self.width = min(0xFFFF, max(1, parsed?.width ?? width))
        self.height = min(0xFFFF, max(1, parsed?.height ?? height))
        // ISO/IEC 14496-15 §5.3.3.1.2：高档次的配置记录在 PPS 之后追加色度格式与位深。
        if let parsed, ![66, 77, 88].contains(parsed.profileIDC) {
            self.highProfileFields = [
                0xFC | UInt8(parsed.chromaFormatIDC & 0x3),
                0xF8 | UInt8((parsed.bitDepthLuma - 8) & 0x7),
                0xF8 | UInt8((parsed.bitDepthChroma - 8) & 0x7),
                0,  // numOfSequenceParameterSetExt
            ]
        } else {
            self.highProfileFields = nil
        }
    }

    /// `SourceBuffer` 的 MIME codecs 串，如 `avc1.64001F`（RFC 6381：档次、约束位、级别各一字节十六进制）。
    public var codecString: String {
        hevcCodecString ?? String(format: "avc1.%02X%02X%02X", profile, compat, level)
    }

    /// 给定参数集是否与本复用器一致（一致则无需重发 init 段）。
    public func matches(parameterSets units: [Data]) -> Bool {
        if codec == .h265 {
            let known = videoParameterSets + sequenceParameterSets + pictureParameterSets
            return units.filter { NALInspector.parameterSetRank($0, codec: .h265) != nil }
                .allSatisfy(known.contains)
        }
        let sps = units.filter { ($0.first ?? 0) & 0x1F == 7 }
        let pps = units.filter { ($0.first ?? 0) & 0x1F == 8 }
        return sps.allSatisfy(sequenceParameterSets.contains) && pps.allSatisfy(pictureParameterSets.contains)
    }

    /// 采样项类型：参数集只放在配置记录里、样本里不带（`avc1` / `hvc1`）。
    private var sampleEntryType: String { codec == .h265 ? "hvc1" : "avc1" }

    // MARK: - init 段

    /// AVCDecoderConfigurationRecord（avcC 盒的负载）。
    public func decoderConfigurationRecord() -> Data {
        if let hevcRecord { return hevcRecord }
        // 版本 1、档次、约束位、级别、0xFC|lengthSizeMinusOne(3)、0xE0|SPS 数
        var record = Data([1, profile, compat, level, 0xFF, 0xE0 | UInt8(sequenceParameterSets.count)])
        for sps in sequenceParameterSets { record += Self.be16(UInt16(sps.count)) + sps }
        record.append(UInt8(pictureParameterSets.count))
        for pps in pictureParameterSets { record += Self.be16(UInt16(pps.count)) + pps }
        if let highProfileFields { record.append(contentsOf: highProfileFields) }
        return record
    }

    public func initSegment() -> Data {
        let ftyp = Self.box(
            "ftyp",
            Self.ascii("isom") + Self.be32(0x200) + Self.ascii("isom") + Self.ascii("iso6")
                + Self.ascii(sampleEntryType) + Self.ascii("mp41"))

        // VisualSampleEntry：reserved(6) + data_reference_index + pre_defined/reserved(16)
        var avc1 = Data(count: 6) + Self.be16(1) + Data(count: 16)
        avc1 += Self.be16(UInt16(width)) + Self.be16(UInt16(height))
        avc1 += Self.be32(0x0048_0000) + Self.be32(0x0048_0000) + Self.be32(0)  // 72dpi ×2 + reserved
        avc1 += Self.be16(1) + Data(count: 32)  // frame_count + compressorname
        avc1 += Self.be16(0x18) + Self.be16(0xFFFF)  // depth 24 + pre_defined -1
        avc1 += Self.box(codec == .h265 ? "hvcC" : "avcC", decoderConfigurationRecord())

        let stsd = Self.fullBox("stsd", 0, 0, Self.be32(1) + Self.box(sampleEntryType, avc1))
        let stbl = Self.box(
            "stbl",
            stsd + Self.fullBox("stts", 0, 0, Self.be32(0))
                + Self.fullBox("stsc", 0, 0, Self.be32(0))
                + Self.fullBox("stsz", 0, 0, Self.be32(0) + Self.be32(0))
                + Self.fullBox("stco", 0, 0, Self.be32(0)))
        let dinf = Self.box(
            "dinf", Self.fullBox("dref", 0, 0, Self.be32(1) + Self.fullBox("url ", 0, 1, Data())))
        let minf = Self.box("minf", Self.fullBox("vmhd", 0, 1, Self.be16(0) + Data(count: 6)) + dinf + stbl)
        let mdhd = Self.fullBox(
            "mdhd", 0, 0,
            Self.be32(0) + Self.be32(0) + Self.be32(timescale) + Self.be32(0) + Self.be16(0x55C4)
                + Self.be16(0))
        let hdlr = Self.fullBox(
            "hdlr", 0, 0,
            Self.be32(0) + Self.ascii("vide") + Data(count: 12) + Self.ascii("VideoHandler") + Data([0]))
        let mdia = Self.box("mdia", mdhd + hdlr + minf)

        var tkhd = Self.be32(0) + Self.be32(0) + Self.be32(1) + Self.be32(0) + Self.be32(0) + Data(count: 8)
        tkhd += Self.be16(0) + Self.be16(0) + Self.be16(0) + Self.be16(0) + Self.matrix()
        tkhd += Self.be32(UInt32(width) << 16) + Self.be32(UInt32(height) << 16)
        let trak = Self.box("trak", Self.fullBox("tkhd", 0, 0x7, tkhd) + mdia)

        // 时长留 0 且不带 mehd：表示「时长未知的直播流」，浏览器据此走低延迟渲染。
        var mvhd = Self.be32(0) + Self.be32(0) + Self.be32(timescale) + Self.be32(0)
        mvhd += Self.be32(0x0001_0000) + Self.be16(0x0100) + Self.be16(0) + Self.be32(0) + Self.be32(0)
        mvhd += Self.matrix() + Data(count: 24) + Self.be32(2)  // pre_defined + next_track_id
        let trex = Self.fullBox(
            "trex", 0, 0, Self.be32(1) + Self.be32(1) + Self.be32(0) + Self.be32(0) + Self.be32(0))
        let moov = Self.box("moov", Self.fullBox("mvhd", 0, 0, mvhd) + trak + Self.box("mvex", trex))
        return ftyp + moov
    }

    // MARK: - 媒体片段

    /// 把一帧 Annex-B 转成 avc1 样本（4 字节大端长度前缀）。剔除 SPS/PPS/AUD：avc1 的参数集只放在
    /// avcC 里（ISO/IEC 14496-15 §5.3.3）。没有切片（纯参数集帧）返回 nil。
    public static func sample(fromAnnexB annexB: Data, codec: VideoCodec = .h264) -> Data? {
        guard let units = try? AnnexB.units(in: annexB) else { return nil }
        var sample = Data()
        var hasSlice = false
        for unit in units {
            let first = unit[unit.startIndex]
            if codec == .h265 {
                // VPS(32) / SPS(33) / PPS(34) 只放在 hvcC 里；AUD(35) 不需要。0...31 是切片。
                let type = (first >> 1) & 0x3F
                if (32...35).contains(type) { continue }
                if type <= 31 { hasSlice = true }
            } else {
                let type = first & 0x1F
                if type == 7 || type == 8 || type == 9 { continue }
                if (1...5).contains(type) { hasSlice = true }
            }
            sample += be32(UInt32(unit.count)) + unit
        }
        return hasSlice ? sample : nil
    }

    /// 一帧片段。`avccSample` 来自 `sample(fromAnnexB:)`；`duration` 为本帧时长（timescale 单位）。
    public func fragment(
        avccSample: Data, sequenceNumber: UInt32, baseDecodeTime: UInt64, duration: UInt32,
        keyframe: Bool
    ) -> Data {
        let mfhd = Self.fullBox("mfhd", 0, 0, Self.be32(sequenceNumber))
        let tfhd = Self.fullBox("tfhd", 0, 0x02_0000, Self.be32(1))  // default-base-is-moof + track_id
        let tfdt = Self.fullBox("tfdt", 1, 0, Self.be64(baseDecodeTime))
        // 关键帧：sample_depends_on=2（不依赖他帧）且为同步点；其余：depends_on=1 + is_non_sync。
        let sampleFlags: UInt32 = keyframe ? 0x0200_0000 : 0x0101_0000
        // trun flags：data-offset(0x1) + sample-duration(0x100) + sample-size(0x200) + sample-flags(0x400)
        var trunPayload = Self.be32(1) + Self.be32(0)  // sample_count + data_offset 占位
        trunPayload += Self.be32(duration) + Self.be32(UInt32(avccSample.count)) + Self.be32(sampleFlags)
        let trun = Self.fullBox("trun", 0, 0x701, trunPayload)
        let traf = Self.box("traf", tfhd + tfdt + trun)
        var moof = Self.box("moof", mfhd + traf)
        // 回填 trun.data_offset：相对 moof 起点，指向 mdat 负载 = moof 大小 + mdat 头(8)。
        let dataOffsetPos = 8 + mfhd.count + 8 + tfhd.count + tfdt.count + 8 + 4 + 4
        let dataOffset = Self.be32(UInt32(moof.count + 8))
        for i in 0..<4 { moof[moof.startIndex + dataOffsetPos + i] = dataOffset[dataOffset.startIndex + i] }
        return moof + Self.box("mdat", avccSample)
    }

    // MARK: - 盒工具

    private static func box(_ type: String, _ payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + ascii(type) + payload
    }

    private static func fullBox(_ type: String, _ version: UInt8, _ flags: UInt32, _ payload: Data) -> Data {
        box(type, Data([version]) + be24(flags) + payload)
    }

    private static func ascii(_ s: String) -> Data { Data(s.utf8) }

    private static func be16(_ v: UInt16) -> Data { Data([UInt8(v >> 8), UInt8(v & 0xFF)]) }

    private static func be24(_ v: UInt32) -> Data {
        Data([UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    private static func be32(_ v: UInt32) -> Data {
        Data([UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    private static func be64(_ v: UInt64) -> Data {
        var out = Data(count: 8)
        for i in 0..<8 { out[i] = UInt8((v >> (8 * (7 - i))) & 0xFF) }
        return out
    }

    private static func matrix() -> Data {
        be32(0x0001_0000) + be32(0) + be32(0) + be32(0) + be32(0x0001_0000) + be32(0) + be32(0) + be32(0)
            + be32(0x4000_0000)
    }
}
