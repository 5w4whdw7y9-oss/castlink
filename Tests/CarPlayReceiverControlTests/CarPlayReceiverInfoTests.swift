import BinaryPlist
import CastLinkCore
import Foundation
import XCTest

@testable import CarPlayReceiverControl

/// 能力档案（/info plist、Bonjour TXT、HID 描述符）的确定性校验。
final class CarPlayReceiverInfoTests: XCTestCase {
    /// `/info` 里该有的那一项没有。抛它是让用例**失败**：早先这几处抛的是 `XCTSkip`，把 `displays` /
    /// `viewAreas` / `audioFormats` 改没了，用例全变成「跳过」，门禁照样是 0 败。
    private struct Missing: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private var config: CarPlayReceiverInfo.Config {
        CarPlayReceiverInfo.Config(
            name: "CastLink", deviceID: "AA:BB:CC:DD:EE:FF", width: 2016, height: 756,
            maxFPS: 47, audioEnabled: false)
    }

    func testSanitizedFPS() {
        XCTAssertEqual(CarPlayReceiverInfo.sanitizedFPS(10), 30)
        XCTAssertEqual(CarPlayReceiverInfo.sanitizedFPS(30), 30)
        XCTAssertEqual(CarPlayReceiverInfo.sanitizedFPS(33), 35, "四舍五入到 5 的倍数（半进位）")
        XCTAssertEqual(CarPlayReceiverInfo.sanitizedFPS(47), 45)
        XCTAssertEqual(CarPlayReceiverInfo.sanitizedFPS(48), 50)
        XCTAssertEqual(CarPlayReceiverInfo.sanitizedFPS(90), 60)
    }

    func testFeaturesAudioMask() {
        XCTAssertEqual(CarPlayReceiverInfo.features(audio: true), 0x61_5653_AEE2)
        let noAudio = CarPlayReceiverInfo.features(audio: false)
        XCTAssertEqual(noAudio & 0x100_0454_0A00, 0, "关音频应清掉音频相关位")
        XCTAssertNotEqual(noAudio, 0)
    }

