import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 落盘的诊断记录读起来的开销：写完不再变的那几份只解一遍，而且文件怎么挪、谁挪的，读到的都是对的。
final class DiagnosticsFileReadingTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "castlink-diagnostics-reading-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func record(_ kind: DiagnosticsRecord.Kind, at seconds: Double) -> DiagnosticsRecord {
        DiagnosticsRecord(
            time: Date(timeIntervalSince1970: 1_800_000_000 + seconds), process: .app, kind: kind)
    }

    /// 写完不再变的那几份（上一份和更早的）只解一遍：界面上「这一次投屏」那一页每秒读一遍全部记录，
    /// 文件写满时不能每秒重新解几 MB。这一次还在写的那两份每次照读。
    func testFilesThatNoLongerChangeAreDecodedOnlyOnce() throws {
        let directory = try temporaryDirectory()
        for run in 1...4 {
            let store = FileDiagnosticsStore(directory: directory, name: "app")
            store.append(record(.launched, at: Double(run * 10)))
            store.append(record(.throughput, at: Double(run * 10 + 1)))
            store.flush()
        }
        // 现在有：这一次的两份（两路各一份），加上不再变的六份（两路各三份往前的）。
        let reader = FileDiagnosticsStore(directory: directory, name: "app", startsNewRun: false)
        let first = reader.records()
        XCTAssertEqual(reader.filesDecoded, 8, "头一遍每一份都要解")
        let second = reader.records()
        XCTAssertEqual(reader.filesDecoded, 10, "第二遍只解这一次还在写的那两份")
        XCTAssertEqual(second, first)
        XCTAssertEqual(first.filter { $0.kind == .launched }.count, 4)
    }

    /// 留着的那几份跟得上文件的变动：别的地方（下一次打开）把各份往前挪了一格，再读就是挪过之后的样子。
    func testKeptFilesFollowARotationDoneElsewhere() throws {
        let directory = try temporaryDirectory()
        for run in 1...3 {
            let store = FileDiagnosticsStore(directory: directory, name: "app")
            store.append(record(.launched, at: Double(run * 10)))
            store.flush()
        }
        let reader = FileDiagnosticsStore(directory: directory, name: "app", startsNewRun: false)
        XCTAssertEqual(reader.records().map(\.time), [10, 20, 30].map { record(.launched, at: $0).time })

        // 又打开了两次：每一次都把各份往前挪一格。各份的大小一模一样，认不认得出
        // 「已经不是原来那一份」不能靠大小。
        for run in 4...5 {
            let store = FileDiagnosticsStore(directory: directory, name: "app")
            store.append(record(.launched, at: Double(run * 10)))
            store.flush()
        }
        XCTAssertEqual(
            reader.records().map(\.time), [10, 20, 30, 40, 50].map { record(.launched, at: $0).time },
            "读到的是挪过之后的五份，不是留着的旧的")
    }

    /// 自己写满上限、往前挪了一格之后，再读也是对的：留着的旧的不会混进来、也不会少。
    func testKeptFilesFollowTheStoresOwnRotation() throws {
        let directory = try temporaryDirectory()
        let earlier = FileDiagnosticsStore(directory: directory, name: "app", maxBytes: 600)
        earlier.append(record(.launched, at: 0))
        earlier.flush()
        let store = FileDiagnosticsStore(directory: directory, name: "app", maxBytes: 600)
        var expected = [record(.launched, at: 0).time]
        for index in 0..<12 {
            let next = record(.foreground, at: Double(100 + index))
            store.append(next)
            expected.append(next.time)
            // 每写一条读一遍：中间会挪好几回，每一回之后读到的都得是全的、按先后的。
            let times = store.records().map(\.time)
            XCTAssertEqual(times, Array(expected.suffix(times.count)), "第 \(index) 条之后")
            XCTAssertGreaterThanOrEqual(times.count, min(expected.count, 2))
        }
    }
}
