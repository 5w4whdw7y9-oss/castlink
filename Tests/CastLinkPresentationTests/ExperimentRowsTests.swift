import CastLinkCore
import CastLinkPresentation
import XCTest

@testable import CastLinkAppCore

/// 设置里「实验功能」那一组画哪几行、每一行上的字。
final class ExperimentRowsTests: XCTestCase {
    private let languages: [CastCopy] = [.chineseSimplified, .english]

    /// 正在试的每一项，两种语言里都有标题和一句说明、而且真的不一样；「几选一」的每一档都有叫法。
    /// 表里加了一行、字没写的，红在这里——不然界面上那一行只剩一个英文标识。
    func testEveryLiveExperimentHasItsWordsInBothLanguages() {
        for experiment in Experiments.all {
            let id = experiment.id
            let titles = languages.map { $0.experimentTitle(id) }
            let notes = languages.map { $0.experimentNote(id) }
            XCTAssertFalse(titles.contains(nil), "\(id) 没有标题")
            XCTAssertFalse(notes.contains(nil), "\(id) 没有说明")
            XCTAssertNotEqual(titles[0], titles[1], "\(id) 的标题两种语言一样")
            XCTAssertNotEqual(notes[0], notes[1], "\(id) 的说明两种语言一样")
            for text in (titles + notes).compactMap({ $0 }) {
                XCTAssertFalse(text.isEmpty, id)
                XCTAssertNotEqual(text, id, "\(id) 的字就是标识本身")
            }
            if case .choice(let options) = experiment.kind {
                for option in options {
                    let labels = languages.map { $0.experimentOption(id, option) }
                    XCTAssertFalse(labels.contains(nil), "\(id) 的「\(option)」那一档没有叫法")
                    XCTAssertNotEqual(labels[0], labels[1], "\(id) 的「\(option)」两种语言一样")
                }
            }
        }
    }

    /// 两种生效时机各有一句，两种语言都有、互不相同。
    func testEachEffectHasItsOwnSentence() {
        let effects: [Experiment.Effect] = [.nextCast, .nextLaunch]
        for copy in languages {
            let sentences = effects.map(copy.experimentEffect)
            XCTAssertEqual(Set(sentences).count, effects.count, "\(sentences)")
        }
        XCTAssertEqual(CastCopy.chineseSimplified.experimentEffect(.nextCast), "下次投屏时生效。")
        XCTAssertEqual(CastCopy.chineseSimplified.experimentEffect(.nextLaunch), "重新打开 CastLink 后生效。")
        XCTAssertEqual(CastCopy.english.experimentEffect(.nextCast), "Takes effect at the next cast.")
        XCTAssertEqual(
            CastCopy.english.experimentEffect(.nextLaunch), "Takes effect after CastLink is reopened.")
    }

    /// 正在试的那几项画出来的样子：照表里的先后一项一行；说明后面接着生效那一句（中文直接接，英文空一格）。
    func testTheLiveRowsCarryTheNoteFollowedByWhenItTakesEffect() throws {
        for (copy, gap) in [(CastCopy.chineseSimplified, 0), (CastCopy.english, 1)] {
            let rows = CastPresentation(copy: copy).experimentRows(ExperimentChoices())
            XCTAssertEqual(rows.map(\.id), Experiments.all.map(\.id))
            for (row, experiment) in zip(rows, Experiments.all) {
                let note = try XCTUnwrap(copy.experimentNote(experiment.id))
                let effect = copy.experimentEffect(experiment.effect)
                XCTAssertEqual(row.title, copy.experimentTitle(experiment.id))
                XCTAssertTrue(row.note.hasPrefix(note), row.note)
                XCTAssertTrue(row.note.hasSuffix(effect), row.note)
                XCTAssertEqual(row.note.count, note.count + effect.count + gap, row.note)
            }
        }
        let chinese = CastPresentation(copy: .chineseSimplified)
        var choices = ExperimentChoices()
        XCTAssertEqual(
            chinese.experimentRows(choices).first { $0.id == Experiments.cornerMasks }?.control,
            .toggle(isOn: false))
        choices.set(Experiments.cornerMasks, on: true)
        XCTAssertEqual(
            chinese.experimentRows(choices).first { $0.id == Experiments.cornerMasks }?.control,
            .toggle(isOn: true))
    }

