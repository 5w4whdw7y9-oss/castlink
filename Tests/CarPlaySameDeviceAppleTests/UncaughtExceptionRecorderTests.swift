import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlaySameDeviceApple

final class UncaughtExceptionRecorderTests: XCTestCase {
    func testUnrecognizedSelectorIsExtractedWithoutPointerOrInstanceDescription() {
        let instanceReason =
            "-[FakeExampleService handleSample:reply:]: unrecognized selector sent to instance 0x104a8c320"
        XCTAssertEqual(
            UncaughtExceptionRecorder.extractUnrecognizedSelector(from: instanceReason),
            "-[FakeExampleService handleSample:reply:]")

        let classReason = "+[NSData castlink_privateHelper]: unrecognized selector sent to class 0x1e8f00000"
        XCTAssertEqual(
            UncaughtExceptionRecorder.extractUnrecognizedSelector(from: classReason),
            "+[NSData castlink_privateHelper]")
    }

    func testArbitraryReasonWithSecretsIsNeverIncluded() {
        let sensitiveReasons = [
            "Cannot connect to WiFi HomeNet-5G password=SuperSecretPassword123!",
            "NSInvalidArgumentException: /Users/alice/private/key.pem invalid",
            "prefix -[Foo bar:]: unrecognized selector sent to instance 0x123",
            "-[Foo bar:]: something else about SecretToken999",
            "",
        ]
        for reason in sensitiveReasons {
            XCTAssertNil(
                UncaughtExceptionRecorder.extractUnrecognizedSelector(from: reason),
                "非白名单句式绝不能提取：\(reason)")
            let note = UncaughtExceptionRecorder.makeNote(
                from: .init(name: "NSInvalidArgumentException", reason: reason, callStackSymbols: []))
            XCTAssertNil(note.fields.first(where: { $0.name == "selector" }))
            let dump = note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            XCTAssertFalse(dump.contains("HomeNet"))
            XCTAssertFalse(dump.contains("SuperSecretPassword123"))
            XCTAssertFalse(dump.contains("/Users/alice"))
            XCTAssertFalse(dump.contains("SecretToken999"))
        }
    }

    func testNameSanitizationLimitsCharacterSetAndLength() {
        XCTAssertEqual(
            UncaughtExceptionRecorder.sanitizeName("NSInvalidArgumentException"),
            "NSInvalidArgumentException")
        XCTAssertEqual(
            UncaughtExceptionRecorder.sanitizeName("Bad Name / With = Secrets 中文!"),
            "BadNameWithSecrets")
        XCTAssertEqual(UncaughtExceptionRecorder.sanitizeName("   ///   "), "unknown")

        let longName = String(repeating: "A", count: 80)
        XCTAssertEqual(UncaughtExceptionRecorder.sanitizeName(longName).count, 48)
    }

    func testFramesStripAddressesOffsetsAndPathsAndCapAt12FramesAnd1024Chars() {
        let rawSymbols =
            [
                "0   CoreFoundation                      0x000000018040e123 __exceptionPreprocess + 164",
                "1   libobjc.A.dylib                     0x0000000180054abc objc_exception_throw + 60",
                "2   /Users/alice/Build/CastLink         0x0000000104a1b2c0 -[FakeExampleService alpha:beta:] + 44",
                "3   CastLink                            0x0000000104a1c000 0x104a1c000 + 0",
                "4   CoreAccessories                     0x000000019b123456 __60-[FakeLinkMonitor start]_block_invoke + 12",
            ]
            + (5..<20).map { i in
                "\(i)   Framework\(i)                         0x00000001800000\(String(format: "%02x", i)) sym_\(i) + \(i * 4)"
            }

        let frames = UncaughtExceptionRecorder.sanitizeFrames(rawSymbols)
        let parts = frames.components(separatedBy: "; ")
        XCTAssertEqual(parts.count, 12, "最多保留前 12 帧")
        XCTAssertEqual(parts[0], "CoreFoundation:__exceptionPreprocess")
        XCTAssertEqual(parts[1], "libobjc.A.dylib:objc_exception_throw")
        XCTAssertEqual(parts[2], "CastLink:-[FakeExampleService alpha:beta:]")
        XCTAssertEqual(parts[3], "CastLink:<stripped>")
        XCTAssertEqual(parts[4], "CoreAccessories:__60-[FakeLinkMonitor start]_block_invoke")
        XCTAssertFalse(frames.contains("0x0000"))
        XCTAssertFalse(frames.contains("/Users/alice"))
        XCTAssertFalse(frames.contains("+ 164"))
        XCTAssertFalse(frames.contains("Framework12"))
        XCTAssertLessThanOrEqual(frames.count, 1024)

        let hugeSymbols = (0..<12).map { i in
            "\(i)   VeryLongModuleName_\(String(repeating: "M", count: 40))   0x0000000180000000 "
                + String(repeating: "S", count: 120) + " + 16"
        }
        XCTAssertLessThanOrEqual(UncaughtExceptionRecorder.sanitizeFrames(hugeSymbols).count, 1024)
        XCTAssertEqual(UncaughtExceptionRecorder.sanitizeFrames([]), "none")
    }

