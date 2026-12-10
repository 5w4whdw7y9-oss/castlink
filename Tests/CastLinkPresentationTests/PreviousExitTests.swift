import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 上一次运行在投屏进行中没了下文：下一次启动时认出来、记一笔。
final class PreviousExitTests: XCTestCase {
    private static let info = DiagnosticsInfo(
        app: "0.1.0 (1)", device: "iPhone15,2", system: "iOS 26.1", language: "zh-Hans",
        timeZone: "Asia/Shanghai")

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

    private func record(_ kind: DiagnosticsRecord.Kind, at seconds: Double) -> DiagnosticsRecord {
        DiagnosticsRecord(time: at(seconds), process: .app, kind: kind)
    }

    private func note(_ topic: String, _ fields: KeyValuePairs<String, String> = [:], at seconds: Double)
        -> DiagnosticsRecord
    {
        var record = record(.note, at: seconds)
        record.note = DiagnosticsRecord.Note(
            topic: topic, fields: fields.map { DiagnosticsRecord.Note.Field(name: $0.key, value: $0.value) })
        return record
    }

    // MARK: 认

    func testACastThatStartedAndNeverEndedIsFound() throws {
        let records = [
            record(.launched, at: 0), record(.foreground, at: 0.1),
            note(
                "cast.start", ["n": "1", "source": "carplay.same-device", "peer": "192.168.1.9:8080"], at: 5),
            note("carplay.bridge.started", ["requestedType": "2"], at: 5.2),
            note("carplay.iap2.syn_sent", at: 5.3),
        ]
        let found = try XCTUnwrap(UnfinishedCast.find(in: records))
        XCTAssertEqual(found.number, 1)
        XCTAssertEqual(found.lastTopic, "carplay.iap2.syn_sent", "最后记到哪一步")
        XCTAssertEqual(found.lastAt, at(5.3))
        XCTAssertEqual(found.castMilliseconds, 300)
        XCTAssertEqual(found.state, "foreground")
    }

    func testCastsThatEndedAreNotFound() {
        let ended = [
            record(.launched, at: 0), note("cast.start", ["n": "1"], at: 1),
            note("cast.end", ["n": "1", "cause": "stoppedInApp"], at: 9), record(.background, at: 20),
        ]
        XCTAssertNil(UnfinishedCast.find(in: ended), "投完了再退出：正常")
        XCTAssertNil(UnfinishedCast.find(in: [record(.launched, at: 0), record(.receivers, at: 1)]), "没投过")
        XCTAssertNil(UnfinishedCast.find(in: []))
    }

    func testOnlyTheCastStillOpenAtTheEndCounts() throws {
        let records = [
            record(.launched, at: 0), note("cast.start", ["n": "1"], at: 1),
            note("cast.end", ["n": "1", "cause": "formatChanged"], at: 2),
            note("cast.start", ["n": "2", "by": "format"], at: 2), record(.background, at: 30),
            record(.phase, at: 31),
        ]
        let found = try XCTUnwrap(UnfinishedCast.find(in: records))
        XCTAssertEqual(found.number, 2)
        XCTAssertEqual(found.lastTopic, "phase", "最后一条不是记一笔：写记录的种类")
        XCTAssertEqual(found.castMilliseconds, 29_000)
        XCTAssertEqual(found.state, "background", "退到后台之后没了的")
    }

    /// 文件里有好几次运行时只看最后一次：前一次没收尾的不算到这一次头上。
    func testOnlyTheLastRunInTheRecordsIsLookedAt() {
        let records = [
            record(.launched, at: 0), record(.background, at: 1), note("cast.start", ["n": "1"], at: 2),
            record(.launched, at: 100), record(.receivers, at: 101),
        ]
        XCTAssertNil(UnfinishedCast.find(in: records))
    }

    func testRecordsWithoutAUsableNumberAreIgnored() {
        let records = [
            record(.launched, at: 0), note("cast.start", ["n": "一"], at: 1), note("cast.start", at: 2),
            note("cast.end", ["n": "7"], at: 3),
        ]
        XCTAssertNil(UnfinishedCast.find(in: records))
    }

