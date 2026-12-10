import BinaryPlist
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback

/// 随便一种不是协议层的错误：两种不带东西的，一种带着一段字的。
enum JournalSampleError: Error {
    case plain
    case other
    case carrying(String)
}

/// `ControlJournal`：控制连接的流水账进诊断之前要过的几道——对面发来的字怎么收拾、错误怎么称呼、
/// SETUP 的正文里哪些能记。「每条请求一笔」那一半要协议内核来喂，在场景用例里验（`CarPlayDiagnosticsScenarioTests`）。
final class ControlJournalTests: XCTestCase {
    private func texts(_ notes: RecordingNotes, _ topic: String) -> [String] {
        notes.notes(about: topic).map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    // MARK: 对面发来的字

    func testPathsKeepOnlyThePathItself() {
        XCTAssertEqual(ControlJournal.tracePath("/info"), "/info")
        XCTAssertEqual(ControlJournal.tracePath("/info?token=abc&x=1"), "/info", "查询串不要")
        XCTAssertEqual(ControlJournal.tracePath("*"), "*")
        XCTAssertEqual(ControlJournal.tracePath("rtsp://192.168.1.9/3412341"), "rtsp:", "主机和会话号不要")
        XCTAssertEqual(ControlJournal.tracePath("http://host.example/a/b?c"), "http:")
        XCTAssertEqual(ControlJournal.tracePath(""), "?")
        XCTAssertEqual(ControlJournal.tracePath("no-slash-no-colon"), "?")
        XCTAssertEqual(
            ControlJournal.tracePath("/" + String(repeating: "a", count: 100)).count, 48, "截到 48 个字符")
        XCTAssertEqual(ControlJournal.tracePath("/a b\u{1}é\u{7F}"), "/a?b???", "空格、控制字符、非 ASCII 都换掉")
        XCTAssertEqual(ControlJournal.tracePath("R\u{0}TSP://x/y"), "R?TSP:")
        XCTAssertEqual(
            ControlJournal.tracePath(String(repeating: "s", count: 40) + "://x"),
            String(repeating: "s", count: 15) + ":",
            "协议名也截短")
    }

    func testMethodsAreCutAndCleaned() {
        XCTAssertEqual(ControlJournal.printable("OPTIONS", limit: 16), "OPTIONS")
        XCTAssertEqual(ControlJournal.printable(String(repeating: "X", count: 40), limit: 16).count, 16)
        XCTAssertEqual(ControlJournal.printable("GE\nT 请求~!", limit: 16), "GE?T???~!")
        XCTAssertEqual(ControlJournal.printable("", limit: 16), "")
    }

    // MARK: 错误怎么称呼

    func testErrorsAreNamedByKindNeverByDescription() {
        XCTAssertEqual(ControlJournal.kind(of: ProtocolError.malformed("RTSP 请求行非法：SECRET")), "malformed")
        XCTAssertEqual(ControlJournal.kind(of: ProtocolError.limitExceeded("x")), "limitExceeded")
        XCTAssertEqual(ControlJournal.kind(of: ProtocolError.negotiationFailed("x")), "negotiationFailed")
        XCTAssertEqual(
            ControlJournal.kind(of: ProtocolError.authenticationFailed("x")), "authenticationFailed")
        XCTAssertEqual(ControlJournal.kind(of: ProtocolError.closed), "closed")
        XCTAssertEqual(ControlJournal.kind(of: ProtocolError.timedOut("x")), "timedOut")

        // 别的错误：错误域#错误码——域是类型名，码分得开是哪一种。带在错误里的东西（这里是一段字）不出现。
        let carrying = ControlJournal.kind(of: JournalSampleError.carrying("SECRET-IN-THE-ERROR"))
        let plain = ControlJournal.kind(of: JournalSampleError.plain)
        let other = ControlJournal.kind(of: JournalSampleError.other)
        XCTAssertFalse(carrying.contains("SECRET"), carrying)
        for kind in [carrying, plain, other] {
            XCTAssertTrue(kind.hasPrefix("CastLinkCoreTests.JournalSampleError#"), kind)
            XCTAssertNotNil(Int(kind.split(separator: "#").last ?? ""), kind)
        }
        XCTAssertEqual(Set([carrying, plain, other]).count, 3, "三种错误三个码")
        XCTAssertEqual(
            ControlJournal.kind(of: JournalSampleError.carrying("another")), carrying, "带的东西不同，称呼一样")
        XCTAssertEqual(
            ControlJournal.kind(
                of: NSError(domain: "NSPOSIXErrorDomain", code: 48, userInfo: ["x": "SECRET"])),
            "NSPOSIXErrorDomain#48")
        let longDomain = ControlJournal.kind(of: NSError(domain: String(repeating: "d", count: 200), code: 7))
        XCTAssertEqual(longDomain, String(repeating: "d", count: 60) + "#7", "域也截短")
    }

    /// 起监听那一笔里的 `bind=`：端点里的主机是 `0.0.0.0`（或 `::`）就是不限本机地址、所有网卡都听（`all`）；
    /// 别的都是只开在那一个地址上（`one`）——那时连到本机别的地址的连接由系统直接拒掉，诊断里看不到。
    func testTheListeningNoteSaysWhetherThePortsAreOpenOnEveryInterface() {
        XCTAssertEqual(CarPlayLoopbackSource.bindScope(of: TransportEndpoint("0.0.0.0:7000")), "all")
        XCTAssertEqual(CarPlayLoopbackSource.bindScope(of: TransportEndpoint("[::]:7000")), "all")
        XCTAssertEqual(CarPlayLoopbackSource.bindScope(of: TransportEndpoint(":::7000")), "all")
        XCTAssertEqual(CarPlayLoopbackSource.bindScope(of: TransportEndpoint("192.168.1.23:7000")), "one")
        XCTAssertEqual(CarPlayLoopbackSource.bindScope(of: TransportEndpoint("carplay-receiver:7000")), "one")
        XCTAssertEqual(CarPlayLoopbackSource.bindScope(of: TransportEndpoint("127.0.0.1:7000")), "one")
        XCTAssertEqual(CarPlayLoopbackSource.bindScope(of: TransportEndpoint("no-port")), "one")
    }

    /// 配的端口被占着时退到哪：同一个地址、端口交给系统分配。配的本来就是「系统分配」（0）、或者端点里没有
    /// 端口的，没有退路——那时照旧报端口被占。
    func testABusyPortFallsBackToASystemAssignedOneOnTheSameAddress() {
        XCTAssertEqual(
            CarPlayLoopbackSource.systemAssigned(TransportEndpoint("0.0.0.0:7000")),
            TransportEndpoint("0.0.0.0:0"))
        XCTAssertEqual(
            CarPlayLoopbackSource.systemAssigned(TransportEndpoint("carplay-receiver:7100")),
            TransportEndpoint("carplay-receiver:0"))
        XCTAssertEqual(
            CarPlayLoopbackSource.systemAssigned(TransportEndpoint("[::]:7200")), TransportEndpoint("[::]:0"))
        XCTAssertNil(CarPlayLoopbackSource.systemAssigned(TransportEndpoint("carplay-receiver:0")))
        XCTAssertNil(CarPlayLoopbackSource.systemAssigned(TransportEndpoint("no-port")))
        XCTAssertNil(CarPlayLoopbackSource.systemAssigned(TransportEndpoint("host:http")))
    }

    /// 那几句写死的话得真是协议层现在说的：那边改了说法、删了某一句，这里就成了认不出来的摆设。
    /// 对着两个源文件核——每一句都在其中一个文件里以写死的字面量出现。
    func testEveryFixedSayingIsStillSaidByTheProtocolLayer() throws {
        let here = URL(fileURLWithPath: #filePath)
        let root = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = try [
            "Sources/Protocols/CarPlayReceiverControl/CarPlayReceiverControl.swift",
            "Sources/Protocols/RTSPMessage/RTSPMessage.swift",
        ].map { try String(contentsOf: root.appendingPathComponent($0), encoding: .utf8) }
        for saying in ControlJournal.fixedSayings.sorted() {
            XCTAssertTrue(
                sources.contains { $0.contains("(\"\(saying)\")") }, "协议层已经不说这一句了：\(saying)")
        }
    }

    /// 错误带的那句话，只有协议层写死的那几句原样带上；别的（里面可能拼着对面发来的字）只留类别。
    func testOnlyTheFixedSayingsAreQuoted() {
        XCTAssertEqual(ControlJournal.fixedSayings.count, 10)
        for saying in ControlJournal.fixedSayings {
            XCTAssertEqual(
                ControlJournal.reason(for: ProtocolError.authenticationFailed(saying)),
                "authenticationFailed（\(saying)）")
            XCTAssertEqual(
                ControlJournal.reason(for: ProtocolError.malformed(saying)), "malformed（\(saying)）")
            XCTAssertEqual(
                ControlJournal.reason(for: ProtocolError.malformed(saying + "：SECRET")), "malformed",
                "多出一截就不是那一句了")
        }
        XCTAssertEqual(ControlJournal.reason(for: ProtocolError.malformed("RTSP 头部行非法：SECRET")), "malformed")
        XCTAssertEqual(ControlJournal.reason(for: ProtocolError.limitExceeded("控制缓冲")), "limitExceeded（控制缓冲）")
        XCTAssertEqual(
            ControlJournal.reason(for: ProtocolError.timedOut("验证前收到 SETUP")), "timedOut（验证前收到 SETUP）")
        XCTAssertEqual(
            ControlJournal.reason(for: ProtocolError.negotiationFailed("RTSP 正文")),
            "negotiationFailed（RTSP 正文）")
        XCTAssertEqual(ControlJournal.reason(for: ProtocolError.closed), "closed")
        XCTAssertFalse(ControlJournal.reason(for: JournalSampleError.carrying("SECRET")).contains("SECRET"))
    }

    /// 没有哪条请求被拒、协议内核却抛了错：是读不出来。
    func testAnErrorWithNoRefusedRequestIsUnreadable() {
        let journal = ControlJournal(notes: nil, connection: 3)
        XCTAssertEqual(journal.refusal(ProtocolError.malformed("RTSP 请求行非法：SECRET")), "unreadable: malformed")
        XCTAssertEqual(
            journal.refusal(ProtocolError.limitExceeded("RTSP 头部")), "unreadable: limitExceeded（RTSP 头部）")
        XCTAssertEqual(journal.requestCount, 0)
    }

    // MARK: 连接来去

    func testAcceptedAndEndedCarryTheConnectionNumber() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 7)
        journal.accepted()
        journal.ended(call: nil, why: "disconnected")
        journal.ended(call: 2, why: "superseded")
        XCTAssertEqual(
            texts(notes, "carplay.receiver.control"),
            [
                "event=accepted conn=7",
                "event=ended conn=7 call=- requests=0 feedback=0 notImplemented=0 why=disconnected",
                "event=ended conn=7 call=2 requests=0 feedback=0 notImplemented=0 why=superseded",
            ])
    }

