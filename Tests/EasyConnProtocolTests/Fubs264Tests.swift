import CastLinkCore
import XCTest

@testable import EasyConnProtocol

/// Fubs264 容器（有线路径亿连视频帧线上格式）的编解码测试。
final class Fubs264Tests: XCTestCase {
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private let idr = Data([0x65, 0x88, 0x84, 0x00, 0x11])
    private let nonIDR = Data([0x41, 0x9A, 0x22])
    private let startCode = Data([0, 0, 0, 1])

    private func annexB(_ units: [Data]) -> Data {
        units.reduce(Data()) { $0 + startCode + $1 }
    }

    // MARK: - 线上字节布局

    func testWireLayoutMatchesExpectedFormat() throws {
        let packet = try Fubs264.encode(nalUnits: [nonIDR], avcC: nil)
        // totalLen@0 == 整包长（容器第一道长度校验）
        XCTAssertEqual(Int(EasyConnFraming.readLE(packet, 0)), packet.count)
        // 0x04..0x14 保留区：发送端零填充
        XCTAssertEqual(packet.subdata(in: 4..<0x14), Data(count: 16))
        // sbuf 块：len@0x14、魔数 "fubs"@0x18（'sbuf' 的小端字节）
        XCTAssertEqual(Int(EasyConnFraming.readLE(packet, 0x14)), packet.count - 0x14)
        XCTAssertEqual(packet.subdata(in: 0x18..<0x1C), Data("fubs".utf8))
        // 顶层记录 'sdat' @0x1c：线上字节 "tads"
        XCTAssertEqual(packet.subdata(in: 0x20..<0x24), Data("tads".utf8))
        // AVCC：4 字节大端 NAL 长度 + NAL
        XCTAssertEqual(
            packet.subdata(in: 0x24..<0x28), Data([0, 0, 0, UInt8(nonIDR.count)]))
        XCTAssertEqual(packet.suffix(nonIDR.count), nonIDR)
    }

    // MARK: - 少拷贝热路径与慢参考逐字节一致

    /// 优化后的 `encode(annexB:)`（少拷贝）必须与「按 NAL 列表组合」的参考实现逐字节一致。
    func testFastEncodeMatchesReference() throws {
        func reference(_ annexB: Data, keyframe: Bool) throws -> Data {
            let units = try referenceUnits(annexB)
            var sps: Data?
            var pps: Data?
            var frame: [Data] = []
            for unit in units {
                let type = unit[unit.startIndex] & 0x1F
                if keyframe, type == 7, sps == nil {
                    sps = unit
                } else if keyframe, type == 8, pps == nil {
                    pps = unit
                } else {
                    frame.append(unit)
                }
            }
            var avcC: Data?
            if keyframe, let sps, let pps { avcC = try Fubs264.makeAVCC(sps: sps, pps: pps) }
            return try Fubs264.encode(nalUnits: frame, avcC: avcC)
        }

        let cases: [(units: [Data], keyframe: Bool)] = [
            ([nonIDR], false),
            ([idr], false),
            ([sps, pps, idr], true),
            ([sps, pps, idr, nonIDR], true),
            ([idr], true),  // 关键帧但无参数集
            ([nonIDR, nonIDR, nonIDR], false),
            ([sps, pps, Data([0x06, 0x01]), idr], true),  // 含 SEI
            ([Data(repeating: 0x41, count: 4096)], false),  // 大帧
        ]
        for (units, keyframe) in cases {
            let input = annexB(units)
            let fast = try Fubs264.encode(annexB: input, keyframe: keyframe)
            let ref = try reference(input, keyframe: keyframe)
            XCTAssertEqual(fast, ref, "少拷贝编码应与参考逐字节一致（units=\(units.count), kf=\(keyframe)）")
            // 并且仍能被解回原始 Annex-B。
            let decoded = try Fubs264.decode(fast)
            if keyframe, units.contains(where: { $0[$0.startIndex] & 0x1F == 7 }) {
                XCTAssertTrue(decoded.keyframe)
            }
        }
    }

    /// 参考用的朴素 NAL 切分（与被测实现独立，避免自证）。
    private func referenceUnits(_ data: Data) throws -> [Data] {
        var out: [Data] = []
        let bytes = [UInt8](data)
        var i = 0
        func startCodeLen(_ at: Int) -> Int? {
            if at + 4 <= bytes.count, bytes[at] == 0, bytes[at + 1] == 0, bytes[at + 2] == 0,
                bytes[at + 3] == 1
            {
                return 4
            }
            if at + 3 <= bytes.count, bytes[at] == 0, bytes[at + 1] == 0, bytes[at + 2] == 1 {
                return 3
            }
            return nil
        }
        // 找到首个起始码。
        while i < bytes.count, startCodeLen(i) == nil { i += 1 }
        while i < bytes.count {
            guard let len = startCodeLen(i) else { break }
            let contentStart = i + len
            var j = contentStart
            while j < bytes.count, startCodeLen(j) == nil { j += 1 }
            out.append(Data(bytes[contentStart..<j]))
            i = j
        }
        return out
    }

