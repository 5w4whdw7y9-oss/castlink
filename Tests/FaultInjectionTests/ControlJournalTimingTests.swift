import CarPlayPairing
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback
@testable import CarPlayReceiverControl

/// 控制连接的流水账里每条请求的 `ms`：我们这头处理这一条用了多少毫秒。
///
/// 配对里有几步是大数运算，手机上要算多久没量过。真机要是停在配对上，看这个数分得清是我们算得慢、
/// 还是手机不认。这里用自己拨的时钟验它量的是哪一段：从收齐请求的那一段字节交给协议内核起，到这条请求
/// 处理完；等手机、等网络的时间不算。
///
/// （放在这个测试包里是因为要自己造协议内核的回调参数，得能看到那个模块里面。）
final class ControlJournalTimingTests: XCTestCase {
    private typealias Event = CarPlayReceiverControl.TraceEvent

    private func event(
        _ method: String = "POST", _ path: String = "/pair-setup", status: Int? = 200,
        setup: PairSetupServer.Stage = .expectM3
    ) -> Event {
        Event(
            method: method, path: path, status: status, requestBytes: 6, responseBytes: 409, encrypted: false,
            pairSetupStage: setup, pairVerifyStage: .expectM1, authSetupCompleted: false, error: nil)
    }

    private func requests(_ notes: RecordingNotes) -> [String] {
        notes.notes(about: "carplay.receiver.request").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 从交给协议内核到处理完隔了多久，就记多久；写在这一笔的最后。
    func testARequestNotesHowLongItTookToServe() {
        let (notes, clock) = (RecordingNotes(), VirtualClock())
        let journal = ControlJournal(notes: notes, connection: 1, clock: clock)
        clock.advance(by: .seconds(100))

        journal.began()
        clock.advance(by: .milliseconds(1840))
        journal.served(event())
        journal.began()
        clock.advance(by: .milliseconds(3))
        journal.served(event("GET", "/info"))
        XCTAssertEqual(
            requests(notes),
            [
                "conn=1 n=1 method=POST path=/pair-setup status=200 in=6 out=409 enc=0 next=expectM3 ms=1840",
                "conn=1 n=2 method=GET path=/info status=200 in=6 out=409 enc=0 ms=3",
            ])
    }

    /// 不到一毫秒记 0；毫秒以下的零头舍掉。
    func testLessThanAMillisecondIsZero() {
        let (notes, clock) = (RecordingNotes(), VirtualClock())
        let journal = ControlJournal(notes: notes, connection: 1, clock: clock)
        journal.began()
        clock.advance(by: TimeSpan(nanos: 999_999))
        journal.served(event("GET", "/info"))
        journal.began()
        clock.advance(by: TimeSpan(nanos: 2_999_999))
        journal.served(event("GET", "/info"))
        journal.began()
        journal.served(event("GET", "/info"))
        XCTAssertEqual(
            requests(notes).map { $0.components(separatedBy: " ").last }, ["ms=0", "ms=2", "ms=0"])
    }

    /// 一段字节里连着两条请求：第二条从第一条处理完起算。
    func testASecondRequestInTheSameChunkIsTimedFromTheEndOfTheFirst() {
        let (notes, clock) = (RecordingNotes(), VirtualClock())
        let journal = ControlJournal(notes: notes, connection: 1, clock: clock)
        journal.began()
        clock.advance(by: .milliseconds(5))
        journal.served(event("OPTIONS", "*"))
        clock.advance(by: .milliseconds(12))
        journal.served(event("GET", "/info"))
        XCTAssertEqual(requests(notes).map { $0.components(separatedBy: " ").last }, ["ms=5", "ms=12"])
    }

    /// 一条请求分两段到：等后一半的那段时间不算我们的，从收齐的那一段起算。
    func testWaitingForTheRestOfARequestIsNotCounted() {
        let (notes, clock) = (RecordingNotes(), VirtualClock())
        let journal = ControlJournal(notes: notes, connection: 1, clock: clock)
        journal.began()
        clock.advance(by: .seconds(3))
        journal.began()
        clock.advance(by: .milliseconds(4))
        journal.served(event())
        XCTAssertEqual(requests(notes).map { $0.components(separatedBy: " ").last }, ["ms=4"])
    }

    /// 没给时钟、或者从没说过「开始」：不记这一项，别的照旧。
    func testWithoutAClockOrAStartNothingIsTimed() {
        let notes = RecordingNotes()
        let unclocked = ControlJournal(notes: notes, connection: 1)
        unclocked.began()
        unclocked.served(event())
        let clock = VirtualClock()
        let unstarted = ControlJournal(notes: notes, connection: 2, clock: clock)
        clock.advance(by: .milliseconds(9))
        unstarted.served(event())
        XCTAssertEqual(
            requests(notes),
            [
                "conn=1 n=1 method=POST path=/pair-setup status=200 in=6 out=409 enc=0 next=expectM3",
                "conn=2 n=1 method=POST path=/pair-setup status=200 in=6 out=409 enc=0 next=expectM3",
            ])
    }

    /// 被拒的请求（没有状态码）一样记用了多久。
    func testARefusedRequestIsTimedToo() {
        let (notes, clock) = (RecordingNotes(), VirtualClock())
        let journal = ControlJournal(notes: notes, connection: 1, clock: clock)
        journal.began()
        clock.advance(by: .milliseconds(2))
        journal.served(event("SETUP", "rtsp://10.0.0.1/1", status: nil))
        XCTAssertEqual(
            requests(notes), ["conn=1 n=1 method=SETUP path=rtsp: status=refused in=6 out=409 enc=0 ms=2"])
    }

    /// 头 48 条之后正常的请求不再逐条记，但计时照走：后面记下来的那一条量的还是它自己那一段。
    func testRequestsThatAreNoLongerNotedStillMoveTheTimer() {
        let (notes, clock) = (RecordingNotes(), VirtualClock())
        let journal = ControlJournal(notes: notes, connection: 1, clock: clock)
        journal.began()
        for _ in 0..<ControlJournal.detailed {
            clock.advance(by: .milliseconds(1))
            journal.served(event("POST", "/command"))
        }
        // 第 49 条正常：不记。第 50 条答了 501：记，量的是它自己的 7 毫秒，不是连上一条的 57。
        clock.advance(by: .milliseconds(50))
        journal.served(event("POST", "/command"))
        clock.advance(by: .milliseconds(7))
        journal.served(event("POST", "/fp-setup", status: 501))
        let noted = requests(notes)
        XCTAssertEqual(noted.count, ControlJournal.detailed + 1)
        XCTAssertEqual(
            noted.last, "conn=1 n=50 method=POST path=/fp-setup status=501 in=6 out=409 enc=0 ms=7")
        XCTAssertTrue(noted.dropLast().allSatisfy { $0.hasSuffix(" ms=1") })
    }

    private func ended(_ notes: RecordingNotes) -> [String] {
        notes.notes(about: "carplay.receiver.control").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 出了画面之后手机每两秒一条 `/feedback`（真手机的日志里是这样）：只逐条记头两条，其余只数数，
    /// 收场那一笔说一共来过几条。
    func testFeedbackIsNotedTwiceAndCountedAfterThat() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 1)
        journal.served(event("RECORD", "rtsp://10.0.0.1/1"))
        for _ in 0..<100 { journal.served(event("POST", "/feedback")) }
        journal.served(event("TEARDOWN", "rtsp://10.0.0.1/1"))
        journal.ended(call: 1, why: "disconnected")
        XCTAssertEqual(
            requests(notes),
            [
                "conn=1 n=1 method=RECORD path=rtsp: status=200 in=6 out=409 enc=0",
                "conn=1 n=2 method=POST path=/feedback status=200 in=6 out=409 enc=0",
                "conn=1 n=3 method=POST path=/feedback status=200 in=6 out=409 enc=0",
                "conn=1 n=102 method=TEARDOWN path=rtsp: status=200 in=6 out=409 enc=0",
            ])
        XCTAssertEqual(
            ended(notes),
            ["event=ended conn=1 call=1 requests=102 feedback=100 notImplemented=0 why=disconnected"])
    }

