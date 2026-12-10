import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 设置 › 诊断信息 ›「清空诊断信息」：各存储删空，记录器随即从头记。
final class DiagnosticsClearingTests: XCTestCase {
    private static let info = DiagnosticsInfo(
        app: "0.1.0 (1)", device: "iPhone15,2", system: "iOS 26.1", language: "zh-Hans",
        timeZone: "Asia/Shanghai")

    /// 每次取一个往后 0.1 秒的时刻：记录的先后看得出来，又不依赖真实时间。
    private final class Ticks: @unchecked Sendable {
        private let lock = NSLock()
        private var next = Date(timeIntervalSince1970: 1_800_000_000)
        func now() -> Date {
            lock.withLock {
                defer { next += 0.1 }
                return next
            }
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "castlink-diagnostics-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func record(_ kind: DiagnosticsRecord.Kind, at seconds: Double) -> DiagnosticsRecord {
        DiagnosticsRecord(
            time: Date(timeIntervalSince1970: 1_800_000_000 + seconds), process: .app, kind: kind)
    }

    func testTheInMemoryStoreIsEmptiedAndKeepsRecordingAfterwards() {
        let store = InMemoryDiagnosticsStore()
        store.append(record(.launched, at: 0))
        store.append(record(.foreground, at: 1))
        store.removeAll()
        XCTAssertEqual(store.records(), [])
        store.append(record(.background, at: 2))
        XCTAssertEqual(store.records().map(\.kind), [.background])
    }

    func testTheFileStoreDeletesEveryFileOfBothStreamsAndStartsOver() throws {
        let directory = try temporaryDirectory()
        // 先攒出每一种文件：前几次运行的（上一份、再往前的三份）、这一次的，事件和速率汇总两路。
        for run in 0..<4 {
            let earlier = FileDiagnosticsStore(directory: directory, name: "app")
            earlier.append(record(.launched, at: Double(run * 10)))
            earlier.append(record(.throughput, at: Double(run * 10 + 1)))
            earlier.flush()
        }
        let store = FileDiagnosticsStore(directory: directory, name: "app")
        store.append(record(.launched, at: 100))
        store.append(record(.throughput, at: 101))
        store.flush()
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(
            before,
            [
                "app.jsonl", "app.periodic.jsonl", "app.periodic.previous.2.jsonl",
                "app.periodic.previous.3.jsonl", "app.periodic.previous.4.jsonl",
                "app.periodic.previous.jsonl",
                "app.previous.2.jsonl", "app.previous.3.jsonl", "app.previous.4.jsonl", "app.previous.jsonl",
            ], "清之前十份文件都在")
        XCTAssertEqual(store.records().count, 5 + 5, "两路都留着五次运行的")

        // 清的那一下前面还排着一条没写完的：先写完再删，不会删完又被它写回来。
        store.append(record(.foreground, at: 102))
        store.removeAll()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [], "一份不剩")
        XCTAssertEqual(store.records(), [])
        XCTAssertEqual(store.previousRunRecords(), [])

