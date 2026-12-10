import CastLinkAppCore
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 设置 ›「画面」那一组的两项：帧率上限、分辨率上限。都是全局一条，都是点一下就地弹出几档来选（不另进一页）。
/// 界面那一半只在 Mac 上编，这里拿源码文字钉着。
final class VideoSettingsTests: XCTestCase {
    private let chinese = CastCopy.chineseSimplified
    private let english = CastCopy.english

    private func source(_ file: String) throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: repository.appendingPathComponent(file), encoding: .utf8)
    }

    /// 帧率上限在设置 › 画面里，全局一条：默认 60；点一下就地弹出来选（不另进一页）；页脚不再说「未单独设置
    /// 帧率上限的车机」。
    func testTheFrameRateLimitIsOneGlobalSettingChosenFromAMenu() throws {
        XCTAssertEqual(CastSettings().maxFrameRate, 60)
        XCTAssertEqual(CastSettings.frameRateOptions, [30, 60])
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 60), [30, 60])
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 15), [30, 60], "不再列出 15 / 24")
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 24), [30, 60], "不再列出 15 / 24")
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 50), [30, 50, 60], "存着更高的别的数也列出来")
        XCTAssertEqual(chinese.frameRateFooter, "下次投屏时生效。车机要求的帧率更低时，以车机为准。")
        XCTAssertEqual(
            english.frameRateFooter,
            "Takes effect from the next cast. If the car requests a lower frame rate, the car’s rate is used."
        )

        let settings = try source("Sources/AppUI/Views/SettingsView.swift")
        XCTAssertTrue(
            settings.contains(
                "                    Text(copy.maxFrameRate)\n                } icon: {\n"
                    + "                    SymbolTile(symbol: \"speedometer\", tint: .indigo)\n                }\n"
                    + "            }\n            // 只有几档：点一下就地弹出来选，不另进一页\n"
                    + "            .pickerStyle(.menu)\n"),
            "设置页的帧率上限是就地弹出来选的")
    }

    /// 分辨率上限和帧率上限一个样，就地弹出来选：自动 / 1280 × 720 / 1920 × 1080 / 3840 × 2160，照
    /// `Resolution.allCases` 的先后列，最大的一档排最后；默认「自动」。页脚说清它只是上限（不放大）、画面尺寸
    /// 由车机定的时候管不到。设置页里不再有点进一页去选的项。
    func testTheResolutionLimitIsChosenFromAMenuAndGoesUpTo3840By2160() throws {
        XCTAssertEqual(CastSettings().resolution, .automatic)
        XCTAssertEqual(
            CastSettings.Resolution.allCases.map(chinese.resolutionName),
            ["自动", "1280 × 720", "1920 × 1080", "3840 × 2160"])
        XCTAssertEqual(
            CastSettings.Resolution.allCases.map(english.resolutionName),
            ["Automatic", "1280 × 720", "1920 × 1080", "3840 × 2160"])
        XCTAssertEqual(
            chinese.resolutionFooter,
            "限制画面的最大宽度和高度：超出时按比例缩小，未超出时不放大。下次投屏时生效。仅在画面尺寸由手机决定时有效（如车机浏览器）；由车机决定时以车机为准。")
        XCTAssertEqual(
            english.resolutionFooter,
            "Limits the largest width and height: bigger video is scaled down proportionally, smaller video isn’t "
                + "enlarged. Takes effect from the next cast. It applies only when the phone sets the video size, "
                + "such as with the car browser; when the car sets it, the car’s size is used.")

        let settings = try source("Sources/AppUI/Views/SettingsView.swift")
        XCTAssertTrue(
            settings.contains(
                "            Picker(selection: resolution) {\n"
                    + "                ForEach(CastSettings.Resolution.allCases, id: \\.self) { value in\n"
                    + "                    Text(copy.resolutionName(value)).tag(value)\n                }\n"),
            "各档照 allCases 的先后列")
        XCTAssertTrue(
            settings.contains(
                "                    Text(copy.resolutionLimit)\n                } icon: {\n"
                    + "                    SymbolTile(symbol: \"aspectratio\", tint: .indigo)\n                }\n"
                    + "            }\n            // 和上面那一行一个样：就地弹出来选\n"
                    + "            .pickerStyle(.menu)\n"),
            "设置页的分辨率上限是就地弹出来选的")
        for file in ["Sources/AppUI/Views/SettingsView.swift", "Sources/AppUI/Views/Components.swift"] {
            let text = try source(file)
            XCTAssertFalse(text.contains("navigationLinkPicker"), "\(file) 里还有点进一页去选的那个样式")
            XCTAssertFalse(text.contains(".navigationLink)"), "\(file) 里还有点进一页去选的那个样式")
        }
    }
}