    // MARK: - 往返

    func testKeyframeRoundTrip() throws {
        let original = annexB([sps, pps, idr])
        let packet = try Fubs264.encode(annexB: original, keyframe: true)
        let decoded = try Fubs264.decode(packet)
        XCTAssertTrue(decoded.keyframe, "带 avcC 应判关键帧")
        XCTAssertEqual(decoded.config, annexB([sps, pps]), "参数集应从 avcC 还原")
        XCTAssertEqual(decoded.annexB, original, "参数集+帧数据应与原始 Annex-B 一致")
    }

    func testNonKeyframeRoundTrip() throws {
        let original = annexB([nonIDR])
        let packet = try Fubs264.encode(annexB: original, keyframe: false)
        let decoded = try Fubs264.decode(packet)
        XCTAssertFalse(decoded.keyframe)
        XCTAssertNil(decoded.config)
        XCTAssertEqual(decoded.annexB, original)
    }

    func testKeyframeWithoutParameterSetsDecodesAsDelta() throws {
        // 标了关键帧但流里没有 SPS/PPS → 无 avcC → 按容器规则不判为关键帧。
        let packet = try Fubs264.encode(annexB: annexB([idr]), keyframe: true)
        let decoded = try Fubs264.decode(packet)
        XCTAssertFalse(decoded.keyframe)
        XCTAssertEqual(decoded.annexB, annexB([idr]))
    }

    func testSEISkippedLikeCar() throws {
        let sei = Data([0x06, 0x05, 0xFF])
        let packet = try Fubs264.encode(nalUnits: [sei, idr], avcC: nil)
        let decoded = try Fubs264.decode(packet)
        XCTAssertEqual(decoded.annexB, annexB([idr]), "首字节 0x06 的 SEI 应被跳过")
    }

    func testEmptyFrame() throws {
        let packet = try Fubs264.encode(nalUnits: [], avcC: nil)
        let decoded = try Fubs264.decode(packet)
        XCTAssertEqual(decoded.annexB, Data())
        XCTAssertFalse(decoded.keyframe)
    }

    func testUnknownTopLevelChunkIgnored() throws {
        // 在 sbuf 里插入未知块（如 'free'），解析器只认 fdsc/sdat → 应被忽略。
        let records =
            Fubs264.chunk("free", Data([1, 2, 3]))
            + Fubs264.chunk("sdat", Data([0, 0, 0, UInt8(nonIDR.count)]) + nonIDR)
        let sbuf = Fubs264.chunk("sbuf", records)
        let packet = EasyConnFraming.le(UInt32(4 + 16 + sbuf.count)) + Data(count: 16) + sbuf
        let decoded = try Fubs264.decode(packet)
        XCTAssertEqual(decoded.annexB, annexB([nonIDR]))
    }

    // MARK: - avcC

    func testMakeAVCCAndCarStyleParse() throws {
        let avcC = try Fubs264.makeAVCC(sps: sps, pps: pps)
        // 标准 avcC 头：version/profile/compat/level/lengthSize/numSPS
        XCTAssertEqual(avcC.prefix(6), Data([1, 0x42, 0x00, 0x1F, 0xFF, 0xE1]))
        XCTAssertEqual(try Fubs264.avcCToAnnexB(avcC), annexB([sps, pps]))
    }

    func testMakeAVCCRejectsBadInput() {
        XCTAssertThrowsError(try Fubs264.makeAVCC(sps: Data([0x67]), pps: pps))
        XCTAssertThrowsError(try Fubs264.makeAVCC(sps: sps, pps: Data()))
    }

    func testAvcCBoundsChecked() {
        XCTAssertThrowsError(try Fubs264.avcCToAnnexB(Data([1, 2, 3])))
        // SPS 长度声称 100 但没那么多字节
        XCTAssertThrowsError(try Fubs264.avcCToAnnexB(Data([1, 0x42, 0, 0x1F, 0xFF, 0xE1, 0, 100, 0x67])))
        // PPS 长度越界
        var avcC = try! Fubs264.makeAVCC(sps: sps, pps: pps)
        avcC[avcC.count - pps.count - 1] = 200
        XCTAssertThrowsError(try Fubs264.avcCToAnnexB(avcC))
    }

    // MARK: - 解码防御