    // MARK: SETUP 里能记的

    /// 第一段（不带流）：记它要口、它自己的对表口、对表方式（认得的才照抄）；别的键只算个数。
    func testTheFirstSetupSegmentNotesPortsOnly() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 1)
        journal.setup(
            asked: .dict([
                "timingPort": .integer(51234), "timingProtocol": .string("NTP"),
                "deviceID": .string("AA:BB:CC:DD:EE:FF"), "name": .string("某人的手机 SECRET"),
                "ekey": .data(Data("SECRET-KEY".utf8)), "eiv": .data(Data("SECRET-IV".utf8)),
                "sessionUUID": .string("SECRET-SESSION"),
            ]),
            answered: .dict([
                "eventPort": .integer(7200), "timingPort": .integer(6001),
                "enabledFeatures": .array([.string("hevc"), .string("viewAreas"), .integer(7)]),
            ]), call: 4)
        journal.setup(
            asked: .dict(["timingProtocol": .string("SECRET-PROTOCOL")]),
            answered: .dict([
                "eventPort": .integer(7200), "timingPort": .integer(0), "enabledFeatures": .array([]),
            ]), call: nil)
        XCTAssertEqual(
            texts(notes, "carplay.receiver.setup"),
            [
                "conn=1 call=4 keys=7 asks=ports peerTimingPort=51234 timingProtocol=NTP eventPort=7200 "
                    + "timingPort=6001 features=hevc,viewAreas",
                "conn=1 call=- keys=1 asks=ports timingProtocol=other eventPort=7200 timingPort=0 features=none",
            ])
    }

    /// 带流的那一段：每一路记类型、认得的用途名、是数的那几项参数；流号、密钥、别的键都不记。
    func testAStreamSetupNotesTypesPurposesAndNumbers() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 2)
        journal.setup(
            asked: .dict([
                "streams": .array([
                    .dict([
                        "type": .integer(110), "streamConnectionID": .integer(1_234_567_890_123),
                        "streamConnectionKey": .data(Data("SECRET-KEY".utf8)), "latencyMs": .integer(90),
                    ]),
                    .dict([
                        "type": .integer(100), "audioType": .string("telephony"), "audioFormat": .integer(8),
                        "sr": .integer(16000), "spf": .integer(320), "ct": .integer(2),
                        "audioLatencyMs": .integer(30), "shk": .data(Data("SECRET-KEY".utf8)),
                        "vocoderInfo": .dict(["name": .string("SECRET-VOCODER")]),
                        "sr2": .string("SECRET-NOT-A-NUMBER"),
                    ]),
                    .dict([
                        "type": .integer(102), "audioType": .string("SECRET-PURPOSE"),
                        "sr": .string("SECRET"),
                    ]),
                    .string("SECRET-NOT-A-STREAM"),
                    .dict(["audioType": .string("media")]),
                ])
            ]),
            answered: .dict([
                "streams": .array([
                    .dict(["type": .integer(110), "dataPort": .integer(7100)]),
                    .dict(["type": .integer(100), "dataPort": .integer(6002), "controlPort": .integer(6003)]),
                    .dict(["type": .integer(102), "dataPort": .integer(7300), "controlPort": .integer(0)]),
                    .dict(["dataPort": .integer(1)]),
                ])
            ]), call: 1)
        let noted = texts(notes, "carplay.receiver.setup")
        XCTAssertEqual(
            noted,
            [
                "conn=2 call=1 keys=1 asks=110,100,102,?,? stream110=keys=4 latencyMs=90 id=plain "
                    + "stream100=keys=10 audioType=telephony audioFormat=8 sr=16000 spf=320 ct=2 audioLatencyMs=30 "
                    + "input=0 dataPort=0 "
                    + "stream102=keys=3 audioType=other granted=110:7100,100:6002+6003,102:7300"
            ])
        XCTAssertFalse(noted[0].contains("SECRET"))
        XCTAssertFalse(noted[0].contains("1234567890123"), "流号是派生密钥的输入，不记")
    }

    /// 流号本身不记，只记它是怎么写上线的：最高位是 1 的那一半有两种写法（16 字节的正数 / 8 字节的负数），
    /// 真手机用哪一种要靠诊断里这一项看；回填用的就是收到的那一种。
    func testAStreamSetupNotesHowTheStreamNumberWasWrittenButNotTheNumber() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 1)
        journal.setup(
            asked: .dict([
                "streams": .array([
                    .dict(["type": .integer(110), "streamConnectionID": .unsigned(0xF123_4567_89AB_CDEF)]),
                    .dict([
                        "type": .integer(100),
                        "streamConnectionID": .integer(Int64(bitPattern: 0xE0FE_DCBA_9876_5432)),
                    ]),
                    .dict(["type": .integer(101), "streamConnectionID": .integer(0x1234_5678_9ABC_DEF0)]),
                    .dict(["type": .integer(102), "streamConnectionID": .string("SECRET-NOT-A-NUMBER")]),
                    .dict(["type": .integer(103)]),
                ])
            ]), answered: .dict(["streams": .array([])]), call: 1)
        let noted = texts(notes, "carplay.receiver.setup")
        XCTAssertEqual(
            noted,
            [
                "conn=1 call=1 keys=1 asks=110,100,101,102,103 stream110=keys=2 id=wide "
                    + "stream100=keys=2 id=negative input=0 dataPort=0 "
                    + "stream101=keys=2 id=plain stream102=keys=2 id=other "
                    + "stream103=keys=1 granted=none"
            ])
        for number in [
            "17375672038090919407", "f123456789abcdef", "F123456789ABCDEF", "-2234066890152476622",
            "16212677183557075022", "e0fedcba98765432", "1311768467463790320", "123456789abcdef0", "SECRET",
        ] {
            XCTAssertFalse(noted[0].contains(number), number)
        }
    }

    /// 流 100（通话 / Siri）记 `input` 与 `dataPort` 有无（0/1），绝不把端口号原文写进诊断。
    func testStream100NotesInputAndDataPortPresenceWithoutPortNumber() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 1)
        journal.setup(
            asked: .dict([
                "streams": .array([
                    .dict([
                        "type": .integer(100),
                        "audioType": .string("speechRecognition"),
                        "input": .bool(true),
                        "dataPort": .integer(54321),
                    ])
                ])
            ]),
            answered: .dict(["streams": .array([])]), call: 1)
        journal.setup(
            asked: .dict([
                "streams": .array([
                    .dict([
                        "type": .integer(100),
                        "audioType": .string("telephony"),
                        "input": .bool(false),
                        "dataPort": .integer(0),
                    ])
                ])
            ]),
            answered: .dict(["streams": .array([])]), call: 1)
        let noted = texts(notes, "carplay.receiver.setup")
        XCTAssertEqual(noted.count, 2)
        XCTAssertTrue(noted[0].contains("input=1 dataPort=1"), noted[0])
        XCTAssertFalse(noted[0].contains("54321"), "只记 dataPort 有无，不记端口号原文")
        XCTAssertTrue(noted[1].contains("input=0 dataPort=0"), noted[1])
    }

    func testOddSetupsAreStillNoted() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 1)
        // 正文不是一张表。
        journal.setup(asked: .string("SECRET"), answered: .dict([:]), call: 1)
        // 流的清单是空的；应答里一路也没给。
        journal.setup(
            asked: .dict(["streams": .array([])]), answered: .dict(["streams": .array([])]), call: 1)
        // 一口气要十路：只逐路记前八路，后面给总数。
        let ten = (0..<10).map { BinaryPlist.Value.dict(["type": .integer(Int64(100 + $0))]) }
        journal.setup(asked: .dict(["streams": .array(ten)]), answered: .string("SECRET"), call: 1)
        XCTAssertEqual(
            texts(notes, "carplay.receiver.setup"),
            [
                "conn=1 call=1 asks=notADictionary",
                "conn=1 call=1 keys=1 asks=none granted=none",
                "conn=1 call=1 keys=1 asks=100,101,102,103,104,105,106,107,…共10 "
                    + (0..<8).map {
                        $0 == 0
                            ? "stream100=keys=1 input=0 dataPort=0"
                            : "stream\(100 + $0)=keys=1"
                    }.joined(separator: " "),
            ])
    }

    /// 一条连接上 SETUP 最多记 32 次（手机反复锁屏解锁时每次都有，这个量够看了）。
    func testSetupNotesAreCapped() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 1)
        for _ in 0..<(ControlJournal.setups + 5) {
            journal.setup(asked: .dict([:]), answered: .dict([:]), call: 1)
        }
        XCTAssertEqual(notes.notes(about: "carplay.receiver.setup").count, ControlJournal.setups)
        XCTAssertEqual(ControlJournal.setups, 32)
        XCTAssertEqual(ControlJournal.detailed, 48)
        XCTAssertEqual(ControlJournal.extra, 48)
    }

    /// 没给记录的地方（运行环境里没有）：什么都不做，不崩。
    func testWithoutNotesNothingHappens() {
        let journal = ControlJournal(notes: nil, connection: 1)
        journal.accepted()
        journal.setup(asked: .dict([:]), answered: .dict([:]), call: 1)
        journal.ended(call: 1, why: "disconnected")
    }
}
