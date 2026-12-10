import CastLinkCore
import Foundation
import XCTest

@testable import CarPlayLoopback

/// 接收端看一个 Annex-B 单元里有什么（`CarPlayLoopbackSource.inspect`）：下游拿「能不能从这里起解」当关键帧记号
/// （只有真带关键帧画面的才算，光有参数集不算），盯关键帧的那一位要分清「来了关键帧画面」「来了画面」「只来了参数集」。
final class CarPlayUnitInspectionTests: XCTestCase {
    private let four = Data([0, 0, 0, 1])
    private let three = Data([0, 0, 1])

    private func h264(_ types: [UInt8], startCode: Data? = nil) -> Data {
        var data = Data()
        for type in types { data += (startCode ?? four) + Data([0x60 | type, 0x88, 0x11, 0x22]) }
        return data
    }

    private func hevc(_ types: [UInt8]) -> Data {
        var data = Data()
        for type in types { data += four + Data([type << 1, 0x01, 0x88, 0x11]) }
        return data
    }

    private func check(
        _ data: Data, _ codec: VideoCodec, picture: Bool, keyPicture: Bool, _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let found = CarPlayLoopbackSource.inspect(data, codec: codec)
        XCTAssertEqual(found.picture, picture, "\(what)：有没有画面", file: file, line: line)
        XCTAssertEqual(found.keyPicture, keyPicture, "\(what)：有没有关键帧画面", file: file, line: line)
        XCTAssertEqual(
            CarPlayLoopbackSource.containsRandomAccess(data, codec: codec), keyPicture,
            "\(what)：对外的那个判断（能不能从这里起解）只看有没有关键帧画面", file: file, line: line)
    }

    func testH264Units() {
        check(h264([7, 8]), .h264, picture: false, keyPicture: false, "只有参数集")
        check(h264([7, 8, 5]), .h264, picture: true, keyPicture: true, "参数集 + 关键帧片")
        check(h264([5]), .h264, picture: true, keyPicture: true, "不带参数集的关键帧片")
        check(h264([1]), .h264, picture: true, keyPicture: false, "增量片")
        check(h264([6, 1]), .h264, picture: true, keyPicture: false, "SEI + 增量片")
        check(h264([6]), .h264, picture: false, keyPicture: false, "只有 SEI")
        check(h264([9, 7, 8, 1]), .h264, picture: true, keyPicture: false, "参数集后面跟的是增量片")
        check(
            h264([5], startCode: three), .h264, picture: true, keyPicture: true, "三字节起始码")
        check(
            h264([1], startCode: three), .h264, picture: true, keyPicture: false,
            "三字节起始码的增量片")
    }

    func testHEVCUnits() {
        check(hevc([32, 33, 34]), .h265, picture: false, keyPicture: false, "只有参数集")
        check(
            hevc([32, 33, 34, 19]), .h265, picture: true, keyPicture: true, "参数集 + IDR")
        for type in UInt8(16)...21 {
            check(hevc([type]), .h265, picture: true, keyPicture: true, "随机访问片 \(type)")
        }
        check(hevc([1]), .h265, picture: true, keyPicture: false, "增量片")
        check(hevc([0]), .h265, picture: true, keyPicture: false, "增量片（类型 0）")
        check(hevc([39, 1]), .h265, picture: true, keyPicture: false, "SEI + 增量片")
        check(hevc([39]), .h265, picture: false, keyPicture: false, "只有 SEI")
        check(hevc([35]), .h265, picture: false, keyPicture: false, "分隔符")
    }

    /// 参数集认得出来（H.264 看 SPS，HEVC 看 VPS / SPS / PPS），第一个片从哪儿开始也说得出来：
    /// 接收端靠它把「跟着画面一起来的参数集」切下来记住。
    func testParameterSetsAndWhereThePictureStarts() {
        let alone = CarPlayLoopbackSource.inspect(h264([7, 8]), codec: .h264)
        XCTAssertTrue(alone.parameterSets)
        XCTAssertNil(alone.pictureStart, "只有参数集：没有片")

        let keyframe = h264([7, 8, 5])
        let withPicture = CarPlayLoopbackSource.inspect(keyframe, codec: .h264)
        XCTAssertTrue(withPicture.parameterSets)
        let start = try? XCTUnwrap(withPicture.pictureStart)
        XCTAssertEqual(start.map { Data(keyframe[keyframe.startIndex..<$0]) }, h264([7, 8]), "片之前正好是那份参数集")
        XCTAssertEqual(start.map { Data(keyframe[$0...]) }, h264([5]))

        let bare = CarPlayLoopbackSource.inspect(h264([5]), codec: .h264)
        XCTAssertFalse(bare.parameterSets)
        XCTAssertEqual(bare.pictureStart, 0)
        XCTAssertFalse(CarPlayLoopbackSource.inspect(h264([8, 1]), codec: .h264).parameterSets, "光有 PPS 不算")

        let hevc = self.hevc([32, 33, 34, 19])
        let hevcKey = CarPlayLoopbackSource.inspect(hevc, codec: .h265)
        XCTAssertTrue(hevcKey.parameterSets)
        XCTAssertEqual(
            hevcKey.pictureStart.map { Data(hevc[hevc.startIndex..<$0]) }, self.hevc([32, 33, 34]))
        XCTAssertFalse(CarPlayLoopbackSource.inspect(self.hevc([19]), codec: .h265).parameterSets)
        XCTAssertTrue(CarPlayLoopbackSource.inspect(self.hevc([33]), codec: .h265).parameterSets)

        // 切过片的数据（下标不从 0 起）：位置是它自己的下标。
        let sliced = (Data([0xFF, 0xFF, 0xFF]) + keyframe).dropFirst(3)
        let inSlice = CarPlayLoopbackSource.inspect(sliced, codec: .h264)
        XCTAssertEqual(inSlice.pictureStart.map { Data(sliced[sliced.startIndex..<$0]) }, h264([7, 8]))
    }

    func testOddInput() {
        check(Data(), .h264, picture: false, keyPicture: false, "空的")
        check(Data([0, 0, 0]), .h264, picture: false, keyPicture: false, "不够一个起始码")
        check(Data([0, 0, 0, 1]), .h264, picture: false, keyPicture: false, "起始码后面没有东西")
        check(
            Data([0x65, 0x88, 0x11, 0x22, 0x33]), .h264, picture: false,
            keyPicture: false, "没有起始码")
        // 切过片的数据（下标不从 0 起）照样认得。
        let sliced = (Data([0xFF, 0xFF]) + h264([7, 8, 5])).dropFirst(2)
        check(Data(sliced), .h264, picture: true, keyPicture: true, "拷出来的")
        let found = CarPlayLoopbackSource.inspect(sliced, codec: .h264)
        XCTAssertTrue(found.keyPicture, "下标不从 0 起的切片")
    }
}
