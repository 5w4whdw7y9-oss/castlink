import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 首页每台车机那一行的状态是单行、放不下就截尾，所以拼出来的那一句不能长。
final class HomeRowStatusLineTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")

    /// 车机把声音切走了：那一句是「正在投屏」加「车机正在播放其他音源」，不带画面尺寸。三段拼在一起一行放不下，
    /// 被截掉的正是末尾要说的那件事；尺寸在详情的连接诊断里。
    func testWhenTheCarPlaysAnotherSourceTheStatusLineLeavesOutThePictureSize() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        guard case .streaming(let format) = session.phase else { return XCTFail("前提：正在投") }
        func home(_ presentation: CastPresentation) -> CastHome {
            presentation.castHome(snapshot, receiverProtocol: Self.easyConn)
        }
        let size = "\(format.width) × \(format.height)"
        XCTAssertEqual(home(chinese).cardStatus, "正在投屏 · \(size)", "平常：卡上带尺寸、不带帧率")
        XCTAssertEqual(home(chinese).rows.first?.subtitle, "正在投屏 · \(size) · \(format.fps) 帧/秒")

        session.audio = .displaced
        snapshot.session = session
        XCTAssertEqual(home(chinese).cardStatus, "正在投屏 · 车机正在播放其他音源")
        XCTAssertEqual(home(chinese).rows.first?.subtitle, "正在投屏 · 车机正在播放其他音源")
        XCTAssertEqual(home(chinese).rows.first?.state, .live, "画面照常在投，不用警示色")
        let detail = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(detail.status, "正在投屏 · 车机正在播放其他音源")
        XCTAssertEqual(detail.explanation, "车机已切换至收音机或本地音乐，投屏声音已暂停。")
        XCTAssertEqual(detail.action, .stop)
        let englishDetail = CastPresentation(copy: .english).castDetail(snapshot, history: nil)
        XCTAssertEqual(englishDetail.status, "Casting · Car is playing another source")
        XCTAssertEqual(
            englishDetail.explanation,
            "The car switched to the radio or its own music, so casting audio is paused.")
        XCTAssertEqual(
            home(CastPresentation(copy: .english)).cardStatus, "Casting · Car is playing another source")
    }

    /// 详情页不再展示手动「恢复投屏声音」按钮，视图模型也不再提供手动恢复按钮入口。
    func testDetailViewHasNoManualResumeAudioButton() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        func uncommented(_ relative: String) throws -> String {
            let raw = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
            return
                raw
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> String in
                    let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                    return trimmed.hasPrefix("//") ? "" : String(line)
                }
                .joined(separator: "\n")
        }
        let detailSource = try uncommented("Sources/AppUI/Views/CastDetailView.swift")
        let viewModelSource = try uncommented("Sources/AppUI/CastViewModel.swift")
        XCTAssertFalse(detailSource.contains("resumeAudio"))
        XCTAssertFalse(detailSource.contains("audioDisplaced"))
        XCTAssertFalse(viewModelSource.contains("func resumeAudio("))
    }

    /// 声音被占着期间掉线重连：详情顶部说明仍显示重连原因，不被「车机已切换至收音机或本地音乐」盖掉。
    func testReconnectingWhileAudioDisplacedKeepsReconnectingExplanation() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        let cause = CastFailure(stage: .media, reason: .connectionLost, detail: "eof")
        session.phase = .reconnecting(attempt: 1, cause: cause)
        session.audio = .displaced
        snapshot.session = session

        let detail = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(detail.state, .recovering)
        XCTAssertEqual(detail.explanation, "原因：连接已断开。")
    }

    /// 声音被占着且车机切到其他界面：详情顶部说明仍显示切回提示，不被占音说明盖掉。
    func testReceiverAwayWhileAudioDisplacedKeepsReturnToCarExplanation() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        session.presence = .away
        session.audio = .displaced
        snapshot.session = session

        let detail = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(detail.state, .away)
        XCTAssertEqual(detail.explanation, "在车机上再次打开投屏应用后，画面将自动恢复。")
    }
}
