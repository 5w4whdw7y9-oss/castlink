import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 一条假的蓝牙通道：记下写过的每一块、被断开了几次；写完的应答可以自动给，也可以由用例一块一块给。
private final class FakeLink: BluetoothCarLink, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var waiting: [@Sendable (Bool) -> Void] = []
    private var closed = 0
    private var kept = 0
    private var automatic = true

    var written: [Data] { lock.withLock { chunks } }
    var closes: Int { lock.withLock { closed } }
    /// 被告知「这条连接留着」几次（`BluetoothCarLink.keep()`）。
    var keeps: Int { lock.withLock { kept } }

    func keep() { lock.withLock { kept += 1 } }

    /// 之后写的块不自动应答，等用例叫 `answer`。
    func holdWrites() {
        lock.withLock { automatic = false }
    }

    func write(_ chunk: Data, done: @escaping @Sendable (Bool) -> Void) {
        let answerNow: Bool = lock.withLock {
            chunks.append(chunk)
            if !automatic { waiting.append(done) }
            return automatic
        }
        if answerNow { done(true) }
    }

    /// 最早那一块还没应答的写：现在应答。
    func answer(_ ok: Bool = true) {
        let done: (@Sendable (Bool) -> Void)? = lock.withLock {
            waiting.isEmpty ? nil : waiting.removeFirst()
        }
        done?(ok)
    }

    func close() {
        lock.withLock { closed += 1 }
    }
}

/// 假的读法：车机推来的字节凑成一行（换行结尾）算一条回答，行的内容就是命令号；点了名的行换成给定的回答。
private final class LineReader: BluetoothProbeReader {
    private var buffer = Data()
    private let named: [String: BluetoothProbeReply]

    init(named: [String: BluetoothProbeReply]) {
        self.named = named
    }

    func received(_ chunk: Data) -> [BluetoothProbeReply] {
        buffer.append(chunk)
        var replies: [BluetoothProbeReply] = []
        while let end = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...end)
            replies.append(named[line] ?? BluetoothProbeReply(command: line))
        }
        return replies
    }
}

/// `BluetoothProbeRun`：照脚本对着车机问一遍，什么时候写、什么时候等、什么时候收场，记什么、不记什么。
final class BluetoothProbeRunTests: XCTestCase {
    private let notes = RecordingNotes()
    private let clock = VirtualClock()
    private let link = FakeLink()
    private let outcomes = Outcomes()

