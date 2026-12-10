import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

/// 用蓝牙向车机问一遍建网的事：手机这头的内核（帧、分片、报文、读器）对着用例里的假车机走完整的一来一回。
/// 假车机照协议答，帧的拼法、读法是另写的一遍——它答的不是实车量到的。
final class EasyConnBluetoothProbeTests: XCTestCase {
    private typealias Link = EasyConnBluetooth

    private static let phoneID = "2F1C9A6E-0000-4000-8000-1234567890AB"

    /// 照平台那一层的跑法走一遍：一步一步写块，车机推回来的块交给读器；读器说「到这里为止」就不再往下发。
    private func play(
        _ steps: [Link.ProbeStep], against car: VirtualEasyConnBluetoothCar, maximumChunk: Int = 182
    ) -> [Link.ProbeFinding] {
        var reader = Link.ProbeReader()
        var findings: [Link.ProbeFinding] = []
        for step in steps {
            for chunk in step.chunks(maximumChunk: maximumChunk) {
                for pushed in car.written(chunk) { findings += reader.receive(pushed) }
            }
            if findings.contains(where: \.stops) { break }
        }
        return findings
    }

    private func names(_ finding: Link.ProbeFinding?) -> [String] {
        (finding?.fields ?? []).map { "\($0.name):\($0.bytes)" }
    }

    // MARK: - 只问能力

