import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// Annex-B → fragmented MP4 复用器。
/// 参数集与 `avcC` 期望值是真实的（x264 产出 / ffmpeg 复用同一码流的结果）；这里逐字段核对盒内容。
/// 「浏览器能不能播」不在单测范围，由 `Tools/browser-e2e` 用 ffprobe 与真 Chrome 验证。
final class Fmp4MuxerTests: XCTestCase {
    private typealias F = H264Fixtures

    // MARK: - init 段

    func testConfigurationRecordMatchesFFmpegByteForByte() throws {
        let baseline = try XCTUnwrap(Fmp4Muxer(annexBKeyframe: F.keyframe64x48, width: 0, height: 0))
        XCTAssertEqual(baseline.decoderConfigurationRecord(), F.avcC64x48, "Baseline：无扩展字段")

        let high = try XCTUnwrap(Fmp4Muxer(annexBKeyframe: F.keyframe720p, width: 0, height: 0))
        XCTAssertEqual(high.decoderConfigurationRecord(), F.avcC720pHigh, "High：PPS 后追加 fd f8 f8 00")

        let high422 = try XCTUnwrap(
            Fmp4Muxer(parameterSets: [F.sps422, F.pps720pHigh], width: 0, height: 0))
        XCTAssertEqual(high422.decoderConfigurationRecord(), F.avcC422, "4:2:2：色度格式字段为 fe")
    }

    func testCodecStringAndDimensionsComeFromSPS() throws {
        // 调用方给的协商宽高是错的（1920x1080），以 SPS 里的真实值为准。
        let muxer = try XCTUnwrap(Fmp4Muxer(annexBKeyframe: F.keyframe720p, width: 1920, height: 1080))
        XCTAssertEqual(muxer.codecString, "avc1.64001F")
        XCTAssertEqual(muxer.width, 1280)
        XCTAssertEqual(muxer.height, 720)

        let tiny = try XCTUnwrap(Fmp4Muxer(annexBKeyframe: F.keyframe64x48, width: 1920, height: 1080))
        XCTAssertEqual(tiny.codecString, "avc1.42C00A")
        XCTAssertEqual([tiny.width, tiny.height], [64, 48])
    }

    func testFallsBackToGivenDimensionsWhenSPSIsUnparsable() throws {
        let stub = Data([0x67, 0x42, 0x00, 0x1F])  // 只有档次/级别，后面截断
        let muxer = try XCTUnwrap(Fmp4Muxer(parameterSets: [stub, F.pps64x48], width: 800, height: 480))
        XCTAssertEqual([muxer.width, muxer.height], [800, 480])
        XCTAssertEqual(muxer.codecString, "avc1.42001F")
    }

    func testInitSegmentBoxTree() throws {
        let muxer = try XCTUnwrap(Fmp4Muxer(annexBKeyframe: F.keyframe720p, width: 0, height: 0))
        let segment = muxer.initSegment()
        let top = try XCTUnwrap(Mp4Box.parse(segment), "顶层盒大小必须自洽")
        XCTAssertEqual(top.map(\.type), ["ftyp", "moov"])
        let moov = top[1]
        XCTAssertEqual(moov.children.map(\.type), ["mvhd", "trak", "mvex"])
        // 定长盒的大小与 ffmpeg 写出的一致（ISO/IEC 14496-12 的版本 0 布局）。
        XCTAssertEqual(moov.find(["mvhd"])?.size, 108)
        XCTAssertEqual(moov.find(["trak", "tkhd"])?.size, 92)
        XCTAssertEqual(moov.find(["trak", "mdia", "mdhd"])?.size, 32)
        XCTAssertEqual(moov.find(["trak", "mdia", "minf", "vmhd"])?.size, 20)
        XCTAssertEqual(moov.find(["mvex", "trex"])?.size, 32)
        XCTAssertEqual(
            moov.find(["trak", "mdia", "minf", "stbl"])?.children.map(\.type),
            ["stsd", "stts", "stsc", "stsz", "stco"])

        // mvhd：时间刻度 90000；时长 0 且没有 mehd → 浏览器按「时长未知的直播」处理。
        let mvhd = try XCTUnwrap(moov.find(["mvhd"]))
        XCTAssertEqual(mvhd.uint(at: 12, bytes: 4), 90000)
        XCTAssertEqual(mvhd.uint(at: 16, bytes: 4), 0)
        XCTAssertNil(moov.find(["mvex", "mehd"]))

        // tkhd：宽高是 16.16 定点。
        let tkhd = try XCTUnwrap(moov.find(["trak", "tkhd"]))
        XCTAssertEqual(tkhd.uint(at: 76, bytes: 4), 1280 << 16)
        XCTAssertEqual(tkhd.uint(at: 80, bytes: 4), 720 << 16)

        // stsd → avc1（VisualSampleEntry 78 字节）→ avcC。
        let stsd = try XCTUnwrap(moov.find(["trak", "mdia", "minf", "stbl", "stsd"]))
        let entry = try XCTUnwrap(Mp4Box.parse(Data(stsd.payload.dropFirst(8)))?.first)
        XCTAssertEqual(entry.type, "avc1")
        XCTAssertEqual(entry.uint(at: 24, bytes: 2), 1280)
        XCTAssertEqual(entry.uint(at: 26, bytes: 2), 720)
        let avcC = try XCTUnwrap(Mp4Box.parse(Data(entry.payload.dropFirst(78)))?.first)
        XCTAssertEqual(avcC.type, "avcC")
        XCTAssertEqual(avcC.payload, F.avcC720pHigh)
    }

