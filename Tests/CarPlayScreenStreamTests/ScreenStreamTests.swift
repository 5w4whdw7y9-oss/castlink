import CarPlayCrypto
import CastLinkCore
import Foundation
import VideoFraming
import XCTest

@testable import CarPlayScreenStream

/// 投屏数据流解帧+解密：用对称的加密端（同 HKDF 密钥 + 计数器 nonce）构造线上字节验证。
final class ScreenStreamTests: XCTestCase {
    private let secret = Data(repeating: 0x5A, count: 32)
    private let connectionID: UInt64 = 7

    private var sendKey: Data {
        CarPlayCrypto.hkdfSHA512(
            ikm: secret,
            salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8),
            count: 32)
    }

    /// 发送端（手机侧）视角封一条类型 0 加密记录。
    private func sealedRecord(_ plaintext: Data, counter: UInt64, headerFill: UInt8 = 0) throws
        -> Data
    {
        var header = Data(repeating: headerFill, count: ScreenStream.headerSize)
        header[4] = 0
        header.replaceSubrange(0..<4, with: le32(plaintext.count + 16))
        var nonce = Data(count: 4)
        var value = counter
        for _ in 0..<8 {
            nonce.append(UInt8(truncatingIfNeeded: value))
            value >>= 8
        }
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: sendKey, nonce: nonce, aad: header, plaintext: plaintext)
        return header + sealed.ciphertext + sealed.tag
    }

    private func configRecord(_ body: Data) -> Data {
        var header = Data(count: ScreenStream.headerSize)
        header[4] = 1
        header.replaceSubrange(0..<4, with: le32(body.count))
        return header + body
    }

    private func le32(_ value: Int) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])

    private func avcC() -> Data {
        var d = Data([1, 0x42, 0x00, 0x1F, 0xFF, 0xE1])
        d += Data([0, UInt8(sps.count)]) + sps
        d += Data([1, 0, UInt8(pps.count)]) + pps
        return d
    }

    func testDecryptsAVCCAccessUnits() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        let nal = Data([0x65, 0x11, 0x22])
        let avcc = Data([0, 0, 0, UInt8(nal.count)]) + nal
        let record0 = try sealedRecord(avcc, counter: 0)
        let record1 = try sealedRecord(avcc, counter: 1)
        let units = try stream.append(record0 + record1)
        XCTAssertEqual(units.count, 2)
        XCTAssertEqual(units[0], Data([0, 0, 0, 1]) + nal)
        XCTAssertEqual(units[1], Data([0, 0, 0, 1]) + nal)
    }

    /// 一次 append 里塞很多条记录：游标推进应逐条解出，且顺序与计数器一致
    /// （锁住「整段只压实一次、不每条重分配」的少拷贝改写不改语义）。
    func testManyRecordsInOneAppend() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        var wire = Data()
        var expected: [Data] = []
        for i in 0..<200 {
            let nal = Data([0x41, UInt8(i & 0xFF), UInt8(i >> 8)])
            wire += try sealedRecord(Data([0, 0, 0, UInt8(nal.count)]) + nal, counter: UInt64(i))
            expected.append(Data([0, 0, 0, 1]) + nal)
        }
        let units = try stream.append(wire)
        XCTAssertEqual(units, expected, "200 条应按序解出")
    }

    /// 多条记录 + 尾部半条：已完整的解出，半条留在缓冲等续字节，不丢不错位。
    func testTrailingPartialRecordBuffered() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        let nalA = Data([0x65, 0x01])
        let nalB = Data([0x41, 0x02])
        let recA = try sealedRecord(Data([0, 0, 0, UInt8(nalA.count)]) + nalA, counter: 0)
        let recB = try sealedRecord(Data([0, 0, 0, UInt8(nalB.count)]) + nalB, counter: 1)
        // 一次喂 recA 全 + recB 的前一半。
        var first = try stream.append(recA + recB.prefix(recB.count / 2))
        XCTAssertEqual(first, [Data([0, 0, 0, 1]) + nalA], "完整的 A 立即解出，半条 B 等续")
        // 再喂 recB 剩余。
        first += try stream.append(recB.dropFirst(recB.count / 2))
        XCTAssertEqual(first, [Data([0, 0, 0, 1]) + nalA, Data([0, 0, 0, 1]) + nalB])
    }

    func testAnnexBPlaintextPassesThrough() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        let annexB = Data([0, 0, 0, 1, 0x41, 0x9A])
        let units = try stream.append(try sealedRecord(annexB, counter: 0))
        XCTAssertEqual(units, [annexB])
    }

    /// Annex-B 明文的结构校验未被少拷贝改写削弱：空 NAL（连续两个起始码）仍被拒。
    func testMalformedAnnexBPlaintextRejected() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        let bad = Data([0, 0, 0, 1, 0, 0, 0, 1, 0x41])  // 第一个 NAL 为空
        XCTAssertThrowsError(try stream.append(try sealedRecord(bad, counter: 0)))
    }

    func testIncrementalFeedAcrossBoundaries() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        let nal = Data([0x65, 0x01])
        let record = try sealedRecord(Data([0, 0, 0, UInt8(nal.count)]) + nal, counter: 0)
        var units: [Data] = []
        for byte in record {
            units += try stream.append(Data([byte]))
        }
        XCTAssertEqual(units, [Data([0, 0, 0, 1]) + nal])
    }

    func testAVCConfigurationRecord() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        let units = try stream.append(configRecord(avcC()))
        XCTAssertEqual(stream.codec, .h264)
        XCTAssertEqual(units, [Data([0, 0, 0, 1]) + sps + Data([0, 0, 0, 1]) + pps])
    }

    func testBoxedConfigurationRecord() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        // avcC 包在 MP4 盒子里：... "avcC" + 记录体。
        let boxed = Data([0, 0, 0, 0]) + Data("avcC".utf8) + avcC()
        let units = try stream.append(configRecord(boxed))
        XCTAssertEqual(stream.codec, .h264)
        XCTAssertEqual(units.count, 1)
    }

    func testEmptyConfigurationRecordKeepsStreamOpen() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        let units = try stream.append(configRecord(Data()))
        XCTAssertEqual(units, [])
        // 之后还能正常解密。
        let nal = Data([0x65, 0x33])
        let more = try stream.append(
            try sealedRecord(Data([0, 0, 0, UInt8(nal.count)]) + nal, counter: 0))
        XCTAssertEqual(more.count, 1)
    }

    func testUnknownRecordTypeSkipped() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        var header = Data(count: ScreenStream.headerSize)
        header[4] = 5  // 时间戳/扩展类记录
        header.replaceSubrange(0..<4, with: le32(4))
        let units = try stream.append(header + Data([9, 9, 9, 9]))
        XCTAssertEqual(units, [])
    }

    func testTamperedFrameFailsPermanently() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        var record = try sealedRecord(Data([0, 0, 0, 1, 0x65]), counter: 0)
        record[record.count - 1] ^= 0xFF  // 破坏 tag
        XCTAssertThrowsError(try stream.append(record))
        // 永久失效。
        XCTAssertThrowsError(try stream.append(Data()))
    }

    /// 加密记录短到放不下校验（不到 16 字节）：当场拒收、说得出是这一种错，不拿去解密；这条流从此作废。
    func testAnEncryptedRecordTooShortToHoldItsTagIsRefused() throws {
        for length in [0, 1, 15] {
            let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
            var header = Data(repeating: 0x33, count: ScreenStream.headerSize)
            header[4] = 0
            header.replaceSubrange(0..<4, with: le32(length))
            XCTAssertThrowsError(
                try stream.append(header + Data(repeating: 0xAB, count: length)), "\(length) 字节"
            ) { error in
                XCTAssertEqual(error as? ProtocolError, .malformed("加密视频帧过短"), "\(length) 字节")
            }
            XCTAssertThrowsError(try stream.append(try sealedRecord(Data([0, 0, 0, 1, 0x65]), counter: 0))) {
                error in
                XCTAssertEqual(error as? ProtocolError, .closed, "之后这条流作废")
            }
        }
    }

    func testWrongCounterOrderFails() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        // 发送端用计数器 1 开头 → 接收端期望 0 → 解密失败。
        let record = try sealedRecord(Data([0, 0, 0, 1, 0x65]), counter: 1)
        XCTAssertThrowsError(try stream.append(record))
    }

    func testOversizedLengthRejected() throws {
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        var header = Data(count: ScreenStream.headerSize)
        header[4] = 0
        header.replaceSubrange(0..<4, with: le32(ScreenStream.maxUnit + 1))
        XCTAssertThrowsError(try stream.append(header))
    }

    /// L2 模糊：任意字节喂入，只能返回结果或抛 ProtocolError，不崩溃不死循环。
    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<500 {
            let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
            let n = Int.random(in: 0...512, using: &rng)
            let garbage = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            do {
                _ = try stream.append(garbage)
            } catch is ProtocolError {
                // 预期之一
            } catch {
                return XCTFail("只应抛 ProtocolError，实际 \(error)")
            }
        }
    }

    func testHEVCConfiguration() throws {
        // 最小 hvcC：23 字节头 + 1 个数组（VPS）+ … 这里构造 VPS/SPS/PPS 三个数组。
        var hvcc = Data(count: 23)
        hvcc[0] = 1
        hvcc[21] = 3  // lengthSizeMinusOne
        hvcc[22] = 3  // numArrays
        func array(_ type: UInt8, _ nal: Data) -> Data {
            Data([type, 0, 1, UInt8(nal.count >> 8), UInt8(nal.count & 0xFF)]) + nal
        }
        let vps = Data([0x40, 0x01, 0x0C])
        let hevcSPS = Data([0x42, 0x01, 0x01])
        let hevcPPS = Data([0x44, 0x01, 0xC0])
        hvcc += array(32, vps) + array(33, hevcSPS) + array(34, hevcPPS)
        let (codec, annexB) = try ScreenStream.configuration(hvcc)
        XCTAssertEqual(codec, .h265)
        XCTAssertTrue(annexB.starts(with: [0, 0, 0, 1] + vps))
    }

    // MARK: 配置记录多查的三样（和参考实现查的一样）

    /// H.264 的配置记录至少要有一个 SPS 和一个 PPS：缺了这条流解不了，当场报错、这条流作废，
    /// 不交出一个空的或者不全的参数集单元。裸记录、包在盒子里的都一样。
    func testAnAVCConfigurationWithoutAnSPSOrAPPSIsRefused() throws {
        let head = Data([1, 0x64, 0x00, 0x28, 0xFF])
        var noPPS = head
        noPPS.append(contentsOf: [0xE1, 0, UInt8(sps.count)])
        noPPS.append(sps)
        noPPS.append(0)
        var noSPS = Data("avcC".utf8) + head
        noSPS.append(contentsOf: [0xE0, 1, 0, UInt8(pps.count)])
        noSPS.append(pps)
        var neither = Data("avcC".utf8) + head
        neither.append(contentsOf: [0xE0, 0])
        for (record, what) in [(noPPS, "没有 PPS"), (noSPS, "没有 SPS"), (neither, "都没有")] {
            XCTAssertThrowsError(try ScreenStream.configuration(record), what) {
                XCTAssertEqual($0 as? ProtocolError, .malformed("配置记录里缺 H.264 参数集"), what)
            }
            let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
            XCTAssertThrowsError(try stream.append(configRecord(record)), what)
            XCTAssertThrowsError(try stream.append(configRecord(avcC())), "\(what)：之后这条流作废")
        }
        // 两个 PPS、两个 SPS 的照收。
        var many = Data("avcC".utf8) + head
        many.append(contentsOf: [0xE2, 0, UInt8(sps.count)])
        many.append(sps)
        many.append(contentsOf: [0, UInt8(sps.count)])
        many.append(sps)
        many.append(contentsOf: [2, 0, UInt8(pps.count)])
        many.append(pps)
        many.append(contentsOf: [0, UInt8(pps.count)])
        many.append(pps)
        let (codec, annexB) = try ScreenStream.configuration(many)
        XCTAssertEqual(codec, .h264)
        XCTAssertEqual(try AnnexB.units(in: annexB), [sps, sps, pps, pps])
    }

    /// H.265 的配置记录：NAL 长度得是 4 字节的（后面的画面按 4 字节长度前缀拆，不是的话第一帧就拆错）；
    /// VPS、SPS、PPS 三种都得有。
    func testAnHEVCConfigurationWithOtherLengthSizesOrMissingSetsIsRefused() throws {
        func array(_ type: UInt8, _ nals: [Data]) -> Data {
            var out = Data([type, UInt8(nals.count >> 8), UInt8(nals.count & 0xFF)])
            for nal in nals { out += Data([UInt8(nal.count >> 8), UInt8(nal.count & 0xFF)]) + nal }
            return out
        }
        func record(lengthBits: UInt8, _ arrays: [Data]) -> Data {
            var hvcc = Data(count: 23)
            hvcc[0] = 1
            hvcc[21] = lengthBits
            hvcc[22] = UInt8(arrays.count)
            return arrays.reduce(hvcc, +)
        }
        let vps = Data([0x40, 0x01, 0x0C])
        let hevcSPS = Data([0x42, 0x01, 0x01])
        let hevcPPS = Data([0x44, 0x01, 0xC0])
        let all = [array(0xA0, [vps]), array(0xA1, [hevcSPS]), array(0xA2, [hevcPPS])]

        // 数组头的最高两位不是类型：带着它们照认。长度位只看低两位。
        let (codec, annexB) = try ScreenStream.configuration(record(lengthBits: 0xFF, all))
        XCTAssertEqual(codec, .h265)
        XCTAssertEqual(try AnnexB.units(in: annexB), [vps, hevcSPS, hevcPPS])

        for bits: UInt8 in [0, 1, 2, 0xFC] {
            XCTAssertThrowsError(try ScreenStream.configuration(record(lengthBits: bits, all)), "长度位 \(bits)")
            {
                XCTAssertEqual($0 as? ProtocolError, .malformed("不支持的 HEVC 配置记录"))
            }
        }
        let incomplete: [([Data], String)] = [
            ([all[0], all[1]], "没有 PPS"), ([all[1], all[2]], "没有 VPS"), ([all[0], all[2]], "没有 SPS"),
            ([all[0], all[1], array(0xA2, [])], "PPS 那一组是空的"), ([], "一组都没有"),
            ([all[0], all[1], array(39, [hevcPPS])], "第三组是别的类型"),
        ]
        for (arrays, what) in incomplete {
            let body = Data("hvcC".utf8) + record(lengthBits: 3, arrays)
            XCTAssertThrowsError(try ScreenStream.configuration(body), what) {
                XCTAssertEqual($0 as? ProtocolError, .malformed("配置记录里缺 H.265 参数集"), what)
            }
        }
    }
}
