import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连路口/车道放大图分帧+重组。线格式：
/// 每包 [头字节(bit7 续帧 | bit6 status | bit5 format | 低5位 seq)][图像分片], 末片(bit7=0)交付整图。
final class EasyConnHudPictureTests: XCTestCase {
    func testSinglePacketRoundTrip() {
        let info = EasyConnHudPicture.PictureInfo(
            format: 1, status: 0, data: Data([0xFF, 0xD8, 0xFF, 0xAA, 0xBB]))
        var reasm = EasyConnHudPicture.Reassembler()
        let out = reasm.feed(EasyConnHudPicture.encodeSingle(info))
        XCTAssertEqual(out, info)
    }

    func testHeaderBitLayout() {
        // seq=0、末片、status=1、format=1 → bit6|bit5|seq = 0x40|0x20|0 = 0x60。
        let body = EasyConnHudPicture.encodeSingle(
            EasyConnHudPicture.PictureInfo(format: 1, status: 1, data: Data([0x01])))
        XCTAssertEqual(body.first, 0x60)
        XCTAssertEqual(Array(body.dropFirst()), [0x01])
    }

    func testMultiFragmentRoundTrip() {
        let data = Data((0..<2500).map { UInt8($0 & 0xFF) })
        let info = EasyConnHudPicture.PictureInfo(format: 0, status: 1, data: data)
        let packets = EasyConnHudPicture.fragment(info, maxFragmentBytes: 1000)
        XCTAssertEqual(packets.count, 3, "2500B / 1000 = 3 片")
        // 前两片 bit7=1(续帧), 末片 bit7=0。
        XCTAssertEqual(packets[0].first! & 0x80, 0x80)
        XCTAssertEqual(packets[1].first! & 0x80, 0x80)
        XCTAssertEqual(packets[2].first! & 0x80, 0x00)

        var reasm = EasyConnHudPicture.Reassembler()
        XCTAssertNil(reasm.feed(packets[0]), "非末片不交付")
        XCTAssertNil(reasm.feed(packets[1]))
        let out = reasm.feed(packets[2])
        XCTAssertEqual(out, info, "末片交付, 整图按序拼回一致")
    }

    func testOutOfOrderDiscarded() {
        let info = EasyConnHudPicture.PictureInfo(data: Data((0..<2500).map { UInt8($0 & 0xFF) }))
        let packets = EasyConnHudPicture.fragment(info, maxFragmentBytes: 1000)
        var reasm = EasyConnHudPicture.Reassembler()
        _ = reasm.feed(packets[0])
        XCTAssertNil(reasm.feed(packets[2]), "跳过 seq=1 的乱序片被丢弃, 不交付错图")
    }

    func testLargeImageNoTruncation() {
        // 150KB 图在固定 4096 片大小下需 ~37 片 > 32（5 位序号上限）：旧实现会静默截断。
        // 修复后按需放大每片以 ≤32 片容纳整图，往返必须一字节不丢。
        let big = Data((0..<150_000).map { UInt8($0 & 0xFF) })
        let info = EasyConnHudPicture.PictureInfo(format: 0, status: 1, data: big)
        let packets = EasyConnHudPicture.fragment(info)
        XCTAssertLessThanOrEqual(packets.count, EasyConnHudPicture.maxFragments, "分片数不得超 32")
        var reasm = EasyConnHudPicture.Reassembler()
        var out: EasyConnHudPicture.PictureInfo?
        for packet in packets { if let done = reasm.feed(packet) { out = done } }
        XCTAssertEqual(out?.data, big, "大图整帧重组无丢失、无截断")
    }

    func testEmptyPictureSinglePacket() {
        let packets = EasyConnHudPicture.fragment(EasyConnHudPicture.PictureInfo(data: Data()))
        XCTAssertEqual(packets.count, 1, "空图也发一个末片")
        var reasm = EasyConnHudPicture.Reassembler()
        let out = reasm.feed(packets[0])
        XCTAssertEqual(out?.data, Data())
    }

    func testCommandIds() {
        XCTAssertEqual(EasyConnHudPicture.junctionCommand, 0x0002_03E0)
        XCTAssertEqual(EasyConnHudPicture.laneCommand, 0x0002_0440)
    }
}