    func testBonjourTXT() {
        let txt = CarPlayReceiverInfo.bonjourTXT(
            config: config, pairingID: "pi-1", publicKey: Data([0xAB, 0xCD]))
        XCTAssertEqual(txt["deviceid"], "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(txt["pk"], "abcd")
        XCTAssertEqual(txt["flags"], "0x4")
        XCTAssertEqual(txt["srcvers"], "509.11")
        // features 低 32 位 + 高 32 位（关音频）。
        let bits = CarPlayReceiverInfo.features(audio: false)
        XCTAssertEqual(
            txt["features"],
            String(
                format: "0x%x,0x%x", UInt32(truncatingIfNeeded: bits),
                UInt32(truncatingIfNeeded: bits >> 32)))
    }

    func testInfoPlistShape() throws {
        guard case .dict(let info) = CarPlayReceiverInfo.infoPlist(config: config) else {
            return XCTFail("info 应为字典")
        }
        XCTAssertEqual(info["model"], .string("CastLink1,1"))
        XCTAssertEqual(info["statusFlags"], .integer(4))
        XCTAssertNil(info["audioFormats"], "关音频时无 audioFormats")
        XCTAssertNil(info["hevcInfo"])
        guard case .array(let displays)? = info["displays"],
            case .dict(let display) = displays[0]
        else { return XCTFail("缺 displays") }
        XCTAssertEqual(display["widthPixels"], .integer(2016))
        XCTAssertEqual(display["maxFPS"], .integer(45))
        XCTAssertEqual(display["features"], .integer(0x0A))
        guard case .array(let hid)? = info["hidDevices"] else { return XCTFail("缺 hidDevices") }
        XCTAssertEqual(hid.count, 4)
        // 序列化可被 bplist 轮转（能发给真机）。
        let bytes = try BinaryPlist.serialize(CarPlayReceiverInfo.infoPlist(config: config))
        XCTAssertEqual(try BinaryPlist.parse(bytes), CarPlayReceiverInfo.infoPlist(config: config))
    }

    func testAudioEnabledAddsFormatsAndLatencies() throws {
        var audioConfig = config
        audioConfig.audioEnabled = true
        audioConfig.hevc = true
        guard case .dict(let info) = CarPlayReceiverInfo.infoPlist(config: audioConfig) else {
            return XCTFail("info 应为字典")
        }
        guard case .array(let formats)? = info["audioFormats"] else {
            return XCTFail("开音频应有 audioFormats")
        }
        XCTAssertEqual(formats.count, 9)
        guard case .array(let latencies)? = info["audioLatencies"] else {
            return XCTFail("开音频应有 audioLatencies")
        }
        XCTAssertEqual(latencies.count, 13)
        XCTAssertEqual(info["hevcInfo"], .dict([:]))
        guard case .dict(let modes)? = info["modes"],
            case .array(let resources)? = modes["resources"]
        else { return XCTFail("缺 modes") }
        XCTAssertEqual(resources.count, 2, "音频资源应加入")
    }

    func testTouchDescriptorParametrizedByResolution() {
        let descriptor = CarPlayReceiverInfo.touchDescriptor(width: 2016, height: 756)
        // 2016 = 0xE0 0x07、756 = 0xF4 0x02 以小端嵌在逻辑最大值里，每指各一份。
        let widthBytes = Data([0x26, 0xE0, 0x07])
        let heightBytes = Data([0x26, 0xF4, 0x02])
        XCTAssertNotNil(descriptor.range(of: widthBytes))
        XCTAssertNotNil(descriptor.range(of: heightBytes))
        // 2 指：宽度字节出现两次。
        let first = descriptor.range(of: widthBytes)!
        XCTAssertNotNil(
            descriptor.range(of: widthBytes, in: first.upperBound..<descriptor.endIndex))
        // 集合收尾完整。
        XCTAssertEqual(descriptor.first, 0x05)
        XCTAssertEqual(descriptor.last, 0xC0)
    }

    /// 手机读到的触控屏是什么：两根手指，每根依次是「第几个触点（8 位，0…1）、按没按（1 位）、7 位填充、
    /// 横坐标（16 位，0…宽）、纵坐标（16 位，0…高）」，一份报告正好 12 字节。
    ///
    /// 「第几个触点」的范围得是它自己写的 0…1。描述符里的取值范围是一路带下去的：不写的话，头一指的这一项
    /// 没有范围（0…0），第二指的这一项接着用头一指纵坐标的上限（画面的高）——实车两指缩放没效果，
    /// 查到的就是这一处。
    func testTheTouchDescriptorDeclaresTwoContactsEachWithItsOwnIndexRange() throws {
        let (width, height) = (1904, 672)
        let fields = try HIDDescriptorReading.inputFields(
            CarPlayReceiverInfo.touchDescriptor(width: width, height: height))
        XCTAssertEqual(fields.reduce(0) { $0 + $1.bits }, 6 * 8 * CarPlayReceiverInfo.touchContacts)
        XCTAssertEqual(
            CarPlayReceiverInfo.touchDescriptor(width: width, height: height).count, 6 + 55 * 2 + 1,
            "外层 6 字节 + 每指 55 字节 + 收尾 1 字节")

        for finger in 0..<CarPlayReceiverInfo.touchContacts {
            let own = fields.filter { $0.logicalCollection == finger }
            XCTAssertEqual(
                own.filter(\.constant).map(\.bits), Array(repeating: 1, count: 7), "第 \(finger) 指的填充")
            let digitizers = 0x0D
            let desktop = 0x01
            XCTAssertEqual(
                own.filter { !$0.constant },
                [
                    HIDInputField(
                        usagePage: digitizers, usage: 0x38, bits: 8, logicalMinimum: 0, logicalMaximum: 1,
                        constant: false, logicalCollection: finger),
                    HIDInputField(
                        usagePage: digitizers, usage: 0x33, bits: 1, logicalMinimum: 0, logicalMaximum: 1,
                        constant: false, logicalCollection: finger),
                    HIDInputField(
                        usagePage: desktop, usage: 0x30, bits: 16, logicalMinimum: 0, logicalMaximum: width,
                        constant: false, logicalCollection: finger),
                    HIDInputField(
                        usagePage: desktop, usage: 0x31, bits: 16, logicalMinimum: 0, logicalMaximum: height,
                        constant: false, logicalCollection: finger),
                ], "第 \(finger) 指")
        }
        XCTAssertEqual(
            fields.filter { $0.logicalCollection == nil }, [], "两根手指之外没有别的字段")
    }

    /// 手机不知道我们的报告是怎么排的，它只照描述符读。这里也只照描述符读（`HIDDescriptorReading.values`）：
    /// 编出来的报告读回来就是我们的意思——第几个触点、按没按、在哪。
    func testAPhoneReadingOnlyTheDescriptorGetsBackWhatEachTouchReportMeans() throws {
        let (width, height) = (1904, 672)
        let moments: [[CarPlayReceiverInfo.TouchContact]] = [
            [],
            [.init(slot: 0, x: 0, y: 0, down: true)],
            [.init(slot: 0, x: 1904, y: 672, down: true), .init(slot: 1, x: 7, y: 300, down: true)],
            [.init(slot: 0, x: 500, y: 100, down: false), .init(slot: 1, x: 1203, y: 671, down: true)],
            [.init(slot: 1, x: 65, y: 2, down: false)],
        ]
        let fields = try HIDDescriptorReading.inputFields(
            CarPlayReceiverInfo.touchDescriptor(width: width, height: height))
        for contacts in moments {
            let report = CarPlayReceiverInfo.touchReport(contacts)
            let values = try XCTUnwrap(
                HIDDescriptorReading.values(in: report, fields: fields), "报告和描述符一样长")
            for finger in 0..<CarPlayReceiverInfo.touchContacts {
                let contact = contacts.first { $0.slot == finger }
                var read: [Int: Int] = [:]
                for (field, value) in zip(fields, values) where field.logicalCollection == finger {
                    guard let usage = field.usage else {
                        XCTAssertEqual(value, 0, "第 \(finger) 指：填充位是 0")
                        continue
                    }
                    XCTAssertNil(read[field.usagePage << 16 | usage], "一个用途一根手指里只出现一次")
                    read[field.usagePage << 16 | usage] = value
                    XCTAssertLessThanOrEqual(value, field.logicalMaximum, "不出声明的范围")
                }
                let meant: [Int: Int] = [
                    0x0D_0038: finger, 0x0D_0033: contact?.down == true ? 1 : 0,
                    0x01_0030: Int(contact?.x ?? 0), 0x01_0031: Int(contact?.y ?? 0),
                ]
                XCTAssertEqual(read, meant, "第 \(finger) 指，\(contacts)")
            }
        }
        // 报告逐字节是这个样子（试另外两种写法之前、之后都是）。
        XCTAssertEqual(
            [UInt8](CarPlayReceiverInfo.touchReport(moments[2])),
            [0, 1, 0x70, 0x07, 0xA0, 0x02, 1, 1, 7, 0, 0x2C, 0x01])
        XCTAssertEqual(
            [UInt8](CarPlayReceiverInfo.touchReport(moments[3])),
            [0, 0, 0xF4, 0x01, 100, 0, 1, 1, 0xB3, 0x04, 0x9F, 0x02], "抬起的那一根：按没按是 0，位置照报")
    }

    /// `/info` 里触控屏那一项的描述符就是 `touchDescriptor` 给的那一份；后面是旋钮、多媒体键、电话键。
    func testInfoCarriesTheTouchDescriptor() throws {
        let config = CarPlayReceiverInfo.Config(
            name: "T", deviceID: "11:22:33:44:55:66", width: 1904, height: 672)
        guard case .dict(let info) = CarPlayReceiverInfo.infoPlist(config: config),
            case .array(let devices)? = info["hidDevices"]
        else { throw Missing("hidDevices 应存在") }
        let descriptors = try devices.map { device -> Data in
            guard case .dict(let fields) = device, case .data(let descriptor)? = fields["hidDescriptor"]
            else { throw Missing("每个设备都有描述符") }
            return descriptor
        }
        XCTAssertEqual(
            descriptors,
            [
                CarPlayReceiverInfo.touchDescriptor(width: 1904, height: 672),
                CarPlayReceiverInfo.knobDescriptor, CarPlayReceiverInfo.mediaDescriptor,
                CarPlayReceiverInfo.telephonyDescriptor,
            ])
    }

    /// 四个描述符里每一个数据字段：声明的取值范围装得进它自己的位宽。前一项的范围落到后一项头上、装不下的
    /// （触控屏第二指原来的「第几个触点」：8 位，声明的是 0…画面的高），这里红。
    func testEveryDeclaredRangeFitsTheFieldItBelongsTo() throws {
        let descriptors: [(String, Data)] = [
            ("触控屏", CarPlayReceiverInfo.touchDescriptor(width: 1904, height: 672)),
            ("触控屏（大画面）", CarPlayReceiverInfo.touchDescriptor(width: 3840, height: 2160)),
            ("旋钮", CarPlayReceiverInfo.knobDescriptor),
            ("多媒体键", CarPlayReceiverInfo.mediaDescriptor),
            ("电话键", CarPlayReceiverInfo.telephonyDescriptor),
        ]
        for (name, descriptor) in descriptors {
            let fields = try HIDDescriptorReading.inputFields(descriptor)
            XCTAssertFalse(fields.isEmpty, name)
            for (position, field) in fields.enumerated() where !field.constant {
                let what = "\(name) 第 \(position) 个字段（用途 \(field.usage ?? -1)，\(field.bits) 位）"
                XCTAssertLessThanOrEqual(field.logicalMinimum, field.logicalMaximum, what)
                XCTAssertGreaterThan(field.bits, 0, what)
                let span: Int = 1 << field.bits
                if field.logicalMinimum >= 0 {
                    XCTAssertLessThan(field.logicalMaximum, span, "\(what)：上限装不下")
                } else {
                    XCTAssertGreaterThanOrEqual(field.logicalMinimum, -(span / 2), "\(what)：下限装不下")
                    XCTAssertLessThan(field.logicalMaximum, span / 2, "\(what)：上限装不下")
                }
            }
        }
    }

    /// 读描述符的那个帮手自己：范围是一路带下去的（出了集合也不清）；有符号的值照位宽还原；集合不成对的认得出。
    func testTheDescriptorReaderCarriesRangesAcrossCollectionsTheWayTheSpecificationSays() throws {
        // 两个逻辑集合：头一个里先一项不写范围（0…0），再一项写 0…300（16 位）；第二个里的一项不写范围。
        let carried = Data([
            0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01,
            0x09, 0x22, 0xA1, 0x02,
            0x09, 0x38, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02,
            0x05, 0x01, 0x26, 0x2C, 0x01, 0x09, 0x30, 0x75, 0x10, 0x81, 0x02,
            0xC0,
            0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02,
            0x09, 0x38, 0x75, 0x08, 0x81, 0x02,
            0xC0,
            0xC0,
        ])
        let fields = try HIDDescriptorReading.inputFields(carried)
        XCTAssertEqual(fields.map(\.logicalMaximum), [0, 300, 300], "第二个集合里的那一项接着用前一个集合留下的上限")
        XCTAssertEqual(fields.map(\.logicalCollection), [0, 0, 1])
        XCTAssertEqual(fields.map(\.usage), [0x38, 0x30, 0x38])

        let signed = try HIDDescriptorReading.inputFields(
            Data([0x05, 0x01, 0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06]))
        XCTAssertEqual(signed.map(\.logicalMinimum), [-127])
        XCTAssertEqual(signed.map(\.logicalMaximum), [127])

        XCTAssertThrowsError(try HIDDescriptorReading.inputFields(Data([0x05, 0x0D, 0xA1, 0x01]))) {
            XCTAssertEqual($0 as? HIDDescriptorReading.Problem, .collectionsDoNotBalance)
        }
        XCTAssertThrowsError(try HIDDescriptorReading.inputFields(Data([0x05, 0x0D, 0xC0]))) {
            XCTAssertEqual($0 as? HIDDescriptorReading.Problem, .collectionsDoNotBalance)
        }
        XCTAssertThrowsError(try HIDDescriptorReading.inputFields(Data([0x26, 0x2C]))) {
            XCTAssertEqual($0 as? HIDDescriptorReading.Problem, .cutShort(at: 0))
        }
    }

    func testStaticDescriptorsWellFormed() {
        for descriptor in [
            CarPlayReceiverInfo.knobDescriptor, CarPlayReceiverInfo.mediaDescriptor,
            CarPlayReceiverInfo.telephonyDescriptor,
        ] {
            XCTAssertEqual(descriptor.first, 0x05, "以 Usage Page 开始")
            XCTAssertEqual(descriptor.last, 0xC0, "以 End Collection 结束")
        }
    }

    func testDisplaySizeAndPhysicalWidthAreSanitizedToReferenceBounds() {
        // 合法车机与标准尺寸原样保留。
        for (w, h) in [(1904, 672), (1920, 1080), (1280, 720), (1024, 484), (800, 480), (800, 400)] {
            let got = CarPlayReceiverInfo.sanitizedDisplaySize(width: w, height: h)
            XCTAssertEqual(got.width, w)
            XCTAssertEqual(got.height, h)
        }

        // 小于 320 下限（如浏览器小窗）：按比例放大到每边 ≥ 320、偶数、面积不超限。
        let tiny = CarPlayReceiverInfo.sanitizedDisplaySize(width: 200, height: 100)
        XCTAssertGreaterThanOrEqual(tiny.width, 320)
        XCTAssertGreaterThanOrEqual(tiny.height, 320)
        XCTAssertEqual(tiny.width % 2, 0)
        XCTAssertEqual(tiny.height % 2, 0)
        XCTAssertEqual(tiny.width, 640)
        XCTAssertEqual(tiny.height, 320)

        // 奇数、超宽与超面积上限：规整到偶数且不超过 3840 与 3840×2160。
        for (w, h) in [(801, 481), (5000, 3000), (3840, 3840), (100, 900), (0, 0), (-10, 500)] {
            let got = CarPlayReceiverInfo.sanitizedDisplaySize(width: w, height: h)
            XCTAssertTrue((320...3840).contains(got.width), "\(w)x\(h) -> \(got)")
            XCTAssertTrue((320...3840).contains(got.height), "\(w)x\(h) -> \(got)")
            XCTAssertEqual(got.width % 2, 0, "\(w)x\(h) -> \(got)")
            XCTAssertEqual(got.height % 2, 0, "\(w)x\(h) -> \(got)")
            XCTAssertLessThanOrEqual(got.width * got.height, 3840 * 2160, "\(w)x\(h) -> \(got)")
        }

        // 非正像素尺寸不除零崩溃；报不出去的毫米数不夹，按默认的 200 报。
        XCTAssertTrue(CarPlayReceiverInfo.acceptsPhysicalWidthMM(200))
        XCTAssertTrue(CarPlayReceiverInfo.acceptsPhysicalWidthMM(1.5))
        XCTAssertTrue(CarPlayReceiverInfo.acceptsPhysicalWidthMM(500))
        for refused in [0, 1, -20, 500.1, 999, Double.nan, Double.infinity] {
            XCTAssertFalse(CarPlayReceiverInfo.acceptsPhysicalWidthMM(refused), "\(refused)")
            XCTAssertEqual(CarPlayReceiverInfo.effectivePhysicalWidthMM(refused), 200, "\(refused)")
        }
        XCTAssertEqual(CarPlayReceiverInfo.effectivePhysicalWidthMM(361.6), 361.6)
        XCTAssertEqual(CarPlayReceiverInfo.physicalMMText(200), "200")
        XCTAssertEqual(CarPlayReceiverInfo.physicalMMText(241.2), "241.2")

        let zeroInfo = CarPlayReceiverInfo.infoPlist(
            config: CarPlayReceiverInfo.Config(
                name: "Zero", deviceID: "11:22:33:44:55:66", width: 0, height: 0, widthPhysicalMM: 999))
        guard case .dict(let root) = zeroInfo,
            case .array(let displays)? = root["displays"],
            case .dict(let d)? = displays.first
        else { return XCTFail("displays 应存在") }
        XCTAssertEqual(d["widthPixels"], .integer(1280))
        XCTAssertEqual(d["heightPixels"], .integer(720))
        XCTAssertEqual(d["widthPhysical"], .integer(200), "999 毫米报不出去：按默认的报，不夹成别的数")
    }

    /// 物理尺寸写进去的总是整数毫米：手机只认整数，带小数的它把小数直接丢掉（真机系统日志：
    /// 报 361.6×203.4 它记成 361×203，报 241.2×135.675 记成 241×135）。所以取整我们自己做——宽四舍五入，
    /// 高按写进去的那个整数宽和像素的宽高比算、四舍五入；带小数的宽写出来和它四舍五入后的整数逐字节一样。
    func testPhysicalSizeIsAlwaysWrittenInWholeMillimetres() throws {
        func config(_ mm: Double, _ width: Int, _ height: Int) -> CarPlayReceiverInfo.Config {
            CarPlayReceiverInfo.Config(
                name: "P", deviceID: "11:22:33:44:55:66", width: width, height: height, widthPhysicalMM: mm)
        }
        func physical(_ mm: Double, _ width: Int, _ height: Int) throws -> [BinaryPlist.Value?] {
            guard case .dict(let root) = CarPlayReceiverInfo.infoPlist(config: config(mm, width, height)),
                case .array(let displays)? = root["displays"], case .dict(let display)? = displays.first
            else { throw Missing("displays 应存在") }
            let written = CarPlayReceiverInfo.writtenPhysicalSize(config: config(mm, width, height))
            XCTAssertEqual(
                [display["widthPhysical"], display["heightPhysical"]],
                [.integer(Int64(written.widthMM)), .integer(Int64(written.heightMM))],
                "\(mm)：说写了多少和真写进去的是同一对数")
            return [display["widthPhysical"], display["heightPhysical"]]
        }
        let cases: [(mm: Double, pixels: (Int, Int), written: (Int64, Int64), why: String)] = [
            (200, (1920, 1080), (200, 113), "整数照旧"),
            (241, (1920, 1080), (241, 136), "整数照旧"),
            (500, (1904, 672), (500, 176), "整数照旧"),
            // 带小数：四舍五入（不是照手机那样丢掉小数），高从取整之后的宽算。
            (241.2, (1920, 1080), (241, 136), "往小里取"),
            (361.6, (1920, 1080), (362, 204), "往大里取；362 × 1080 ÷ 1920 = 203.6"),
            (361.4, (1920, 1080), (361, 203), "361 × 1080 ÷ 1920 = 203.1"),
            (240.5, (1920, 1080), (241, 136), "正好一半往大里取"),
            (358.6, (1904, 672), (359, 127), "359 × 672 ÷ 1904 = 126.7"),
            // 取整之后仍在报得出去的整数范围（2–500）里。
            (1.2, (1920, 1080), (2, 1), "不低于 2"),
            (499.6, (1920, 1080), (500, 281), "不超过 500"),
        ]
        for (mm, pixels, written, why) in cases {
            let got = try physical(mm, pixels.0, pixels.1)
            XCTAssertEqual(got, [.integer(written.0), .integer(written.1)], "\(mm)：\(why)")
        }
        XCTAssertEqual(
            CarPlayReceiverInfo.infoPlist(config: config(241.2, 1920, 1080)),
            CarPlayReceiverInfo.infoPlist(config: config(241, 1920, 1080)),
            "241.2 和 241 整份应答一个字不差")
    }

    /// 高另外给了就按给的写（四舍五入成整数），不再从宽算；报不出去的高当没给。
    /// 角上遮罩的开关写在屏幕那一项的顶层，开了它显示区域里就没有安全区。
    func testHeightCanBeGivenSeparatelyAndCornerMasksReplaceTheSafeArea() throws {
        func screen(
            _ change: (inout CarPlayReceiverInfo.Config) -> Void
        ) throws -> [String: BinaryPlist.Value] {
            var config = CarPlayReceiverInfo.Config(
                name: "H", deviceID: "11:22:33:44:55:66", width: 1904, height: 672, widthPhysicalMM: 318)
            change(&config)
            guard case .dict(let root) = CarPlayReceiverInfo.infoPlist(config: config),
                case .array(let displays)? = root["displays"], case .dict(let display)? = displays.first
            else { throw Missing("displays 应存在") }
            return display
        }
        XCTAssertEqual(try screen { _ in }["heightPhysical"], .integer(112), "没给：318 × 672 ÷ 1904 = 112.2")
        let given: [(height: Double, written: Int64, why: String)] = [
            (120, 120, "整数照给的写"),
            (126.6, 127, "带小数的四舍五入：往大里取"),
            (126.4, 126, "带小数的四舍五入：往小里取"),
            (119.5, 120, "正好一半往大里取"),
            (1.3, 2, "取整后不低于 2"),
            (900, 112, "报不出去的当没给"),
            (Double.nan, 112, "不是数的当没给"),
        ]
        for (height, written, why) in given {
            let got = try screen { $0.heightPhysicalMM = height }["heightPhysical"]
            XCTAssertEqual(got, .integer(written), "\(height)：\(why)")
        }

        let masked = try screen { $0.cornerMasks = true }
        XCTAssertEqual(masked["cornerMasks"], .bool(true))
        guard case .array(let areas)? = masked["viewAreas"], case .dict(let area)? = areas.first else {
            return XCTFail("显示区域应有一块")
        }
        XCTAssertNil(area["safeArea"], "开了角上遮罩就不写安全区")
        XCTAssertNil(area["cornerMasks"], "开关不在显示区域里")
        XCTAssertNil(try screen { _ in }["cornerMasks"], "默认不带")
    }

    /// 显示区域里的「安全区」默认带着；说了不带就整项不出现（试 `cornerMasks` 时要拿掉——公开资料说
    /// 两样不能并存，没验过），别的一项不少。
    func testTheSafeAreaCanBeLeftOutOfTheViewArea() throws {
        func viewArea(safeArea: Bool?) throws -> [String: BinaryPlist.Value] {
            var config = CarPlayReceiverInfo.Config(
                name: "S", deviceID: "11:22:33:44:55:66", width: 1920, height: 1080)
            if let safeArea { config.safeArea = safeArea }
            guard case .dict(let root) = CarPlayReceiverInfo.infoPlist(config: config),
                case .array(let displays)? = root["displays"], case .dict(let display)? = displays.first,
                case .array(let areas)? = display["viewAreas"], case .dict(let area)? = areas.first
            else { throw Missing("displays / viewAreas 应存在") }
            return area
        }
        let usual = try viewArea(safeArea: nil)
        let without = try viewArea(safeArea: false)
        XCTAssertNotNil(usual["safeArea"], "默认带安全区")
        XCTAssertNil(without["safeArea"])
        XCTAssertEqual(Set(usual.keys).subtracting(["safeArea"]), Set(without.keys), "别的一项不少")
        XCTAssertEqual(without["widthPixels"], .integer(1920))
    }

    /// 声明音频时，`/info` 的 `audioFormats` 恒保留 9 项输出与全部 4 项输入格式
    ///（`compatibility` / `default` / `telephony` / `speechRecognition`）：真机系统日志已证实去掉
    /// `telephony` 或 `speechRecognition` 任一项的 `audioInputFormats` 都会让整张声音格式表作废、
    /// 手机一路声音都不开。
    func testAudioEnabledInfoPlistAlwaysIncludesAllFourAudioInputFormats() throws {
        let config = CarPlayReceiverInfo.Config(
            name: "Mic", deviceID: "11:22:33:44:55:66", width: 1920, height: 1080,
            audioEnabled: true)
        guard case .dict(let root) = CarPlayReceiverInfo.infoPlist(config: config),
            case .array(let list)? = root["audioFormats"]
        else { throw Missing("audioFormats 应存在") }
        let entries = list.compactMap { if case .dict(let d) = $0 { return d } else { return nil } }
        XCTAssertEqual(entries.count, 9)
        let inputs = entries.filter { $0["audioInputFormats"] != nil }.compactMap { entry -> String? in
            guard case .integer(let type)? = entry["type"],
                case .string(let audioType)? = entry["audioType"]
            else { return nil }
            return "\(type) \(audioType)"
        }
        XCTAssertEqual(
            inputs, ["100 compatibility", "100 default", "100 telephony", "100 speechRecognition"],
            "开启音频时四项输入格式必须齐全，不得省略 Siri 或电话的 audioInputFormats")
        for entry in entries {
            XCTAssertNotNil(entry["audioOutputFormats"])
        }
    }

    /// 关闭 `physicalSizeEnabled` 时 `displays[0]` 完全不写 `widthPhysical` / `heightPhysical`，其余字段原样保留。
    func testDisablingPhysicalSizeOmitsWidthAndHeightPhysicalFromInfoPlist() throws {
        func screen(physicalSizeEnabled: Bool) throws -> [String: BinaryPlist.Value] {
            let config = CarPlayReceiverInfo.Config(
                name: "NoPhys", deviceID: "11:22:33:44:55:66", width: 1904, height: 672,
                widthPhysicalMM: 358, heightPhysicalMM: 126,
                physicalSizeEnabled: physicalSizeEnabled)
            guard case .dict(let root) = CarPlayReceiverInfo.infoPlist(config: config),
                case .array(let displays)? = root["displays"],
                case .dict(let first)? = displays.first
            else { throw Missing("displays[0] 应存在") }
            return first
        }
        let withSize = try screen(physicalSizeEnabled: true)
        let withoutSize = try screen(physicalSizeEnabled: false)
        XCTAssertEqual(withSize["widthPhysical"], .integer(358))
        XCTAssertEqual(withSize["heightPhysical"], .integer(126))
        XCTAssertNil(withoutSize["widthPhysical"])
        XCTAssertNil(withoutSize["heightPhysical"])
        XCTAssertEqual(
            Set(withSize.keys).subtracting(["widthPhysical", "heightPhysical"]),
            Set(withoutSize.keys),
            "其余显示字段应完全保留")
        XCTAssertEqual(withoutSize["widthPixels"], .integer(1904))
        XCTAssertEqual(withoutSize["heightPixels"], .integer(672))
    }
}
