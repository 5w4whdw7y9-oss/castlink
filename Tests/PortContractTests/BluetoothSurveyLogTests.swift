import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// `BluetoothSurveyLog`：一次蓝牙扫描记什么、不记什么。扫到的大多是旁人的设备，名字只有像车机的才进记录。
final class BluetoothSurveyLogTests: XCTestCase {
    private let notes = RecordingNotes()
    private lazy var log = BluetoothSurveyLog(
        notes: notes, carServices: ["0000fff0-0000-1000-8000-00805f9b34fb"])

    private var story: [String] {
        notes.notes.filter { $0.topic.hasPrefix("ble.") }.map { note in
            ([note.topic] + note.fields.map { "\($0.name)=\($0.value)" }).joined(separator: " ")
        }
    }

    func testAScanIsBracketedByStartedAndFinishedWithTotals() {
        log.began(seconds: 20)
        log.saw(key: "a", BluetoothSighting(name: "EasyConn-0002", rssi: -50))
        log.saw(key: "b", BluetoothSighting(name: "somebody's watch", rssi: -70))
        log.finished()
        XCTAssertEqual(story.first, "ble.scan state=started seconds=20")
        XCTAssertEqual(story.last, "ble.scan state=finished devices=2 carLike=1 listed=0")
    }

    /// 像车机的那一台多记厂商数据的摘要（加过盐的那一种）：头一包没带、后到的补记一笔；再来的不重记；给来的
    /// 不是摘要的样子（比如把原文递了进来）记成 `?`；不像车机的不记这一项。
    func testACarLikeDeviceIsNotedWithTheSaltedDigestOfItsManufacturerData() {
        var car = BluetoothSighting(
            name: "EasyConn-0002", services: ["6967"], connectable: true, rssi: -48, manufacturerBytes: 6)
        log.saw(key: "car", car)
        car.manufacturerDigest = "salted:0123abcd"
        log.saw(key: "car", car)
        log.saw(key: "car", car)
        var raw = car
        raw.manufacturerDigest = "AA:BB:CC:DD:EE:FF"
        log.saw(key: "raw", raw)
        log.saw(
            key: "watch",
            BluetoothSighting(
                name: "somebody's watch", services: ["180F"], rssi: -70, manufacturerBytes: 6,
                manufacturerDigest: "salted:0123abcd"))
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=1 name=EasyConn-0002 services=6967 connectable=1 rssi=-48 mfgBytes=6",
                "ble.seen n=1 carLike=1 name=EasyConn-0002 services=6967 connectable=1 rssi=-48 mfgBytes=6 "
                    + "mfg=salted:0123abcd late=1",
                "ble.seen n=2 carLike=1 name=EasyConn-0002 services=6967 connectable=1 rssi=-48 mfgBytes=6 mfg=?",
                "ble.seen n=3 carLike=0 named=1 services=180F connectable=- rssi=-70 mfgBytes=6",
            ])
        XCTAssertTrue(BluetoothSurveyLog.isSaltedDigest("salted:0123abcd"))
        for wrong in [
            "salted:0123ABCD", "salted:0123abc", "salted:0123abcde", "sha256:0123abcd", "0123abcd", "",
        ] {
            XCTAssertFalse(BluetoothSurveyLog.isSaltedDigest(wrong), wrong)
        }
    }

    /// 「像不像车机」「是不是直接带着那个服务」只判不记；同一台记成第几台查得到。
    func testJudgingASightingRecordsNothingAndTellsNameFromService() {
        let named = log.judge(BluetoothSighting(name: "easyconn-0002", rssi: -50))
        XCTAssertTrue(named.looksLikeCar)
        XCTAssertFalse(named.advertisesCarService)
        let serving = log.judge(
            BluetoothSighting(name: nil, services: ["0000FFF0-0000-1000-8000-00805F9B34FB"], rssi: -50))
        XCTAssertTrue(serving.looksLikeCar)
        XCTAssertTrue(serving.advertisesCarService)
        let other = log.judge(BluetoothSighting(name: "watch", services: ["180F"], rssi: -50))
        XCTAssertFalse(other.looksLikeCar)
        XCTAssertFalse(other.advertisesCarService)
        XCTAssertEqual(story, [])

        XCTAssertNil(log.number(of: "a"))
        log.saw(key: "a", BluetoothSighting(name: "watch", rssi: -70))
        log.saw(key: "b", BluetoothSighting(name: "EasyConn-0002", rssi: -50))
        XCTAssertEqual(log.number(of: "a"), 1)
        XCTAssertEqual(log.number(of: "b"), 2)
    }

    // MARK: 额外的认法（`BluetoothCarHint`）

    /// 厂商版的那一种广播：名字是写死的厂商名、16 位服务号 6967、6 字节厂商数据，不带连上之后才看得到的那个服务。
    private let vendorKind = BluetoothSighting(
        name: "车机", services: ["6967"], connectable: true, rssi: -48, manufacturerBytes: 6)

    func testAHintIsServicesAndOptionallyTheLengthOfTheManufacturerData() throws {
        let both = try XCTUnwrap(BluetoothCarHint(services: ["6967"], manufacturerBytes: 6))
        XCTAssertTrue(both.matches(vendorKind))
        var other = vendorKind
        other.manufacturerBytes = 8
        XCTAssertFalse(both.matches(other), "厂商数据长度对不上")
        other = vendorKind
        other.services = ["180F"]
        XCTAssertFalse(both.matches(other), "服务号对不上")
        other = vendorKind
        other.services = []
        XCTAssertFalse(both.matches(other), "这一包没带服务号：按包认，不算")

        let servicesOnly = try XCTUnwrap(BluetoothCarHint(services: ["fff0", "6967"]))
        other = vendorKind
        other.manufacturerBytes = 0
        XCTAssertTrue(servicesOnly.matches(other), "没给长度就不看长度；几个服务号里对上一个就行，不分大小写")
    }

    func testAHintIsWrittenAsOneWordAndReadBack() throws {
        for (word, services, bytes) in [
            ("6967", ["6967"], nil), ("6967/6", ["6967"], 6), ("6967,FFF0/0", ["6967", "FFF0"], 0),
            ("0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC/255", ["0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC"], 255),
        ] as [(String, [String], Int?)] {
            let hint = try XCTUnwrap(BluetoothCarHint(word: word), word)
            XCTAssertEqual(hint.services, services, word)
            XCTAssertEqual(hint.manufacturerBytes, bytes, word)
            XCTAssertEqual(hint.word, word)
            XCTAssertFalse(hint.word.contains(" "), "要能当成一个词存")
        }
        XCTAssertEqual(BluetoothCarHint(word: "fff0/6")?.word, "FFF0/6", "存的时候一律大写")
        for bad in [
            "", "/6", "6967/", "6967/-1", "6967/256", "6967/6/6", "696", "6967,", ",6967", "69G7", "6967/ 6",
            "6967,6968,6969,696A,696B", "6967/６",
        ] {
            XCTAssertNil(BluetoothCarHint(word: bad), bad)
        }
        XCTAssertNil(BluetoothCarHint(services: []))
    }

    /// 默认就认广播里带 `6967` 的（之前只认名字前缀和「广播里带 B360」，
    /// 这种广播认不出，名字也不记）。写成全长的同一个服务号也认。不算「额外认法」，那一笔不带 `hint`。
    func testByDefaultABroadcastCarryingTheCarServiceNumberIsACar() {
        let usual = BluetoothSurveyLog(notes: notes)
        let judged = usual.judge(vendorKind)
        XCTAssertTrue(judged.looksLikeCar)
        XCTAssertTrue(judged.advertisesCarService, "广播里直接带着车机的服务号：不用像只凭名字的那样让一小段")
        XCTAssertEqual(usual.saw(key: "vendor", vendorKind)?.looksLikeCar, true)
        var written = vendorKind
        written.services = ["00006967-0000-1000-8000-00805f9b34fb"]
        XCTAssertTrue(usual.judge(written).looksLikeCar, "全长的写法是同一个服务号")
        XCTAssertEqual(usual.saw(key: "written", written)?.looksLikeCar, true)
        var other = vendorKind
        other.services = ["6968"]
        XCTAssertFalse(usual.judge(other).looksLikeCar)
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=1 name=车机 services=6967 connectable=1 rssi=-48 mfgBytes=6",
                // 记录里照听到的样子写，不替它改短。
                "ble.seen n=2 carLike=1 name=车机 services=00006967.0000.1000.8000.00805F9B34FB connectable=1 "
                    + "rssi=-48 mfgBytes=6",
            ])
        XCTAssertEqual(BluetoothSurveyLog.defaultCarServices, ["0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC"])
        XCTAssertEqual(
            BluetoothSurveyLog.defaultCarAdvertisedServices,
            ["6967", "0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC"],
            "连上之后要找的服务不含 6967：它只在广播里")
    }

    func testAServiceIdentifierIsComparedInItsShortUpperCaseForm() {
        XCTAssertEqual(BluetoothSurveyLog.canonical("00006967-0000-1000-8000-00805f9b34fb"), "6967")
        XCTAssertEqual(BluetoothSurveyLog.canonical("6967"), "6967")
        XCTAssertEqual(BluetoothSurveyLog.canonical("fff0"), "FFF0")
        XCTAssertEqual(BluetoothSurveyLog.canonical("12345678-0000-1000-8000-00805F9B34FB"), "12345678")
        XCTAssertEqual(
            BluetoothSurveyLog.canonical("0000b360-d6d8-c7ec-bdf0-eab1bfc6bcbc"),
            "0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC", "不在蓝牙基准段里的不缩")
    }

    /// 只认别的服务号的记录器（没有默认那一个）：这种广播认不出，名字不记。
    func testWithoutTheServiceNumberOrAHintTheBroadcastIsNotRecognisedAndItsNameIsNotNoted() {
        XCTAssertFalse(log.judge(vendorKind).looksLikeCar)
        XCTAssertEqual(log.saw(key: "vendor", vendorKind)?.looksLikeCar, false)
        XCTAssertEqual(
            story, ["ble.seen n=1 carLike=0 named=1 services=6967 connectable=1 rssi=-48 mfgBytes=6"])
    }

    func testWithAHintItCountsAsACarAndTheNoteSaysItWasTheHint() throws {
        let hint = try XCTUnwrap(BluetoothCarHint(word: "6967/6"))
        // 默认已经认 6967 了；这里把默认的拿掉（只留连上之后找的那个服务），单看「额外认法」这一条路。
        let hinted = BluetoothSurveyLog(
            notes: notes, carServices: BluetoothSurveyLog.defaultCarServices, hints: [hint])
        let judged = hinted.judge(vendorKind)
        XCTAssertTrue(judged.looksLikeCar)
        XCTAssertFalse(judged.advertisesCarService, "只是「候选」：广播里并没有带着那个服务")
        XCTAssertEqual(hinted.saw(key: "vendor", vendorKind)?.looksLikeCar, true)
        // 旁人的设备照旧不记名字；平常认法认出来的不带 hint。
        hinted.saw(key: "watch", BluetoothSighting(name: "somebody's watch", services: ["180F"], rssi: -70))
        hinted.saw(
            key: "car",
            BluetoothSighting(name: "EasyConn-0002", services: ["6967"], rssi: -50, manufacturerBytes: 6))
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=1 name=车机 services=6967 connectable=1 rssi=-48 mfgBytes=6 hint=1",
                "ble.seen n=2 carLike=0 named=1 services=180F connectable=- rssi=-70 mfgBytes=0",
                "ble.seen n=3 carLike=1 name=EasyConn-0002 services=6967 connectable=- rssi=-50 mfgBytes=6",
            ])
    }

    /// 先来的一包对不上（没带服务号），后来的一包对上了：补记一笔。
    func testAHintThatMatchesOnlyALaterPacketIsNotedLate() throws {
        let hinted = BluetoothSurveyLog(
            notes: notes, carServices: BluetoothSurveyLog.defaultCarServices,
            hints: [try XCTUnwrap(BluetoothCarHint(word: "6967/6"))])
        hinted.saw(key: "vendor", BluetoothSighting(name: "车机", rssi: -48))
        hinted.saw(key: "vendor", vendorKind)
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=0 named=1 services=- connectable=- rssi=-48 mfgBytes=0",
                "ble.seen n=1 carLike=1 name=车机 services=6967 connectable=1 rssi=-48 mfgBytes=6 hint=1 late=1",
            ])
    }

    // MARK: 要配对

    func testWhichSystemErrorsMeanThePeerWantsPairingFirst() {
        for code in [5, 8, 12, 15] {
            XCTAssertTrue(
                BluetoothSurveyLog.asksForPairing(domain: "CBATTErrorDomain", code: code), "att:\(code)")
        }
        for code in [14, 15] {
            XCTAssertTrue(
                BluetoothSurveyLog.asksForPairing(domain: "CBErrorDomain", code: code), "cb:\(code)")
        }
        // 别的错误不是：读不了 / 写不了（2、3）、句柄不对（1）、连接超时（6）、对面断开（7）、别的类。
        for (domain, code) in [
            ("CBATTErrorDomain", 1), ("CBATTErrorDomain", 2), ("CBATTErrorDomain", 3), ("CBErrorDomain", 6),
            ("CBErrorDomain", 7), ("CBErrorDomain", 5), ("NSPOSIXErrorDomain", 5), ("", 15),
        ] {
            XCTAssertFalse(BluetoothSurveyLog.asksForPairing(domain: domain, code: code), "\(domain):\(code)")
        }
    }

    /// 连上的那一下记一笔设备标识的摘要；递进来的不是摘要的样子（比如标识的原文）就不照写。
    func testConnectingNotesADigestOfTheDeviceIdentifierAndNeverTheIdentifierItself() {
        log.connected(number: 2, deviceDigest: "sha256:0a1b2c3d")
        XCTAssertEqual(story, ["ble.gatt n=2 state=connected device=sha256:0a1b2c3d"])

        let raw = "6F1C2D3E-4A5B-4C6D-8E7F-0123456789AB"
        for wrong in [
            raw, "sha256:" + raw, "sha256:0A1B2C3D", "sha256:0a1b2c3", "sha256:0a1b2c3d4", "0a1b2c3d", "",
        ] {
            XCTAssertFalse(BluetoothSurveyLog.isDeviceDigest(wrong), wrong)
            log.connected(number: 3, deviceDigest: wrong)
            XCTAssertEqual(story.last, "ble.gatt n=3 state=connected device=?", wrong)
        }
        XCTAssertFalse(story.joined().contains("6F1C2D3E"), "标识的原文不进记录")
        XCTAssertTrue(BluetoothSurveyLog.isDeviceDigest("sha256:ffffffff"))
    }

    /// 和某一台的通道在哪一步断的、系统给的错误编号：只有类别和编号，没有系统的描述文字。
    func testALinkEndingIsNotedWithTheSystemErrorNumber() {
        log.linkEnded(number: 2, ending: "serviceMissing")
        log.linkEnded(
            number: 3, ending: "subscribeFailed",
            error: BluetoothSurveyLog.errorWord(domain: "CBATTErrorDomain", code: 5))
        XCTAssertEqual(
            story,
            ["ble.gatt n=2 state=serviceMissing", "ble.gatt n=3 state=subscribeFailed err=att:5"])
        XCTAssertEqual(BluetoothSurveyLog.errorWord(domain: "CBErrorDomain", code: 7), "cb:7")
        XCTAssertEqual(BluetoothSurveyLog.errorWord(domain: "NSPOSIXErrorDomain", code: 60), "other:60")
    }

    /// 启动参数给的服务标识先看写得对不对：写错的交给系统会让 App 当场退出。
    func testServiceIdentifiersWrittenWrongAreToldApart() {
        for good in [
            "B360", "0000b360", "0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC",
            "0000fff0-0000-1000-8000-00805f9b34fb",
        ] {
            XCTAssertTrue(BluetoothSurveyLog.isServiceIdentifier(good), good)
        }
        for bad in [
            "", "B36", "B3600", "xyz1", "0000B360-D6D8-C7EC-BDF0", "0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBG",
            "0000B360D6D8C7ECBDF0EAB1BFC6BCBC", "0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC ", "Ｂ３６０", "-B360",
        ] {
            XCTAssertFalse(BluetoothSurveyLog.isServiceIdentifier(bad), bad)
        }
    }

    func testADeviceThatLooksLikeTheCarIsNotedWithItsName() {
        log.saw(
            key: "car",
            BluetoothSighting(
                name: "EC_MIRROR_0002", services: ["fee7", "180a"], connectable: true, rssi: -48,
                manufacturerBytes: 9))
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=1 name=EC_MIRROR_0002 services=FEE7,180A connectable=1 rssi=-48 "
                    + "mfgBytes=9"
            ])
    }

    func testTheNamePrefixIsMatchedWithoutRegardToCase() {
        XCTAssertEqual(log.saw(key: "1", BluetoothSighting(name: "carbit-0001"))?.looksLikeCar, true)
        XCTAssertEqual(log.saw(key: "2", BluetoothSighting(name: "EASYCONN box"))?.looksLikeCar, true)
        // 名字中间带着前缀的不算：前缀就是开头。
        XCTAssertEqual(log.saw(key: "3", BluetoothSighting(name: "my Carbit"))?.looksLikeCar, false)
    }

    func testANamedServiceMakesADeviceLookLikeTheCarEvenWithoutAName() {
        let seen = log.saw(
            key: "car", BluetoothSighting(services: ["0000FFF0-0000-1000-8000-00805F9B34FB"], rssi: -60))
        XCTAssertEqual(seen?.looksLikeCar, true)
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=1 name=- services=0000FFF0.0000.1000.8000.00805F9B34FB connectable=- "
                    + "rssi=-60 mfgBytes=0"
            ])
    }

    /// 实测中出现过 `services=…(36)`：照常写的 36 个字符被落盘前那道兜底的去敏当成不透明
    /// 数据遮掉了，看不出听到的是不是车机那个服务。像车机的那一台，写进记录的标识过那一道
    /// 之后要一个字不差。
    func testTheCarsLongIdentifiersGetPastTheLastRedactionUntouched() {
        let usual = "0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC"
        XCTAssertNotEqual(ErrorDigest.redacting(usual), usual, "照常的写法要是不被遮了，这条用例就不用再守着")
        let plain = BluetoothSurveyLog(notes: notes)
        plain.saw(key: "car", BluetoothSighting(services: [usual.lowercased(), "180a"]))
        plain.listed(
            number: 1,
            BluetoothServiceListing(
                id: usual.lowercased(),
                characteristics: [
                    .init(id: "0000b362-d6d8-c7ec-bdf0-eab1bfc6bcbc", writable: true),
                    .init(id: "0000b364-d6d8-c7ec-bdf0-eab1bfc6bcbc", notifies: true),
                ]))
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=1 name=- services=0000B360.D6D8.C7EC.BDF0.EAB1BFC6BCBC,180A connectable=- "
                    + "rssi=0 mfgBytes=0",
                "ble.gatt n=1 service=0000B360.D6D8.C7EC.BDF0.EAB1BFC6BCBC "
                    + "characteristics=0000B362.D6D8.C7EC.BDF0.EAB1BFC6BCBC:w,0000B364.D6D8.C7EC.BDF0.EAB1BFC6BCBC:n",
            ])
        for note in notes.notes where note.topic.hasPrefix("ble.") {
            for field in note.fields {
                XCTAssertEqual(ErrorDigest.redacting(field.value), field.value, "\(note.topic) \(field.name)")
            }
        }
    }

    /// 旁人的设备：128 位的标识只留头一段（有的设备拿整串标识当自己的编号）。短写的照原样。
    func testSomebodyElsesLongIdentifierIsCutToItsFirstGroup() {
        log.saw(
            key: "tag",
            BluetoothSighting(services: ["12345678-9abc-def0-1234-56789abcdef0", "180f"], rssi: -70))
        XCTAssertEqual(
            story,
            ["ble.seen n=1 carLike=0 named=0 services=12345678*,180F connectable=- rssi=-70 mfgBytes=0"])
    }

    func testHowAnIdentifierIsWritten() {
        let long = "0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC"
        XCTAssertEqual(BluetoothSurveyLog.written(long, whole: true), "0000B360.D6D8.C7EC.BDF0.EAB1BFC6BCBC")
        XCTAssertEqual(BluetoothSurveyLog.written(long, whole: false), "0000B360*")
        for short in ["FEE7", "0000FEE7", "", "0000B360-D6D8", "not-an-identifier-at-all-x"] {
            XCTAssertEqual(BluetoothSurveyLog.written(short, whole: true), short)
            XCTAssertEqual(BluetoothSurveyLog.written(short, whole: false), short)
        }
    }

    /// 旁人的设备：名字不进记录，只记有没有名字。
    func testSomebodyElsesDeviceIsNotedWithoutItsName() {
        log.saw(
            key: "phone",
            BluetoothSighting(name: "张三的 iPhone", services: ["fd6f"], connectable: false, rssi: -81))
        log.saw(key: "tag", BluetoothSighting(rssi: -90, manufacturerBytes: 27))
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=0 named=1 services=FD6F connectable=0 rssi=-81 mfgBytes=0",
                "ble.seen n=2 carLike=0 named=0 services=- connectable=- rssi=-90 mfgBytes=27",
            ])
        XCTAssertFalse(story.joined().contains("张三"))
        XCTAssertFalse(story.joined().contains("phone"), "去重用的标识不进记录")
    }

    /// 亿连车机建网服务标识，不用另外点名即可识别。
    func testTheCarsOwnServiceIsKnownWithoutBeingNamed() {
        let plain = BluetoothSurveyLog(notes: notes)
        let seen = plain.saw(
            key: "car", BluetoothSighting(services: ["0000b360-d6d8-c7ec-bdf0-eab1bfc6bcbc"]))
        XCTAssertEqual(seen?.looksLikeCar, true)
        XCTAssertEqual(plain.saw(key: "other", BluetoothSighting(services: ["180f"]))?.looksLikeCar, false)
    }

    func testTheSameDeviceIsNotedOnce() {
        XCTAssertNotNil(log.saw(key: "a", BluetoothSighting(rssi: -60)))
        XCTAssertNil(log.saw(key: "a", BluetoothSighting(rssi: -40)))
        let again = BluetoothSighting(name: "somebody's watch", services: ["180f"], rssi: -40)
        XCTAssertNil(log.saw(key: "a", again))
        XCTAssertEqual(story.count, 1)
    }

    /// 广播包和它的应答包分开到：头一包没有名字、没有服务标识，后一包才有。后一包让它像车机了，要补记，
    /// 不能就此当成旁人的设备。
    func testADeviceThatOnlyLaterLooksLikeTheCarIsNotedAgain() {
        let first = log.saw(key: "car", BluetoothSighting(connectable: true, rssi: -55))
        XCTAssertEqual(first?.looksLikeCar, false)
        let later = log.saw(
            key: "car", BluetoothSighting(name: "EasyConn-0002", connectable: true, rssi: -54))
        XCTAssertEqual(later?.number, 1)
        XCTAssertEqual(later?.looksLikeCar, true)
        // 认出来之后再来的包不再记。
        XCTAssertNil(log.saw(key: "car", BluetoothSighting(name: "EasyConn-0002", rssi: -50)))
        log.finished()
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=0 named=0 services=- connectable=1 rssi=-55 mfgBytes=0",
                "ble.seen n=1 carLike=1 name=EasyConn-0002 services=- connectable=1 rssi=-54 mfgBytes=0 late=1",
                "ble.scan state=finished devices=1 carLike=1 listed=0",
            ])
    }

    /// 列满了之后才出现的车机照样记：要找的就是它。
    /// 真机联调中同一台假车机可能先后报出 `name=-` 与 `name=HeadUnit-Demo`——服务标识在广播包里、
    /// 名字在应答包里，头一眼靠服务认成了车机，名字后到就没人记了。后到的名字补记一笔；
    /// 这个名字不在认得的前缀里也照记（实车的名字没人见过）。
    func testANameThatArrivesAfterTheCarWasKnownByItsServiceIsNotedOnce() {
        let service = "0000fff0-0000-1000-8000-00805f9b34fb"
        let first = log.saw(key: "car", BluetoothSighting(services: [service], connectable: true, rssi: -66))
        XCTAssertEqual(first?.looksLikeCar, true)
        let later = log.saw(key: "car", BluetoothSighting(name: "IEC-HeadUnit", connectable: true, rssi: -64))
        XCTAssertEqual(later?.number, 1)
        XCTAssertEqual(later?.looksLikeCar, true, "说的是这一台，不是这一包")
        XCTAssertNil(
            log.saw(key: "car", BluetoothSighting(name: "IEC-HeadUnit", services: [service], rssi: -60)))
        log.finished()
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=1 name=- services=0000FFF0.0000.1000.8000.00805F9B34FB connectable=1 "
                    + "rssi=-66 mfgBytes=0",
                "ble.seen n=1 carLike=1 name=IEC-HeadUnit services=- connectable=1 rssi=-64 mfgBytes=0 late=1",
                "ble.scan state=finished devices=1 carLike=1 listed=0",
            ])
    }

    /// 反过来：靠名字认成了车机，点了名的服务后到——「名字像、有没有那个服务」要靠这一笔才看得出。
    func testTheCarsServiceThatArrivesAfterItsNameIsNotedOnce() {
        let service = "0000fff0-0000-1000-8000-00805f9b34fb"
        log.saw(key: "car", BluetoothSighting(name: "EasyConn-0002", rssi: -50))
        // 后到的包带着别的服务，不是点了名的那个：不补记。
        XCTAssertNil(
            log.saw(key: "car", BluetoothSighting(name: "EasyConn-0002", services: ["180a"], rssi: -50)))
        XCTAssertNotNil(log.saw(key: "car", BluetoothSighting(services: [service], rssi: -49)))
        XCTAssertNil(
            log.saw(key: "car", BluetoothSighting(name: "EasyConn-0002", services: [service], rssi: -48)))
        XCTAssertEqual(
            story,
            [
                "ble.seen n=1 carLike=1 name=EasyConn-0002 services=- connectable=- rssi=-50 mfgBytes=0",
                "ble.seen n=1 carLike=1 name=- services=0000FFF0.0000.1000.8000.00805F9B34FB connectable=- "
                    + "rssi=-49 mfgBytes=0 late=1",
            ])
    }

    /// 旁人的设备后来的包带来什么都不补记：名字不进记录，也不因为它多了个名字再写一笔。
    func testSomebodyElsesLaterPacketsAreNotNoted() {
        log.saw(key: "watch", BluetoothSighting(services: ["180f"], rssi: -70))
        XCTAssertNil(
            log.saw(key: "watch", BluetoothSighting(name: "张三的手表", services: ["180f", "180a"], rssi: -69)))
        XCTAssertEqual(story.count, 1)
    }

    func testTheCarIsListedEvenAfterTheListIsFull() {
        for index in 0..<BluetoothSurveyLog.maxListed {
            log.saw(key: "device-\(index)", BluetoothSighting(rssi: -70))
        }
        XCTAssertNil(log.saw(key: "one-more", BluetoothSighting(rssi: -70)))
        XCTAssertEqual(log.saw(key: "car", BluetoothSighting(name: "EasyConn-0002"))?.looksLikeCar, true)
        // 先没认出来、列满之后才认出来的也记。
        let late = log.saw(key: "one-more", BluetoothSighting(name: "EC_MIRROR_0002"))
        XCTAssertEqual(late?.looksLikeCar, true)
        XCTAssertEqual(story.filter { $0.contains("carLike=1") }.count, 2)
    }

    func testOnlyTheFirstFortyAreListedButAllAreCounted() {
        for index in 0..<(BluetoothSurveyLog.maxListed + 5) {
            let seen = log.saw(key: "device-\(index)", BluetoothSighting(rssi: -70))
            XCTAssertEqual(seen == nil, index >= BluetoothSurveyLog.maxListed)
        }
        log.finished()
        XCTAssertEqual(story.filter { $0.hasPrefix("ble.seen") }.count, BluetoothSurveyLog.maxListed)
        XCTAssertEqual(story.last, "ble.scan state=finished devices=45 carLike=0 listed=0")
    }

    func testALongListOfServicesIsCutWithACount() {
        let many = (0..<15).map { String(format: "18%02x", $0) }
        log.saw(key: "a", BluetoothSighting(services: many))
        // `first`，不拿下标取：一笔都没记的时候是这一条红，不是整个测试进程崩掉。
        let services = story.first?.components(separatedBy: " ").first { $0.hasPrefix("services=") }
        let listed = services?.components(separatedBy: ",").count
        XCTAssertEqual(listed, BluetoothSurveyLog.maxIdentifiersPerNote + 1)
        XCTAssertEqual(services?.hasSuffix(",+3"), true)
    }

    func testAListedServiceNotesItsCharacteristicsAndWhatTheyAllow() {
        log.saw(key: "car", BluetoothSighting(name: "EasyConn-0002"))
        log.listed(
            number: 1,
            BluetoothServiceListing(
                id: "fff0",
                characteristics: [
                    .init(id: "fff1", readable: true, notifies: true), .init(id: "fff2", writable: true),
                    .init(id: "fff3"),
                ]))
        log.connection(number: 1, .listed, services: 1)
        log.finished()
        XCTAssertEqual(
            Array(story.dropFirst()),
            [
                "ble.gatt n=1 service=FFF0 characteristics=FFF1:rn,FFF2:w,FFF3:-",
                "ble.gatt n=1 state=listed services=1",
                "ble.scan state=finished devices=1 carLike=1 listed=1",
            ])
    }

    func testAConnectionThatFailsOrTimesOutIsNoted() {
        log.connection(number: 2, .failed)
        log.connection(number: 3, .timedOut)
        XCTAssertEqual(
            story, ["ble.gatt n=2 state=failed services=0", "ble.gatt n=3 state=timedOut services=0"])
    }

    func testBluetoothBeingOffOrNotAllowedIsNoted() {
        log.unavailable(.poweredOff)
        log.unavailable(.unauthorized)
        XCTAssertEqual(
            story,
            ["ble.scan state=unavailable why=poweredOff", "ble.scan state=unavailable why=unauthorized"])
    }

    func testFinishingTwiceNotesOnce() {
        log.finished()
        log.finished()
        XCTAssertEqual(story, ["ble.scan state=finished devices=0 carLike=0 listed=0"])
    }

    // MARK: - 一轮里的几段（隔一阵听一次）

    private let dawn = Instant(nanos: 9_000_000_000_000)

    /// 一轮里的一段：开头、看到这些设备（键 → 那一包）、收尾。
    private func part(
        _ number: Int, of round: BluetoothSurveyRound, at seconds: Int64, sees: [(String, BluetoothSighting)]
    ) {
        round.begins(part: number, now: dawn.adding(.seconds(seconds)))
        let segment = BluetoothSurveyLog(notes: notes, round: round)
        segment.began(seconds: 15, part: number)
        for (key, sighting) in sees { segment.saw(key: key, sighting) }
        segment.finished()
    }

    private func strangers(_ range: ClosedRange<Int>) -> [(String, BluetoothSighting)] {
        range.map { ("stranger-\($0)", BluetoothSighting(name: "某人的耳机", rssi: -70)) }
    }

    /// 旁人的设备一轮里列过的不再列，没再列的进收尾的 `known`；这一轮里后来才出现的照样列。开头那一笔带第几段。
    func testWithinARoundAStrangerIsListedOnce() {
        let round = BluetoothSurveyRound()
        part(1, of: round, at: 0, sees: strangers(1...2))
        part(2, of: round, at: 30, sees: strangers(2...3))
        XCTAssertEqual(
            story,
            [
                "ble.scan state=started seconds=15 part=1",
                "ble.seen n=1 carLike=0 named=1 services=- connectable=- rssi=-70 mfgBytes=0",
                "ble.seen n=2 carLike=0 named=1 services=- connectable=- rssi=-70 mfgBytes=0",
                "ble.scan state=finished devices=2 carLike=0 listed=0 known=0",
                "ble.scan state=started seconds=15 part=2",
                "ble.seen n=2 carLike=0 named=1 services=- connectable=- rssi=-70 mfgBytes=0",
                "ble.scan state=finished devices=2 carLike=0 listed=0 known=1",
            ])
    }

    /// 像车机的不过这一道：每一段照样记（读记录的人要看它从哪一段起有、到哪一段没了）。
    func testTheCarIsNotedInEveryPartOfARound() {
        let round = BluetoothSurveyRound()
        part(1, of: round, at: 0, sees: [("vendor", vendorKind)])
        part(2, of: round, at: 30, sees: [("vendor", vendorKind)])
        XCTAssertEqual(story.filter { $0.hasPrefix("ble.seen") }.count, 2)
        XCTAssertEqual(story.last, "ble.scan state=finished devices=1 carLike=1 listed=0 known=0")
    }

    /// 这件事是为它做的：停车场里每一段都有四十多台旁人的设备，车机到第 7 段才开始广播。一轮下来 `ble.seen`
    /// 一共 41 笔——旁人的合起来只列 `maxListed` 台——离现场记录每个题目 200 笔的额度还远，车机那一笔记得上。
    /// （每段都重列的话到第 6 段额度就用完了，车机那一笔整笔丢掉。）
    func testACrowdedRoundStillLeavesRoomForTheCarThatShowsUpLate() {
        let round = BluetoothSurveyRound()
        for number in 1...8 {
            var sees = strangers(1...45)
            if number >= 7 { sees.append(("vendor", vendorKind)) }
            part(number, of: round, at: Int64(number - 1) * 30, sees: sees)
        }
        let seen = story.filter { $0.hasPrefix("ble.seen") }
        XCTAssertEqual(seen.filter { $0.contains("carLike=0") }.count, BluetoothSurveyLog.maxListed)
        XCTAssertEqual(seen.filter { $0.contains("carLike=1") }.count, 2, "第 7、第 8 段各一笔")
        XCTAssertLessThan(seen.count, 200)
        XCTAssertEqual(story.last, "ble.scan state=finished devices=46 carLike=1 listed=0 known=40")
    }

    /// 记性什么时候清：一轮的头一段、而且离上一次清够两分钟了。App 切出去又切回来（又是头一段）不到两分钟的不清；
    /// 不是头一段的不清。
    func testTheRoundForgetsOnlyAtAFirstPartAndNotMoreOftenThanEveryTwoMinutes() {
        let round = BluetoothSurveyRound()
        part(1, of: round, at: 0, sees: strangers(1...1))
        part(1, of: round, at: 119, sees: strangers(1...1))
        part(5, of: round, at: 500, sees: strangers(1...1))
        XCTAssertEqual(story.filter { $0.hasPrefix("ble.seen") }.count, 1, "还记得：没再列")
        part(1, of: round, at: 501, sees: strangers(1...1))
        XCTAssertEqual(story.filter { $0.hasPrefix("ble.seen") }.count, 2, "新的一轮、够久了：清掉重新列")
        part(1, of: round, at: 501 + 120, sees: strangers(1...1))
        XCTAssertEqual(story.filter { $0.hasPrefix("ble.seen") }.count, 3)
    }

    // MARK: - 一轮没有段数上限：哪几段逐笔照记

    func testWhichPartsOfARoundAreNotedInFull() {
        XCTAssertEqual((1...45).filter(BluetoothSurveyRound.notesInFull(part:)), Array(1...8) + [20, 40])
    }

    /// 一轮走 300 段（15 秒一段是 75 分钟），旁人的设备每段都在、没有像车机的：`ble.scan` 只有头 8 段和之后每
    /// 20 段一段的开头、收尾，46 笔，离现场记录每个题目 200 笔的额度还远。（每段都记的话到第 100 段额度就用完了，
    /// 之后还在不在听从记录里看不出来。）
    func testALongRoundNotesOnlyTheFirstPartsAndThenEveryTwentieth() {
        let round = BluetoothSurveyRound()
        for number in 1...300 { part(number, of: round, at: Int64(number - 1) * 15, sees: strangers(1...3)) }
        let scans = story.filter { $0.hasPrefix("ble.scan") }
        let started = scans.filter { $0.contains("state=started") }
        XCTAssertEqual(
            started.map { $0.components(separatedBy: "part=").last },
            (Array(1...8) + Array(stride(from: 20, through: 300, by: 20))).map { "\($0)" })
        XCTAssertEqual(scans.count, 2 * started.count, "照记的段开头、收尾各一笔")
        XCTAssertEqual(scans.count, 46)
        XCTAssertLessThan(scans.count, 200)
        XCTAssertEqual(story.filter { $0.hasPrefix("ble.seen") }.count, 3, "旁人的设备一轮里只列头一次")
    }

    /// 不逐笔照记的那一段里**新**听到了像车机的（上一段里没有它）：从那一下起照记——补上开头那一笔（带段号）、
    /// 那一台、收尾。连着听到的同一台在这样的段里不再记；隔了一段又听到、换了一台、多出一台，都算新的。
    /// 记不记只是记录的事：每一段都照旧告诉叫的人「听到了」（首页那一组靠它）。
    func testAPartThatIsNotNotedInFullIsNotedWhenACarIsNewlyHeard() {
        let round = BluetoothSurveyRound()
        let car = BluetoothSighting(name: "EasyConn-0002", rssi: -50)
        let other = BluetoothSighting(name: "EasyConn-0777", rssi: -60)
        for number in 1...12 { part(number, of: round, at: Int64(number - 1) * 15, sees: strangers(1...2)) }
        let before = story.count
        round.begins(part: 13, now: dawn.adding(.seconds(180)))
        let segment = BluetoothSurveyLog(notes: notes, round: round)
        segment.began(seconds: 15, part: 13)
        XCTAssertNil(segment.saw(key: "stranger-1", BluetoothSighting(name: "某人的耳机", rssi: -70)))
        XCTAssertEqual(story.count, before, "还没听到像车机的：开头那一笔压着")
        XCTAssertEqual(segment.saw(key: "car", car)?.looksLikeCar, true)
        segment.finished()
        XCTAssertEqual(
            Array(story[before...]),
            [
                "ble.scan state=started seconds=15 part=13",
                "ble.seen n=2 carLike=1 name=EasyConn-0002 services=- connectable=- rssi=-50 mfgBytes=0",
                "ble.scan state=finished devices=2 carLike=1 listed=0 known=1",
            ])

        // 下一段还是它：不记，可照样说「听到了」。
        var quiet = story.count
        round.begins(part: 14, now: dawn.adding(.seconds(195)))
        let next = BluetoothSurveyLog(notes: notes, round: round)
        next.began(seconds: 15, part: 14)
        XCTAssertEqual(next.saw(key: "car", car)?.looksLikeCar, true, "连着听到的不记，可听到了照旧要告诉首页")
        next.finished()
        XCTAssertEqual(story.count, quiet, "连着听到的同一台：这一段一笔都不记")

        // 多出一台：只记新的那一台。
        part(15, of: round, at: 210, sees: [("car", car), ("other", other)])
        XCTAssertEqual(
            Array(story[quiet...]),
            [
                "ble.scan state=started seconds=15 part=15",
                "ble.seen n=2 carLike=1 name=EasyConn-0777 services=- connectable=- rssi=-60 mfgBytes=0",
                "ble.scan state=finished devices=2 carLike=2 listed=0 known=0",
            ])

        // 一整段没有像车机的，再下一段又听到：算新听到，照记。
        quiet = story.count
        part(16, of: round, at: 225, sees: strangers(1...2))
        XCTAssertEqual(story.count, quiet, "没有像车机的：这一段一笔都不记")
        part(17, of: round, at: 240, sees: [("car", car)])
        XCTAssertEqual(
            Array(story[quiet...]),
            [
                "ble.scan state=started seconds=15 part=17",
                "ble.seen n=1 carLike=1 name=EasyConn-0002 services=- connectable=- rssi=-50 mfgBytes=0",
                "ble.scan state=finished devices=1 carLike=1 listed=0 known=0",
            ])
    }

    /// 旁边停着一台一直在广播的车机，App 在前台摆 75 分钟（300 段）：它只在头 8 段和之后每 20 段一段里记，
    /// `ble.scan` 46 笔、`ble.seen` 23 笔，离每个题目 200 笔的额度还远——每段都记的话 25 分钟就用完，之后真出了事
    /// 记录里看不到。每一段照旧都告诉叫的人「听到了」。
    func testACarHeardInEveryPartOfALongRoundDoesNotUseUpTheRecord() {
        let round = BluetoothSurveyRound()
        let car = BluetoothSighting(name: "EasyConn-0002", rssi: -50)
        var told = 0
        for number in 1...300 {
            round.begins(part: number, now: dawn.adding(.seconds(Int64(number - 1) * 15)))
            let segment = BluetoothSurveyLog(notes: notes, round: round)
            segment.began(seconds: 15, part: number)
            if segment.saw(key: "car", car)?.looksLikeCar == true { told += 1 }
            XCTAssertNil(segment.saw(key: "car", car), "同一段里再来的包不重复说")
            segment.finished()
        }
        XCTAssertEqual(told, 300, "每一段都说了「听到了」")
        let scans = story.filter { $0.hasPrefix("ble.scan") }
        let seen = story.filter { $0.hasPrefix("ble.seen") }
        XCTAssertEqual(scans.count, 46)
        XCTAssertEqual(seen.count, 23)
        XCTAssertEqual(
            scans.filter { $0.contains("state=started") }.map { $0.components(separatedBy: "part=").last },
            (Array(1...8) + Array(stride(from: 20, through: 300, by: 20))).map { "\($0)" })
    }

    /// 不逐笔照记的那些段里新出现的旁人的设备：不列，也不算进这一轮「列过的」——下一个照记的段里还在就列。
    func testAStrangerFirstSeenInASparingPartIsListedInTheNextNotedOne() {
        let round = BluetoothSurveyRound()
        for number in 1...8 { part(number, of: round, at: Int64(number - 1) * 15, sees: strangers(1...1)) }
        for number in 9...19 { part(number, of: round, at: Int64(number - 1) * 15, sees: strangers(1...2)) }
        XCTAssertEqual(story.filter { $0.hasPrefix("ble.seen") }.count, 1)
        part(20, of: round, at: 285, sees: strangers(1...2))
        XCTAssertEqual(story.filter { $0.hasPrefix("ble.seen") }.count, 2)
        XCTAssertEqual(story.last, "ble.scan state=finished devices=2 carLike=0 listed=0 known=1")
    }

    /// 单独的一段（没给是哪一轮）照原样：每段自己最多列 `maxListed` 台，开头、收尾不多那两项。
    func testWithoutARoundEachScanListsItsOwnForty() {
        for _ in 1...2 {
            let alone = BluetoothSurveyLog(notes: notes)
            alone.began(seconds: 15)
            for (key, sighting) in strangers(1...45) { alone.saw(key: key, sighting) }
            alone.finished()
        }
        XCTAssertEqual(story.filter { $0.hasPrefix("ble.seen") }.count, 2 * BluetoothSurveyLog.maxListed)
        XCTAssertEqual(story.first, "ble.scan state=started seconds=15")
        XCTAssertEqual(story.last, "ble.scan state=finished devices=45 carLike=0 listed=0")
    }
}