    private final class Outcomes: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [BluetoothProbeRun.Outcome] = []
        var list: [BluetoothProbeRun.Outcome] { lock.withLock { all } }
        func add(_ outcome: BluetoothProbeRun.Outcome) { lock.withLock { all.append(outcome) } }
    }

    private static func slices(_ text: String) -> @Sendable (Int) -> [Data] {
        { size in
            let bytes = Array(text.utf8)
            return stride(from: 0, to: bytes.count, by: size).map {
                Data(bytes[$0..<min($0 + size, bytes.count)])
            }
        }
    }

    private func script(
        named: [String: BluetoothProbeReply] = [:],
        firstAnsweredBy: (@Sendable (BluetoothProbeReply) -> Bool)? = nil,
        firstWaits: TimeSpan = .milliseconds(0)
    ) -> BluetoothProbeScript {
        BluetoothProbeScript(
            steps: [
                .init(
                    name: "0x30", waitsBefore: firstWaits, chunks: Self.slices("ask-who-are-you"),
                    answeredBy: firstAnsweredBy),
                .init(name: "0x50", chunks: Self.slices("ask-network")),
            ],
            makeReader: { LineReader(named: named) })
    }

    private func makeRun(
        _ script: BluetoothProbeScript, limits: BluetoothProbeRun.Limits = .init()
    ) -> BluetoothProbeRun {
        let probe = BluetoothProbeRun(script: script, notes: notes, clock: clock, limits: limits) {
            [outcomes] in outcomes.add($0)
        }
        probe.attach(link)
        return probe
    }

    private var story: [String] {
        notes.notes(about: BluetoothProbeRun.topic).map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    private var writtenText: [String] { link.written.map { String(decoding: $0, as: UTF8.self) } }

    func testEachStepIsWrittenInChunksAndTheNextWaitsForAnAnswer() {
        let probe = makeRun(script())
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 6))
        XCTAssertEqual(writtenText, ["ask-wh", "o-are-", "you"], "第一步切成三块依次写；回答没来，第二步不写")
        probe.handle(.received(Data("0x31\n".utf8)))
        XCTAssertEqual(writtenText.suffix(2), ["ask-ne", "twork"])
        XCTAssertTrue(outcomes.list.isEmpty)
        probe.handle(.received(Data("0x51\n".utf8)))
        XCTAssertEqual(
            outcomes.list, [.init(ending: .done, attempted: true, wrote: true, steps: 2, replies: 2)])
        XCTAssertEqual(link.closes, 1, "问完自己断开")
        XCTAssertEqual(
            story,
            [
                "state=connecting", "state=opened maximumChunk=6", "step=0x30 state=sent chunks=3 bytes=15",
                "step=0x30 state=reply command=0x31 status=- fields=-",
                "step=0x50 state=sent chunks=2 bytes=11",
                "step=0x50 state=reply command=0x51 status=- fields=-",
                "state=finished why=done steps=2 replies=2 receivedBytes=10 wrote=1",
            ])
        XCTAssertEqual(clock.pendingCount, 0, "收场之后不留闹钟")
    }

    func testAnAnswerSplitAcrossPiecesCountsOnceItIsWhole() {
        let probe = makeRun(script())
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("0x".utf8)))
        XCTAssertEqual(writtenText, ["ask-who-are-you"], "回答只到了一半，不往下走")
        probe.handle(.received(Data("31\n".utf8)))
        XCTAssertEqual(writtenText.last, "ask-network")
    }

    func testTheNextChunkWaitsUntilThePreviousOneWasTaken() {
        link.holdWrites()
        let probe = makeRun(script())
        probe.handle(.opened(maximumChunk: 6))
        XCTAssertEqual(writtenText, ["ask-wh"])
        link.answer()
        XCTAssertEqual(writtenText, ["ask-wh", "o-are-"])
        // 回答在还没写完的时候就到了：写完再往下走，不抢在前面。
        probe.handle(.received(Data("0x31\n".utf8)))
        XCTAssertEqual(writtenText, ["ask-wh", "o-are-"])
        link.answer()
        XCTAssertEqual(writtenText, ["ask-wh", "o-are-", "you"])
        link.answer()
        XCTAssertEqual(writtenText.last, "ask-ne", "三块都交出去了，回答早到了，直接走下一步")
    }

    func testWithoutAnAnswerInTimeTheRestIsNotAsked() {
        let probe = makeRun(script())
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 20))
        clock.advance(by: .milliseconds(4_999))
        XCTAssertTrue(outcomes.list.isEmpty)
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(
            outcomes.list, [.init(ending: .noReply, attempted: true, wrote: true, steps: 0, replies: 0)])
        XCTAssertEqual(writtenText, ["ask-who-are-you"], "第一步没人答，第二步不问")
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(story.last, "state=finished why=noReply steps=0 replies=0 receivedBytes=0 wrote=1")
    }

    func testAReplyThatDoesNotAnswerTheStepIsNotedButDoesNotMoveOn() {
        let probe = makeRun(script(firstAnsweredBy: { $0.command == "0x31" }))
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("0x7f\n".utf8)))
        XCTAssertEqual(writtenText, ["ask-who-are-you"])
        XCTAssertEqual(story.last, "step=0x30 state=reply command=0x7f status=- fields=-")
        probe.handle(.received(Data("0x31\n".utf8)))
        XCTAssertEqual(writtenText.last, "ask-network")
    }

    /// 订上通知之后可先等待指定时长再发第一句：脚本说等多久就等多久，等的时候到的回答不算答了这一步。
    func testAStepCanWaitBeforeItIsWritten() {
        let probe = makeRun(script(firstWaits: .seconds(1)))
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 20))
        XCTAssertTrue(link.written.isEmpty)
        probe.handle(.received(Data("0x31\n".utf8)))
        clock.advance(by: .milliseconds(999))
        XCTAssertTrue(link.written.isEmpty, "还没到点")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(writtenText, ["ask-who-are-you"], "等的时候到的那一条不算回答：写完第一步照样等")
        XCTAssertEqual(
            story.suffix(2),
            ["step=- state=reply command=0x31 status=- fields=-", "step=0x30 state=sent chunks=1 bytes=15"])
        probe.handle(.received(Data("0x31\n".utf8)))
        XCTAssertEqual(writtenText.last, "ask-network")
        XCTAssertTrue(outcomes.list.isEmpty)
    }

    func testBeingStoppedWhileWaitingWritesNothing() {
        let probe = makeRun(script(firstWaits: .seconds(1)))
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 20))
        probe.stop()
        XCTAssertEqual(clock.pendingCount, 0, "叫停的那一下就把等着的闹钟撤了，不是等它自己到点")
        clock.advance(by: .seconds(2))
        XCTAssertTrue(link.written.isEmpty)
        XCTAssertEqual(
            outcomes.list, [.init(ending: .stopped, attempted: true, wrote: false, steps: 0, replies: 0)])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 回答说后面的不用问了（比如车机说它不支持建网）：剩下的步骤不发，直接断开。
    func testAReplyCanSayTheRestNeedNotBeAsked() {
        let no = BluetoothProbeReply(command: "0x30", status: "noBuildNet", stops: true)
        let probe = makeRun(script(named: ["no": no]))
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("no\n".utf8)))
        XCTAssertEqual(writtenText, ["ask-who-are-you"], "第二步没发")
        XCTAssertEqual(
            outcomes.list, [.init(ending: .declined, attempted: true, wrote: true, steps: 0, replies: 1)])
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(
            story.suffix(2),
            [
                "step=0x30 state=reply command=0x30 status=noBuildNet fields=- stops=1",
                "state=finished why=declined steps=0 replies=1 receivedBytes=3 wrote=1",
            ])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 叫停的那一条答的正好是最后一步：这是问完了，不是被叫停。
    func testAStoppingAnswerToTheLastStepIsSimplyTheEnd() {
        let last = BluetoothProbeReply(
            command: "0x50", status: "succeeded", networkName: "Car-AP", stops: true)
        let probe = makeRun(script(named: ["net": last]))
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("0x31\n".utf8)))
        probe.handle(.received(Data("net\n".utf8)))
        XCTAssertEqual(
            outcomes.list, [.init(ending: .done, attempted: true, wrote: true, steps: 2, replies: 2)])
        XCTAssertEqual(story.last, "state=finished why=done steps=2 replies=2 receivedBytes=9 wrote=1")
    }

    /// 读不懂的回答不当场收场（后面可能就跟着读得懂的）；到点还没等到算数的回答，收场说的是「读不懂」，
    /// 和「没人答」「车机说不用往下问了」分开。
    func testAnUnreadableAnswerIsNotTheEndUntilTheWaitRunsOut() {
        let garbled = BluetoothProbeReply(command: "-", malformed: true, stops: true)
        let probe = makeRun(script(named: ["??": garbled]))
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("??\n".utf8)))
        XCTAssertTrue(outcomes.list.isEmpty, "读不懂的那一条到了，不当场收场")
        XCTAssertEqual(story.last, "step=0x30 state=reply command=- status=- fields=- malformed=1 stops=1")
        clock.advance(by: .seconds(5))
        XCTAssertEqual(outcomes.list.map(\.ending), [.unreadable])
        XCTAssertEqual(writtenText, ["ask-who-are-you"])
        XCTAssertEqual(link.closes, 1)
    }

    /// 读不懂的后面跟着读得懂的（同一批里，或者稍后）：认读得懂的那一条。
    func testAReadableAnswerAfterGarbageStillCounts() {
        let garbled = BluetoothProbeReply(command: "-", malformed: true, stops: true)
        let together = makeRun(script(named: ["??": garbled]))
        together.handle(.opened(maximumChunk: 20))
        together.handle(.received(Data("??\n0x31\n".utf8)))
        XCTAssertEqual(writtenText.last, "ask-network", "同一批里：前面是杂字节，后面是回答——往下走")

        let later = makeRun(script(named: ["??": garbled]))
        later.handle(.opened(maximumChunk: 20))
        later.handle(.received(Data("??\n".utf8)))
        clock.advance(by: .seconds(2))
        later.handle(.received(Data("0x31\n".utf8)))
        XCTAssertEqual(writtenText.suffix(2), ["ask-who-are-you", "ask-network"], "稍后才到的也认")
        XCTAssertTrue(outcomes.list.isEmpty)
    }

    /// 还没开始写的那一会儿（订上通知之后等的那一秒）里到的字节——车机特征上残留的半帧、它自己推来的——
    /// 只记不理：不叫停，这一次探测照样往下走（原来会一个字节没写就收场，
    /// 把只有一次的预约用掉）。
    func testWhateverArrivesBeforeAnythingWasWrittenIsOnlyNoted() {
        let garbled = BluetoothProbeReply(command: "-", malformed: true, stops: true)
        let refusal = BluetoothProbeReply(command: "0x30", status: "no", stops: true)
        let probe = makeRun(script(named: ["??": garbled, "no": refusal], firstWaits: .seconds(1)))
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("??\n".utf8)))
        probe.handle(.received(Data("no\n".utf8)))
        XCTAssertTrue(outcomes.list.isEmpty, "等的时候到的，读不懂的、叫停的，都不收场")
        XCTAssertTrue(link.written.isEmpty)
        XCTAssertEqual(
            story.suffix(2),
            [
                "step=- state=reply command=- status=- fields=- malformed=1 stops=1",
                "step=- state=reply command=0x30 status=no fields=- stops=1",
            ])
        clock.advance(by: .seconds(1))
        XCTAssertEqual(writtenText, ["ask-who-are-you"], "到点照样问")
        probe.handle(.received(Data("0x31\n".utf8)))
        XCTAssertEqual(writtenText.last, "ask-network")
        // 写出去之后等不到回答、期间没来过读不懂的：是「没人答」，之前那一条读不懂的不算在这一步头上。
        clock.advance(by: .seconds(5))
        XCTAssertEqual(outcomes.list.map(\.ending), [.noReply])
    }

    func testTheWholeThingHasADeadline() {
        let probe = makeRun(script(), limits: .init(replySeconds: 15, totalSeconds: 20))
        probe.handle(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(10))
        probe.handle(.received(Data("0x31\n".utf8)))
        clock.advance(by: .milliseconds(9_999))
        XCTAssertTrue(outcomes.list.isEmpty)
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(outcomes.list.map(\.ending), [.timedOut])
        XCTAssertEqual(outcomes.list.first?.steps, 1)
        XCTAssertEqual(link.closes, 1)
    }

    func testTooMuchComingBackEndsIt() {
        let probe = makeRun(script(), limits: .init(receivedBytes: 8))
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data(repeating: 0x41, count: 8)))
        XCTAssertTrue(outcomes.list.isEmpty)
        probe.handle(.received(Data([0x41])))
        XCTAssertEqual(outcomes.list.map(\.ending), [.tooMuch])
        XCTAssertEqual(link.closes, 1)
    }

    func testAWriteThatFailsEndsIt() {
        link.holdWrites()
        let probe = makeRun(script())
        probe.handle(.opened(maximumChunk: 6))
        link.answer(false)
        XCTAssertEqual(outcomes.list.map(\.ending), [.writeFailed])
        XCTAssertEqual(writtenText, ["ask-wh"])
        XCTAssertEqual(link.closes, 1)
    }

    func testChunksThatDoNotFitAreRefusedBeforeAnythingIsWritten() {
        let tooBig = BluetoothProbeScript(
            steps: [.init(name: "0x30", chunks: { _ in [Data(repeating: 1, count: 21)] })],
            makeReader: { LineReader(named: [:]) })
        let first = makeRun(tooBig)
        first.handle(.opened(maximumChunk: 20))
        XCTAssertEqual(
            outcomes.list, [.init(ending: .badScript, attempted: true, wrote: false, steps: 0, replies: 0)])
        XCTAssertTrue(link.written.isEmpty)

        for chunks in [[], [Data()], Array(repeating: Data([1]), count: 65)] as [[Data]] {
            let odd = BluetoothProbeScript(
                steps: [.init(name: "0x30", chunks: { _ in chunks })], makeReader: { LineReader(named: [:]) })
            let next = makeRun(odd)
            next.handle(.opened(maximumChunk: 20))
        }
        XCTAssertEqual(outcomes.list.map(\.ending), [.badScript, .badScript, .badScript, .badScript])
        XCTAssertTrue(link.written.isEmpty)
    }

    func testBeingStoppedBeforeAnythingWasWrittenSaysSo() {
        let probe = makeRun(script())
        probe.handle(.connecting)
        probe.stop()
        XCTAssertEqual(
            outcomes.list, [.init(ending: .stopped, attempted: true, wrote: false, steps: 0, replies: 0)])
        XCTAssertEqual(link.closes, 1)
        // 收场之后来的都不理：不写、不再收场、不再断开。
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("0x31\n".utf8)))
        probe.handle(.closed(.peerClosed))
        probe.stop()
        XCTAssertEqual(outcomes.list.count, 1)
        XCTAssertTrue(link.written.isEmpty)
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(
            story,
            ["state=connecting", "state=finished why=stopped steps=0 replies=0 receivedBytes=0 wrote=0"])
    }

    func testBeingStoppedInTheMiddleIgnoresTheLateWriteAnswer() {
        link.holdWrites()
        let probe = makeRun(script())
        probe.handle(.opened(maximumChunk: 6))
        probe.stop()
        link.answer()
        XCTAssertEqual(writtenText, ["ask-wh"], "叫停之后迟到的「写完了」不引出下一块")
        XCTAssertEqual(outcomes.list.map(\.wrote), [true])
    }

    /// 「开始连了」只报一次，而且只在没收场的时候报：先被叫停的，之后才到的「开始连」不报——那一次没碰车机，
    /// 预约不该被清掉。
    func testTheStartOfAnAttemptIsAnnouncedOnceAndNeverAfterTheEnd() {
        let began = Outcomes()
        let mark = BluetoothProbeRun.Outcome(
            ending: .done, attempted: true, wrote: false, steps: 0, replies: 0)
        func make() -> BluetoothProbeRun {
            let probe = BluetoothProbeRun(
                script: script(), notes: notes, clock: clock, began: { began.add(mark) }
            ) { [outcomes] in outcomes.add($0) }
            probe.attach(link)
            return probe
        }
        let first = make()
        first.handle(.connecting)
        first.handle(.connecting)
        first.handle(.opened(maximumChunk: 20))
        XCTAssertEqual(began.list.count, 1, "连、再连、开了：只报一次")

        let second = make()
        second.stop()
        second.handle(.connecting)
        second.handle(.opened(maximumChunk: 20))
        XCTAssertEqual(began.list.count, 1, "先被叫停的，之后才到的「开始连」不报")
        XCTAssertEqual(
            outcomes.list.last, .init(ending: .stopped, attempted: false, wrote: false, steps: 0, replies: 0))

        // 没经过「开始连」直接开了的通道，也算开始碰车机了。
        let third = make()
        third.handle(.opened(maximumChunk: 20))
        XCTAssertEqual(began.list.count, 2)
    }

    func testEndingsThatComeFromTheLinkAreReportedWithoutClosingItAgain() {
        let cases: [(BluetoothCarLinkEnding, BluetoothProbeRun.Ending)] = [
            (.noCar, .noCar), (.unavailable, .unavailable), (.connectFailed, .connectFailed),
            (.connectTimedOut, .connectTimedOut), (.serviceMissing, .serviceMissing),
            (.unsupported, .unsupported),
            (.subscribeFailed, .subscribeFailed), (.pairingRequired, .pairingRequired),
            (.setupTimedOut, .setupTimedOut),
            (.peerClosed, .peerClosed),
            (.closed, .closed),
        ]
        for (from, _) in cases {
            let probe = makeRun(script())
            probe.handle(.closed(from))
        }
        XCTAssertEqual(outcomes.list.map(\.ending), cases.map(\.1))
        XCTAssertEqual(outcomes.list.map(\.attempted), Array(repeating: false, count: cases.count))
        XCTAssertEqual(link.closes, 0, "通道自己说完了的，不再去断它")
    }

    // MARK: 连上之后至少保持多久；连接真的断开的那一下

    /// 记着「收场了」「连接真的断开了」各叫了几次、谁先谁后。
    private final class Order: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        var list: [String] { lock.withLock { all } }
        func add(_ what: String) { lock.withLock { all.append(what) } }
    }

    private func makeHeldRun(_ order: Order, hold: TimeSpan = .seconds(2)) -> BluetoothProbeRun {
        let probe = BluetoothProbeRun(
            script: script(), notes: notes, clock: clock, limits: .init(holdsAtLeast: hold),
            released: { order.add("released") }
        ) { _ in order.add("finished") }
        probe.attach(link)
        return probe
    }

    private var releasedNotes: [String] {
        story.filter { $0.hasPrefix("state=released") }
    }

    /// 连上不到 `holdsAtLeast` 就收场：结果当场报，连接保满了才断；「真的断开了」在断的那一下说，只说一次，
    /// 总在「收场了」之后。记一笔是怎么放的、从连上到放多久。
    func testALinkEndedEarlyIsHeldUntilTheHoldIsUpAndOnlyThenSaidToBeReleased() {
        let order = Order()
        let probe = makeHeldRun(order)
        probe.handle(.connecting)
        probe.handle(.connected)
        clock.advance(by: .milliseconds(700))
        probe.stop()
        XCTAssertEqual(order.list, ["finished"], "收场当场报；连接还保着，没说断开")
        XCTAssertEqual(link.closes, 0)
        clock.advance(by: .milliseconds(1_299))
        XCTAssertEqual([link.closes, order.list.count], [0, 1])
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(order.list, ["finished", "released"])
        XCTAssertEqual(releasedNotes, ["state=released how=held heldMs=2000"])
        probe.releaseNow()
        clock.advance(by: .seconds(10))
        XCTAssertEqual([link.closes, order.list.count], [1, 2], "断过了：再叫、再等都不断第二回")
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 保着的那一段里叫它当场断：断，到点的那只闹钟撤掉，「真的断开了」说一次。
    func testAHeldLinkCanBeReleasedAtOnce() {
        let order = Order()
        let probe = makeHeldRun(order)
        probe.releaseNow()
        probe.handle(.connecting)
        probe.handle(.connected)
        probe.releaseNow()
        XCTAssertEqual([link.closes, order.list.count], [0, 0], "还没收场：叫它当场断什么都不做")
        clock.advance(by: .milliseconds(400))
        probe.stop()
        XCTAssertEqual(link.closes, 0)
        probe.releaseNow()
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(order.list, ["finished", "released"])
        XCTAssertEqual(releasedNotes, ["state=released how=forced heldMs=400"])
        XCTAssertEqual(clock.pendingCount, 0, "到点的那只闹钟撤了")
    }

    /// 连上已经够久、从头没连上、通道自己说完了的：收场的那一下连接就没有了，「真的断开了」紧跟着「收场了」。
    func testALinkThatNeedsNoHoldingIsReleasedRightAfterItEnds() {
        // 连上已经够久：当场断，记一笔。
        var order = Order()
        var probe = makeHeldRun(order)
        probe.handle(.connecting)
        probe.handle(.connected)
        clock.advance(by: .seconds(2))
        probe.stop()
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(order.list, ["finished", "released"])
        XCTAssertEqual(releasedNotes, ["state=released how=now heldMs=2000"])
        // 从头没连上（还在听）：当场断，没有「保持了多久」可记。
        order = Order()
        probe = makeHeldRun(order)
        probe.stop()
        XCTAssertEqual(link.closes, 2)
        XCTAssertEqual(order.list, ["finished", "released"])
        XCTAssertEqual(releasedNotes.count, 1)
        // 通道自己说完了（对方先断的）：不去断它，也不记。
        order = Order()
        probe = makeHeldRun(order)
        probe.handle(.connecting)
        probe.handle(.connected)
        probe.handle(.closed(.peerClosed))
        XCTAssertEqual(link.closes, 2)
        XCTAssertEqual(order.list, ["finished", "released"])
        XCTAssertEqual(releasedNotes.count, 1)
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 通道说「连上了车机、通道没建成，连接还在」（`failed`）：收场照它说的那一种，连接由这里断——连上不到
    /// `holdsAtLeast` 的保满了再断。
    func testAChannelThatFailedToSetUpIsClosedHereAfterTheHold() {
        let order = Order()
        let probe = makeHeldRun(order)
        probe.handle(.connecting)
        probe.handle(.connected)
        clock.advance(by: .milliseconds(250))
        probe.handle(.failed(.subscribeFailed))
        XCTAssertEqual(order.list, ["finished"])
        XCTAssertEqual(
            story.last, "state=finished why=subscribeFailed steps=0 replies=0 receivedBytes=0 wrote=0")
        XCTAssertEqual(link.closes, 0)
        clock.advance(by: .milliseconds(1_750))
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(order.list, ["finished", "released"])
        // 不用保的（没给 `holdsAtLeast`）：当场断。
        let plain = makeRun(script())
        plain.handle(.connecting)
        plain.handle(.connected)
        plain.handle(.failed(.pairingRequired))
        XCTAssertEqual(link.closes, 2)
        XCTAssertEqual(outcomes.list.map(\.ending), [.pairingRequired])
    }

    // MARK: 断开之前要静默

    /// 连上至少保持 2 秒、断开之前静默 0.5 秒、为静默最多多等 2 秒——`BluetoothCarConnector` 平常用的那一组数。
    private static let gentle = BluetoothProbeRun.Limits(
        holdsAtLeast: .seconds(2), quietBeforeClosing: .milliseconds(500), closesWithin: .seconds(2))

    private func makeGentleRun(_ order: Order) -> BluetoothProbeRun {
        let probe = BluetoothProbeRun(
            script: askingScript(), notes: notes, clock: clock, limits: Self.gentle,
            released: { order.add("released") }
        ) { _ in order.add("finished") }
        probe.attach(link)
        return probe
    }

    /// 收场的那一下刚刚还在读写：连满了 2 秒也不当场断，离最后一次读写满 0.5 秒才断（避免读写尚未结束时
    /// 立刻断连导致对端异常）。记录里带着断开那一下离最后一次读写多久。
    func testALinkIsNotClosedUntilItHasBeenQuietForHalfASecond() {
        let order = Order()
        let probe = makeGentleRun(order)
        probe.handle(.connecting)
        probe.handle(.connected)
        probe.handle(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(3))
        push(probe, "0x30")
        XCTAssertEqual(writtenText, ["hello", "build"], "前提：刚写出去一块")
        clock.advance(by: .milliseconds(100))
        probe.stop()
        XCTAssertEqual(order.list, ["finished"], "收场当场报")
        XCTAssertEqual(link.closes, 0, "连上 3.1 秒了，可 0.1 秒之前还在写：不断")
        clock.advance(by: .milliseconds(399))
        XCTAssertEqual(link.closes, 0, "离那一次写 0.499 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1, "满 0.5 秒：断")
        XCTAssertEqual(order.list, ["finished", "released"])
        XCTAssertEqual(releasedNotes, ["state=released how=held heldMs=3500 idleMs=500"])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 最后一次读写是「收到一块」（车机答了在办，我们隔 1 秒才再问、这中间没写）：静默从收到的那一下起算。
    func testTheQuietIsCountedFromTheLastChunkReceivedToo() {
        let order = Order()
        let probe = BluetoothProbeRun(
            script: askingScript(asksAgainAfter: .seconds(1)), notes: notes, clock: clock,
            limits: Self.gentle, released: { order.add("released") }
        ) { _ in order.add("finished") }
        probe.attach(link)
        probe.handle(.connecting)
        probe.handle(.connected)
        probe.handle(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(3))
        push(probe, "0x30")
        clock.advance(by: .milliseconds(300))
        push(probe, "pending")
        XCTAssertEqual(writtenText, ["hello", "build"], "前提：答了在办，还没再问")
        clock.advance(by: .milliseconds(100))
        probe.stop()
        clock.advance(by: .milliseconds(399))
        XCTAssertEqual(link.closes, 0, "离上一次写 0.799 秒，可离收到那一块才 0.499 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(releasedNotes, ["state=released how=held heldMs=3800 idleMs=500"])
    }

    /// 保着的那一段里车机又推来东西：每来一块，断开的时候再往后推 0.5 秒；一直推个不停的，收场之后 2 秒就断。
    func testWhatArrivesWhileHoldingPushesTheCloseBackUpToTheCap() {
        let order = Order()
        let probe = makeGentleRun(order)
        probe.handle(.connecting)
        probe.handle(.connected)
        probe.handle(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(3))
        push(probe, "0x30")
        probe.stop()
        // 每 0.4 秒来一块：一直不够 0.5 秒的静默。
        for _ in 0..<4 {
            clock.advance(by: .milliseconds(400))
            XCTAssertEqual(link.closes, 0)
            probe.handle(.received(Data("more".utf8)))
        }
        XCTAssertEqual(link.closes, 0, "收场之后 1.6 秒，刚又来了一块")
        clock.advance(by: .milliseconds(399))
        XCTAssertEqual(link.closes, 0, "收场之后 1.999 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1, "收场之后满 2 秒：不再等，断")
        XCTAssertEqual(releasedNotes, ["state=released how=held heldMs=5000 idleMs=400"])
        probe.handle(.received(Data("late".utf8)))
        clock.advance(by: .seconds(5))
        XCTAssertEqual([link.closes, order.list.count], [1, 2], "断了之后再来的不理")
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 收场的那一下有一块写出去还没被应：不断；应了之后再静默 0.5 秒才断。一直不应的，收场之后 2 秒断。
    func testAWriteStillUnansweredHoldsTheCloseUntilItIsAnsweredOrTheCap() {
        for answered in [true, false] {
            let link = FakeLink()
            let order = Order()
            let probe = BluetoothProbeRun(
                script: askingScript(), notes: notes, clock: clock, limits: Self.gentle,
                released: { order.add("released") }
            ) { _ in order.add("finished") }
            probe.attach(link)
            probe.handle(.connecting)
            probe.handle(.connected)
            probe.handle(.opened(maximumChunk: 20))
            clock.advance(by: .seconds(3))
            link.holdWrites()
            push(probe, "0x30")
            XCTAssertEqual(link.written.count, 2, "前提：第二步那一块写出去了，还没被应")
            clock.advance(by: .seconds(1))
            probe.stop()
            XCTAssertEqual(link.closes, 0, "离写出去已经 1 秒，可那一块还没被应：不断")
            if answered {
                clock.advance(by: .milliseconds(700))
                link.answer()
                XCTAssertEqual(link.closes, 0, "刚应：从这一下起再静默 0.5 秒")
                clock.advance(by: .milliseconds(499))
                XCTAssertEqual(link.closes, 0)
                clock.advance(by: .milliseconds(1))
                XCTAssertEqual(link.closes, 1)
            } else {
                clock.advance(by: .milliseconds(1_999))
                XCTAssertEqual(link.closes, 0, "一直没应：收场之后 1.999 秒")
                clock.advance(by: .milliseconds(1))
                XCTAssertEqual(link.closes, 1, "收场之后满 2 秒：断")
            }
            XCTAssertEqual(order.list, ["finished", "released"])
            XCTAssertEqual(clock.pendingCount, 0)
        }
    }

    /// 保着的那一段里连接自己没了（对方先断的）：不用断了，当场说「断开了」，闹钟撤掉。通道没建成的那一种
    /// （`failed`）连接还在：照旧到点断。
    func testThePeerHangingUpWhileHoldingReleasesAtOnce() {
        let order = Order()
        let probe = makeGentleRun(order)
        probe.handle(.connecting)
        probe.handle(.connected)
        clock.advance(by: .milliseconds(500))
        probe.stop()
        XCTAssertEqual(order.list, ["finished"])
        probe.handle(.failed(.subscribeFailed))
        XCTAssertEqual(order.list, ["finished"], "通道没建成：连接还在，接着保")
        probe.handle(.closed(.peerClosed))
        XCTAssertEqual(order.list, ["finished", "released"])
        XCTAssertEqual(link.closes, 0, "连接自己没了：不去断它")
        XCTAssertEqual(clock.pendingCount, 0, "到点断开的那只闹钟撤了")
        XCTAssertEqual(releasedNotes, [], "对方先断的不记")
        probe.releaseNow()
        XCTAssertEqual([link.closes, order.list.count], [0, 2])
    }

    /// 没给静默的那两个数（别处用的探测）：照旧，收场当场断。只给了静默、没给上限的：不为静默多等。
    func testWithoutTheQuietLimitsAnEndClosesAtOnce() {
        for limits in [
            BluetoothProbeRun.Limits(), BluetoothProbeRun.Limits(quietBeforeClosing: .milliseconds(500)),
        ] {
            let link = FakeLink()
            let probe = BluetoothProbeRun(
                script: askingScript(), notes: notes, clock: clock, limits: limits, finished: { _ in })
            probe.attach(link)
            probe.handle(.connecting)
            probe.handle(.connected)
            probe.handle(.opened(maximumChunk: 20))
            push(probe, "0x30")
            probe.stop()
            XCTAssertEqual(link.closes, 1)
        }
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 对方答「在办」、同一句又问了一遍：每问一遍说一声、带着问到第几遍（界面拿它知道在等对方）。头一遍不说。
    func testEachTimeTheSameStepIsAskedAgainItSaysSo() {
        let asked = Order()
        let probe = BluetoothProbeRun(
            script: askingScript(asksAgainAfter: .seconds(1)), notes: notes, clock: clock,
            askedAgain: { asked.add("\($0)") }
        ) { _ in }
        probe.attach(link)
        probe.handle(.connecting)
        probe.handle(.connected)
        probe.handle(.opened(maximumChunk: 20))
        push(probe, "0x30")
        XCTAssertEqual(asked.list, [], "头一遍不算「又问」")
        push(probe, "pending")
        XCTAssertEqual(asked.list, [], "答了在办：隔 1 秒才再问")
        clock.advance(by: .seconds(1))
        XCTAssertEqual(asked.list, ["2"])
        push(probe, "pending")
        clock.advance(by: .seconds(1))
        XCTAssertEqual(asked.list, ["2", "3"])
        push(probe, "ready")
        clock.advance(by: .seconds(5))
        XCTAssertEqual(asked.list, ["2", "3"], "有了结果不再问")
    }

    func testThePeerHangingUpHalfWayIsTheEnd() {
        let probe = makeRun(script())
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("0x31\n".utf8)))
        probe.handle(.closed(.peerClosed))
        XCTAssertEqual(
            outcomes.list, [.init(ending: .peerClosed, attempted: true, wrote: true, steps: 1, replies: 1)])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 回答里字段的值一个都不进记录：只有名字和长度。名字、状态里不是字母数字的写成问号；热点名称去掉控制字符。
    func testWhatIsNotedAboutAReplyNeverIncludesAValue() {
        let reply = BluetoothProbeReply(
            command: "0x51", status: "supportFunction=3",
            fields: [
                .init("net.ssid", bytes: 3), .init("list[0].pwd", bytes: 8), .init("au th\n", bytes: -4),
            ],
            networkName: "ie\u{07}c")
        let probe = makeRun(script(named: ["net": reply]))
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("0x31\n".utf8)))
        probe.handle(.received(Data("net\n".utf8)))
        XCTAssertEqual(
            story.filter { $0.contains("command=0x51") },
            [
                "step=0x50 state=reply command=0x51 status=supportFunction=3 "
                    + "fields=net.ssid(3),list[0].pwd(8),au?th?(0) ssid=ie?c"
            ])
    }

    func testLongNamesAndManyFieldsAreCutShort() {
        let fields = (1...30).map { BluetoothProbeReply.Field("f\($0)", bytes: $0) }
        let noted = BluetoothProbeRun.replyFields(
            BluetoothProbeReply(
                command: String(repeating: "x", count: 60), fields: fields,
                networkName: String(repeating: "名", count: 20), malformed: true),
            step: "0x30")
        let text = Dictionary(uniqueKeysWithValues: noted.map { ($0.name, $0.value) })
        XCTAssertEqual(text["command"], String(repeating: "x", count: 40))
        XCTAssertEqual(text["fields"]?.split(separator: ",").count, 25)
        XCTAssertTrue(text["fields"]?.hasSuffix(",+6") == true)
        XCTAssertEqual(text["ssid"], String(repeating: "名", count: 10), "最长 32 字节，不从一个字中间截")
        XCTAssertEqual(text["malformed"], "1")
    }

    // MARK: 要到之后连接留着

    private func granting() -> BluetoothProbeScript {
        script(named: [
            "net": BluetoothProbeReply(command: "0x50", status: "needsPhoneToJoin", keepsLink: true)
        ])
    }

    /// 问完的一趟：连上、开通道、两步各有回答，最后一条是「要到了」。
    private func asked(_ probe: BluetoothProbeRun) {
        probe.handle(.connecting)
        probe.handle(.connected)
        probe.handle(.opened(maximumChunk: 20))
        probe.handle(.received(Data("0x31\n".utf8)))
        probe.handle(.received(Data("net\n".utf8)))
    }

    /// 最后一条回答说「要到了」（`keepsLink`）：问完收场，可这条连接**留着**——不断开、告诉通道留着、时钟上不挂
    /// 到点断它的闹钟，过多久都不断；记一笔留下了。之后车机再推来什么都不读、不记内容，只数字节。有人来放
    /// （`letGo`）才断，记的是放它的原因、留了多久、留着之后收了多少字节。
    func testAfterTheNetworkIsGrantedTheLinkIsKeptUntilSomeoneLetsItGo() {
        let released = Outcomes()
        let probe = BluetoothProbeRun(
            script: granting(), notes: notes, clock: clock,
            limits: .init(
                holdsAtLeast: .seconds(2), quietBeforeClosing: .milliseconds(500), closesWithin: .seconds(2)),
            released: { [released] in
                released.add(.init(ending: .done, attempted: true, wrote: true, steps: 0, replies: 0))
            }
        ) { [outcomes] in outcomes.add($0) }
        probe.attach(link)
        asked(probe)
        XCTAssertEqual(outcomes.list.map(\.ending), [.done], "问完了：照常收场、当场报")
        XCTAssertEqual([link.closes, link.keeps], [0, 1], "不断开；告诉通道这一条留着")
        XCTAssertTrue(probe.isKeepingLink)
        XCTAssertEqual(clock.pendingCount, 0, "不挂到点断它的闹钟")
        XCTAssertEqual(
            story.suffix(2),
            ["state=finished why=done steps=2 replies=2 receivedBytes=9 wrote=1", "state=kept heldMs=0"])
        clock.advance(by: .seconds(600))
        XCTAssertEqual(link.closes, 0, "留十分钟也不断")
        XCTAssertTrue(released.list.isEmpty, "没断开：不说「断开了」")

        // 留着之后车机推来的：不读、不记内容，只数字节。
        let before = story.count
        probe.handle(.received(Data("0x59 anything the car pushes later\n".utf8)))
        probe.handle(.received(Data("net\n".utf8)))
        XCTAssertEqual(story.count, before, "一笔都不多记")
        XCTAssertEqual(outcomes.list.count, 1)

        clock.advance(by: .seconds(1))
        probe.letGo(why: "background")
        XCTAssertEqual(link.closes, 1, "连上早过了 2 秒、离最后一次读写也过了 0.5 秒：当场断")
        XCTAssertFalse(probe.isKeepingLink)
        XCTAssertEqual(story.last, "state=released how=background heldMs=601000 idleMs=1000 rxKept=39")
        XCTAssertEqual(released.list.count, 1, "断开了才说")
        probe.letGo(why: "again")
        probe.releaseNow()
        XCTAssertEqual(link.closes, 1, "只断一次")
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 刚要到就来放的（连上还不到 2 秒、刚读写过）：照平常收场的规矩，等连上满 2 秒、静默够了才断，记的还是
    /// 放它的原因。留着的那一段里被叫着当场断（`releaseNow`，退后台要不到后台时间）：当场断，记 `forced`。
    func testLettingGoOfAKeptLinkStillHonoursTheHoldAndTheQuiet() {
        let limits = BluetoothProbeRun.Limits(
            holdsAtLeast: .seconds(2), quietBeforeClosing: .milliseconds(500), closesWithin: .seconds(2))
        let probe = makeRun(granting(), limits: limits)
        asked(probe)
        clock.advance(by: .milliseconds(300))
        probe.letGo(why: "not_used")
        XCTAssertEqual(link.closes, 0, "连上才 0.3 秒：先不断")
        XCTAssertFalse(probe.isKeepingLink, "不算留着了：在等到点")
        clock.advance(by: .milliseconds(1_699))
        XCTAssertEqual(link.closes, 0, "差 1 毫秒到 2 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(story.last, "state=released how=not_used heldMs=2000 idleMs=2000 rxKept=0")
        XCTAssertEqual(clock.pendingCount, 0)

        let other = FakeLink()
        let forced = BluetoothProbeRun(script: granting(), notes: notes, clock: clock, limits: limits) { _ in
        }
        forced.attach(other)
        asked(forced)
        forced.releaseNow()
        XCTAssertEqual(other.closes, 1, "被叫着当场断：不等")
        XCTAssertEqual(story.last, "state=released how=forced heldMs=0 idleMs=0 rxKept=0")
    }

    /// 留了很久之后来放、而车机刚刚还在这条连接上推过东西：照样等静默够了才断。「为静默最多再等多久」从放手的
    /// 那一下算，不从当初要到的那一下算——那早过了，照它算就是当场断，撞上车机正写到一半。
    func testLettingGoAfterALongKeepStillWaitsForTheQuiet() {
        let limits = BluetoothProbeRun.Limits(
            holdsAtLeast: .seconds(2), quietBeforeClosing: .milliseconds(500), closesWithin: .seconds(2))
        let probe = makeRun(granting(), limits: limits)
        asked(probe)
        clock.advance(by: .seconds(60))
        probe.handle(.received(Data("xyz".utf8)))
        clock.advance(by: .milliseconds(100))
        probe.letGo(why: "replaced")
        XCTAssertEqual(link.closes, 0, "车机 0.1 秒前刚推过东西：先不断")
        clock.advance(by: .milliseconds(399))
        XCTAssertEqual(link.closes, 0, "差 1 毫秒静默够 0.5 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(clock.pendingCount, 0)
        XCTAssertTrue(story.last?.hasPrefix("state=released how=replaced ") == true, "\(story.last ?? "")")
        XCTAssertTrue(story.last?.hasSuffix(" idleMs=500 rxKept=3") == true, "\(story.last ?? "")")
    }

    /// 留着的那条连接是对方先断的（车机断的、走远了、蓝牙关了）：不是我们放的，也记一笔 `how=peer`；说一声
    /// 「断开了」；通道不再去关一遍。
    func testAKeptLinkThatTheCarDropsIsNotedAsItsDoing() {
        let released = Outcomes()
        let probe = BluetoothProbeRun(
            script: granting(), notes: notes, clock: clock,
            released: { [released] in
                released.add(.init(ending: .peerClosed, attempted: true, wrote: true, steps: 0, replies: 0))
            }
        ) { [outcomes] in outcomes.add($0) }
        probe.attach(link)
        asked(probe)
        clock.advance(by: .seconds(40))
        probe.handle(.received(Data("xyz".utf8)))
        clock.advance(by: .seconds(5))
        probe.handle(.closed(.peerClosed))
        XCTAssertEqual(link.closes, 0, "已经没了：不再去关")
        XCTAssertFalse(probe.isKeepingLink)
        XCTAssertEqual(story.last, "state=released how=peer heldMs=45000 idleMs=5000 rxKept=3")
        XCTAssertEqual(released.list.count, 1)
        XCTAssertEqual(outcomes.list.map(\.ending), [.done], "收场只报一次，还是问完的那一次")
        probe.letGo(why: "late")
        XCTAssertEqual(link.closes, 0)
    }

    /// 只有问完了、而且最后那条说「要到了」才留：别的回答问完照旧断；说了「要到了」可没问完（到点、被叫停）
    /// 的也照旧断。
    func testOnlyAFinishedAskThatWasGrantedKeepsTheLink() {
        let plain = makeRun(script())
        probe: do {
            plain.handle(.connecting)
            plain.handle(.opened(maximumChunk: 20))
            plain.handle(.received(Data("0x31\n".utf8)))
            plain.handle(.received(Data("0x51\n".utf8)))
        }
        XCTAssertEqual([link.closes, link.keeps], [1, 0], "不是「要到了」：问完就断")
        XCTAssertFalse(plain.isKeepingLink)

        // 头一步的回答就带着「要到了」，第二步还没答就被叫停：没问完，不留。
        let early = FakeLink()
        let stopped = BluetoothProbeRun(
            script: script(named: ["first": BluetoothProbeReply(command: "0x31", keepsLink: true)]),
            notes: notes,
            clock: clock
        ) { _ in }
        stopped.attach(early)
        stopped.handle(.connecting)
        stopped.handle(.opened(maximumChunk: 20))
        stopped.handle(.received(Data("first\n".utf8)))
        stopped.stop()
        XCTAssertEqual([early.closes, early.keeps], [1, 0])
        XCTAssertFalse(stopped.isKeepingLink)
    }

    /// 回答里各项的长度过了落盘前的去敏还都看得见，内容一个字不出现：「名字(字节数)」不是去敏认的「名字:值」
    /// 的写法，`pwd` 那一项不会把排在它后面的 `ssid` 一起盖掉（原来写成 `pwd:8,ssid:3`，从 `pwd:` 起整段被盖）。
    func testEveryFieldLengthSurvivesRedactionAndNoValueIsEverWritten() {
        let reply = BluetoothProbeReply(
            command: "0x50", status: "needsPhoneToJoin",
            fields: [
                .init("carNetDeviceInfo.mac", bytes: 0), .init("carNetDeviceInfo.mode", bytes: 1),
                .init("carNetDeviceInfo.name", bytes: 0), .init("carNetDeviceInfo.pwd", bytes: 8),
                .init("carNetDeviceInfo.ssid", bytes: 3),
            ])
        let noted = BluetoothProbeRun.replyFields(reply, step: "0x50")
        let listed = noted.first { $0.name == "fields" }?.value
        XCTAssertEqual(
            listed,
            "carNetDeviceInfo.mac(0),carNetDeviceInfo.mode(1),carNetDeviceInfo.name(0),"
                + "carNetDeviceInfo.pwd(8),carNetDeviceInfo.ssid(3)")
        let line = noted.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        let written = ErrorDigest.redacting(line)
        XCTAssertEqual(written, line, "去敏一个字都不动：没有「名字:值」那种写法")
        XCTAssertTrue(written.contains("carNetDeviceInfo.pwd(8)"), written)
        XCTAssertTrue(written.contains("carNetDeviceInfo.ssid(3)"), written)
        XCTAssertFalse(written.contains(ErrorDigest.redacted), written)
        // 对照：原来的写法过了去敏，`pwd` 后面的都没了。
        let old = ErrorDigest.redacting("fields=carNetDeviceInfo.pwd:8,carNetDeviceInfo.ssid:3")
        XCTAssertFalse(old.contains("ssid"), old)
    }

    // MARK: - 「在办，再问一遍」

    private static let pending = BluetoothProbeReply(command: "0x50", status: "authPending", asksAgain: true)
    private static let ready = BluetoothProbeReply(
        command: "0x50", status: "needsPhoneToJoin", fields: [.init("pwd", bytes: 8)], networkName: "CarAP",
        stops: true)

    /// 两步：`0x30`（等回答 6 秒）、`0x50`（等回答 30 秒）；整件事 30 秒。车机推来的一行 `pending` 是「在办」，
    /// `ready` 是结果。
    private func askingScript(asksAgainAfter: TimeSpan = .milliseconds(0)) -> BluetoothProbeScript {
        BluetoothProbeScript(
            steps: [
                .init(
                    name: "0x30", chunks: Self.slices("hello"), answeredBy: { $0.command == "0x30" },
                    repliesWithin: .seconds(6)),
                .init(
                    name: "0x50", chunks: Self.slices("build"), answeredBy: { $0.command == "0x50" },
                    repliesWithin: .seconds(30), asksAgainAfter: asksAgainAfter),
            ],
            makeReader: { LineReader(named: ["pending": Self.pending, "ready": Self.ready]) },
            wholeWithin: .seconds(30))
    }

    private func push(_ probe: BluetoothProbeRun, _ text: String) {
        probe.handle(.received(Data((text + "\n").utf8)))
    }

    /// 车机答「在办」：同一句当场再写一遍，不等、不数次数，直到来了结果。再问的几遍不逐遍记，了结时补一笔。
    func testAPendingAnswerIsAskedAgainAtOnceUntilTheResultComes() {
        let probe = makeRun(askingScript())
        probe.handle(.connecting)
        probe.handle(.connected)
        probe.handle(.opened(maximumChunk: 20))
        push(probe, "0x30")
        XCTAssertEqual(writtenText, ["hello", "build"])
        push(probe, "pending")
        XCTAssertEqual(writtenText, ["hello", "build", "build"], "答「在办」：同一句当场再写一遍")
        XCTAssertTrue(outcomes.list.isEmpty)
        push(probe, "pending")
        push(probe, "pending")
        XCTAssertEqual(writtenText.count, 5)
        push(probe, "ready")
        XCTAssertEqual(writtenText.count, 5, "有了结果不再问")
        XCTAssertEqual(
            outcomes.list, [.init(ending: .done, attempted: true, wrote: true, steps: 2, replies: 5)])
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(
            story,
            [
                "state=connecting", "state=connected", "state=opened maximumChunk=20",
                "step=0x30 state=sent chunks=1 bytes=5",
                "step=0x30 state=reply command=0x30 status=- fields=-",
                "step=0x50 state=sent chunks=1 bytes=5",
                "step=0x50 state=reply command=0x50 status=authPending fields=- again=1",
                "step=0x50 state=reply command=0x50 status=needsPhoneToJoin fields=pwd(8) ssid=CarAP stops=1",
                "step=0x50 state=asked times=4 pending=3",
                "state=finished why=done steps=2 replies=5 receivedBytes=35 wrote=1",
                "state=released how=now heldMs=0 idleMs=0",
            ])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 整件事的时限从蓝牙连上那一刻算——找服务、订通知、等配对用掉的算在里面——再问不重新算。一直答「在办」的
    /// 车机到点收场：只断开。
    func testAskingAgainEndsAtTheWholeDeadlineCountedFromConnected() {
        let probe = makeRun(askingScript())
        probe.handle(.connecting)
        probe.handle(.connected)
        clock.advance(by: .seconds(12))
        probe.handle(.opened(maximumChunk: 20))
        push(probe, "0x30")
        for _ in 1...5 {
            clock.advance(by: .seconds(3))
            push(probe, "pending")
        }
        clock.advance(by: .milliseconds(2_999))
        XCTAssertTrue(outcomes.list.isEmpty, "连上之后第 29.999 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(
            outcomes.list, [.init(ending: .timedOut, attempted: true, wrote: true, steps: 1, replies: 6)])
        XCTAssertEqual(writtenText, ["hello"] + Array(repeating: "build", count: 6))
        XCTAssertEqual(link.closes, 1, "到点只断开，不另写什么")
        XCTAssertEqual(
            Array(story.suffix(3)),
            [
                "step=0x50 state=asked times=6 pending=5",
                "state=finished why=timedOut steps=1 replies=6 receivedBytes=45 wrote=1",
                "state=released how=now heldMs=30000 idleMs=3000",
            ])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 连上的头一台没有那个服务，通道换一台再连（听到的像车机的不止一台时会这样）：整件事的 30 秒从后一台连上
    /// 算，不接着头一台的。原来只记头一台连上的时刻：头一台耗掉 20 秒、真车机的配对框再等 12 秒，通道一开就
    /// 到点收场，一个字节没写，预约还算用掉了。
    func testSwitchingToAnotherDeviceStartsTheWholeDeadlineOver() {
        let probe = makeRun(askingScript())
        probe.handle(.connecting)
        probe.handle(.connected)
        clock.advance(by: .seconds(20))
        probe.handle(.connecting)
        probe.handle(.connected)
        clock.advance(by: .seconds(12))
        probe.handle(.opened(maximumChunk: 20))
        XCTAssertTrue(outcomes.list.isEmpty, "从后一台连上算才过了 12 秒")
        XCTAssertEqual(writtenText, ["hello"])
        push(probe, "0x30")
        clock.advance(by: .milliseconds(17_999))
        XCTAssertTrue(outcomes.list.isEmpty, "后一台连上之后第 29.999 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(outcomes.list.map(\.ending), [.timedOut])
        XCTAssertEqual(
            story.prefix(5).map { $0 },
            [
                "state=connecting", "state=connected", "state=connecting", "state=connected",
                "state=opened maximumChunk=20",
            ],
            "每连一台、每连上一台各记一笔")
    }

    /// 后一台那条通道要是不报「连上了」，也不拿头一台的时刻算：从它开了算。
    func testSwitchingToADeviceThatNeverSaysConnectedCountsFromOpened() {
        let probe = makeRun(askingScript())
        probe.handle(.connecting)
        probe.handle(.connected)
        clock.advance(by: .seconds(40))
        probe.handle(.connecting)
        probe.handle(.opened(maximumChunk: 20))
        XCTAssertTrue(outcomes.list.isEmpty, "头一台是 40 秒前连上的，不算在这一台头上")
        XCTAssertEqual(writtenText, ["hello"])
        // 过 1 秒才答：这样「请建网」自己的 30 秒排在整件事的 30 秒后面，到点的只会是整件事的那一只闹钟。
        clock.advance(by: .seconds(1))
        push(probe, "0x30")
        clock.advance(by: .milliseconds(28_999))
        XCTAssertTrue(outcomes.list.isEmpty)
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(outcomes.list.map(\.ending), [.timedOut])
    }

    /// 通道不报「连上了」的（用例里的假通道）：时限从它开了算。
    func testWithoutAConnectedEventTheWholeDeadlineCountsFromOpened() {
        let probe = makeRun(askingScript())
        probe.handle(.opened(maximumChunk: 20))
        push(probe, "0x30")
        clock.advance(by: .seconds(10))
        push(probe, "pending")
        clock.advance(by: .milliseconds(19_999))
        XCTAssertTrue(outcomes.list.isEmpty)
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(outcomes.list.map(\.ending), [.timedOut])
    }

    /// 连上之后迟迟开不了（配对框没人点）用光了时限：一开就到点，一个字节都不写。
    func testOpeningAfterTheWholeDeadlineWritesNothing() {
        let probe = makeRun(askingScript())
        probe.handle(.connecting)
        probe.handle(.connected)
        clock.advance(by: .seconds(31))
        probe.handle(.opened(maximumChunk: 20))
        XCTAssertEqual(
            outcomes.list, [.init(ending: .timedOut, attempted: true, wrote: false, steps: 0, replies: 0)],
            "当场收场，不等闹钟——这份脚本的头一步是不用等的，排闹钟的话它会先写出去")
        XCTAssertTrue(link.written.isEmpty)
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(clock.pendingCount, 0)
        XCTAssertEqual(
            Array(story.suffix(3)),
            [
                "state=opened maximumChunk=20",
                "state=finished why=timedOut steps=0 replies=0 receivedBytes=0 wrote=0",
                "state=released how=now heldMs=31000",
            ])
        // 刚好还剩一点（连上之后 29.999 秒才开）：照常问，到点收场。
        let late = BluetoothProbeRun(script: askingScript(), notes: notes, clock: clock) { _ in }
        late.attach(FakeLink())
        late.handle(.connected)
        clock.advance(by: .milliseconds(29_999))
        late.handle(.opened(maximumChunk: 20))
        XCTAssertEqual(clock.pendingCount, 2, "整件事的闹钟（还剩 1 毫秒）和头一步等回答的闹钟")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(clock.pendingCount, 0)
        XCTAssertEqual(
            Array(story.suffix(2)),
            [
                "state=finished why=timedOut steps=0 replies=0 receivedBytes=0 wrote=1",
                "state=released how=now heldMs=30000 idleMs=1",
            ])
    }

    /// 正写着的时候「在办」就到了：不抢着写，这一遍写完了再问。
    func testAPendingAnswerThatArrivesWhileStillWritingIsAskedAgainOnceTheWriteIsTaken() {
        let probe = makeRun(askingScript())
        probe.handle(.opened(maximumChunk: 20))
        link.holdWrites()
        push(probe, "0x30")
        XCTAssertEqual(writtenText, ["hello", "build"])
        push(probe, "pending")
        XCTAssertEqual(writtenText.count, 2, "上一块还没被收下：不写")
        link.answer()
        XCTAssertEqual(writtenText, ["hello", "build", "build"])
        // 再问的那一遍还在写，结果就到了：了结，迟到的「写完了」不理。
        push(probe, "ready")
        XCTAssertEqual(
            outcomes.list, [.init(ending: .done, attempted: true, wrote: true, steps: 2, replies: 3)])
        link.answer()
        XCTAssertEqual(writtenText.count, 3)
        XCTAssertTrue(
            story.contains("step=0x50 state=asked times=2 pending=1"), story.joined(separator: "\n"))
    }

    /// 同一批里既有「在办」又有结果：认结果，不再问。
    func testAResultInTheSameBatchAsAPendingAnswerWins() {
        let probe = makeRun(askingScript())
        probe.handle(.opened(maximumChunk: 20))
        push(probe, "0x30")
        push(probe, "pending\nready")
        XCTAssertEqual(writtenText, ["hello", "build"])
        XCTAssertEqual(outcomes.list.map(\.ending), [.done])
        XCTAssertTrue(
            story.contains("step=0x50 state=asked times=1 pending=1"), story.joined(separator: "\n"))
    }

    /// 每一步各等各的：`0x30` 这一步给的是 6 秒，不是默认的 5 秒。
    func testEachStepWaitsItsOwnTimeForAnAnswer() {
        let probe = makeRun(askingScript())
        probe.handle(.opened(maximumChunk: 20))
        clock.advance(by: .milliseconds(5_999))
        XCTAssertTrue(outcomes.list.isEmpty)
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(outcomes.list.map(\.ending), [.noReply])
    }

    /// 再问之间可以隔一会儿（默认不隔）：隔着的时候不写，到点才写；隔着的时候收场，问了几遍照样补记。
    func testAskingAgainCanBeSpacedOut() {
        let probe = makeRun(askingScript(asksAgainAfter: .milliseconds(200)))
        probe.handle(.opened(maximumChunk: 20))
        push(probe, "0x30")
        push(probe, "pending")
        XCTAssertEqual(writtenText, ["hello", "build"], "隔着：还没写")
        clock.advance(by: .milliseconds(199))
        XCTAssertEqual(writtenText.count, 2)
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(writtenText, ["hello", "build", "build"])
        push(probe, "pending")
        probe.stop()
        XCTAssertEqual(outcomes.list.map(\.ending), [.stopped])
        XCTAssertTrue(
            story.contains("step=0x50 state=asked times=2 pending=2"), story.joined(separator: "\n"))
        XCTAssertEqual(clock.pendingCount, 0)
    }
}

/// `BluetoothProbeBooking`：预约是一次性的，会过期。
final class BluetoothProbeBookingTests: XCTestCase {
    private let store = InMemoryKeyValueStore()
    private lazy var booking = BluetoothProbeBooking(store: store)
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testNothingIsBookedUntilAsked() {
        XCTAssertFalse(booking.isBooked(at: start))
        // 没点名手机种类时照苹果手机报：车机把不是 0 的当苹果手机，0 是装成安卓（那会让车机等手机开热点）。
        XCTAssertEqual(BluetoothProbeBooking.defaultPhoneType, 1)
    }

    func testABookingLastsUntilItIsClearedOrGrowsOld() {
        booking.book(at: start, phoneType: 1)
        XCTAssertTrue(booking.isBooked(at: start))
        XCTAssertEqual(
            booking.booked(at: start.addingTimeInterval(3_600)),
            .init(at: start, phoneType: 1, buildsNetwork: false),
            "约的时刻不因为问了一次就变；没点名就不带「请车机建网」")
        XCTAssertTrue(booking.isBooked(at: start.addingTimeInterval(BluetoothProbeBooking.lifetime - 1)))
        XCTAssertFalse(booking.isBooked(at: start.addingTimeInterval(BluetoothProbeBooking.lifetime)))
        XCTAssertNil(store.data(forKey: BluetoothProbeBooking.key), "过期的顺手清掉")
        XCTAssertFalse(booking.isBooked(at: start), "清掉之后把钟拨回去也不再算数")

        booking.book(at: start, phoneType: 0)
        booking.clear()
        XCTAssertFalse(booking.isBooked(at: start))
    }

    /// 「请车机建网」不是只读的，要点名才带上；重新约一次不点名，就又不带了。
    func testAskingTheCarToBuildItsNetworkHasToBeBookedByName() {
        booking.book(at: start, phoneType: 2, buildsNetwork: true)
        XCTAssertEqual(booking.booked(at: start), .init(at: start, phoneType: 2, buildsNetwork: true))
        booking.book(at: start.addingTimeInterval(5), phoneType: 0)
        XCTAssertEqual(
            booking.booked(at: start.addingTimeInterval(5)),
            .init(at: start.addingTimeInterval(5), phoneType: 0, buildsNetwork: false))
    }

    func testABookingFromTheFutureOrOneThatCannotBeReadDoesNotCount() {
        booking.book(at: start, phoneType: 1)
        XCTAssertFalse(booking.isBooked(at: start.addingTimeInterval(-60)))
        XCTAssertNil(store.data(forKey: BluetoothProbeBooking.key))

        for odd in [
            "yes", "1800000000", "1800000000 iphone", "1800000000 1 everything", "1800000000 1 buildNet x",
            "", "1800000000 1 buildNet buildNet", "1800000000 1 also=", "1800000000 1 also=69G7",
            "1800000000 1 also=6967/x", "1800000000 1 also=6967 also=FFF0",
            "1800000000 1 also=6967 buildNet 9",
        ] {
            store.set(Data(odd.utf8), forKey: BluetoothProbeBooking.key)
            XCTAssertFalse(booking.isBooked(at: start), odd)
            XCTAssertNil(store.data(forKey: BluetoothProbeBooking.key), odd)
        }
    }
}

extension BluetoothProbeBookingTests {
    /// 额外的认法跟预约一起存：车上是点图标启动的，带不了启动参数（我们见过的一版车机的广播照平常的认法认不出）。
    func testTheExtraWayOfRecognisingTheCarIsKeptWithTheBooking() throws {
        let hint = try XCTUnwrap(BluetoothCarHint(services: ["6967"], manufacturerBytes: 6))
        booking.book(at: start, phoneType: 1, buildsNetwork: true, hint: hint)
        let booked = try XCTUnwrap(booking.booked(at: start.addingTimeInterval(7_200)))
        XCTAssertEqual(booked, .init(at: start, phoneType: 1, buildsNetwork: true, hint: hint))
        XCTAssertEqual(
            store.data(forKey: BluetoothProbeBooking.key).map { String(decoding: $0, as: UTF8.self) },
            "1800000000 1 buildNet also=6967/6")

        // 没算用掉、原样放回去：认法还在，约的时刻不变。
        booking.clear()
        booking.book(booked)
        XCTAssertEqual(booking.booked(at: start.addingTimeInterval(7_300)), booked)

        // 不带建网、只带认法；次序反过来写的也读得回来。
        booking.book(at: start, phoneType: 1, hint: BluetoothCarHint(services: ["6967", "fff0"]))
        XCTAssertEqual(booking.booked(at: start)?.hint?.word, "6967,FFF0")
        XCTAssertEqual(booking.booked(at: start)?.buildsNetwork, false)
        store.set(Data("1800000000 2 also=6967/6 buildNet".utf8), forKey: BluetoothProbeBooking.key)
        XCTAssertEqual(
            booking.booked(at: start), .init(at: start, phoneType: 2, buildsNetwork: true, hint: hint))
    }

    /// 旧版本存下的预约（没有认法那一项）照样读得出来。
    func testABookingWrittenBeforeHintsExistedStillReads() {
        store.set(Data("1800000000 1".utf8), forKey: BluetoothProbeBooking.key)
        XCTAssertEqual(booking.booked(at: start), .init(at: start, phoneType: 1))
        store.set(Data("1800000000 1 buildNet".utf8), forKey: BluetoothProbeBooking.key)
        XCTAssertEqual(booking.booked(at: start), .init(at: start, phoneType: 1, buildsNetwork: true))
    }
}

/// `BluetoothSurveyPlanner`：什么时候听一段蓝牙。
final class BluetoothSurveyPlannerTests: XCTestCase {
    /// 起头的那一问，平常的条件（在前台、没在投、没找到车机）。
    private func open(_ planner: inout BluetoothSurveyPlanner) -> BluetoothSurveyPlanner.Answer {
        planner.mayListen(opens: true, casting: false, inFront: true)
    }

    /// 一段听满了回来问的那一问。
    private func again(_ planner: inout BluetoothSurveyPlanner) -> BluetoothSurveyPlanner.Answer {
        planner.mayListen(opens: false, casting: false, inFront: true)
    }

    private func ticket(
        _ answer: BluetoothSurveyPlanner.Answer, file: StaticString = #filePath, line: UInt = #line
    )
        throws -> Int
    {
        guard case .listen(let ticket, _) = answer else {
            XCTFail("没让听：\(answer)", file: file, line: line)
            throw CancellationError()
        }
        return ticket
    }

    /// 听满 `parts` 段：每一段听满了紧接着问下一段。交回最后那一段的号（它还在听）。
    private func listen(_ planner: inout BluetoothSurveyPlanner, parts: Int) throws -> Int {
        var granted = try ticket(open(&planner))
        for _ in 1..<parts {
            XCTAssertEqual(planner.finished(granted), .again)
            granted = try ticket(again(&planner))
        }
        return granted
    }

    func testItListensOnlyInFrontAndNotWhileCastingNorOnceACarIsFound() {
        var planner = BluetoothSurveyPlanner(casting: false)
        XCTAssertEqual(planner.mayListen(opens: true, casting: false, inFront: false), .no)
        XCTAssertEqual(planner.mayListen(opens: true, casting: true, inFront: true), .no)
        XCTAssertEqual(
            planner.mayListen(opens: true, casting: false, inFront: true, carFound: true), .no,
            "网络上已经找到车机了：不听")
        XCTAssertFalse(planner.isListening)
        XCTAssertEqual(open(&planner), .listen(ticket: 1, part: 1))
        XCTAssertTrue(planner.isListening)
    }

    func testAskedForByNameItNeedNotBeInFront() {
        var planner = BluetoothSurveyPlanner(casting: false)
        XCTAssertEqual(
            planner.mayListen(opens: true, casting: false, inFront: false, mustBeInFront: false),
            .listen(ticket: 1, part: 1))
        var casting = BluetoothSurveyPlanner(casting: true)
        XCTAssertEqual(
            casting.mayListen(opens: true, casting: true, inFront: false, mustBeInFront: false), .no)
    }

    /// 一轮：一段接一段，听满一段马上就能起下一段（不歇），听多少段都接着起（没有时间上限）。
    /// 15 秒一段的话 4 分钟是 16 段、一小时是 240 段：这里走 300 段。
    func testARoundGoesOnPartAfterPartWithNoRestAndNoEnd() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        var granted = try ticket(open(&planner))
        for part in 2...300 {
            XCTAssertEqual(again(&planner), .no, "还在听：这一段听满了自己会来问下一段")
            XCTAssertEqual(planner.finished(granted), .again, "第 \(part - 1) 段听满了：接着问下一段，这一轮没有完")
            let answer = again(&planner)
            XCTAssertEqual(answer, .listen(ticket: part, part: part), "听满了马上就能起下一段，不用等")
            granted = try ticket(answer)
        }
        XCTAssertTrue(planner.isListening)
    }

    /// 听了很久的一轮，该停的时候照样停：开投了、网络上找到车机了、App 离开前台了。
    func testALongRunningRoundStillStopsForTheSameThings() throws {
        var cast = BluetoothSurveyPlanner(casting: false)
        _ = try listen(&cast, parts: 40)
        XCTAssertEqual(cast.castingChanged(to: true), .stop)
        XCTAssertFalse(cast.isListening)
        XCTAssertEqual(again(&cast), .no, "开投打断的那一轮不接着走")

        var found = BluetoothSurveyPlanner(casting: false)
        _ = try listen(&found, parts: 40)
        XCTAssertEqual(found.carFoundChanged(to: true), .stop)
        XCTAssertFalse(found.isListening)

        var left = BluetoothSurveyPlanner(casting: false)
        _ = try listen(&left, parts: 40)
        XCTAssertEqual(left.leftForeground(), .stop)
        XCTAssertFalse(left.isListening)
        XCTAssertEqual(again(&left), .no, "退过后台，那一轮不接着走")
        XCTAssertEqual(open(&left), .listen(ticket: 41, part: 1), "回到前台是新的一轮，从第 1 段数")
    }

    /// 一段刚听满就来了新的起头（App 切出去又切回来）：马上听，不用等；新的一轮从第 1 段数。
    func testANewOpeningRightAfterAPartListensAtOnce() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        let first = try ticket(open(&planner))
        XCTAssertEqual(planner.finished(first), .again)
        XCTAssertEqual(open(&planner), .listen(ticket: 2, part: 1))
    }

    /// 一段听满了回来问下一段，条件却不成立了（下拉了通知栏、盖着横幅：不在前台活动状态，可也没退到后台）：
    /// 不听，这一轮也到此为止——**要说出来**（App 照着记一笔收尾），不然这一轮就悄悄完了。
    func testComingBackToFindItMayNotListenEndsTheRoundAndSaysWhy() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        let first = try ticket(open(&planner))
        XCTAssertEqual(planner.finished(first), .again)
        XCTAssertEqual(planner.mayListen(opens: false, casting: false, inFront: false), .over(.notInFront))
        XCTAssertEqual(again(&planner), .no, "那一轮已经到此为止了：只说一次")
        XCTAssertEqual(planner.leftForeground(), .none, "随后真退到后台了：收尾已经记过，不再记一笔")
        XCTAssertEqual(open(&planner), .listen(ticket: 2, part: 1))
    }

    /// 听着的时候蓝牙帮不上了（选的投屏协议换成了别的）：不当场停，这一段听满了回来问下一段时这一轮到此为止、
    /// 说出为什么——一轮没有时间上限，不在这里收住它会一直听下去。起头时就帮不上的，不听也不出声。
    func testARoundEndsAtTheNextPartOnceBluetoothIsNoLongerUseful() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        XCTAssertEqual(
            planner.mayListen(opens: true, casting: false, inFront: true, useful: false), .no,
            "起头时就帮不上：不听")
        XCTAssertEqual(planner.leftForeground(), .none, "没起过头：不欠收尾")
        let granted = try listen(&planner, parts: 20)
        XCTAssertEqual(planner.finished(granted), .again)
        XCTAssertEqual(
            planner.mayListen(opens: false, casting: false, inFront: true, useful: false), .over(.notUseful))
        XCTAssertFalse(planner.isListening)
        XCTAssertEqual(
            planner.mayListen(opens: false, casting: false, inFront: true, useful: false), .no, "只说一次")
        XCTAssertEqual(again(&planner), .no, "那一轮已经到此为止了：又帮得上了也要等下一次起头")
        XCTAssertEqual(open(&planner), .listen(ticket: 21, part: 1))
    }

    /// 一段听满了回来问的那一下，「开投了 / 网络上有车机了」的通知还没到：这一轮在这里收尾、说出为什么；
    /// 通知随后到了，不再记第二笔。
    func testComingBackAheadOfTheNewsEndsTheRoundOnce() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        let first = try ticket(open(&planner))
        XCTAssertEqual(planner.finished(first), .again)
        XCTAssertEqual(planner.mayListen(opens: false, casting: true, inFront: true), .over(.cast))
        XCTAssertEqual(planner.castingChanged(to: true), .none, "收尾已经记过")
        XCTAssertEqual(planner.castingChanged(to: false), .listenAgain)

        let second = try ticket(open(&planner))
        XCTAssertEqual(planner.finished(second), .again)
        XCTAssertEqual(
            planner.mayListen(opens: false, casting: false, inFront: true, carFound: true), .over(.carFound))
        XCTAssertEqual(planner.carFoundChanged(to: true), .none)

        // 正听着的时候这样问一句，不算数：那一段听满了自己会来问下一段。
        var listening = BluetoothSurveyPlanner(casting: false)
        _ = try ticket(open(&listening))
        XCTAssertEqual(listening.mayListen(opens: false, casting: false, inFront: false), .no)
        XCTAssertEqual(listening.leftForeground(), .stop, "这一轮还在")
    }

    /// 不在一轮里的时候（还没起过头、上一轮的收尾已经记过）：开投了 / 找到车机了 / 退后台了都**不要**一笔收尾
    /// （不然记录里多出一笔前面没有起头的收尾），不是起头的问法也不听。
    func testNothingIsOwedWhenNoRoundIsRunning() throws {
        var fresh = BluetoothSurveyPlanner(casting: false)
        XCTAssertEqual(again(&fresh), .no, "没有在走的一轮：不是起头的问法不听")
        XCTAssertEqual(fresh.leftForeground(), .none)
        XCTAssertEqual(fresh.carFoundChanged(to: true), .none)
        XCTAssertEqual(fresh.castingChanged(to: true), .none)

        // 上一轮是在两段之间被打断完的（收尾记过了）：再来一次打断不出声。
        var ended = BluetoothSurveyPlanner(casting: false)
        let first = try ticket(open(&ended))
        XCTAssertEqual(ended.finished(first), .again)
        XCTAssertEqual(ended.leftForeground(), .roundOver)
        XCTAssertEqual(ended.leftForeground(), .none, "上一轮的收尾记过了")
        XCTAssertEqual(ended.castingChanged(to: true), .none)
        XCTAssertEqual(again(&ended), .no)
    }

    /// 正听着的时候来了新的起头（切出去又切回来）：前面那一笔起头还悬着，所以听满之后、下一段来问之前被打断，
    /// 照样要一笔收尾。
    func testAReopenedRoundStillOwesTheClosingWord() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        let only = try ticket(open(&planner))
        XCTAssertEqual(open(&planner), .no, "新的起头：正听着，不另起一段")
        XCTAssertEqual(planner.finished(only), .again)
        XCTAssertEqual(planner.castingChanged(to: true), .roundOver, "头一段的起头记过，要收尾")
        XCTAssertEqual(planner.castingChanged(to: true), .none)
    }

    /// 正听着又来了一次起头（下拉了一下控制中心又回来）：不另起一段，这一轮改成从这一次算起、接下来的从第 1 段
    /// 重新数；之后照样一段接一段。
    func testAnOpeningWhileListeningRestartsTheRoundWithoutASecondListener() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        var granted = try listen(&planner, parts: 3)
        XCTAssertEqual(open(&planner), .no, "正听着：不另起一段")
        var parts: [Int] = []
        for _ in 1...20 {
            XCTAssertEqual(planner.finished(granted), .again)
            guard case .listen(let next, let part) = again(&planner) else { return XCTFail("没接着听") }
            granted = next
            parts.append(part)
        }
        XCTAssertEqual(parts, Array(1...20), "从那一次起头重新数，一直数下去")
    }

    func testCastingStopsItAndTheNextOpeningListensAtOnce() {
        var planner = BluetoothSurveyPlanner(casting: false)
        XCTAssertEqual(open(&planner), .listen(ticket: 1, part: 1))
        XCTAssertEqual(planner.castingChanged(to: true), .stop)
        XCTAssertFalse(planner.isListening)
        XCTAssertEqual(planner.castingChanged(to: true), .none, "已经停了，还在投：没有要做的")
        XCTAssertEqual(planner.castingChanged(to: false), .listenAgain)
        XCTAssertEqual(open(&planner), .listen(ticket: 2, part: 1), "投屏结束是新的起头")
    }

    /// 两段之间开投了（上一段收场了、下一段还没来问）：没有正在听的可停，可这一轮到此为止——回来问也不听。
    func testCastingBetweenPartsEndsTheRound() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        let first = try ticket(open(&planner))
        XCTAssertEqual(planner.finished(first), .again)
        XCTAssertEqual(planner.castingChanged(to: true), .roundOver, "没有正在听的可停，可这一轮到此为止（要记一笔）")
        XCTAssertEqual(planner.castingChanged(to: false), .listenAgain)
        XCTAssertEqual(again(&planner), .no, "投过一回，原来那一轮不接着走")
        XCTAssertEqual(open(&planner), .listen(ticket: 2, part: 1), "投屏结束是新的起头")
    }

    /// 网络上找到车机了：正听着的停掉、这一轮到此为止；车机又不见了是新的起头。
    func testFindingTheCarOnTheNetworkStopsItAndLosingItOpensAgain() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        XCTAssertEqual(planner.carFoundChanged(to: false), .none)
        XCTAssertEqual(open(&planner), .listen(ticket: 1, part: 1))
        XCTAssertEqual(planner.carFoundChanged(to: true), .stop)
        XCTAssertFalse(planner.isListening)
        XCTAssertEqual(planner.carFoundChanged(to: true), .none)
        XCTAssertEqual(again(&planner), .no)
        XCTAssertEqual(planner.carFoundChanged(to: false), .listenAgain)
        XCTAssertEqual(planner.carFoundChanged(to: false), .none)
        XCTAssertEqual(open(&planner), .listen(ticket: 2, part: 1))
        // 两段之间找到的：没有可停的，这一轮也到此为止。
        XCTAssertEqual(planner.finished(2), .again)
        XCTAssertEqual(planner.carFoundChanged(to: true), .roundOver)
        XCTAssertEqual(planner.carFoundChanged(to: false), .listenAgain)
        XCTAssertEqual(again(&planner), .no)
    }

    func testALateFinishFromAStoppedOneDoesNotEndTheNewOne() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        let first = try ticket(open(&planner))
        XCTAssertEqual(planner.castingChanged(to: true), .stop)
        XCTAssertEqual(planner.castingChanged(to: false), .listenAgain)
        let second = try ticket(open(&planner))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(planner.finished(first), .stale)
        XCTAssertTrue(planner.isListening, "早先被停掉的那一段迟到的收场，不把新的一段算成听完了")
        XCTAssertEqual(planner.finished(second), .again)
        XCTAssertFalse(planner.isListening)
    }

    /// 头一次打开、还在引导页上：不听，也不算听过——引导走完那一下就能听。
    func testItDoesNotListenDuringTheIntroductionAndThatDoesNotCount() {
        var planner = BluetoothSurveyPlanner(casting: false)
        XCTAssertEqual(planner.mayListen(opens: true, casting: false, inFront: true, introducing: true), .no)
        XCTAssertFalse(planner.isListening)
        XCTAssertEqual(open(&planner), .listen(ticket: 1, part: 1))
    }

    /// 没听上的那一段（用户还在看系统的许可框、蓝牙关着）：这一轮不再起下一段——不紧接着再试一遍；
    /// 点了允许回到前台（新的起头）马上能听。
    func testOneThatNeverGotToListenEndsTheRound() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        let first = try ticket(open(&planner))
        XCTAssertEqual(planner.finished(first, listened: false), .roundAbandoned)
        XCTAssertEqual(again(&planner), .no, "这一轮不再试")
        XCTAssertEqual(planner.leftForeground(), .none, "没听上的那一轮已经完了，App 记过收尾")
        let second = try ticket(open(&planner))
        // 早先那一段迟到的「没听上」不把这一段算没。
        XCTAssertEqual(planner.finished(first, listened: false), .stale)
        XCTAssertTrue(planner.isListening)
        XCTAssertEqual(planner.finished(second), .again, "听上了的那一段照旧接着起下一段")
        XCTAssertEqual(again(&planner), .listen(ticket: 3, part: 2))
    }

    /// 听着的时候 App 离开了前台：停掉——回到前台马上能再听。两段之间离开前台没有要停的，可这一轮到此为止。
    func testLeavingTheForegroundStopsItAndComingBackListensAtOnce() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        XCTAssertEqual(planner.leftForeground(), .none, "不在一轮里")
        let first = try ticket(open(&planner))
        XCTAssertEqual(planner.leftForeground(), .stop)
        XCTAssertFalse(planner.isListening)
        XCTAssertEqual(planner.leftForeground(), .none, "已经停了")
        let second = try ticket(open(&planner))
        XCTAssertEqual(planner.finished(first), .stale)
        XCTAssertTrue(planner.isListening, "被停掉的那一段迟到的收场，不把新的一段算成听完了")
        XCTAssertEqual(planner.finished(second), .again)
        XCTAssertEqual(planner.leftForeground(), .roundOver, "两段之间：没有要停的，可这一轮到此为止")
        XCTAssertEqual(planner.leftForeground(), .none, "一轮只说一次")
        XCTAssertEqual(again(&planner), .no, "退过后台，那一轮不接着走")
    }

    /// 收尾那一笔记录要带的「这一轮起听过几段」：当场停掉的那一段也算，没听上的不算；正听着来了新的起头、
    /// 接着被打断的，说的还是原来那一轮的数。
    func testItKnowsHowManyPartsTheRoundListenedTo() throws {
        var planner = BluetoothSurveyPlanner(casting: false)
        XCTAssertEqual(planner.partsThisRound, 0)
        _ = try listen(&planner, parts: 40)
        XCTAssertEqual(planner.castingChanged(to: true), .stop)
        XCTAssertEqual(planner.partsThisRound, 40, "当场停掉的那一段也算")
        XCTAssertEqual(planner.castingChanged(to: false), .listenAgain)

        let first = try ticket(open(&planner))
        XCTAssertEqual(planner.partsThisRound, 1, "新的一轮从头数")
        XCTAssertEqual(planner.finished(first, listened: false), .roundAbandoned)
        XCTAssertEqual(planner.partsThisRound, 0, "没听上的那一段不算")

        let granted = try listen(&planner, parts: 3)
        XCTAssertEqual(open(&planner), .no, "正听着来了新的起头")
        XCTAssertEqual(planner.leftForeground(), .stop)
        XCTAssertEqual(planner.partsThisRound, 3, "被打断的还是原来那一轮：说它的数")
        XCTAssertEqual(planner.finished(granted), .stale)

        let second = try listen(&planner, parts: 2)
        XCTAssertEqual(planner.finished(second), .again)
        XCTAssertEqual(planner.mayListen(opens: false, casting: false, inFront: false), .over(.notInFront))
        XCTAssertEqual(planner.partsThisRound, 2)
    }

    func testStartedWhileAlreadyCastingItWaitsForTheCastToEnd() {
        var planner = BluetoothSurveyPlanner(casting: true)
        XCTAssertEqual(planner.castingChanged(to: true), .none)
        XCTAssertEqual(planner.castingChanged(to: false), .listenAgain)
    }
}