    /// 带过来的只有我们自己的主题名：上一次的文件里万一有怪东西，也只留字母、数字、点和下划线。
    func testTheLastTopicIsReducedToANameAndNoFieldValuesAreCarriedOver() throws {
        let records = [
            record(.launched, at: 0), note("cast.start", ["n": "3", "peer": "192.168.1.9:8080"], at: 1),
            note(
                "odd topic/with\npin=3939 " + String(repeating: "x", count: 80), ["secret": "hunter2"], at: 2),
        ]
        let found = try XCTUnwrap(UnfinishedCast.find(in: records))
        XCTAssertEqual(found.lastTopic, "oddtopicwithpin3939" + String(repeating: "x", count: 45))
        XCTAssertEqual(found.lastTopic.count, 64)
        let written = found.note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        XCTAssertFalse(written.contains("192.168.1.9"))
        XCTAssertFalse(written.contains("hunter2"))
        XCTAssertEqual(
            found.note.fields.map(\.name),
            ["unclean", "during", "n", "last", "lastAt", "castMs", "state", "willTerminate"])
        XCTAssertEqual(found.note.fields[0].value, "1")
        XCTAssertEqual(found.note.fields[1].value, "cast")
        XCTAssertEqual(found.note.fields[2].value, "3")
        XCTAssertEqual(found.note.fields[5].value, "1000")
        XCTAssertEqual(found.note.fields[6].value, "unknown", "那次运行没记过前台后台")
        XCTAssertEqual(found.note.fields[7].value, "0", "那次运行没记过系统的「要结束了」")
    }

    // MARK: 系统通知过「要结束了」没有

    /// 进程结束前系统通知过（用户划掉、系统正常收掉）：那一次运行的末尾有一笔 `app.terminating`。
    func testARunThatWasToldToTerminateSaysSo() throws {
        let records = [
            record(.launched, at: 0), record(.foreground, at: 0.1), note("cast.start", ["n": "4"], at: 5),
            record(.background, at: 30), note("cast.keepalive.task", ["state": "started"], at: 30.1),
            note("app.terminating", at: 30.4),
        ]
        let found = try XCTUnwrap(UnfinishedCast.find(in: records))
        XCTAssertTrue(found.wasToldToTerminate)
        XCTAssertEqual(found.note.fields.last.map { "\($0.name)=\($0.value)" }, "willTerminate=1")
        XCTAssertEqual(found.lastTopic, "app.terminating", "最后一条就是这一笔：`last` 照实写")
        XCTAssertEqual(found.castMilliseconds, 25_400)
        XCTAssertEqual(found.state, "background")
    }

    /// 没有那一笔的（闪退、被杀，或者那一次是还不记这一笔的旧版）：`willTerminate=0`。
    func testARunThatJustStoppedWasNotTold() throws {
        let records = [
            record(.launched, at: 0), note("cast.start", ["n": "4"], at: 5), record(.background, at: 30),
        ]
        let found = try XCTUnwrap(UnfinishedCast.find(in: records))
        XCTAssertFalse(found.wasToldToTerminate)
        XCTAssertEqual(found.note.fields.last.map { "\($0.name)=\($0.value)" }, "willTerminate=0")
    }

    /// 只看最后一次运行：更早那一次被通知过，不算到这一次头上。
    func testBeingToldInAnEarlierRunDoesNotCount() throws {
        let records = [
            record(.launched, at: 0), note("cast.start", ["n": "1"], at: 1), note("app.terminating", at: 2),
            record(.launched, at: 100), note("cast.start", ["n": "1"], at: 101), record(.phase, at: 102),
        ]
        let found = try XCTUnwrap(UnfinishedCast.find(in: records))
        XCTAssertEqual(found.lastTopic, "phase")
        XCTAssertFalse(found.wasToldToTerminate)
    }

    /// 没在投的时候被通知要结束：不算「投着的时候没了」，照旧什么都不记。
    func testBeingToldWhileNotCastingIsNotAnUnfinishedCast() {
        let records = [
            record(.launched, at: 0), note("cast.start", ["n": "1"], at: 1),
            note("cast.end", ["n": "1", "cause": "stoppedInApp"], at: 2), note("app.terminating", at: 3),
        ]
        XCTAssertNil(UnfinishedCast.find(in: records))
    }