    /// 拿一张自己摆的表看每一种的画法：开关跟着拨的走；几选一带着各档和当前那一档；字还没写的那一项拿标识顶着、
    /// 说明只剩生效那一句（界面不空着）。一项都没开也是这几行。
    func testATableOfBothKindsIsDrawnInOrderAndMissingWordsFallBackToTheIdentifier() {
        let table = [
            Experiment("alpha", effect: .nextLaunch),
            Experiment("report", choices: ["current", "other"], effect: .nextCast),
            Experiment(Experiments.cornerMasks, effect: .nextLaunch),
        ]
        let presentation = CastPresentation(copy: .chineseSimplified)
        var choices = ExperimentChoices()
        let untouched = presentation.experimentRows(choices, in: table)
        XCTAssertEqual(untouched.map(\.id), ["alpha", "report", Experiments.cornerMasks])
        XCTAssertEqual(untouched[0].title, "alpha", "字还没写：拿标识顶着")
        XCTAssertEqual(untouched[0].note, "重新打开 CastLink 后生效。")
        XCTAssertEqual(untouched[0].control, .toggle(isOn: false))
        XCTAssertEqual(
            untouched[1].control,
            .choice(
                options: [.init(id: "current", label: "current"), .init(id: "other", label: "other")],
                selected: "current"))
        XCTAssertEqual(untouched[1].note, "下次投屏时生效。")
        XCTAssertEqual(untouched[2].title, "屏幕圆角遮罩")
        XCTAssertTrue(untouched[2].note.hasSuffix("重新打开 CastLink 后生效。"), "生效那一句照这张表里写的，不照字")

        choices.set("alpha", on: true, in: table)
        choices.choose("report", "other", in: table)
        let chosen = presentation.experimentRows(choices, in: table)
        XCTAssertEqual(chosen[0].control, .toggle(isOn: true))
        XCTAssertEqual(
            chosen[1].control,
            .choice(
                options: [.init(id: "current", label: "current"), .init(id: "other", label: "other")],
                selected: "other"))
        XCTAssertEqual(chosen[2].control, .toggle(isOn: false))
        XCTAssertEqual(presentation.experimentRows(choices, in: []), [])
    }

    /// 设置页上只有一行「实验功能」，各项在点进去的那一页里。行尾写那一页里开着几个开关——默认开着的也算，
    /// 手动关掉的不算；几选一选了别的档的也算一项；一个都没有时不写。表是空的就没有这一行。
    func testTheSettingsPageShowsOneRowSayingHowManyAreOn() {
        let table = [
            Experiment("alpha", effect: .nextLaunch),
            Experiment("report", choices: ["current", "other"], effect: .nextCast),
            Experiment("beta", effect: .nextCast),
        ]
        let chinese = CastPresentation(copy: .chineseSimplified)
        let english = CastPresentation(copy: .english)
        var choices = ExperimentChoices()
        XCTAssertEqual(
            chinese.experimentsEntry(choices, in: table), ExperimentsEntry(title: "实验功能", value: nil))
        XCTAssertEqual(english.experimentsEntry(choices, in: table)?.title, "Experimental Features")

        choices.set("alpha", on: true, in: table)
        XCTAssertEqual(chinese.experimentsEntry(choices, in: table)?.value, "已开启 1 项")
        choices.choose("report", "other", in: table)
        XCTAssertEqual(chinese.experimentsEntry(choices, in: table)?.value, "已开启 2 项", "几选一选了别的档也算一项")
        XCTAssertEqual(english.experimentsEntry(choices, in: table)?.value, "2 On")
        choices.choose("report", "current", in: table)
        choices.set("alpha", on: false, in: table)
        XCTAssertNil(chinese.experimentsEntry(choices, in: table)?.value, "都拨回默认：不写")

        XCTAssertNil(chinese.experimentsEntry(choices, in: []), "没有在试的功能：那一行不出现")
        XCTAssertNotNil(chinese.experimentsEntry(ExperimentChoices()), "正在试的那张表不空：有这一行")
        // 那一页里开着几个开关，行尾就写几：默认开着的那一项也算。只数「额外打开的」的话，那一页看着 4 个开关
        // 开着、行尾写「已开启 3 项」，对不上。
        XCTAssertEqual(
            chinese.experimentsEntry(ExperimentChoices())?.value, "已开启 1 项", "什么都没拨过：默认开着的那一项算一项")
        var threeMore = ExperimentChoices()
        for id in [Experiments.quietWhenSilent, Experiments.cornerMasks, Experiments.audioFeedbackV2] {
            threeMore.set(id, on: true)
        }
        XCTAssertEqual(chinese.experimentsEntry(threeMore)?.value, "已开启 4 项", "拨开的三项 + 默认开着的一项")
        XCTAssertEqual(english.experimentsEntry(threeMore)?.value, "4 On")

        // 默认开着的那一项手动关掉：不算。别的都关着时不写，不能说「已开启 1 项」。
        var turnedOffIgnoreActivation = ExperimentChoices()
        turnedOffIgnoreActivation.set(Experiments.ignoreActivation, on: false)
        XCTAssertNil(
            chinese.experimentsEntry(turnedOffIgnoreActivation)?.value,
            "仅将默认开的 ignoreActivation 拨关且其余全关时，行尾必须为 nil")
        turnedOffIgnoreActivation.set(Experiments.cornerMasks, on: true)
        XCTAssertEqual(
            chinese.experimentsEntry(turnedOffIgnoreActivation)?.value, "已开启 1 项",
            "只开着 cornerMasks 时计为 1 项")
    }