    func testDecodeRejectsBadTotalLen() throws {
        var packet = try Fubs264.encode(nalUnits: [nonIDR], avcC: nil)
        packet[0] &+= 1
        XCTAssertThrowsError(try Fubs264.decode(packet))
    }

    func testDecodeRejectsBadMagic() throws {
        var packet = try Fubs264.encode(nalUnits: [nonIDR], avcC: nil)
        packet[0x18] = UInt8(ascii: "x")
        XCTAssertThrowsError(try Fubs264.decode(packet))
    }

    func testDecodeRejectsShortPacket() {
        XCTAssertThrowsError(try Fubs264.decode(Data(count: 8)))
    }

    func testDecodeRejectsOversizedSbufLen() throws {
        var packet = try Fubs264.encode(nalUnits: [nonIDR], avcC: nil)
        packet.replaceSubrange(0x14..<0x18, with: EasyConnFraming.le(UInt32(packet.count)))
        XCTAssertThrowsError(try Fubs264.decode(packet))
    }

    func testDecodeRejectsTruncatedChunk() {
        // 记录声称 len=16 但只有 8 字节
        let bad = Fubs264.chunk("sbuf", EasyConnFraming.le(16) + EasyConnFraming.le(Fubs264.code("sdat")))
        let packet = EasyConnFraming.le(UInt32(4 + 16 + bad.count)) + Data(count: 16) + bad
        XCTAssertThrowsError(try Fubs264.decode(packet))
    }

    func testDecodeRejectsBadNALLength() {
        // sdat 里 NAL 长度超过剩余字节
        let sdat = Fubs264.chunk("sdat", Data([0, 0, 0, 99, 0x65]))
        let sbuf = Fubs264.chunk("sbuf", sdat)
        let packet = EasyConnFraming.le(UInt32(4 + 16 + sbuf.count)) + Data(count: 16) + sbuf
        XCTAssertThrowsError(try Fubs264.decode(packet))
    }

    func testEncodeRejectsEmptyNAL() {
        XCTAssertThrowsError(try Fubs264.encode(nalUnits: [Data()], avcC: nil))
    }

    // MARK: - 音频

    func testAudioRoundTrip() throws {
        let pcm = Data((0..<64).map { UInt8($0) })
        let packet = Fubs264.encodeAudio(pcm)
        XCTAssertEqual(Int(EasyConnFraming.readLE(packet, 0)), packet.count)
        XCTAssertEqual(packet.subdata(in: 0x18..<0x1C), Data("fubs".utf8))
        XCTAssertEqual(try Fubs264.decodeAudio(packet), pcm)
    }

    func testAudioDecodeRejectsBadMagic() {
        var packet = Fubs264.encodeAudio(Data([1, 2, 3]))
        packet[0x18] = 0
        XCTAssertThrowsError(try Fubs264.decodeAudio(packet))
    }

    func testAudioDecodeWithoutSdatReturnsEmpty() throws {
        let sbuf = Fubs264.chunk("sbuf", Fubs264.chunk("free", Data([9])))
        let packet = EasyConnFraming.le(UInt32(4 + 16 + sbuf.count)) + Data(count: 16) + sbuf
        XCTAssertEqual(try Fubs264.decodeAudio(packet), Data())
    }

    // MARK: - 模糊

    /// L2 模糊：任意字节只能解出结果或抛 ProtocolError，不崩溃、不越界。
    func testDecodeFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<1500 {
            let n = Int.random(in: 0...200, using: &rng)
            var garbage = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            // 一半样本给个"看起来合法"的开头，逼解析器走得更深。
            if Bool.random(using: &rng), garbage.count >= 0x1c {
                garbage.replaceSubrange(0..<4, with: EasyConnFraming.le(UInt32(garbage.count)))
                garbage.replaceSubrange(0x18..<0x1C, with: Data("fubs".utf8))
            }
            do {
                _ = try Fubs264.decode(garbage)
                _ = try Fubs264.decodeAudio(garbage)
            } catch is ProtocolError {
                // 预期
            } catch {
                return XCTFail("只应抛 ProtocolError，实际 \(error)")
            }
        }
    }

    // MARK: - fourcc

    func testFourCCCodesMatchWireConstants() {
        // 与线上用的四个字节序常量一一对应。
        XCTAssertEqual(Fubs264.code("sbuf"), 0x7362_7566)
        XCTAssertEqual(Fubs264.code("fdsc"), 0x6664_7363)
        XCTAssertEqual(Fubs264.code("extn"), 0x6578_746E)
        XCTAssertEqual(Fubs264.code("idxk"), 0x6964_786B)
        XCTAssertEqual(Fubs264.code("sdat"), 0x7364_6174)
    }
}