        // 之后照常写，从头记；两路都写得进去。
        store.append(record(.launched, at: 110))
        store.append(record(.throughput, at: 111))
        XCTAssertEqual(store.records().map(\.kind), [.launched, .throughput])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["app.jsonl", "app.periodic.jsonl"])
    }

    func testWritingRightAfterClearingAnAlmostFullFileLeavesNoStrayPreviousFile() throws {
        // 差一点就写满的时候清空，接着再写：记录在这一次的文件里，不冒出一份「上一份」。
        let directory = try temporaryDirectory()
        let store = FileDiagnosticsStore(directory: directory, name: "app", maxBytes: 600)
        // 先量一条占多少字节，再写到只差不到一条就满。
        store.append(record(.foreground, at: 0))
        store.flush()
        let current = directory.appendingPathComponent("app.jsonl")
        let line = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: current.path)[.size] as? Int)
        let fits = 600 / line
        XCTAssertGreaterThan(fits, 2)
        for index in 1..<fits { store.append(record(.foreground, at: Double(index))) }
        store.flush()
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path), ["app.jsonl"], "还没满：没挪")
        store.removeAll()
        store.append(record(.foreground, at: 10))
        store.append(record(.foreground, at: 11))
        XCTAssertEqual(store.records().map(\.kind), [.foreground, .foreground])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path), ["app.jsonl"],
            "没有被当成写满了往前挪")
    }

    func testAfterClearingTheRecorderStartsOverWithALaunchRecordAndSaysItWasCleared() async throws {
        let world = try await DemoWorld.freeze(at: .carNearby)
        let store = InMemoryDiagnosticsStore()
        let ticks = Ticks()
        let recorder = DiagnosticsRecorder(store: store, now: ticks.now)
        let snapshot = await world.controller.snapshot
        recorder.launched(Self.info)
        recorder.record(snapshot)
        XCTAssertEqual(store.records().map(\.kind), [.launched, .receivers, .addresses, .settings, .source])
        recorder.record(snapshot)
        XCTAssertEqual(store.records().count, 5, "没变就不记")

        store.removeAll()
        recorder.cleared(Self.info)
        let after = store.records()
        XCTAssertEqual(after.map(\.kind), [.launched, .note])
        XCTAssertEqual(after.first?.info, Self.info, "版本、机型还在：之后导出的文件认得出是哪一版写的")
        XCTAssertEqual(after.last?.note?.topic, "diagnostics.cleared")
        XCTAssertEqual(DiagnosticsRecorder.clearedTopic, "diagnostics.cleared")

        // 记着的「上一份快照」都忘了：同一份快照再来，车机清单、本机地址、设置、内容源重新各记一条。
        recorder.record(snapshot)
        XCTAssertEqual(
            store.records().map(\.kind), [.launched, .note, .receivers, .addresses, .settings, .source])
        recorder.record(snapshot)
        XCTAssertEqual(store.records().count, 6)
    }

    func testAfterClearingTheEndingOfTheCastThatWasDeletedIsNotRecordedAgain() async throws {
        // 快照里一直带着「上一次投屏是怎么结束的」。清空之后同一份快照再来：清掉的那一遍的「会话结束」不能又冒出来
        // ——不然刚清空的「投屏记录」里凭空多一条没头没尾的。
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        let snapshot = await world.controller.snapshot
        XCTAssertNotNil(snapshot.lastEnding)
        recorder.launched(Self.info)
        recorder.record(snapshot)
        XCTAssertEqual(store.records().filter { $0.kind == .sessionEnded }.count, 1)

        store.removeAll()
        recorder.cleared(Self.info)
        recorder.record(snapshot)
        XCTAssertEqual(store.records().filter { $0.kind == .sessionEnded }, [], "清掉的那一遍的结束不再记")
        XCTAssertEqual(store.records().prefix(2).map(\.kind), [.launched, .note])
    }
}