    func testDispatcherRecordsOnceFlushesBeforeForwardingAndBlocksReentrancy() {
        final class RecorderNotes: DiagnosticNotes, @unchecked Sendable {
            private let lock = NSLock()
            private var list: [DiagnosticNote] = []
            var onRecord: (@Sendable () -> Void)?

            var notes: [DiagnosticNote] { lock.withLock { list } }

            func record(_ note: DiagnosticNote) {
                let hook: (@Sendable () -> Void)? = lock.withLock {
                    list.append(note)
                    return onRecord
                }
                hook?()
            }
        }

        final class EventLog: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            var events: [String] { lock.withLock { items } }
            func append(_ s: String) { lock.withLock { items.append(s) } }
        }

        let dispatcher = UncaughtExceptionRecorder.Dispatcher<String>()
        let notes1 = RecorderNotes()
        let notes2 = RecorderNotes()
        let log = EventLog()
        var attachCount = 0
        var captureCount = 0

        dispatcher.register(
            notes: notes1, flush: { log.append("flush1") },
            capturePrevious: {
                captureCount += 1
                return "original-handler"
            },
            attachSystemHandler: { attachCount += 1 })

        // 重复安装幂等：更新出口但不再次挂系统 handler，也不覆盖原 previous。
        dispatcher.register(
            notes: notes2, flush: { log.append("flush2") },
            capturePrevious: {
                captureCount += 1
                return "would-be-self"
            },
            attachSystemHandler: { attachCount += 1 })

        XCTAssertEqual(attachCount, 1)
        XCTAssertEqual(captureCount, 1)

        let snapshot = UncaughtExceptionRecorder.Snapshot(
            name: "NSInvalidArgumentException",
            reason: "-[FakeExampleService missingAction:]: unrecognized selector sent to instance 0x1234",
            callStackSymbols: [
                "0   CoreFoundation   0x000000018040e123 __exceptionPreprocess + 164"
            ],
            isMainThread: true)

        // 模拟记日志期间发生重入异常：必须被一次性门闩挡下，不能重复写、不能递归。
        notes2.onRecord = {
            log.append("record")
            dispatcher.handle(snapshot) { prev in log.append("reentrant-forward:\(prev)") }
        }

        dispatcher.handle(snapshot) { prev in
            log.append("forward:\(prev)")
        }

        XCTAssertEqual(notes1.notes.count, 0)
        XCTAssertEqual(notes2.notes.count, 1)
        XCTAssertEqual(notes2.notes[0].topic, "app.uncaught_exception")
        XCTAssertEqual(
            notes2.notes[0].fields.map { "\($0.name)=\($0.value)" },
            [
                "name=NSInvalidArgumentException",
                "main=1",
                "selector=-[FakeExampleService missingAction:]",
                "frames=CoreFoundation:__exceptionPreprocess",
            ])
        XCTAssertEqual(log.events, ["record", "flush2", "forward:original-handler"])

        let bgNote = UncaughtExceptionRecorder.makeNote(
            from: .init(name: "NSRangeException", callStackSymbols: [], isMainThread: false))
        XCTAssertEqual(
            bgNote.fields.map { "\($0.name)=\($0.value)" },
            ["name=NSRangeException", "main=0", "frames=none"])
    }
}