    func testRejectsMissingParameterSets() {
        XCTAssertNil(Fmp4Muxer(annexBKeyframe: F.annexB([F.idr]), width: 1920, height: 1080), "没有参数集")
        XCTAssertNil(
            Fmp4Muxer(annexBKeyframe: F.annexB([F.sps64x48, F.idr]), width: 1920, height: 1080), "缺 PPS")
        XCTAssertNil(
            Fmp4Muxer(annexBKeyframe: F.annexB([F.pps64x48, F.idr]), width: 1920, height: 1080), "缺 SPS")
        XCTAssertNil(Fmp4Muxer(annexBKeyframe: Data([1, 2, 3]), width: 1920, height: 1080), "不是 Annex-B")
    }

    func testParameterSetMatching() throws {
        let muxer = try XCTUnwrap(Fmp4Muxer(annexBKeyframe: F.keyframe64x48, width: 0, height: 0))
        XCTAssertTrue(muxer.matches(parameterSets: [F.sps64x48, F.pps64x48, F.idr]))
        XCTAssertTrue(muxer.matches(parameterSets: [F.idr]), "没带参数集的帧沿用现有 init 段")
        XCTAssertFalse(muxer.matches(parameterSets: [F.sps720pHigh, F.pps720pHigh]), "分辨率变了要重发 init 段")
    }

    func testDuplicateParameterSetsAreWrittenOnce() throws {
        let doubled = F.annexB([F.sps64x48, F.pps64x48, F.sps64x48, F.pps64x48, F.idr])
        let muxer = try XCTUnwrap(Fmp4Muxer(annexBKeyframe: doubled, width: 0, height: 0))
        XCTAssertEqual(muxer.decoderConfigurationRecord(), F.avcC64x48)
    }

    // MARK: - 样本与片段

    func testSampleStripsParameterSetsAndDelimiters() throws {
        let frame = F.annexB([F.aud, F.sps64x48, F.pps64x48, F.sei, F.idr])
        let sample = try XCTUnwrap(Fmp4Muxer.sample(fromAnnexB: frame))
        // avc1 的参数集只在 avcC 里：样本只剩 SEI + 切片，各带 4 字节大端长度。
        XCTAssertEqual(sample, Data([0, 0, 0, 5]) + F.sei + Data([0, 0, 0, 5]) + F.idr)
        XCTAssertNil(Fmp4Muxer.sample(fromAnnexB: F.annexB([F.sps64x48, F.pps64x48])), "纯参数集帧不是样本")
        XCTAssertNil(Fmp4Muxer.sample(fromAnnexB: Data([9, 9])), "非法 Annex-B")
    }