    /// 行尾的数和点进去那一页画出来的对得上：现在在试的那几项开关，每一种拨法下，那一页画着开的有几个，行尾就写
    /// 几（一个都没有时不写）。置灰的那一行照它开关画的样子算——「投屏时传输声音」关着时，存着开的那一项画着开、
    /// 置灰，照样算一项。
    func testTheCountOnTheSettingsRowMatchesTheSwitchesDrawnOn() {
        let chinese = CastPresentation(copy: .chineseSimplified)
        let toggles = Experiments.all.filter { $0.kind == .toggle }.map(\.id)
        XCTAssertEqual(toggles.count, Experiments.all.count, "前提：现在在试的都是开关")
        for mask in 0..<(1 << toggles.count) {
            var choices = ExperimentChoices()
            for (index, id) in toggles.enumerated() {
                choices.set(id, on: mask & (1 << index) != 0)
            }
            for sendsAudio in [true, false] {
                let rows = chinese.experimentRows(CastSettings(sendsAudio: sendsAudio, experiments: choices))
                let drawnOn = rows.filter { $0.control == .toggle(isOn: true) }.count
                XCTAssertEqual(
                    chinese.experimentsEntry(choices)?.value, drawnOn == 0 ? nil : "已开启 \(drawnOn) 项",
                    "拨法 \(mask)，传输声音 \(sendsAudio)")
            }
        }
        var greyed = ExperimentChoices()
        greyed.set(Experiments.ignoreActivation, on: false)
        greyed.set(Experiments.siriCarMic, on: true)
        let row = chinese.experimentRows(CastSettings(sendsAudio: false, experiments: greyed)).first {
            $0.id == Experiments.siriCarMic
        }
        XCTAssertEqual(row?.isEnabled, false, "前提：那一行置灰")
        XCTAssertEqual(row?.control, .toggle(isOn: true), "前提：置灰的那一行画着开")
        XCTAssertEqual(chinese.experimentsEntry(greyed)?.value, "已开启 1 项")
    }