    /// 只数数的那些 `/feedback` 不占逐条记的名额：夹着几百条 `/feedback`，别的请求照样记满 48 条才停。
    func testFeedbackDoesNotUseUpTheDetailedBudget() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 1)
        for _ in 0..<(ControlJournal.detailed + 5) {
            for _ in 0..<10 { journal.served(event("POST", "/feedback")) }
            journal.served(event("POST", "/command"))
        }
        let noted = requests(notes)
        let commands = noted.filter { $0.contains("path=/command") }
        XCTAssertEqual(commands.count, ControlJournal.detailed - ControlJournal.feedbackDetailed)
        XCTAssertEqual(noted.count, ControlJournal.detailed)
        XCTAssertEqual(ControlJournal.feedbackDetailed, 2)
    }

    /// 没答成 200 的 `/feedback` 不算在里面：照别的不正常的请求一样逐条记。
    func testAFeedbackThatWasNotAnsweredNormallyIsNotedLikeAnyOtherOddRequest() {
        let notes = RecordingNotes()
        let journal = ControlJournal(notes: notes, connection: 1)
        for _ in 0..<5 { journal.served(event("POST", "/feedback")) }
        journal.served(event("POST", "/feedback", status: nil))
        journal.ended(call: 1, why: "refused POST /feedback: malformed")
        XCTAssertEqual(
            requests(notes).last, "conn=1 n=6 method=POST path=/feedback status=refused in=6 out=409 enc=0")
        XCTAssertEqual(requests(notes).count, 3)
        XCTAssertEqual(
            ended(notes),
            [
                "event=ended conn=1 call=1 requests=6 feedback=5 notImplemented=0 "
                    + "why=refused POST /feedback: malformed"
            ])
    }
}
