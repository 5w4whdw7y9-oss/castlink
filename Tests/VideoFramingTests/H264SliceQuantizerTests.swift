import Foundation
import XCTest

@testable import VideoFraming

/// `H264SliceQuantizer`：从切片头读出编码器给这一片定的量化参数（QP）。
///
/// 样本都只留到切片头里 QP 那一项为止（后面的位清零了，不带画面数据）。前三组是 x264 按**固定 QP** 编的，
/// 读出来该是多少是编的时候定的；最后一组是真手机车载界面码流里的
/// 参数集和切片头，QP 是拿同一套读法在整条码流上和 x264 那几组对过之后读出来的。
final class H264SliceQuantizerTests: XCTestCase {
    private func data(_ hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    /// 先喂参数集，再逐片问。
    private func quantizers(sps: String, pps: String, slices: [String]) -> [Int?] {
        var reader = H264SliceQuantizer()
        XCTAssertNil(reader.quantizer(of: data(sps)), "参数集只记下来，不答数")
        XCTAssertNil(reader.quantizer(of: data(pps)))
        return slices.map { reader.quantizer(of: data($0)) }
    }

    /// High 规格、CABAC、带 B 片，固定 QP 18：关键帧、P 片、当参考的 B 片、不当参考的 B 片都读出 18。
    func testFixedQuantizerComesOutOfEveryKindOfSlice() {
        let got = quantizers(
            sps: "6764001eacd940a02ff970110000030001000003003c0f162d96", pps: "68ebe08cb22c",
            slices: ["65888402", "419a236c60", "419e4178c0", "019e626a60"])
        XCTAssertEqual(got, [18, 18, 18, 18])
    }

    /// 基线规格、CAVLC（片头里没有 `cabac_init_idc` 那一项），固定 QP 26。
    func testBaselineStreamsWithoutCABAC() {
        let got = quantizers(
            sps: "6742c01ed900a02ff970110000030001000003003c0f162e48", pps: "68cb8cb2",
            slices: ["65888480", "419a39"])
        XCTAssertEqual(got, [26, 26])
    }

    /// 开了加权预测、3 个参考帧（片头里多出权重表和参考帧数），各种片的 QP 不一样：I 21、P 24、B 25 / 26。
    /// P 片那一截和上面固定 18 的那条码流里的一个字节不差——差在参数集里的起点，所以要对着参数集读。
    func testQuantizerDependsOnTheParameterSetAndSurvivesWeightTables() {
        let got = quantizers(
            sps: "6764001eacd940a02ff970110000030001000003003c0f162d96", pps: "68ebe2cb22c0",
            slices: ["65888400e0", "419a236c60", "419e4178a0", "019e626a48"])
        XCTAssertEqual(got, [21, 24, 25, 26])
    }

    /// 真手机的码流：关键帧 QP 28（录到的 22 个关键帧都是它）；P 片见过 10（画面静下来压到最细）到 36
    /// （关键帧后面的那几帧）。它的片头比 x264 的长（带参考帧标记那一段）。
    func testRealPhoneSliceHeaders() {
        let got = quantizers(
            sps: "2764002aac1314501e0089f966e021a0c0da08846580", pps: "28ee3cb0",
            slices: ["25b800400090", "21e0040025a24a43bc80", "21e01e01010a00", "21e13e0ae2529f8210"])
        XCTAssertEqual(got, [28, 28, 36, 10])
    }

    /// 答不出来的都是 nil：参数集没见过、用的是另一个号的参数集、片头截短了、不是画面单元、空的。
    func testUnreadableSlicesAnswerNil() {
        var reader = H264SliceQuantizer()
        XCTAssertNil(reader.quantizer(of: data("419a236c60")), "参数集还没见过")
        XCTAssertNil(reader.quantizer(of: data("6764001eacd940a02ff970110000030001000003003c0f162d96")))
        XCTAssertNil(reader.quantizer(of: data("419a236c60")), "只见过序列参数集，图像参数集还没见过")
        XCTAssertNil(reader.quantizer(of: data("68ebe08cb22c")))
        XCTAssertEqual(reader.quantizer(of: data("419a236c60")), 18)
        XCTAssertNil(reader.quantizer(of: data("419a23")), "片头截短了")
        XCTAssertNil(reader.quantizer(of: data("41")), "只有单元头")
        XCTAssertNil(reader.quantizer(of: data("0605ffff")), "不是画面单元")
        XCTAssertNil(reader.quantizer(of: Data()))
        // 片头里写的图像参数集号是 1（没见过）：first_mb=0、slice_type=5（P）、pps=1 → 位串 1 00110 010 …
        XCTAssertNil(reader.quantizer(of: data("419900")), "用的是没见过的那一个号")
    }

    /// 参数集换了，之后的片按新的读；换成一份读不了的（带切片组），之后用这个号的片答 nil，不拿旧的顶。
    func testALaterParameterSetReplacesTheEarlierOne() {
        var reader = H264SliceQuantizer()
        _ = reader.quantizer(of: data("6764001eacd940a02ff970110000030001000003003c0f162d96"))
        _ = reader.quantizer(of: data("68ebe08cb22c"))
        XCTAssertEqual(reader.quantizer(of: data("419a236c60")), 18)
        _ = reader.quantizer(of: data("68ebe2cb22c0"))
        XCTAssertEqual(reader.quantizer(of: data("419a236c60")), 24, "同一截片头，参数集的起点换了")
        // pps 0、sps 0、CAVLC、num_slice_groups_minus1 = 1：位串 1 1 0 0 010 …
        _ = reader.quantizer(of: data("68c400"))
        XCTAssertNil(reader.quantizer(of: data("419a236c60")), "带切片组的参数集不认，旧的那一份也作废")
    }

    /// 带切片组的图像参数集不认——哪怕它后面的位照「没有切片组」读碰巧读得通（这里就是：除了切片组那一项，
    /// 别的位和基线那一份一样）。认了的话，后面的片会照错了位的参数读出一个像样的错数。
    func testAParameterSetWithSliceGroupsIsRefusedEvenWhenTheRestWouldParse() {
        var reader = H264SliceQuantizer()
        _ = reader.quantizer(of: data("6742c01ed900a02ff970110000030001000003003c0f162e48"))
        _ = reader.quantizer(of: data("68cb8cb2"))
        XCTAssertEqual(reader.quantizer(of: data("419a39")), 26)
        // 位串：pps 0、sps 0、CAVLC、0、num_slice_groups_minus1 = 1（010），后面照抄基线那一份。
        _ = reader.quantizer(of: data("68c4e32c80"))
        XCTAssertNil(reader.quantizer(of: data("419a39")))
        XCTAssertNil(reader.quantizer(of: data("65888480")))
    }

    /// 算出来的 QP 不在说得通的范围里（8 位是 0–51）就不答：多半是读歪了。两份参数集和基线那一份只差起点
    /// （`pic_init_qp_minus26`）：写成 +25 时起点 51，正好在边上；写成 +26 时是 52，出了范围。
    func testAQuantizerOutOfRangeIsNotAnswered() {
        var reader = H264SliceQuantizer()
        _ = reader.quantizer(of: data("6742c01ed900a02ff970110000030001000003003c0f162e48"))
        _ = reader.quantizer(of: data("68cb80652c80"))
        XCTAssertEqual(reader.quantizer(of: data("419a39")), 51, "片上不加不减：就是起点")
        XCTAssertEqual(reader.quantizer(of: data("65888480")), 51)
        _ = reader.quantizer(of: data("68cb80692c80"))
        XCTAssertNil(reader.quantizer(of: data("419a39")), "52：出了范围，不答")
        XCTAssertNil(reader.quantizer(of: data("65888480")))
    }

    /// 序列参数集也一样：换成一份读不了的（这里是截短了的），同一个号早先的那一份作废——不然后面的片会拿旧的
    /// 位宽去读，读出一个像样的错数。
    func testAnUnreadableSequenceSetRetiresTheEarlierOneWithTheSameNumber() {
        var reader = H264SliceQuantizer()
        _ = reader.quantizer(of: data("6764001eacd940a02ff970110000030001000003003c0f162d96"))
        _ = reader.quantizer(of: data("68ebe08cb22c"))
        XCTAssertEqual(reader.quantizer(of: data("419a236c60")), 18)
        // 同一个号（0），读到色度格式之后就没了。
        _ = reader.quantizer(of: data("6764001eac"))
        XCTAssertNil(reader.quantizer(of: data("419a236c60")), "新的那一份读不了，旧的不拿来顶")
        // 连号都读不出来的（只有三个字节）：谁也不作废。
        var other = H264SliceQuantizer()
        _ = other.quantizer(of: data("6764001eacd940a02ff970110000030001000003003c0f162d96"))
        _ = other.quantizer(of: data("68ebe08cb22c"))
        _ = other.quantizer(of: data("676400"))
        XCTAssertEqual(other.quantizer(of: data("419a236c60")), 18)
    }

    /// 乱字节喂进去不崩、不越界（答什么不管）。
    func testGarbageNeverCrashes() {
        var reader = H264SliceQuantizer()
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt8 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 33)
        }
        for round in 0..<4000 {
            var bytes = [UInt8](repeating: 0, count: Int(next()) % 40)
            for index in bytes.indices { bytes[index] = next() }
            if !bytes.isEmpty { bytes[0] = [0x67, 0x68, 0x65, 0x41, 0x21, 0x25][round % 6] }
            _ = reader.quantizer(of: Data(bytes))
        }
    }
}