    /// 记那一笔：一条没有字段的 `app.terminating`，**先交给存储、再等它写完**才回来（之后进程就没了）。
    func testNotingTerminationAppendsOneFieldlessNoteAndThenWaitsForTheStore() {
        let store = OrderedStore()
        UnfinishedCast.noteTerminating(in: store, at: at(7))
        XCTAssertEqual(store.calls, ["append app.terminating", "flush"])
        let written = store.appended.first
        XCTAssertEqual(written?.kind, .note)
        XCTAssertEqual(written?.process, .app)
        XCTAssertEqual(written?.time, at(7))
        XCTAssertEqual(written?.note?.fields, [])
        XCTAssertEqual(UnfinishedCast.terminatingTopic, "app.terminating")
    }

    // MARK: 记

    private func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "castlink-previous-exit-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// 一次运行：启动、到前台、开始投屏，记了几笔之后进程就没了（没有 `cast.end`）。
    private func runThatDiesWhileCasting(in directory: URL) {
        let store = FileDiagnosticsStore(directory: directory, name: "app")
        let recorder = DiagnosticsRecorder(store: store, now: { self.at(0) })
        recorder.launched(Self.info)
        recorder.lifecycle(foreground: true)
        store.append(note("cast.start", ["n": "1", "source": "carplay.same-device"], at: 3))
        store.append(note("carplay.bridge.first_inbound", ["bytes": "9"], at: 3.5))
        store.flush()
    }

    func testTheNextLaunchNotesThatThePreviousRunDiedWhileCasting() throws {
        let directory = temporaryDirectory()
        runThatDiesWhileCasting(in: directory)

        let store = FileDiagnosticsStore(directory: directory, name: "app")
        // 组合根在界面起来之前就可能记了几笔（读身份文件）：它们是这一次的，不算进上一次。
        store.append(note("carplay.identity", ["status": "imported"], at: 60))
        DiagnosticsRecorder(store: store, now: { self.at(61) }).launched(Self.info)
        store.flush()

        let thisRun = store.records().filter { $0.time >= at(60) }
        XCTAssertEqual(thisRun.map(\.kind), [.note, .launched, .note])
        let exit = try XCTUnwrap(thisRun.last?.note)
        XCTAssertEqual(exit.topic, "app.previous_exit")
        XCTAssertEqual(
            exit.fields.map { "\($0.name)=\($0.value)" },
            [
                "unclean=1", "during=cast", "n=1", "last=carplay.bridge.first_inbound",
                "lastAt=2027-01-15T08:00:03.500Z", "castMs=500", "state=foreground", "willTerminate=0",
            ])
    }

    /// 整条走一遍：投着时系统通知要结束（只叫了 `noteTerminating`，没人另外等存储写完），进程就没了；
    /// 下一次启动读得到那一笔，`app.previous_exit` 带 `willTerminate=1`。
    func testTheNextLaunchSeesThatThePreviousRunWasToldToTerminate() throws {
        let directory = temporaryDirectory()
        let dying = FileDiagnosticsStore(directory: directory, name: "app")
        DiagnosticsRecorder(store: dying, now: { self.at(0) }).launched(Self.info)
        dying.append(note("cast.start", ["n": "2"], at: 3))
        UnfinishedCast.noteTerminating(in: dying, at: at(9))

        let store = FileDiagnosticsStore(directory: directory, name: "app")
        DiagnosticsRecorder(store: store, now: { self.at(61) }).launched(Self.info)
        store.flush()
        let exit = try XCTUnwrap(store.records().last?.note)
        XCTAssertEqual(
            exit.fields.map { "\($0.name)=\($0.value)" },
            [
                "unclean=1", "during=cast", "n=2", "last=app.terminating", "lastAt=2027-01-15T08:00:09.000Z",
                "castMs=6000", "state=unknown", "willTerminate=1",
            ])
    }

