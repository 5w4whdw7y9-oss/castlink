#if canImport(Darwin)
import CastLinkPorts
import Foundation
import SystemRuntime
import XCTest

/// `DeviceConditionWatcher` 对着这台机器真的系统读一次：开始看的那一刻温控和电量各记一笔，写的是认得的词。
/// 「变了才记」的规矩在 `DeviceConditionLogTests` 里（Linux 上也跑）；系统什么时候发通知这里造不出来。
final class DeviceConditionWatcherTests: XCTestCase {
    private final class Notebook: DiagnosticNotes, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [DiagnosticNote] = []
        func record(_ note: DiagnosticNote) { lock.withLock { recorded.append(note) } }
        var notes: [DiagnosticNote] { lock.withLock { recorded } }
    }

    @MainActor
    func testStartingNotesTheCurrentConditionOnce() {
        let notebook = Notebook()
        let watcher = DeviceConditionWatcher(notes: notebook)
        watcher.start()
        watcher.start()

        let thermal = notebook.notes.filter { $0.topic == DeviceConditionLog.thermalTopic }
        XCTAssertEqual(thermal.count, 1)
        XCTAssertTrue(
            ["nominal", "fair", "serious", "critical"].contains(thermal.first?["state"] ?? ""),
            "\(thermal)")

        let battery = notebook.notes.filter { $0.topic == DeviceConditionLog.batteryTopic }
        XCTAssertEqual(battery.count, 1)
        let level = battery.first?["level"] ?? ""
        XCTAssertTrue(level == "unknown" || (0...100).contains(Int(level) ?? -1), "\(battery)")
        XCTAssertTrue(
            ["unplugged", "charging", "full", "unknown"].contains(battery.first?["state"] ?? ""),
            "\(battery)")
    }

    @MainActor
    func testOnAMacTheBatteryIsReportedAsUnreadable() {
        let read = DeviceConditionWatcher.current()
        XCTAssertNotEqual(read.thermal, .unknown)
        #if !os(iOS)
        XCTAssertNil(read.batteryPercent)
        XCTAssertEqual(read.power, .unknown)
        #endif
    }
}
#endif
