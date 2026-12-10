import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连「正在播放」编解码。线格式：
/// 媒体信息 0x202B0 = UTF-8 JSON（键 status/title/artist/album/albumArtist/length/page）；
/// 封面 = `[format:int32 LE][dataLen:int32 LE][图像字节]`。
final class EasyConnMusicTests: XCTestCase {
    func testMusicInfoRoundTrip() throws {
        let info = NowPlayingInfo(
            status: 1, title: "歌名 Song", artist: "歌手", album: "专辑 Album",
            albumArtist: "AA", lengthMillis: 240_000, page: 2)
        let decoded = try EasyConnMusic.decodeInfo(EasyConnMusic.encodeInfo(info))
        XCTAssertEqual(decoded, info)
    }

    /// 断言 body 确实是带那几个键、类型正确的 JSON。
    func testMusicInfoIsJSONWithExpectedKeys() throws {
        let info = NowPlayingInfo(
            status: 2, title: "T", artist: "R", album: "L", albumArtist: "AA",
            lengthMillis: 199_000, page: 3)
        let body = EasyConnMusic.encodeInfo(info)
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(root["status"] as? Int, 2)
        XCTAssertEqual(root["title"] as? String, "T")
        XCTAssertEqual(root["artist"] as? String, "R")
        XCTAssertEqual(root["album"] as? String, "L")
        XCTAssertEqual(root["albumArtist"] as? String, "AA")
        XCTAssertEqual((root["length"] as? NSNumber)?.int64Value, 199_000)
        XCTAssertEqual(root["page"] as? Int, 3)
    }

    func testEmptyStringsRoundTrip() throws {
        let info = NowPlayingInfo(status: 0)
        let decoded = try EasyConnMusic.decodeInfo(EasyConnMusic.encodeInfo(info))
        XCTAssertEqual(decoded, info)
    }

    /// 宽松解析：缺键/类型不符 → 降级默认（字符串→""、数值→0）。
    func testLenientDecodeDefaultsOnMissingOrWrongType() throws {
        let body = Data(#"{"title":"Only Title","length":"not-a-number","page":5}"#.utf8)
        let decoded = try EasyConnMusic.decodeInfo(body)
        XCTAssertEqual(decoded.title, "Only Title")
        XCTAssertEqual(decoded.artist, "")
        XCTAssertEqual(decoded.album, "")
        XCTAssertEqual(decoded.status, 0)
        XCTAssertEqual(decoded.lengthMillis, 0)  // 字符串类型的 length 被降级为 0
        XCTAssertEqual(decoded.page, 5)
    }

    func testLargeLengthSurvivesAsUInt64Range() throws {
        // length 为 64 位无符号整数，支持大值（如超长播客毫秒数）。
        let info = NowPlayingInfo(lengthMillis: 4_000_000_000)
        let decoded = try EasyConnMusic.decodeInfo(EasyConnMusic.encodeInfo(info))
        XCTAssertEqual(decoded.lengthMillis, 4_000_000_000)
    }

    func testNonJSONThrows() {
        XCTAssertThrowsError(try EasyConnMusic.decodeInfo(Data([0, 0, 0])))
    }

    // MARK: - 封面

    func testCoverRoundTrip() throws {
        let data = Data([0xFF, 0xD8, 0xFF, 0x01, 0x02, 0x03])
        let (format, out) = try EasyConnMusic.decodeCover(
            EasyConnMusic.encodeCover(format: 2, data: data))
        XCTAssertEqual(format, 2)
        XCTAssertEqual(out, data)
    }

    /// 断言封面头部布局：format(LE4) + dataLen(LE4) + 图像，且 dataLen 等于图像长度。
    func testCoverWireLayout() throws {
        let data = Data([0xAA, 0xBB, 0xCC])
        let body = EasyConnMusic.encodeCover(format: 1, data: data)
        XCTAssertEqual(Array(body.prefix(8)), [0x01, 0, 0, 0, 0x03, 0, 0, 0])
        XCTAssertEqual(Array(body.suffix(3)), [0xAA, 0xBB, 0xCC])
    }

    func testCoverDataLenMismatchThrows() {
        // format=0, dataLen 声明 99 但只给 2 字节 → 长度不符应抛错。
        var body = Data([0, 0, 0, 0])
        body.append(contentsOf: [99, 0, 0, 0])
        body.append(contentsOf: [0x01, 0x02])
        XCTAssertThrowsError(try EasyConnMusic.decodeCover(body))
    }

    func testCoverTruncatedHeaderThrows() {
        XCTAssertThrowsError(try EasyConnMusic.decodeCover(Data([0, 0, 0])))
    }
}