    func testACleanPreviousRunAFirstLaunchAndAStoreWithoutRunsNoteNothing() {
        let directory = temporaryDirectory()
        let first = FileDiagnosticsStore(directory: directory, name: "app")
        DiagnosticsRecorder(store: first, now: { self.at(0) }).launched(Self.info)
        first.append(note("cast.start", ["n": "1"], at: 1))
        first.append(note("cast.end", ["n": "1", "cause": "stoppedInApp"], at: 2))
        first.flush()
        XCTAssertEqual(
            first.records().compactMap(\.note).filter { $0.topic == "app.previous_exit" }, [], "头一次打开")

        let second = FileDiagnosticsStore(directory: directory, name: "app")
        DiagnosticsRecorder(store: second, now: { self.at(10) }).launched(Self.info)
        second.flush()
        XCTAssertFalse(
            second.records().contains { $0.note?.topic == "app.previous_exit" }, "上一次投完了才退出的")

        let memory = InMemoryDiagnosticsStore()
        memory.append(note("cast.start", ["n": "1"], at: 1))
        DiagnosticsRecorder(store: memory, now: { self.at(2) }).launched(Self.info)
        XCTAssertFalse(memory.records().contains { $0.note?.topic == "app.previous_exit" }, "只在内存里的没有上一次")
    }

    /// 只记一次：再下一次启动时，上一次（它自己正常）不再提更早的那一次。
    func testItIsNotedOnlyOnTheLaunchRightAfter() {
        let directory = temporaryDirectory()
        runThatDiesWhileCasting(in: directory)
        let second = FileDiagnosticsStore(directory: directory, name: "app")
        DiagnosticsRecorder(store: second, now: { self.at(60) }).launched(Self.info)
        second.flush()
        let third = FileDiagnosticsStore(directory: directory, name: "app")
        DiagnosticsRecorder(store: third, now: { self.at(120) }).launched(Self.info)
        third.flush()
        let notedInThird = third.records().filter {
            $0.time >= at(120) && $0.note?.topic == "app.previous_exit"
        }
        XCTAssertTrue(notedInThird.isEmpty)
    }

    /// 未捕获的异常可能就出在写记录的那条线上，处理函数里要「等记录写完」再让进程退出：在那条线上等它自己
    /// 会永远等不到，App 就不是退出而是卡死。在那条线上调这几个要立刻回来；另一个存储的不受影响，照常等。
    func testWaitingForTheStoreFromItsOwnWritingQueueDoesNotHang() {
        let store = FileDiagnosticsStore(directory: temporaryDirectory(), name: "app")
        let other = FileDiagnosticsStore(directory: temporaryDirectory(), name: "app")
        store.append(note("cast.start", ["n": "1"], at: 1))
        let returned = expectation(description: "在写记录的队列上调，回来了")
        let seen = Seen()
        let another = note("cast.start", ["n": "7"], at: 2)
        store.performOnWritingQueue {
            store.flush()
            seen.records = store.records().count
            seen.previous = store.previousRunRecords().count
            other.append(another)
            other.flush()
            seen.others = other.records().count
            returned.fulfill()
        }
        wait(for: [returned], timeout: 10)
        XCTAssertEqual(seen.records, 1)
        XCTAssertEqual(seen.previous, 0)
        XCTAssertEqual(seen.others, 1, "别的存储照常等到写完")
    }
}

/// 记下被叫的先后的存储：`noteTerminating` 要先交记录、再等写完。
private final class OrderedStore: DiagnosticsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var said: [String] = []
    private var stored: [DiagnosticsRecord] = []

    var calls: [String] { lock.withLock { said } }
    var appended: [DiagnosticsRecord] { lock.withLock { stored } }

    func append(_ record: DiagnosticsRecord) {
        lock.withLock {
            said.append("append \(record.note?.topic ?? record.kind.rawValue)")
            stored.append(record)
        }
    }

    func records() -> [DiagnosticsRecord] { appended }

    func flush() {
        lock.withLock { said.append("flush") }
    }

    func removeAll() {
        lock.withLock {
            said.append("removeAll")
            stored = []
        }
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    var records: Int? {
        get { lock.withLock { counts["records"] } }
        set { lock.withLock { counts["records"] = newValue } }
    }
    var previous: Int? {
        get { lock.withLock { counts["previous"] } }
        set { lock.withLock { counts["previous"] = newValue } }
    }
    var others: Int? {
        get { lock.withLock { counts["others"] } }
        set { lock.withLock { counts["others"] = newValue } }
    }
}
