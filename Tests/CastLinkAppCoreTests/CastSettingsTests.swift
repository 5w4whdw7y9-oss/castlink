import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

final class CastSettingsTests: XCTestCase {
    private let wideCar = SinkCapabilities(
        codecs: [.h264], maxWidth: 2016, maxHeight: 756, maxFPS: 30, wantsAudio: false, sendsInput: true)
    private let browser = SinkCapabilities(
        codecs: [.h264, .h265], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, wantsAudio: true,
        sendsInput: true)

    func testDefaults() {
        let settings = CastSettings()
        XCTAssertEqual(settings.resolution, .automatic)
        XCTAssertEqual(settings.maxFrameRate, 60, "默认 60 帧；接收端要的更低时以它为准")
        XCTAssertNil(settings.preferredSource)
    }

    func testFrameRateIsKeptWithinSaneBounds() {
        XCTAssertEqual(CastSettings.minimumFrameRate, 30)
        XCTAssertEqual(CastSettings.frameRateOptions, [30, 60])
        XCTAssertEqual(CastSettings(maxFrameRate: 0).maxFrameRate, 30)
        XCTAssertEqual(CastSettings(maxFrameRate: -30).maxFrameRate, 30)
        XCTAssertEqual(CastSettings(maxFrameRate: 15).maxFrameRate, 30)
        XCTAssertEqual(CastSettings(maxFrameRate: 24).maxFrameRate, 30)
        XCTAssertEqual(CastSettings(maxFrameRate: 29).maxFrameRate, 30)
        XCTAssertEqual(CastSettings(maxFrameRate: 30).maxFrameRate, 30)
        XCTAssertEqual(CastSettings(maxFrameRate: 50).maxFrameRate, 50)
        XCTAssertEqual(CastSettings(maxFrameRate: 60).maxFrameRate, 60)
        XCTAssertEqual(CastSettings(maxFrameRate: 1000).maxFrameRate, 120)

        var mutated = CastSettings()
        mutated.maxFrameRate = 15
        XCTAssertEqual(mutated.maxFrameRate, 30)
        mutated.maxFrameRate = 24
        XCTAssertEqual(mutated.maxFrameRate, 30)
        mutated.maxFrameRate = 1000
        XCTAssertEqual(mutated.maxFrameRate, 120)
    }

    func testAutomaticResolutionOnlyCapsFrameRate() {
        let limited = CastSettings(resolution: .automatic, maxFrameRate: 30).limiting(browser)
        XCTAssertEqual(limited.maxWidth, 1920)
        XCTAssertEqual(limited.maxHeight, 1080)
        XCTAssertEqual(limited.maxFPS, 30)
        XCTAssertEqual(limited.codecs, [.h264, .h265], "别的能力原样保留")
        XCTAssertTrue(limited.wantsAudio)
        XCTAssertTrue(limited.sendsInput)
    }

    func testFrameRateCapNeverRaisesTheReceiverLimit() {
        XCTAssertEqual(CastSettings(maxFrameRate: 60).limiting(wideCar).maxFPS, 30)
    }

    func testResolutionCapScalesProportionallyIntoTheBox() {
        let hd720 = CastSettings(resolution: .hd720)
        let fromFullHD = hd720.limiting(browser)
        XCTAssertEqual([fromFullHD.maxWidth, fromFullHD.maxHeight], [1280, 720])
        let fromWide = hd720.limiting(wideCar)
        XCTAssertEqual([fromWide.maxWidth, fromWide.maxHeight], [1280, 480], "超宽屏按宽度缩，比例不变")

        let wideIn1080 = CastSettings(resolution: .hd1080).limiting(wideCar)
        XCTAssertEqual([wideIn1080.maxWidth, wideIn1080.maxHeight], [1920, 720], "2016 宽超出 1080p 的框，要缩")
        let fullHDIn1080 = CastSettings(resolution: .hd1080).limiting(browser)
        XCTAssertEqual([fullHDIn1080.maxWidth, fullHDIn1080.maxHeight], [1920, 1080], "刚好在框内的不动")
    }