    /// 默认的探测只有一步：报身份（`0x30`），之前等 1 秒；建网请求不发。车机回它的编号和能力，记录里只有
    /// 字段名和长度。
    func testTheDefaultProbeOnlyAsksWhatTheCarCanDo() throws {
        let steps = Link.probe(phoneType: 0, phoneID: Self.phoneID)
        XCTAssertEqual(steps.map(\.name), ["0x30"])
        XCTAssertEqual(steps.map(\.waitBefore), [.seconds(1)])

        let car = VirtualEasyConnBluetoothCar()
        let findings = play(steps, against: car)
        XCTAssertEqual(car.received.map(\.command), [0x30], "车机只收到报身份的那一帧")
        XCTAssertEqual(
            String(decoding: try XCTUnwrap(car.received.first).payload, as: UTF8.self),
            #"{"phoneID":"2F1C9A6E-0000-4000-8000-1234567890AB","phoneType":0}"#)
        XCTAssertEqual(car.discarded, 0)

        XCTAssertEqual(findings.count, 1)
        let finding = try XCTUnwrap(findings.first)
        XCTAssertEqual(finding.command, "0x30")
        XCTAssertEqual(finding.status, "supportFunction=3")
        XCTAssertEqual(names(finding), ["blesdk:1", "pwd:4", "supportFunction:1", "uuid:12"])
        XCTAssertNil(finding.networkName)
        XCTAssertFalse(finding.malformed)
        XCTAssertFalse(finding.stops, "车机说了支持建网：要是还有下一步，可以接着发")
    }

    /// 身份那一条写出去是 20 字节一块，哪怕一次能写 182 字节；能写得更少就按少的来。车机那头按简单的块首重置
    /// 做法收，都收得齐。
    func testTheCarReceivesTheFrameWhateverTheChunkSize() {
        for maximumChunk in [182, 20, 12, 5, 1] {
            let car = VirtualEasyConnBluetoothCar()
            let steps = Link.probe(phoneType: 0, phoneID: Self.phoneID, requestsBuildNet: true)
            XCTAssertTrue(
                steps.flatMap { $0.chunks(maximumChunk: maximumChunk) }.allSatisfy {
                    $0.count <= min(maximumChunk, 20)
                })
            _ = play(steps, against: car, maximumChunk: maximumChunk)
            XCTAssertEqual(car.received.map(\.command), [0x30, 0x50], "每块最多 \(maximumChunk) 字节")
            XCTAssertEqual(car.received.last?.payload, Data(), "建网请求的内容是空的")
            XCTAssertEqual(car.discarded, 0)
        }
    }

    // MARK: - 问能力，再请建网

    /// 明说了要发建网请求才有第二步。车机回「要手机连它」并带着它的热点：记录里有状态和热点的名称，密码
    /// 只有长度，哪里都不出现。
    func testAskingToBuildTheNetworkReportsTheStatusAndTheHotspotNameButNeverThePassword() throws {
        let steps = Link.probe(phoneType: 0, phoneID: Self.phoneID, requestsBuildNet: true)
        XCTAssertEqual(steps.map(\.name), ["0x30", "0x50"])
        XCTAssertEqual(steps.map(\.waitBefore), [.seconds(1), .milliseconds(0)])

        let findings = play(steps, against: VirtualEasyConnBluetoothCar())
        XCTAssertEqual(findings.map(\.command), ["0x30", "0x50"])
        let reply = try XCTUnwrap(findings.last)
        XCTAssertEqual(reply.status, "needsPhoneToJoin")
        XCTAssertEqual(reply.networkName, "CarAP-1234")
        XCTAssertEqual(
            names(reply),
            [
                "carNetDeviceInfo.auth:4", "carNetDeviceInfo.mac:17", "carNetDeviceInfo.mode:1",
                "carNetDeviceInfo.name:6", "carNetDeviceInfo.pwd:12", "carNetDeviceInfo.ssid:10", "status:1",
            ])
        XCTAssertTrue(reply.stops)
        XCTAssertFalse(String(reflecting: findings).contains("car-secret-1"), "发现里不带密码")
    }

    /// 车机怎么写这条回答都读得出同一个结果：数字写成字符串、热点那一段写成字符串、多带几项没见过的字段、
    /// 推回来的块切得多碎。
    func testTheSameAnswerIsReadHoweverTheCarWritesIt() {
        var plain: [Link.ProbeFinding]?
        for variant in 0..<16 {
            var behavior = VirtualEasyConnBluetoothCar.Behavior()
            behavior.numbersAsStrings = variant & 1 != 0
            behavior.networkAsString = variant & 2 != 0
            behavior.notifyChunk = [20, 1, 7, 200][variant >> 2]
            let findings = play(
                Link.probe(phoneType: 0, phoneID: Self.phoneID, requestsBuildNet: true),
                against: VirtualEasyConnBluetoothCar(behavior))
            XCTAssertEqual(
                findings.map(\.status), ["supportFunction=3", "needsPhoneToJoin"], "第 \(variant) 种")
            XCTAssertEqual(findings.last?.networkName, "CarAP-1234", "第 \(variant) 种")
            // 字段表：热点那一段写成字符串时它是一个字段（长度是那段文字的），别的写法都一样。
            if variant & 3 == 0 {
                if let plain { XCTAssertEqual(findings, plain, "只是块切得不一样") } else { plain = findings }
            }
        }

        var extra = VirtualEasyConnBluetoothCar.Behavior()
        extra.extraFields = true
        let findings = play(
            Link.probe(phoneType: 0, phoneID: Self.phoneID, requestsBuildNet: true),
            against: VirtualEasyConnBluetoothCar(extra))
        XCTAssertEqual(findings.map(\.status), ["supportFunction=3", "needsPhoneToJoin"])
        XCTAssertTrue(names(findings.first).contains("futureField.nested:0"))
        XCTAssertFalse(findings.contains(where: \.malformed))
    }

    /// 建网请求的各种回答：五种认得的状态、一种没见过的数。
    func testEveryStatusTheCarMayAnswerWith() {
        let expected: [(Int, String)] = [
            (0, "succeeded"), (1, "needsPhoneToJoin"), (2, "usesPhoneAccessPoint"), (-1, "authPending"),
            (-2, "authFailed"), (9, "9"),
        ]
        for (status, name) in expected {
            var behavior = VirtualEasyConnBluetoothCar.Behavior()
            behavior.statuses = [status]
            let findings = play(
                Link.probe(phoneType: 0, phoneID: Self.phoneID, requestsBuildNet: true),
                against: VirtualEasyConnBluetoothCar(behavior))
            XCTAssertEqual(findings.last?.status, name)
            XCTAssertEqual(findings.last?.networkName, status == 1 ? "CarAP-1234" : nil)
            // 「在办」（−1）不是结果：不叫停，要再问一遍。别的都是结果。
            XCTAssertEqual(findings.last?.asksAgain, status == -1)
            XCTAssertEqual(findings.last?.stops, status != -1)
        }
    }

    /// 写死的两帧（线上的字节，20 字节一块到）：只有 `b364` 的那种车机对「请建网」的两种回答，过
    /// 变换读出来——头一帧是「在办」，要再问；第二帧带热点的名称，密码只有长度。
    func testTheDocumentedRepliesOffTheWireAreReadThroughTheTransform() {
        func bytes(_ hex: String) -> Data {
            Data(hex.split(separator: " ").map { UInt8($0, radix: 16)! })
        }
        func chunks(_ frame: Data) -> [Data] {
            stride(from: 0, to: frame.count, by: 20).map { frame.subdata(in: $0..<min($0 + 20, frame.count)) }
        }
        var reader = Link.ProbeReader(coding: .transformed)
        let pending = bytes("24 50 18 75 4b 70 64 4a 59 30 34 4a 65 67 47 55 56 34 33 3d 45 57 57 22 0a")
        let first = chunks(pending).flatMap { reader.receive($0) }
        XCTAssertEqual(first.map(\.command), ["0x50"])
        XCTAssertEqual(first.map(\.status), ["authPending"])
        XCTAssertEqual(first.map(\.asksAgain), [true])
        XCTAssertEqual(first.map(\.stops), [false])
        XCTAssertEqual(first.map(\.malformed), [false])
        // 第二帧：头 3 个字节、内容、校验和帧尾拼起来。
        let body = "uKpdJY04JegGU6JFa=Do0J+nJBanJ=nim4n8m=TGUuFG0UDcmGAsaJDo0VvLDGAFauLemGAsa6Jk5lwvZ6fOauvx"
        let network = bytes("24 50 5c") + Data(body.utf8) + bytes("71 0a")
        XCTAssertEqual(network.count, 93)
        let second = chunks(network).flatMap { reader.receive($0) }
        XCTAssertEqual(second.map(\.status), ["needsPhoneToJoin"])
        XCTAssertEqual(second.map(\.networkName), ["Car-AP"])
        XCTAssertEqual(second.map(\.asksAgain), [false])
        XCTAssertEqual(second.map(\.stops), [true])
        XCTAssertTrue(names(second.first).contains("carNetDeviceInfo.pwd:8"), "密码只有长度：\(names(second.first))")
    }

    /// 各步等多久：报身份之前等 1 秒、等回答 6 秒；「请建网」没有单独的时限，跟着组网阶段的
    /// 30 秒走（那 30 秒从蓝牙连上算，由跑法管）。
    func testTheStepsCarryTheOfficialWaits() {
        let steps = Link.probe(phoneType: 1, phoneID: Self.phoneID, requestsBuildNet: true)
        XCTAssertEqual(steps.map(\.name), ["0x30", "0x50"])
        XCTAssertEqual(steps.map(\.waitBefore), [.seconds(1), .milliseconds(0)])
        XCTAssertEqual(steps.map(\.replyWithin), [.seconds(6), .seconds(30)])
        XCTAssertEqual(Link.groupingWithin, .seconds(30))
        XCTAssertEqual(Link.capabilityReplyWithin, .seconds(6))
    }

    // MARK: - 到这里为止

    /// 车机没说它支持建网（能力位里没有那一位，或者压根没有这一项）：读器说到这里为止，建网请求不发。
    func testTheBuildNetRequestIsNotSentToACarThatDidNotSayItSupportsIt() {
        for supportFunction in [1, 0, nil] as [Int?] {
            var behavior = VirtualEasyConnBluetoothCar.Behavior()
            behavior.supportFunction = supportFunction
            let car = VirtualEasyConnBluetoothCar(behavior)
            let findings = play(
                Link.probe(phoneType: 0, phoneID: Self.phoneID, requestsBuildNet: true), against: car)
            XCTAssertEqual(car.received.map(\.command), [0x30], "能力位 \(String(describing: supportFunction))")
            XCTAssertEqual(findings.map(\.stops), [true])
            XCTAssertEqual(findings.first?.status, supportFunction.map { "supportFunction=\($0)" })
        }
    }

    /// 车机回的东西读不成帧（校验不对）：记成读不懂，到这里为止，后面的不发。
    func testAnAnswerThatDoesNotCheckOutStopsTheProbe() {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.corruptsChecksum = true
        let car = VirtualEasyConnBluetoothCar(behavior)
        let findings = play(
            Link.probe(phoneType: 0, phoneID: Self.phoneID, requestsBuildNet: true), against: car)
        XCTAssertEqual(car.received.map(\.command), [0x30])
        XCTAssertEqual(findings.map(\.command), ["-"])
        XCTAssertEqual(findings.map(\.malformed), [true])
        XCTAssertEqual(findings.map(\.stops), [true])
    }

    /// 车机回的帧是好的，内容却不是 JSON 对象：同样记成读不懂、到这里为止。
    func testAnAnswerThatIsNotJSONStopsTheProbe() throws {
        let car = VirtualEasyConnBluetoothCar()
        var reader = Link.ProbeReader()
        let garbage = try XCTUnwrap(Link.encode(Link.Frame(command: 0x30, payload: Data("hello".utf8))))
        let findings = car.pushRaw(garbage).flatMap { reader.receive($0) }
        XCTAssertEqual(findings.map(\.command), ["0x30"])
        XCTAssertEqual(findings.map(\.malformed), [true])
        XCTAssertEqual(findings.map(\.stops), [true])
    }

    /// 车机一声不出：没有发现，也不崩；平台那一层自己到点收场。
    func testASilentCarYieldsNoFindings() {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = []
        let car = VirtualEasyConnBluetoothCar(behavior)
        let findings = play(
            Link.probe(phoneType: 0, phoneID: Self.phoneID, requestsBuildNet: true), against: car)
        XCTAssertEqual(findings.map(\.command), ["0x30"], "建网请求没有回答")
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50])
    }

    /// 标识长到一帧放不下：没有步骤可走（不发半截的东西）。
    func testAnIdentifierThatDoesNotFitMeansNoProbe() {
        XCTAssertEqual(Link.probe(phoneType: 0, phoneID: String(repeating: "x", count: 300)), [])
    }

    // MARK: - 车机要用手机的热点时

    /// 车机回「用手机的热点」之后，手机把热点交给它（`0x52`），车机连上后推来自己的地址（`0x53`），手机据此
    /// 知道去哪个地址找它。
    ///
    /// 热点的密码里有 `$`、照 20 字节一块切正好落在块首：若车机按简单做法收（一块以 `$` 开头就把
    /// 攒着的扔掉），我们的切法让上一块少一个字节。不这样切，车机收不到这一帧。
    func testHandingOverThePhoneHotspotBringsBackTheCarsAddress() throws {
        let point = Link.PhoneAccessPoint(
            ssid: "x", password: "0123456789abcdef$xyz", auth: "WPA2", mac: nil, ip: "172.20.10.1")
        let frame = try XCTUnwrap(Link.phoneAccessPoint(point))
        let wire = try XCTUnwrap(Link.encode(frame))
        XCTAssertEqual(wire[60], 0x24, "前提：`$` 落在第四块的块首")

        // 死板地 20 字节一块：车机把前三块扔了，这一帧收不到。
        let naive = VirtualEasyConnBluetoothCar()
        for start in stride(from: 0, to: wire.count, by: 20) {
            XCTAssertEqual(naive.written(wire.subdata(in: start..<min(start + 20, wire.count))), [])
        }
        XCTAssertEqual(naive.received.count, 0, "前提：块首的 `$` 会让这台车机把这一帧扔掉")

        let car = VirtualEasyConnBluetoothCar()
        var reassembler = Link.Reassembler()
        var events: [Link.Reassembler.Event] = []
        for chunk in Link.chunks(of: wire, maximumChunk: 20) {
            for pushed in car.written(chunk) { events += reassembler.receive(pushed) }
        }
        XCTAssertEqual(car.discarded, 0)
        XCTAssertEqual(car.received.map(\.command), [0x52])
        XCTAssertEqual(car.received.first?.payload, frame.payload, "车机收到的和手机发的一个字节不差")

        guard case .frame(let pushed)? = events.first, events.count == 1 else {
            return XCTFail("车机该推来一帧地址：\(events)")
        }
        guard case .carAddresses(let addresses) = Link.read(pushed).content else { return XCTFail("不是 0x53") }
        XCTAssertEqual(addresses.map(\.inviteEndpoint), ["192.168.43.1:10930"])
    }
}
