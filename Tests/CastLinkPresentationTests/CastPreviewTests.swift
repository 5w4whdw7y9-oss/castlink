import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import XCTest

@testable import CastLinkPresentation

/// 首页的投屏画面预览：放在正在投的那一行下面，按画面比例；
/// 设置里关了、没在投时没有；连接中、断了、在重连时留着。
final class CastPreviewTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)

    private func snapshot(at scene: DemoScene) async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: scene)
        return await world.controller.snapshot
    }

    private func home(_ snapshot: CastSnapshot) -> CastHome {
        chinese.castHome(snapshot, receiverProtocol: snapshot.selectedReceiverProtocol)
    }

    func testThePreviewSitsUnderTheCastingRowAtThePictureShape() async throws {
        let snapshot = try await snapshot(at: .casting)
        let format = try XCTUnwrap(snapshot.session.flatMap { CastPresentation.format(of: $0.phase) })
        let page = home(snapshot)
        let preview = try XCTUnwrap(page.preview)
        XCTAssertEqual(page.rows.first { $0.id == preview.rowID }?.action, .stop, "跟着正在投的那一行")
        XCTAssertEqual([preview.width, preview.height], [format.width, format.height])
    }

    /// 首页合成一张卡时卡上那一行不写帧率：下面「画面」那一行是实际的帧率。只在投着时有。
    func testTheCardStatusLeavesTheFrameRateToTheLiveLines() async throws {
        let casting = try await snapshot(at: .casting)
        let format = try XCTUnwrap(casting.session.flatMap { CastPresentation.format(of: $0.phase) })
        let page = home(casting)
        let row = try XCTUnwrap(page.rows.first { $0.id == page.liveStatsRowID })
        XCTAssertTrue(row.subtitle.contains("帧/秒"), row.subtitle)
        XCTAssertEqual(page.cardStatus, "正在投屏 · \(format.width) × \(format.height)")
        let connecting = try await snapshot(at: .connecting)
        XCTAssertNil(home(connecting).cardStatus, "还在连：照那一行原来的说法")
    }

    func testTheBrowserRowHasItToo() async throws {
        let page = home(try await snapshot(at: .castingToBrowser))
        XCTAssertEqual(page.mode, .browser)
        let preview = try XCTUnwrap(page.preview)
        XCTAssertEqual(page.rows.map(\.id), [preview.rowID])
    }

    func testTurningItOffInSettingsRemovesIt() async throws {
        var snapshot = try await snapshot(at: .casting)
        snapshot.settings.showsPreview = false
        XCTAssertNil(home(snapshot).preview)
    }

    /// 调试启动参数 `-CastLinkPreview off|on` 只盖过这一个进程，设置里存的不动。
    func testTheDebugOverrideWinsOverTheSetting() async throws {
        var snapshot = try await snapshot(at: .casting)
        let protocolID = snapshot.selectedReceiverProtocol
        XCTAssertNil(chinese.castHome(snapshot, receiverProtocol: protocolID, showsPreview: false).preview)
        snapshot.settings.showsPreview = false
        XCTAssertNotNil(chinese.castHome(snapshot, receiverProtocol: protocolID, showsPreview: true).preview)
    }

    func testNothingWhenNotCasting() async throws {
        let snapshot = try await snapshot(at: .carNearby)
        XCTAssertNil(home(snapshot).preview)
    }

    /// 连接中就放（为换画面尺寸重新开始的那一趟也从连接中起步，收起的话视图会丢掉最后一帧）；
    /// 还没有格式，比例用这台记着的像素。
    func testWhileConnectingItIsAlreadyThereWithTheRememberedShape() async throws {
        var snapshot = try await snapshot(at: .connecting)
        let peer = try XCTUnwrap(snapshot.session?.peer)
        XCTAssertNil(snapshot.session.flatMap { CastPresentation.format(of: $0.phase) })
        snapshot.interfaceSizes[ReceiverInterfaceSize.key(for: peer)] = ReceiverInterfaceSize(
            choice: nil, pixelWidth: 1704, pixelHeight: 960)
        let preview = try XCTUnwrap(home(snapshot).preview)
        XCTAssertEqual([preview.width, preview.height], [1704, 960])
        XCTAssertFalse(preview.isGuess, "记着的像素不是猜的：框照它定住")
    }

    /// 头一回投某台车机：连接中还没有格式、这台也没记过像素，先按 16:9 摆，并且说明这是猜的——首页那一块的框
    /// 这时不定住；出了画面有了格式，就不是猜的了（框从这一刻定住）。
    func testTheFirstCastToACarStartsFromAGuessedShape() async throws {
        var snapshot = try await snapshot(at: .connecting)
        snapshot.interfaceSizes = [:]
        XCTAssertNil(snapshot.session.flatMap { CastPresentation.format(of: $0.phase) })
        let guessed = try XCTUnwrap(home(snapshot).preview)
        XCTAssertEqual([guessed.width, guessed.height], [16, 9])
        XCTAssertTrue(guessed.isGuess)

        var casting = try await self.snapshot(at: .casting)
        casting.interfaceSizes = [:]
        let format = try XCTUnwrap(casting.session.flatMap { CastPresentation.format(of: $0.phase) })
        let known = try XCTUnwrap(home(casting).preview)
        XCTAssertEqual([known.width, known.height], [format.width, format.height])
        XCTAssertFalse(known.isGuess, "谈成了格式就不是猜的")
    }

    /// 断了在等网络：那一块留着（停在最后一帧），比例用这台出画面时记的像素，没记过按 16:9。
    func testWhileTheLinkIsDownItStaysWithTheRememberedShape() async throws {
        var snapshot = try await snapshot(at: .casting)
        let peer = try XCTUnwrap(snapshot.session?.peer)
        snapshot.session?.phase = .waitingForLink
        snapshot.interfaceSizes[ReceiverInterfaceSize.key(for: peer)] = ReceiverInterfaceSize(
            choice: nil, pixelWidth: 1904, pixelHeight: 672)
        let preview = try XCTUnwrap(home(snapshot).preview)
        XCTAssertEqual([preview.width, preview.height], [1904, 672])

        snapshot.interfaceSizes = [:]
        let unknown = try XCTUnwrap(home(snapshot).preview)
        XCTAssertEqual([unknown.width, unknown.height], [16, 9])
        XCTAssertTrue(unknown.isGuess)
    }

    func testCopy() {
        let english = CastPresentation(copy: .english).copy
        XCTAssertEqual(chinese.copy.previewToggle, "首页显示投屏画面")
        XCTAssertEqual(chinese.copy.previewWaiting, "正在接收画面")
        XCTAssertEqual(chinese.copy.previewLabel, "投屏画面")
        XCTAssertTrue(chinese.copy.previewFooter.contains("轻点可显示或暂停画面"))
        XCTAssertTrue(chinese.copy.previewFooter.contains("车机画面会短暂模糊"))
        XCTAssertTrue(
            chinese.copy.previewFooter.contains("返回 App 后需重新轻点"),
            "退过后台最后一帧留不住，不说停在那一帧")
        XCTAssertEqual(chinese.copy.previewTapToShow, "轻点显示投屏画面")
        XCTAssertEqual(chinese.copy.previewPaused, "投屏画面，已暂停")
        XCTAssertEqual(chinese.copy.previewTapToPause, "轻点暂停")
        XCTAssertEqual(chinese.copy.previewTapToResume, "轻点继续播放")
        XCTAssertEqual(english.previewTapToResume, "Tap to resume")
        XCTAssertEqual(english.previewToggle, "Show Cast Picture on Home")
        XCTAssertEqual(english.previewWaiting, "Receiving picture…")
    }
}