    /// 最大的一档是 3840 × 2160，排在最后（设置里照这个先后列）。它也只是上限：超出的按比例缩进这个框，
    /// 没超出的不放大——选了它，1920 × 1080 的画面还是 1920 × 1080。
    func testTheLargestResolutionCapIs3840By2160AndComesLast() throws {
        XCTAssertEqual(CastSettings.Resolution.allCases, [.automatic, .hd720, .hd1080, .uhd2160])
        let box = try XCTUnwrap(CastSettings.Resolution.uhd2160.box)
        XCTAssertEqual([box.width, box.height], [3840, 2160])

        let largest = CastSettings(resolution: .uhd2160)
        let huge = SinkCapabilities(
            codecs: [.h265], maxWidth: 7680, maxHeight: 4320, maxFPS: 60, wantsAudio: true, sendsInput: true)
        let fromHuge = largest.limiting(huge)
        XCTAssertEqual([fromHuge.maxWidth, fromHuge.maxHeight], [3840, 2160], "比它大的缩进这个框")
        let ultraWide = SinkCapabilities(
            codecs: [.h265], maxWidth: 5120, maxHeight: 1440, maxFPS: 60, wantsAudio: true, sendsInput: true)
        let fromUltraWide = largest.limiting(ultraWide)
        XCTAssertEqual([fromUltraWide.maxWidth, fromUltraWide.maxHeight], [3840, 1080], "超宽屏按宽度缩，比例不变")
        let fromFullHD = largest.limiting(browser)
        XCTAssertEqual([fromFullHD.maxWidth, fromFullHD.maxHeight], [1920, 1080], "没超出的不放大")
        let fromWideCar = largest.limiting(wideCar)
        XCTAssertEqual([fromWideCar.maxWidth, fromWideCar.maxHeight], [2016, 756])

        let stored = try JSONEncoder().encode(largest)
        XCTAssertEqual(
            try JSONDecoder().decode(CastSettings.self, from: stored).resolution, .uhd2160, "存得下、读得回")
    }

    func testFitKeepsSizesAlreadyInsideTheBoxAndProducesEvenNumbers() {
        XCTAssertTrue(CastSettings.fit(width: 800, height: 480, into: (1280, 720)) == (800, 480))
        XCTAssertTrue(CastSettings.fit(width: 1280, height: 720, into: (1280, 720)) == (1280, 720))
        XCTAssertTrue(CastSettings.fit(width: 1080, height: 1920, into: (1280, 720)) == (404, 720), "竖屏按高度缩")
        XCTAssertTrue(CastSettings.fit(width: 1366, height: 768, into: (1280, 720)) == (1280, 718), "结果取偶数")
        XCTAssertTrue(CastSettings.fit(width: 4000, height: 3, into: (1280, 720)) == (1280, 2), "再扁也至少 2 像素")
        XCTAssertTrue(CastSettings.fit(width: 1920, height: 1080, into: nil) == (1920, 1080))
        XCTAssertTrue(CastSettings.fit(width: 0, height: 0, into: (1280, 720)) == (0, 0), "非法尺寸原样交还")
    }