    func testFragmentFields() throws {
        let muxer = try XCTUnwrap(Fmp4Muxer(annexBKeyframe: F.keyframe64x48, width: 0, height: 0))
        let sample = try XCTUnwrap(Fmp4Muxer.sample(fromAnnexB: F.annexB([F.idr])))
        let fragment = muxer.fragment(
            avccSample: sample, sequenceNumber: 7, baseDecodeTime: 0x1_0000_0003, duration: 1500,
            keyframe: true)
        let top = try XCTUnwrap(Mp4Box.parse(fragment), "顶层盒大小必须自洽")
        XCTAssertEqual(top.map(\.type), ["moof", "mdat"])
        let moof = top[0]
        let mdat = top[1]
        XCTAssertEqual(mdat.payload, sample)

        XCTAssertEqual(moof.find(["mfhd"])?.uint(at: 4, bytes: 4), 7, "片段序号")
        let tfhd = try XCTUnwrap(moof.find(["traf", "tfhd"]))
        XCTAssertEqual(tfhd.uint(at: 0, bytes: 4), 0x02_0000, "default-base-is-moof")
        XCTAssertEqual(tfhd.uint(at: 4, bytes: 4), 1, "track_ID")
        let tfdt = try XCTUnwrap(moof.find(["traf", "tfdt"]))
        XCTAssertEqual(tfdt.uint(at: 0, bytes: 1), 1, "版本 1 = 64 位解码时间")
        XCTAssertEqual(tfdt.uint(at: 4, bytes: 8), 0x1_0000_0003)

        let trun = try XCTUnwrap(moof.find(["traf", "trun"]))
        XCTAssertEqual(trun.uint(at: 0, bytes: 4), 0x701, "flags：data-offset + 时长 + 大小 + 样本标志")
        XCTAssertEqual(trun.uint(at: 4, bytes: 4), 1, "sample_count")
        // data_offset 相对 moof 起点，必须正好指到 mdat 负载的第一个字节。
        let dataOffset = Int(trun.uint(at: 8, bytes: 4))
        XCTAssertEqual(dataOffset, moof.size + 8)
        guard dataOffset + sample.count <= fragment.count else {
            return XCTFail("data_offset \(dataOffset) 指到了片段之外（片段共 \(fragment.count) 字节）")
        }
        XCTAssertEqual(fragment.subdata(in: dataOffset..<(dataOffset + sample.count)), sample)
        XCTAssertEqual(trun.uint(at: 12, bytes: 4), 1500, "sample_duration")
        XCTAssertEqual(trun.uint(at: 16, bytes: 4), UInt64(sample.count), "sample_size")
        XCTAssertEqual(trun.uint(at: 20, bytes: 4), 0x0200_0000, "关键帧：不依赖他帧、是同步点")
    }

    func testDeltaFragmentIsMarkedNonSync() throws {
        let muxer = try XCTUnwrap(Fmp4Muxer(annexBKeyframe: F.keyframe64x48, width: 0, height: 0))
        let sample = try XCTUnwrap(Fmp4Muxer.sample(fromAnnexB: F.annexB([F.delta])))
        let fragment = muxer.fragment(
            avccSample: sample, sequenceNumber: 2, baseDecodeTime: 1500, duration: 1500, keyframe: false)
        let trun = try XCTUnwrap(Mp4Box.parse(fragment)?.first?.find(["traf", "trun"]))
        XCTAssertEqual(trun.uint(at: 20, bytes: 4), 0x0101_0000, "差分帧：依赖他帧 + 非同步点")
    }

    // MARK: - 线格式

    func testWireFmp4RoundTrip() throws {
        let initSeg = Data([0x11, 0x22, 0x33])
        let encInit = BrowserWire.encode(.fmp4Init(initSeg))
        XCTAssertEqual(encInit, Data([BrowserWire.opFmp4Init]) + initSeg)
        guard case .fmp4Init(let decodedInit) = try BrowserWire.decodeMedia(encInit) else {
            return XCTFail("应解出 fmp4Init")
        }
        XCTAssertEqual(decodedInit, initSeg)

        let fragData = Data([0xAA, 0xBB, 0xCC])
        let encKey = BrowserWire.encode(
            .fmp4Fragment(keyframe: true, timestampMicros: 123_456, data: fragData))
        XCTAssertEqual(encKey, Data([BrowserWire.opFmp4Key, 0, 0, 0, 0, 0, 0x01, 0xE2, 0x40]) + fragData)
        guard case .fmp4Fragment(let key, let ts, let data) = try BrowserWire.decodeMedia(encKey) else {
            return XCTFail("应解出 fmp4Fragment")
        }
        XCTAssertTrue(key)
        XCTAssertEqual(ts, 123_456)
        XCTAssertEqual(data, fragData)

        let encDelta = BrowserWire.encode(.fmp4Fragment(keyframe: false, timestampMicros: 0, data: fragData))
        XCTAssertEqual(encDelta.first, BrowserWire.opFmp4Delta)
    }

    func testWireFmp4RejectsEmptyAndTruncated() {
        XCTAssertThrowsError(try BrowserWire.decodeMedia(Data([BrowserWire.opFmp4Init])), "空 init")
        XCTAssertThrowsError(try BrowserWire.decodeMedia(Data([BrowserWire.opFmp4Key, 0, 0, 0])), "头截断")
        XCTAssertThrowsError(
            try BrowserWire.decodeMedia(Data([BrowserWire.opFmp4Delta, 0, 0, 0, 0, 0, 0, 0, 0])), "空片段")
    }
}
