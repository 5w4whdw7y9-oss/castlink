import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 「记一笔」端口本身：一笔的形状、仿真记录器、运行环境上的入口。
final class DiagnosticNotesTests: XCTestCase {
    func testANoteKeepsItsFieldsInTheOrderWritten() {
        let note = DiagnosticNote(
            "easyconn.invite", ["host": "192.168.43.77", "status": "true", "attempt": "2"])
        XCTAssertEqual(note.topic, "easyconn.invite")
        XCTAssertEqual(note.fields.map(\.name), ["host", "status", "attempt"])
        XCTAssertEqual(note["status"], "true")
        XCTAssertNil(note["missing"])
        XCTAssertEqual(DiagnosticNote("link.lost").fields, [], "可以只有主题")

        // 同名的两项都留着，取的时候给第一个。
        let repeated = DiagnosticNote(topic: "t", fields: [.init("k", "first"), .init("k", "second")])
        XCTAssertEqual(repeated.fields.count, 2)
        XCTAssertEqual(repeated["k"], "first")
        XCTAssertEqual(
            DiagnosticNote("t", ["a": "1"]), DiagnosticNote(topic: "t", fields: [.init("a", "1")]), "两种写法等价")
    }

    func testTheRecorderKeepsNotesInArrivalOrder() {
        let recorder = RecordingNotes()
        recorder.note("a", ["n": "1"])
        recorder.note("b")
        recorder.note("a", ["n": "2"])
        XCTAssertEqual(recorder.topics, ["a", "b", "a"])
        XCTAssertEqual(recorder.notes(about: "a").map { $0["n"] }, ["1", "2"])
        XCTAssertEqual(recorder.notes(about: "c"), [])
    }

    /// 插件会从各自的任务里记：同时来也一笔不丢。
    func testNotesFromManyTasksAtOnceAreAllKept() async {
        let recorder = RecordingNotes()
        await withTaskGroup(of: Void.self) { group in
            for task in 0..<16 {
                group.addTask {
                    for index in 0..<250 { recorder.note("t\(task)", ["i": "\(index)"]) }
                }
            }
        }
        XCTAssertEqual(recorder.notes.count, 4_000)
        for task in 0..<16 {
            XCTAssertEqual(
                recorder.notes(about: "t\(task)").map { $0["i"] }, (0..<250).map { "\($0)" }, "同一个任务记的先后不乱")
        }
    }

    func testTheRuntimeEnvironmentForwardsNotesOrDropsThem() {
        let recorder = RecordingNotes()
        let with = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(), notes: recorder)
        with.note("encoder.open", ["size": "1904x672"])
        XCTAssertEqual(recorder.notes, [DiagnosticNote("encoder.open", ["size": "1904x672"])])

        // 没接记录器：调了也没事。
        let without = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        XCTAssertNil(without.notes)
        without.note("encoder.open", ["size": "1904x672"])
    }
}