    /// 设置页「声音」那一组只有「投屏时传输声音」一个开关：画的是设置里的
    /// 值，页脚说清「关」是什么（投屏不传声音、手机的声音照它自己的去向走、开投时请车机切到蓝牙音乐）和几时算数
    /// （下次投屏）。不再提实验功能——那一项撤下了；方向盘的切歌键只说「以便使用」，实车上没验过的不写成已经管用。
    func testTheSoundSwitchIsTheOnlyOneAndItsFooterSaysWhatOffMeansAndWhenItCounts() {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)
        func idle(_ settings: CastSettings) -> CastSnapshot {
            CastSnapshot(
                receivers: ReceiverList(), session: nil, lastEnding: nil, settings: settings,
                lastReceiver: nil, sources: [SourceID("carplay.same-device")],
                selectedSource: SourceID("carplay.same-device"),
                receiverProtocols: [SinkID("easyconn.reverse")],
                selectedReceiverProtocol: SinkID("easyconn.reverse"), localAddresses: [])
        }
        let footer =
            "关闭后投屏不传输声音，手机的声音（包括 Siri 与通话）仍由手机自行播放，已连接车机蓝牙时经车机蓝牙播放；"
            + "开始投屏时会请车机切换到蓝牙音乐，以便使用方向盘的切歌按键。更改将于下次投屏时生效。"
        for sendsAudio in [true, false] {
            let row = zh.audioSetting(idle(CastSettings(sendsAudio: sendsAudio)))
            XCTAssertEqual(
                row,
                AudioSettingRow(header: "声音", title: "投屏时传输声音", isOn: sendsAudio, footer: footer))
        }
        XCTAssertFalse(footer.contains("实验功能"))
        XCTAssertFalse(footer.contains("立即生效"), "原来「关立即生效」那条路没有了")
        let english = en.audioSetting(idle(CastSettings())).footer
        XCTAssertEqual(
            english,
            "When off, casting sends no audio. The phone keeps playing its own sound, including Siri and calls, "
                + "over the car’s Bluetooth when connected. When casting starts, the car is asked to switch to "
                + "Bluetooth audio so the steering wheel’s track buttons can be used. Changes take effect on the "
                + "next cast.")
        XCTAssertNil(CastCopy.chineseSimplified.experimentTitle("audioViaCarBluetooth"), "那一项的字也撤了")
        XCTAssertNil(CastCopy.chineseSimplified.experimentNote("audioViaCarBluetooth"))
        XCTAssertFalse(
            zh.experimentRows(ExperimentChoices()).contains { $0.id == "audioViaCarBluetooth" },
            "实验功能那一页里没有它了")
    }

    /// 「Siri 使用手机麦克风」已撤掉：即便旧存档里存着 `"usePhoneMicForVoice": "on"`，读入不崩、
    /// 实验功能列表里不再出现该项，也不影响其余正常项。
    func testRetiredPhoneMicrophoneForSiriDoesNotAppearEvenWhenSavedInLegacySettings() throws {
        let zh = CastPresentation(copy: .chineseSimplified)
        let legacyJSON = Data(#"{"usePhoneMicForVoice":"on","cornerMasks":"on"}"#.utf8)
        let choices = try JSONDecoder().decode(ExperimentChoices.self, from: legacyJSON)
        let settings = CastSettings(sendsAudio: false, experiments: choices)
        let rows = zh.experimentRows(settings)
        XCTAssertFalse(rows.contains { $0.id == "usePhoneMicForVoice" }, "已撤掉的项不再出现在实验功能列表里")
        XCTAssertEqual(rows.count, Experiments.all.count)
        XCTAssertTrue(
            rows.filter { $0.id != Experiments.siriCarMic }.allSatisfy(\.isEnabled),
            "其余实验项不随「投屏时传输声音」置灰")
        XCTAssertNil(CastCopy.chineseSimplified.experimentTitle("usePhoneMicForVoice"))
        XCTAssertNil(CastCopy.chineseSimplified.experimentNote("usePhoneMicForVoice"))
    }

    /// 「Siri 使用车机麦克风」默认关；当「投屏时传输声音」关着时该项不生效并置灰，说明换成原因。
    func testSiriCarMicExperimentRowDisablesWhenSendAudioIsOff() throws {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)

        let audioOnRows = zh.experimentRows(CastSettings(sendsAudio: true))
        let onRow = try XCTUnwrap(audioOnRows.first { $0.id == Experiments.siriCarMic })
        XCTAssertEqual(onRow.title, "Siri 使用车机麦克风")
        XCTAssertEqual(onRow.control, .toggle(isOn: false), "默认关")
        XCTAssertTrue(onRow.isEnabled)
        XCTAssertTrue(onRow.note.contains("自动停止"))
        XCTAssertTrue(onRow.note.hasSuffix("下次投屏时生效。"))

        var turnedOn = CastSettings(sendsAudio: false)
        turnedOn.experiments.set(Experiments.siriCarMic, on: true)
        let audioOffRows = zh.experimentRows(turnedOn)
        let offRow = try XCTUnwrap(audioOffRows.first { $0.id == Experiments.siriCarMic })
        XCTAssertFalse(offRow.isEnabled, "「投屏时传输声音」关闭时置灰")
        XCTAssertEqual(offRow.control, .toggle(isOn: true), "置灰仍照存着的值画")
        XCTAssertEqual(offRow.note, "需先开启「投屏时传输声音」。")

        let enOffRow = try XCTUnwrap(
            en.experimentRows(turnedOn).first { $0.id == Experiments.siriCarMic })
        XCTAssertEqual(enOffRow.title, "Use Car Microphone for Siri")
        XCTAssertFalse(enOffRow.isEnabled)
        XCTAssertEqual(enOffRow.note, "Turn on Send Audio to Car first.")
    }

    /// 苹果端入口接线（Linux 不编 `App/`，拿源码文字钉死）：
    /// 实验开关 `siriCarMic` 必须同时接到同机源的 Siri 上下行以及亿连接收端的「车机报无麦也照请」闭包。
    func testAppCompositionRootWiresSiriCarMicExperimentIntoCarPlayAndEasyConn() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let registration = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/ExperimentalCarPlayRegistration.swift"),
            encoding: .utf8)
        XCTAssertTrue(
            registration.contains(
                """
                                if experiments.isOn(Experiments.siriCarMic) {
                                    debugConfig.enablesSiriMicrophoneUplink = true
                                    debugConfig.forwardsSiriAudio = true
                                }
                """),
            "同机源注册须按 siriCarMic 打开 Siri 上下行")
        let liveEnv = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/LiveEnvironment.swift"),
            encoding: .utf8)
        XCTAssertTrue(
            liveEnv.contains(
                "asksForMicrophoneEvenIfTheCarSaysNone: experiments.isOn(Experiments.siriCarMic)"),
            "亿连接收端须按 siriCarMic 每次开投现读决定是否硬请")
    }

    /// 上一条说的那一行是展示层给的；设置页（只在 Apple 平台上编）得真照它画：拿整份设置去要各行（不是只拿实验功能的
    /// 那几个选择——那样要不到「置灰」），开关照 `isEnabled` 置灰。这里拿源码对着，Linux 上也看得住。
    func testTheSettingsPageDrawsTheExperimentRowsFromTheWholeSettingsAndDisablesTheGreyedOne() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/SettingsView.swift"), encoding: .utf8
        )
        XCTAssertTrue(
            source.contains("let rows = model.presentation.experimentRows(model.snapshot.settings)\n"))
        XCTAssertTrue(source.contains(".disabled(!row.isEnabled)"))
    }

    /// 正投着的时候拨「投屏时传输声音」：这一遍照开投时的走。开关画的是拨成的值；这一遍
    /// 开投时的值和它不一样，页脚后面明说这一遍怎样、几时生效——不然用户拨了没变化，以为这个开关没用。一样的、
    /// 没在投的，不接这一句。
    func testFlippingTheSoundSwitchDuringACastSaysThisCastStaysAsItStarted() {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)
        let peer = DiscoveredPeer(id: "car:10930", name: "我的车", sinkID: SinkID("easyconn.reverse"))
        func snapshot(sendsAudio: Bool, castAudio: SessionAudio?) -> CastSnapshot {
            let session = castAudio.map {
                SessionSnapshot(
                    peer: peer, source: SourceID("carplay.same-device"),
                    phase: .streaming(
                        NegotiatedFormat(width: 1904, height: 672, fps: 30, videoCodec: .h264, hasAudio: true)
                    ),
                    reconnects: 0, throughput: .zero, audio: $0)
            }
            return CastSnapshot(
                receivers: ReceiverList(), session: session, lastEnding: nil,
                settings: CastSettings(sendsAudio: sendsAudio),
                lastReceiver: nil, sources: [SourceID("carplay.same-device")],
                selectedSource: SourceID("carplay.same-device"),
                receiverProtocols: [SinkID("easyconn.reverse")],
                selectedReceiverProtocol: SinkID("easyconn.reverse"), localAddresses: [])
        }
        let base = zh.audioSetting(snapshot(sendsAudio: true, castAudio: nil)).footer

        // 1. 开着开的投（在出声、暂无声音、被车机占着、源没有声音——都不是「留给手机」），中途拨成关。
        for carried: SessionAudio in [
            .playing, .idle, .displaced, .off(.sourceHasNone), .off(.receiverTakesNone),
        ] {
            let row = zh.audioSetting(snapshot(sendsAudio: false, castAudio: carried))
            XCTAssertFalse(row.isOn, "开关画的是拨成的值")
            XCTAssertEqual(row.footer, base + "本次投屏仍按开始时的设置进行。", "\(carried)")
            XCTAssertEqual(
                zh.audioSetting(snapshot(sendsAudio: true, castAudio: carried)).footer, base, "没拨：不接")
        }
        XCTAssertTrue(
            en.audioSetting(snapshot(sendsAudio: false, castAudio: .playing)).footer.hasSuffix(
                " Changes take effect on the next cast. This cast continues with the setting it started with."
            ))

        // 2. 关着开的投（声音留给手机），中途拨成开。
        let turnedOn = zh.audioSetting(snapshot(sendsAudio: true, castAudio: .off(.leftToPhone)))
        XCTAssertTrue(turnedOn.isOn)
        XCTAssertEqual(turnedOn.footer, base + "本次投屏仍按开始时的设置进行。")
        XCTAssertEqual(
            zh.audioSetting(snapshot(sendsAudio: false, castAudio: .off(.leftToPhone))).footer, base, "没拨：不接")

        // 3. 没在投：只有平常那一句。
        XCTAssertEqual(zh.audioSetting(snapshot(sendsAudio: false, castAudio: nil)).footer, base)
    }
}