/// 导出的诊断文件放哪、留到什么时候（`DiagnosticsExports`）：导出过的
/// 文件原来留在临时目录里没人管，「清空诊断信息」也不带它们。
final class DiagnosticsExportsTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "castlink-exports-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func write(_ url: URL, modified: Date? = nil) throws {
        try Data("{}".utf8).write(to: url)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
    }

    private func names(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    /// 导出的文件写进临时目录下自己的子目录（没有就建），名字照给的。
    func testAnExportGoesIntoItsOwnDirectory() throws {
        let temporary = try temporaryDirectory()
        let url = try DiagnosticsExports.location(
            for: "castlink-diagnostics-20270115-170000.json", in: temporary)
        XCTAssertEqual(url.lastPathComponent, "castlink-diagnostics-20270115-170000.json")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, DiagnosticsExports.directoryName)
        XCTAssertEqual(url.deletingLastPathComponent().deletingLastPathComponent().path, temporary.path)
        try write(url)
        XCTAssertEqual(names(in: temporary), [DiagnosticsExports.directoryName])
        // 紧接着再导出一份：刚才那一份写下还不到一分钟，留着（系统可能还在读它）。
        let second = try DiagnosticsExports.location(
            for: "castlink-diagnostics-20270115-170005.json", in: temporary)
        try write(second)
        XCTAssertEqual(
            names(in: DiagnosticsExports.directory(in: temporary)),
            ["castlink-diagnostics-20270115-170000.json", "castlink-diagnostics-20270115-170005.json"])
    }

    /// 每次导出把以前导出的删掉，只留写下还不到一分钟的（系统可能还在读它）。以前的版本直接写在临时目录里的那几份
    /// 一样算。
    func testEarlierExportsAreDroppedAtTheNextExportExceptThoseWrittenWithinTheLastMinute() throws {
        XCTAssertEqual(DiagnosticsExports.keptFor, 60)
        let temporary = try temporaryDirectory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let inside = DiagnosticsExports.directory(in: temporary)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try write(inside.appendingPathComponent("castlink-diagnostics-old.json"), modified: now - 61)
        try write(inside.appendingPathComponent("castlink-diagnostics-recent.json"), modified: now - 59)
        try write(
            temporary.appendingPathComponent("castlink-diagnostics-legacy-old.json"), modified: now - 7200)
        try write(
            temporary.appendingPathComponent("castlink-diagnostics-legacy-recent.json"), modified: now - 5)

        let url = try DiagnosticsExports.location(
            for: "castlink-diagnostics-new.json", in: temporary, now: now)
        try write(url)
        XCTAssertEqual(
            names(in: inside), ["castlink-diagnostics-new.json", "castlink-diagnostics-recent.json"])
        XCTAssertEqual(
            names(in: temporary),
            [DiagnosticsExports.directoryName, "castlink-diagnostics-legacy-recent.json"])
    }

    /// 「清空诊断信息」：导出过的都删掉——子目录里的、以前直接写在临时目录里的；别的东西不碰（别的名字、
    /// 不是 `.json` 的、同样开头的目录）。
    func testClearingRemovesEveryExportAndNothingElse() throws {
        let temporary = try temporaryDirectory()
        let inside = DiagnosticsExports.directory(in: temporary)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try write(inside.appendingPathComponent("castlink-diagnostics-20270115-170000.json"))
        try write(inside.appendingPathComponent("castlink-diagnostics-20270115-170005-cast-080439.json"))
        try write(temporary.appendingPathComponent("castlink-diagnostics-20270114-090000.json"))
        try write(temporary.appendingPathComponent("someone-elses.json"))
        try write(temporary.appendingPathComponent("castlink-diagnostics-notes.txt"))
        let lookalike = temporary.appendingPathComponent("castlink-diagnostics-ABCDEF.json")
        try FileManager.default.createDirectory(at: lookalike, withIntermediateDirectories: true)
        try write(lookalike.appendingPathComponent("kept.txt"))

        XCTAssertEqual(DiagnosticsExports.removeAll(in: temporary), 3)
        XCTAssertEqual(
            names(in: temporary),
            ["castlink-diagnostics-ABCDEF.json", "castlink-diagnostics-notes.txt", "someone-elses.json"])
        XCTAssertEqual(names(in: lookalike), ["kept.txt"])
        // 再清一次、目录根本不在：都是 0，不出错。
        XCTAssertEqual(DiagnosticsExports.removeAll(in: temporary), 0)
        XCTAssertEqual(
            DiagnosticsExports.removeAll(in: temporary.appendingPathComponent("does-not-exist")), 0)
        // 清空之后照样能导出。
        let url = try DiagnosticsExports.location(for: "castlink-diagnostics-again.json", in: temporary)
        try write(url)
        XCTAssertEqual(names(in: inside), ["castlink-diagnostics-again.json"])
    }
}
