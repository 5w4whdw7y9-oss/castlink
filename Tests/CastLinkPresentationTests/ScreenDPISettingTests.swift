import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 每台接收端的「屏幕 DPI」：默认「自动」带出按这块屏算的数；常用值只列这块屏填得了的、
/// 和自动一样的不重复；「其他」直接填整数，填不了的说能填的范围；不说缩不缩。
final class ScreenDPISettingTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)

    /// 投着车机（内容源是车载界面）的快照，那一台记着的像素和选择按给的来。
    private func snapshot(
        _ choice: InterfaceSizeChoice? = nil, pixels: (Int, Int)?
    ) async throws -> (CastSnapshot, DiscoveredPeer) {
        let world = try await DemoWorld.freeze(at: .connecting)
        var snapshot = await world.controller.snapshot
        let peer = try XCTUnwrap(snapshot.session?.peer)
        snapshot.interfaceSizes[ReceiverInterfaceSize.key(for: peer)] = ReceiverInterfaceSize(
            choice: choice, pixelWidth: pixels?.0, pixelHeight: pixels?.1)
        return (snapshot, peer)
    }

    private func setting(_ choice: InterfaceSizeChoice? = nil, pixels: (Int, Int)?) async throws
        -> ScreenDPISetting
    {
        let (snapshot, _) = try await snapshot(choice, pixels: pixels)
        return try XCTUnwrap(chinese.screenDPI(about: nil, in: snapshot))
    }

    /// 1904×672（宽屏车机）：自动是 135；常用值 160 / 202 / 240（135 不重复列）；能填的范围按这块屏算。
    func testAShortScreenShowsItsAutomaticValueAndTheOtherCommonValues() async throws {
        let dpi = try await setting(pixels: (1904, 672))
        XCTAssertEqual(dpi.value, "自动（135，屏宽 358 毫米）")
        XCTAssertEqual(dpi.choices.map(\.title), ["自动", "160", "202", "240"])
        XCTAssertEqual(dpi.choices.first?.detail, "135（屏宽 358 毫米）")
        XCTAssertEqual(dpi.choices.dropFirst().map(\.detail), ["屏宽 302 毫米", "屏宽 239 毫米", "屏宽 202 毫米"])
        XCTAssertEqual(dpi.choices.filter(\.isSelected).map(\.title), ["自动"])
        XCTAssertNil(dpi.note)
        XCTAssertTrue(dpi.knowsScreen)
        XCTAssertEqual(dpi.accepted, InterfaceSizing.dotsPerInchRange(width: 1904, height: 672))
        XCTAssertEqual(dpi.accepted.lowerBound, 97)
        XCTAssertEqual(dpi.footer, "DPI 越低，图标越小，一屏显示的内容越多；具体显示效果由手机决定。下次投屏时生效。")
        XCTAssertFalse(dpi.footer.contains("缩放") || dpi.footer.contains("毫米"), "不说缩不缩、不说毫米")
    }

    /// 1920×1080：自动是 202，常用值里不再列 202。
    func testATallScreenShowsTwoHundredAndTwoAsAutomatic() async throws {
        let dpi = try await setting(pixels: (1920, 1080))
        XCTAssertEqual(dpi.value, "自动（202，屏宽 241 毫米）")
        XCTAssertEqual(dpi.choices.map(\.title), ["自动", "135", "160", "240"])
    }

    /// 「自动」的屏宽写实际报给手机的那个数：它是直接定的整数毫米，拿取整后的 DPI 折回去在 2560×1440 上会差 1
    /// （报 321，折回去是 320）。
    func testTheAutomaticWidthIsTheOneReportedToThePhone() async throws {
        let dpi = try await setting(pixels: (2560, 1440))
        let reported = Int(InterfaceSizing.resolve(nil, width: 2560, height: 1440).physicalWidthMM.rounded())
        XCTAssertEqual(reported, 321)
        XCTAssertEqual(dpi.value, "自动（203，屏宽 321 毫米）")
        XCTAssertEqual(dpi.choices.first?.detail, "203（屏宽 321 毫米）")
    }

    /// 没投过、像素不知道：只能是「自动」（算不出数），常用值全列，「其他」先按 50–600 收。
    func testAScreenNotCastToYetAcceptsALooseRange() async throws {
        let dpi = try await setting(pixels: nil)
        XCTAssertEqual(dpi.value, "自动")
        XCTAssertEqual(dpi.choices.first?.detail, "首次投屏后显示")
        XCTAssertEqual(dpi.choices.map(\.title), ["自动", "135", "160", "202", "240"])
        XCTAssertEqual(dpi.choices.compactMap(\.detail), ["首次投屏后显示"], "像素不知道：不写屏宽")
        XCTAssertFalse(dpi.knowsScreen)
        XCTAssertEqual(dpi.accepted, 50...600)
    }

    /// 指定过的数：那一行写它，列表里有它、打勾（不是常用值也列出来）。
    func testAChosenValueIsShownAndTicked() async throws {
        let dpi = try await setting(.dotsPerInch(150), pixels: (1904, 672))
        XCTAssertEqual(dpi.value, "150（屏宽 322 毫米）")
        XCTAssertEqual(dpi.choices.map(\.title), ["自动", "150", "160", "202", "240"])
        XCTAssertEqual(dpi.choices.filter(\.isSelected).map(\.dotsPerInch), [150])
        XCTAssertNil(dpi.note)
    }

    /// 没投过时填的数在这块屏上用不了：那一行下面说已按自动。
    func testAValueThisScreenCannotUseSaysAutomaticWasUsed() async throws {
        let dpi = try await setting(.dotsPerInch(60), pixels: (1904, 672))
        XCTAssertEqual(dpi.value, "60（屏宽 806 毫米）")
        XCTAssertEqual(dpi.note, "填写的 DPI 不适用于此屏幕，已改用自动。")
    }

    /// 「其他」：整数、在能填的范围里才给；不是就说能填的范围（知道像素时说「这块屏」）；空着什么都不说。
    func testTheOtherEntryTakesOnlyWholeNumbersInRange() async throws {
        let wide = try await setting(pixels: (1904, 672))
        let upper = wide.accepted.upperBound
        XCTAssertTrue(chinese.screenDPIEntry("", in: wide) == (nil, nil))
        XCTAssertTrue(chinese.screenDPIEntry(" 150 ", in: wide) == (150, nil))
        XCTAssertTrue(chinese.screenDPIEntry("90", in: wide) == (nil, "此屏幕的可用范围为 97 至 \(upper)"))
        XCTAssertTrue(chinese.screenDPIEntry("1.5", in: wide) == (nil, "此屏幕的可用范围为 97 至 \(upper)"))
        let unknown = try await setting(pixels: nil)
        XCTAssertTrue(chinese.screenDPIEntry("700", in: unknown) == (nil, "可用范围为 50 至 600"))
        XCTAssertTrue(chinese.screenDPIEntry("60", in: unknown) == (60, nil))
    }

    /// 车机详情里「屏幕 DPI」按身份读写：车机在线或在离线详情里都读到原存的值，不丢不串。
    func testDetailScreenDPIReadsAndPreservesSavedValueWhetherCarIsListedOrAway() async throws {
        var (snapshot, peer) = try await snapshot(.dotsPerInch(150), pixels: (1904, 672))
        let identity = try XCTUnwrap(peer.identity)
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: peer.sinkID.raw, identity: identity, name: peer.name)
        let listedRow = ReceiverRow(peer: peer, isLastUsed: true)
        let listed = try XCTUnwrap(chinese.screenDPI(about: listedRow, in: snapshot))
        XCTAssertEqual(listed.value, "150（屏宽 322 毫米）")
        XCTAssertEqual(
            ReceiverInterfaceSize.key(for: listed.receiver), ReceiverInterfaceSize.key(for: peer))

        // 车机不在清单里时，经离线详情入口 `carDetails(forKey:in:)` 照样读到同一份存着的 DPI。
        snapshot.receivers = ReceiverList()
        let key = CastPresentation.wifiKey(for: peer)
        let awayCar = try XCTUnwrap(chinese.carDetails(forKey: key, in: snapshot))
        XCTAssertFalse(awayCar.isListed)
        let away = try XCTUnwrap(chinese.screenDPI(about: awayCar.row, in: snapshot))
        XCTAssertEqual(away.value, "150（屏宽 322 毫米）", "车机不在跟前：按记着的身份找到它那一份")
        XCTAssertEqual(
            ReceiverInterfaceSize.key(for: away.receiver), ReceiverInterfaceSize.key(for: peer))
    }

    /// 全局设置页不再包含「屏幕 DPI」行，但「画面」组里的帧率上限与分辨率上限保留不动。
    func testSettingsViewHasNoScreenDPIRowAndKeepsFrameRateAndResolution() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let raw = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/SettingsView.swift"),
            encoding: .utf8)
        let code =
            raw
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                return trimmed.hasPrefix("//") ? "" : String(line)
            }
            .joined(separator: "\n")
        XCTAssertFalse(code.contains("screenDPIRow"))
        XCTAssertFalse(code.contains("settingsScreenDPI"))
        XCTAssertFalse(code.contains("ScreenDPIView"))
        XCTAssertFalse(code.contains("copy.screenDPI"))
        XCTAssertTrue(code.contains("copy.maxFrameRate"))
        XCTAssertTrue(code.contains("copy.resolutionLimit"))
    }

    /// 内容源不是车载界面时没有这一项。
    func testOnlyTheInCarInterfaceHasAScreenDPI() async throws {
        var (snapshot, _) = try await snapshot(pixels: (1904, 672))
        snapshot.selectedSource = SourceID("demo.other")
        XCTAssertNil(chinese.screenDPI(about: nil, in: snapshot))
    }

    func testEnglish() async throws {
        let (snapshot, _) = try await snapshot(pixels: (1904, 672))
        let dpi = try XCTUnwrap(CastPresentation(copy: .english).screenDPI(about: nil, in: snapshot))
        XCTAssertEqual(dpi.value, "Automatic (135, 358 mm wide)")
        XCTAssertEqual(dpi.choices.first?.title, "Automatic")
    }
}