    func testLimitingAFormat() {
        let format = NegotiatedFormat(width: 1920, height: 1080, fps: 60, videoCodec: .h265, hasAudio: true)
        let settings = CastSettings(resolution: .hd720, maxFrameRate: 30)
        XCTAssertEqual(
            settings.limiting(format),
            NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h265, hasAudio: true))
        XCTAssertEqual(
            settings.limitingFrameRate(of: format),
            NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h265, hasAudio: true),
            "只收帧率时尺寸不动")
    }

    // MARK: 存取

    func testRoundTripsThroughTheStore() {
        let store = InMemoryKeyValueStore()
        let saved = CastSettings(
            resolution: .hd1080, maxFrameRate: 60,
            preferredSource: "carplay.loopback", preferredReceiverProtocol: "browser.receiver")
        XCTAssertEqual(saved.preferredReceiverProtocol, "browser.receiver")
        SettingsStore(store: store).save(saved)
        XCTAssertEqual(SettingsStore(store: store).load(), saved)
        XCTAssertEqual(store.keys, ["castlink.settings"])
    }

    func testMissingOrCorruptArchiveGivesDefaults() {
        XCTAssertEqual(SettingsStore(store: InMemoryKeyValueStore()).load(), CastSettings())
        let corrupt = InMemoryKeyValueStore(["castlink.settings": Data("不是 JSON".utf8)])
        XCTAssertEqual(SettingsStore(store: corrupt).load(), CastSettings())
    }

    /// 旧版本存的、或将来版本存的档：认得的项照用，缺的、认不出的、类型不对的用默认值。
    func testDecodingToleratesUnknownAndMissingFields() throws {
        func decode(_ json: String) throws -> CastSettings {
            try JSONDecoder().decode(CastSettings.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode("{}"), CastSettings())
        XCTAssertEqual(try decode("{}").maxFrameRate, 60, "存档里没有帧率上限：跟着现在的默认值走")
        XCTAssertEqual(try decode(#"{"maxFrameRate": 30}"#).maxFrameRate, 30, "存过 30 的照旧是 30，不被新默认值顶掉")
        XCTAssertEqual(try decode(#"{"maxFrameRate": 60}"#), CastSettings(maxFrameRate: 60))
        XCTAssertEqual(
            try decode(#"{"resolution": "uhd4k", "maxFrameRate": 60, "futureOption": [1, 2]}"#),
            CastSettings(resolution: .automatic, maxFrameRate: 60), "认不出的分辨率档退回默认，别的项不受牵连")
        XCTAssertEqual(
            try decode(#"{"resolution": 720, "maxFrameRate": "fast", "sendsAudio": false}"#),
            CastSettings(sendsAudio: false), "类型不对的项用默认值")
        XCTAssertEqual(try decode(#"{"maxFrameRate": 15}"#).maxFrameRate, 30, "旧存档里的 15 读成最低档 30")
        XCTAssertEqual(try decode(#"{"maxFrameRate": 24}"#).maxFrameRate, 30, "旧存档里的 24 读成最低档 30")
        XCTAssertEqual(try decode(#"{"maxFrameRate": 0}"#).maxFrameRate, 30, "存档里低于最低档的值收到 30")
        XCTAssertEqual(try decode(#"{"maxFrameRate": 100000}"#).maxFrameRate, 120, "存档里的越界值同样收进范围")
        for legacy in [15, 24] {
            let legacyStore = InMemoryKeyValueStore([
                "castlink.settings": Data(#"{"maxFrameRate": \#(legacy)}"#.utf8)
            ])
            XCTAssertEqual(SettingsStore(store: legacyStore).load().maxFrameRate, 30)
        }
        XCTAssertEqual(
            try decode(#"{"preferredSource": "carplay.same-device"}"#).preferredSource, "carplay.same-device")
        XCTAssertNil(try decode(#"{"preferredSource": 7}"#).preferredSource)
        XCTAssertNil(try decode(#"{"maxFrameRate": 30}"#).preferredReceiverProtocol, "旧存档里没有投屏协议这一项")
        XCTAssertEqual(
            try decode(#"{"preferredReceiverProtocol": "carlife"}"#).preferredReceiverProtocol, "carlife")
        XCTAssertNil(try decode(#"{"preferredReceiverProtocol": ["carlife"]}"#).preferredReceiverProtocol)
    }

    /// 「首页显示投屏画面」默认开；旧存档里没有这一项、类型不对都按开读；关掉的存得住。
    func testShowsPreviewDefaultsOnAndAnOffSurvivesTheStore() throws {
        func decode(_ json: String) throws -> CastSettings {
            try JSONDecoder().decode(CastSettings.self, from: Data(json.utf8))
        }
        XCTAssertTrue(CastSettings().showsPreview)
        XCTAssertTrue(try decode(#"{"sendsAudio": false}"#).showsPreview, "旧存档里没有这一项")
        XCTAssertTrue(try decode(#"{"showsPreview": "no"}"#).showsPreview, "类型不对")
        XCTAssertFalse(try decode(#"{"showsPreview": false}"#).showsPreview)
        let store = InMemoryKeyValueStore()
        SettingsStore(store: store).save(CastSettings(showsPreview: false))
        XCTAssertEqual(SettingsStore(store: store).load(), CastSettings(showsPreview: false))
    }

    /// 「圆角」（cornerMasks）默认关；缺项或类型不对按关读；通过 `experiments` 存取。
    func testCornerMasksDefaultsOffAndSurvivesTheStore() throws {
        func decode(_ json: String) throws -> CastSettings {
            try JSONDecoder().decode(CastSettings.self, from: Data(json.utf8))
        }
        XCTAssertFalse(CastSettings().cornerMasks)
        XCTAssertFalse(try decode(#"{"sendsAudio": true}"#).cornerMasks)
        XCTAssertFalse(try decode(#"{"experiments": {"cornerMasks": true}}"#).cornerMasks, "类型不对")
        XCTAssertTrue(try decode(#"{"experiments": {"cornerMasks": "on"}}"#).cornerMasks)
        let store = InMemoryKeyValueStore()
        SettingsStore(store: store).save(CastSettings(cornerMasks: true))
        XCTAssertEqual(SettingsStore(store: store).load(), CastSettings(cornerMasks: true))
    }

    /// 「圆角」是实验功能里的一项：读写 `cornerMasks` 即读写 `experiments` 里的那一项，不再读旧顶层 `cornerMasks`。
    func testCornerMasksIsStoredStrictlyInExperiments() throws {
        func decode(_ json: String) throws -> CastSettings {
            try JSONDecoder().decode(CastSettings.self, from: Data(json.utf8))
        }
        var settings = CastSettings()
        XCTAssertFalse(settings.experiments.isOn(Experiments.cornerMasks))
        settings.cornerMasks = true
        XCTAssertTrue(settings.experiments.isOn(Experiments.cornerMasks))
        XCTAssertEqual(settings.experiments.summary(), [Experiments.cornerMasks])
        XCTAssertEqual(settings, CastSettings(cornerMasks: true))
        settings.experiments.set(Experiments.cornerMasks, on: false)
        XCTAssertFalse(settings.cornerMasks)
        XCTAssertEqual(settings, CastSettings())

        // 不再兼容旧顶层 `cornerMasks` 键。
        XCTAssertFalse(try decode(#"{"cornerMasks": true, "sendsAudio": false}"#).cornerMasks)

        let enabled = CastSettings(cornerMasks: true)
        let saved = String(decoding: try JSONEncoder().encode(enabled), as: UTF8.self)
        let keys = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(saved.utf8)) as? [String: Any], saved)
        XCTAssertNil(keys["cornerMasks"], "顶层不再写 cornerMasks：\(saved)")
        XCTAssertEqual(keys["experiments"] as? [String: String], ["cornerMasks": "on"])
        XCTAssertEqual(try decode(saved), enabled)
    }

    /// 「实验功能」这一组读坏了不连累别的设置；表里已经没有的项读进来就丢，再存出去就没有它了。
    func testExperimentsSurviveTheStoreAndABrokenOrStaleArchiveDoesNoHarm() throws {
        func decode(_ json: String) throws -> CastSettings {
            try JSONDecoder().decode(CastSettings.self, from: Data(json.utf8))
        }
        for broken in [#""on""#, "7", "[]", "null", #"{"cornerMasks": true}"#] {
            let settings = try decode("{\"maxFrameRate\": 30, \"experiments\": \(broken)}")
            XCTAssertEqual(settings.maxFrameRate, 30, broken)
            XCTAssertEqual(settings.experiments, ExperimentChoices(), broken)
        }
        let stale = try decode(#"{"experiments": {"removedLongAgo": "on", "cornerMasks": "on"}}"#)
        XCTAssertEqual(stale.experiments.summary(), [Experiments.cornerMasks])
        let store = InMemoryKeyValueStore()
        SettingsStore(store: store).save(stale)
        let saved = String(decoding: try XCTUnwrap(store.data(forKey: "castlink.settings")), as: UTF8.self)
        XCTAssertFalse(saved.contains("removedLongAgo"), saved)
        XCTAssertEqual(SettingsStore(store: store).load(), stale)
    }

    /// 已撤下的实验项键读入时直接丢弃，不再改写 `sendsAudio` 或其他设置。
    func testUnknownOrRemovedExperimentKeyIsPrunedWithoutAlteringSendsAudio() throws {
        func decode(_ json: String) throws -> CastSettings {
            try JSONDecoder().decode(CastSettings.self, from: Data(json.utf8))
        }
        let loaded = try decode(
            #"{"sendsAudio": true, "experiments": {"removedExperiment": "on", "cornerMasks": "on"}}"#)
        XCTAssertTrue(loaded.sendsAudio)
        XCTAssertEqual(loaded.experiments.summary(), [Experiments.cornerMasks])
    }
}
