import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

/// 文案齐全：每个阶段、原因、手动地址错误在两种语言里都有说法，而且两种语言真的不同。
final class CastCopyTests: XCTestCase {
    private let stages: [CastStage] = [.discovery, .link, .handshake, .negotiation, .media]
    /// 全部原因：新加的原因自动进来，没有说法就红。
    private let reasons = CastFailure.Reason.allCases
    private let languages: [CastCopy] = [.chineseSimplified, .english]

    func testEveryStageReasonAndManualErrorHasCopyInBothLanguages() {
        for copy in languages {
            for stage in stages {
                XCTAssertFalse(copy.failureTitle(stage, receiver: nil).isEmpty)
                XCTAssertTrue(copy.failureTitle(stage, receiver: "我的车").contains("我的车"), "点名时标题里要有名字")
            }
            for reason in reasons {
                XCTAssertFalse(copy.reasonMessage(reason).isEmpty)
                XCTAssertFalse(copy.reasonSuggestion(reason).isEmpty)
            }
            for error in [ManualReceiverError.invalidHost, .invalidPort, .unknownProtocol] {
                XCTAssertFalse(copy.manualError(error).isEmpty)
            }
            XCTAssertEqual(
                Set(stages.map { copy.failureTitle($0, receiver: nil) }).count, stages.count, "每个阶段的标题各不相同")
            XCTAssertEqual(Set(reasons.map { copy.reasonMessage($0) }).count, reasons.count, "每个原因的说法各不相同")
        }
    }

    /// 只有「配件身份没被手机接受」才叫用户去看证书。真机上认证通过了、手机却没有来连的那几遍，
    /// 以前给的建议就是证书那一句：笼统的「投屏内容未能开始」和别的原因都不许再指向证书。
    func testOnlyTheTwoIdentityReasonsPointAtTheCertificate() {
        for copy in languages {
            let pointing = reasons.filter { reason in
                let advice = copy.reasonSuggestion(reason)
                return advice.contains("证书") || advice.lowercased().contains("certificate")
            }
            XCTAssertEqual(pointing.map { "\($0)" }, ["identityRejected", "identityMissing"])
        }
    }

    /// 清空诊断信息前问的那一句里「不受影响」的几样：MFi 证书只在需要导入的那种包里列；安装包里自带证书的包里
    /// 证书不归用户管理，界面不提。
    func testClearingDiagnosticsNamesTheCertificateOnlyWhereItIsImported() {
        let chinese = CastCopy.chineseSimplified
        XCTAssertEqual(
            chinese.clearDiagnosticsMessage(mentionsCertificate: true),
            "将删除全部投屏记录和诊断日志，无法恢复。设置、车机热点、MFi 证书和车机列表不受影响。")
        XCTAssertEqual(
            chinese.clearDiagnosticsMessage(mentionsCertificate: false),
            "将删除全部投屏记录和诊断日志，无法恢复。设置、车机热点和车机列表不受影响。")
        let english = CastCopy.english
        XCTAssertEqual(
            english.clearDiagnosticsMessage(mentionsCertificate: true),
            "All cast history and diagnostic logs will be deleted. This can’t be undone. Settings, car hotspots, the MFi certificate, and the car list aren’t affected."
        )
        XCTAssertEqual(
            english.clearDiagnosticsMessage(mentionsCertificate: false),
            "All cast history and diagnostic logs will be deleted. This can’t be undone. Settings, car hotspots, and the car list aren’t affected."
        )
    }

    func testTheTwoLanguagesAreActuallyDifferent() {
        let chinese = CastCopy.chineseSimplified
        let english = CastCopy.english
        func hasHan(_ text: String) -> Bool {
            text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        }
        for stage in stages {
            XCTAssertTrue(hasHan(chinese.failureTitle(stage, receiver: nil)))
            XCTAssertFalse(hasHan(english.failureTitle(stage, receiver: nil)))
        }
        for reason in reasons {
            XCTAssertTrue(hasHan(chinese.reasonSuggestion(reason)))
            XCTAssertFalse(hasHan(english.reasonSuggestion(reason)))
        }
    }

    func testPreferredLanguageIsTheFirstSupportedOne() {
        XCTAssertEqual(CastCopy.preferred(["zh-Hans-CN"]), .chineseSimplified)
        XCTAssertEqual(CastCopy.preferred(["zh-Hant-TW", "en"]), .chineseSimplified)
        XCTAssertEqual(CastCopy.preferred(["en-GB", "zh-Hans"]), .english)
        XCTAssertEqual(CastCopy.preferred(["ja-JP", "zh-Hans-CN"]), .chineseSimplified, "日语不支持，往后找")
        XCTAssertEqual(CastCopy.preferred(["fr-FR"]), .english)
        XCTAssertEqual(CastCopy.preferred([]), .english)
    }

    func testProtocolAndSourceNames() {
        let chinese = CastCopy.chineseSimplified
        let english = CastCopy.english
        XCTAssertEqual(chinese.protocolName(SinkID("easyconn.reverse")), "车机")
        XCTAssertEqual(english.protocolName(SinkID("easyconn.reverse")), "Car")
        XCTAssertEqual(chinese.protocolName(SinkID("carlife")), "车机（实验性）")
        XCTAssertEqual(chinese.protocolName(SinkID("browser.receiver")), "车机浏览器")
        XCTAssertEqual(chinese.protocolName(SinkID("future.sink")), "future.sink", "不认识的协议原样显示")
        XCTAssertEqual(english.sourceName(SourceID("carplay.loopback")), "In-Car Interface")
        XCTAssertEqual(chinese.sourceName(SourceID("carplay.same-device")), "车载界面", "实验性的同机源：界面上不写商标名")
        XCTAssertEqual(english.sourceName(SourceID("recording")), "recording")
    }

    func testResolutionLimitsAreWidthByHeightNotTelevisionNames() {
        XCTAssertEqual(CastCopy.chineseSimplified.resolutionName(.automatic), "自动")
        XCTAssertEqual(CastCopy.chineseSimplified.resolutionName(.hd720), "1280 × 720", "车机多是宽屏：写宽 × 高")
        XCTAssertEqual(CastCopy.english.resolutionName(.hd1080), "1920 × 1080")
        XCTAssertEqual(CastCopy.chineseSimplified.resolutionName(.uhd2160), "3840 × 2160", "最大的一档也写宽 × 高")
        XCTAssertEqual(CastCopy.english.resolutionName(.uhd2160), "3840 × 2160")
    }

    func testParameterizedCopy() {
        XCTAssertEqual(CastCopy.chineseSimplified.statusReconnecting(attempt: 3), "连接中断，正在重新连接（第 3 次）")
        XCTAssertEqual(
            CastCopy.english.statusReconnecting(attempt: 3), "Connection lost. Reconnecting (attempt 3).")
        XCTAssertEqual(CastCopy.english.statusViewers(1), "1 browser watching")
        XCTAssertEqual(CastCopy.english.statusViewers(2), "2 browsers watching")
        // 实时数据里「已发送 N 帧」：英文里数是 1 时用单数（写成过 1 frames sent）。
        XCTAssertEqual(CastCopy.english.liveSent("1"), "1 frame sent")
        XCTAssertEqual(CastCopy.english.liveSent("1,234"), "1,234 frames sent")
        XCTAssertEqual(CastCopy.english.liveSent("0"), "0 frames sent")
        XCTAssertEqual(CastCopy.chineseSimplified.liveSent("1"), "已发送 1 帧")
        XCTAssertEqual(CastCopy.chineseSimplified.failureTitle(.link, receiver: "我的车"), "无法连接“我的车”")
        XCTAssertEqual(
            CastCopy.english.failureTitle(.link, receiver: "My Car"), "Unable to Connect to “My Car”")
        XCTAssertEqual(CastCopy.chineseSimplified.unavailableTitle("车机"), "车机搜索失败")
    }

    /// 等手机把车载界面准备好的那一句，两种语言说的是同一件事：中文是「可能需要数十秒」，英文不另说一个上限
    /// （写成过「最多一分钟」）。
    func testWaitingForTheInCarInterfaceSaysTheSameInBothLanguages() {
        XCTAssertEqual(CastCopy.chineseSimplified.detailWaitingForInCar, "手机的车载界面就绪后将显示画面，可能需要数十秒。")
        XCTAssertEqual(
            CastCopy.english.detailWaitingForInCar,
            "The picture appears once the phone’s in-car interface is ready, which can take tens of seconds.")
    }

    /// 待统一的术语只写在 `terms` 里，别处一律引用：调整叫法时改一处，按钮、标题、提示、帮助一起变。
    func testUndecidedTermsAreWrittenOnlyInTerms() throws {
        var source = try castCopySource()
        let block = try XCTUnwrap(source.range(of: "public var terms: Terms {"))
        let blockEnd = try XCTUnwrap(source.range(of: "\n    }\n", range: block.upperBound..<source.endIndex))
        source.removeSubrange(block.lowerBound..<blockEnd.upperBound)
        // 英文的 Tap 是普通动词，不是待定的词
        let words = Set(
            languages.flatMap { copy in
                let terms = copy.terms
                return [terms.tap]
            }
        ).subtracting(["Tap"])
        for literal in try stringLiterals(in: source) {
            for word in words where literal.contains(word) {
                XCTFail("「\(literal)」里直接写了「\(word)」，改用 `terms`")
            }
        }
    }

    /// 界面文案语气与用词的机检规则：不称呼用户，不使用语气词、问句与感叹，内部术语不进入界面。
    /// 原型那边 `mockups/check.mjs` 查的是同一份清单，改一边要改另一边。
    ///
    /// 第二组是口语：书面的写法是「未 / 无」「此 / 该 / 本」
    /// 「中」「已连接」「填写」「轻点」「帧」。新句子撞上哪一条就改句子；确实要用那个字的，把例外写进那一条的正则里。
    func testCopyFollowsTheToneRules() throws {
        let chinese =
            ["你", "[吧呢啦哦吗]", "[？?！!]", "看看|试试|一下|出了点", "接收端|握手|(?<!输)出画面|拷贝|忘掉"] + Self.colloquialChinese
        let english = [#"(?i)\b(we|we’ll|us|our)\b"#, "[!?]", #"(?i)\bjust\b"#, "—", "Something went wrong"]
        let literals = try stringLiterals(in: castCopySource())
        XCTAssertGreaterThan(literals.count, 300)
        for literal in literals {
            // 手动地址的错误提示要把不允许的字符列出来
            let text = literal.replacingOccurrences(of: #"/ \\ @ ? #"#, with: "")
            let isChinese = text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            for pattern in isChinese ? chinese : english
            where text.range(of: pattern, options: .regularExpression) != nil {
                XCTFail("「\(literal)」不合语气规定（\(pattern)）")
            }
        }
    }

    /// 证书在界面上的叫法（「MFi 证书」）和「导入」这个动词只在 `terms` 里
    /// 各写一次：调整叫法时改那一处，每一句都跟着变。别处再写出这两个词，这一条红。
    /// 中文句子里用的那一项前面带一个空格：它前面都是汉字，汉字和拉丁字母之间空一格（「导入 MFi 证书」）。
    func testTheCertificateNameAndTheImportVerbAreWrittenInOnePlace() throws {
        let literals = try stringLiterals(in: castCopySource())
        let terms = CastCopy.chineseSimplified.terms
        XCTAssertEqual(terms.certificateTitle, "MFi 证书")
        XCTAssertEqual(terms.certificate, " MFi 证书", "句子里用的：前面是汉字，带一个空格")
        XCTAssertEqual(terms.importing, "导入")
        XCTAssertEqual(
            literals.filter { $0.contains(terms.certificateTitle) },
            [terms.certificate, terms.certificateTitle],
            "中文的叫法只在 terms 里：句子里用的、标题上用的各一处")
        XCTAssertFalse(literals.contains { $0.contains("配件证书") }, "旧的叫法不再写")
        XCTAssertEqual(literals.filter { $0.contains(terms.importing) }, [terms.importing])
        let english = CastCopy.english.terms
        XCTAssertEqual(
            literals.filter { $0.range(of: english.certificate, options: .caseInsensitive) != nil },
            [english.certificate, english.certificateTitle])
        // 拼出来的句子里确实带着它
        XCTAssertEqual(CastCopy.chineseSimplified.certificateImport, "导入 MFi 证书")
        XCTAssertEqual(CastCopy.english.certificateImport, "Import MFi Certificate")
        XCTAssertEqual(CastCopy.chineseSimplified.reasonMessage(.identityMissing), "缺少可用的 MFi 证书。")
        XCTAssertEqual(
            CastCopy.english.reasonMessage(.identityMissing), "No MFi certificate is available.")
    }

    /// 叫法是拉丁字母开头的，拼进中文句子时前后的空格要对：句首、单独成一行的不带空格；跟在汉字后面的空一格；
    /// 不出现两个空格连着。每一句拿证书的叫法拼的话都过一遍（三处的标题和按钮、页脚、十七种没成、失败的原因和建议、
    /// 投屏记录里那一步）。
    func testTheCertificateNameSitsRightInChineseSentences() {
        let copy = CastCopy.chineseSimplified
        var sentences = [
            copy.certificateTitle, copy.certificateImport, copy.certificateReplace, copy.certificateRemove,
            copy.certificateMissingTitle, copy.certificateMissingBody, copy.certificateUnreadableTitle,
            copy.certificateUnreadableBody, copy.certificateUnavailableTitle, copy.certificateWhatToChoose,
            copy.certificateMissingFooter, copy.certificateImportedFooter, copy.certificateRemoveMessage,
        ]
        sentences += AccessoryIdentityImportProblem.allCases.map { copy.certificateProblem($0) }
        for reason in [CastFailure.Reason.identityMissing, .identityUnreadable, .identityRejected] {
            sentences.append(copy.reasonMessage(reason))
            sentences.append(copy.reasonSuggestion(reason))
        }
        let named = sentences.filter { $0.contains("MFi") }
        XCTAssertGreaterThanOrEqual(named.count, 20, "拿叫法拼的句子都在这里面")
        for sentence in sentences {
            XCTAssertFalse(sentence.hasPrefix(" "), "「\(sentence)」句首多了空格")
            XCTAssertFalse(sentence.contains("  "), "「\(sentence)」里有两个空格连着")
            XCTAssertNil(
                sentence.range(of: "[\u{4e00}-\u{9fff}]MFi", options: .regularExpression),
                "「\(sentence)」里汉字和 MFi 之间少了空格")
            XCTAssertNil(
                sentence.range(of: "(?<=[，。；：、「（])\\s+MFi", options: .regularExpression),
                "「\(sentence)」里标点后面多了空格")
        }
        XCTAssertEqual(copy.certificateMissingTitle, "尚未导入 MFi 证书")
        XCTAssertEqual(copy.certificateWhatToChoose, "请选择 MFi 证书的证书链和私钥两个文件，或包含两者的 zip、tar 压缩包。")
        XCTAssertEqual(copy.certificateProblem(.nothingRecognized), "所选文件中未找到 MFi 证书，请重新选择。")
    }

    /// 口语的清单，一条一类；右边是书面的写法。
    static let colloquialChinese = [
        "没",  // 未 / 无 / 缺少
        "[这那]",  // 此 / 该 / 本
        "它|把",  // 写出名词；「将」
        "(?<![轻热])点",  // 轻点（`terms.tap`）；「热点」不算
        "里",  // 中
        "着",  // 已连接、已打开
        "(?<![需必重主摘])要(?!求)",  // 需 / 须 / 将
        "就(?!绪)",  // 即 / 将
        "(?<![必选])填(?!写)",  // 填写 / 输入；「必填」「选填」不算
        "连[上回不法]|来连|去连",  // 连接 / 重新连接 / 发起连接
        "带了|关开|关掉|划掉|换[了过]|等了|投过",  // 已发送 / 关闭后重新打开 / 更换 / 等待 / 投屏后
        "可以试|多半|不了|一字不差|别的|跟不上|发虚",  // 可尝试 / 可能 / 无法 / 完全一致 / 其他 / 滞后 / 模糊
        "怎么|哪一|多久|能看到|能填",
        "幅",  // 帧
        "已发(?![送现])",  // 已发送（「已发现」不算）
        "时应用",  // 「下次投屏时生效」，不写「下次投屏时应用」（容易读成 App）
    ]

    /// 清单本身有牙：此前筛出的几句旧口语写法，每一句都撞得上至少一条。
    func testTheColloquialListCatchesTheOldWording() {
        let old = [
            "带了 Wi‑Fi", "没带 Wi‑Fi", "仍在等待：可关开一次 Wi‑Fi", "手机没有来连", "MFi 证书用不了",
            "给这台车机填的 Wi‑Fi 不是手机现在连着的那个。", "车机没再连回来，已自动结束",
            "每台车机各记一份。这里是最近投的那一台，别的车机在它的详情里改。", "填的 DPI 这块屏用不了，已按自动。",
            "画面跟不上每秒 60 幅，在动时会发虚。", "手机要先连上车机的热点，车机上要开着投屏应用。",
            "多半是密码不对或没填。", "对下一次投屏生效，下次投屏时应用。", "还没有投屏记录",
            "已发 1,234 帧",
        ]
        for text in old {
            XCTAssertTrue(
                Self.colloquialChinese.contains { text.range(of: $0, options: .regularExpression) != nil },
                "「\(text)」没被口语清单拦住")
        }
    }

    /// 「请求手机连接」那一步发没发 Wi‑Fi 的三种书面说法。不写「…信息」：详情里那一行的值跟在
    /// 「+1.7 秒 · 」后面，多两个字就折出一个字的尾巴（原型里量过，自检钉着一行放得下）。
    func testTheWiFiNoteInHistoryIsWrittenFormally() throws {
        let source = try castCopySource()
        for text in ["已发送热点", "已发送热点（无密码）", "未发送热点"] {
            XCTAssertTrue(source.contains("\"\(text)\""), "文案里要有「\(text)」")
        }
        let literals = try stringLiterals(in: source)
        for text in ["带了", "没带"] {
            XCTAssertFalse(literals.contains { $0.contains(text) }, "文案里不再写「\(text)」")
        }
    }

    /// 没有哪一句叫人去开手机的个人热点：车机连手机热点那一档车载界面尚未验通，不作推荐。
    /// 说到个人热点的别的话照旧（地址走的是哪个网络、那一档没连上时的原因）。这条路后续验通后再放开。
    func testNothingTellsTheUserToTurnOnThePersonalHotspot() throws {
        let literals = try stringLiterals(in: castCopySource())
        XCTAssertGreaterThan(literals.count, 300)
        let asks = [
            "(开启|打开|启用|开着|开)(手机的?)?个人热点", "个人热点.{0,6}(供|给)车机",
            #"(?i)turn(ing)? on (the |your )?(phone’s )?personal hotspot"#,
            #"(?i)enable (the )?personal hotspot"#,
        ]
        for literal in literals {
            for pattern in asks where literal.range(of: pattern, options: .regularExpression) != nil {
                XCTFail("「\(literal)」叫用户去开个人热点（\(pattern)）")
            }
        }
        XCTAssertEqual(CastCopy.chineseSimplified.noAddress, "手机当前无可用的网络地址。请将手机连接到车机热点。")
        XCTAssertEqual(
            CastCopy.english.noAddress,
            "The phone has no network address. Connect the phone to the car’s hotspot.")
    }

    /// 「车机没有应答」和「答应了却不反连」都是车机卡在半握手：建议同一句，退出重开投屏应用。
    func testANonRespondingCarGetsTheSameAdviceAsOneThatNeverCalledBack() {
        for copy in [CastCopy.chineseSimplified, CastCopy.english] {
            XCTAssertEqual(
                copy.reasonSuggestion(.receiverNotResponding), copy.reasonSuggestion(.receiverDidNotCallBack))
        }
        XCTAssertEqual(
            CastCopy.chineseSimplified.reasonSuggestion(.receiverNotResponding), "请在车机上退出并重新打开投屏应用，然后重试。")
    }

    /// 手机无局域网、无法访问车机、使用个人热点未连上三处建议与实际连接流程一致：不再引导手动连车机热点，
    /// 关掉个人热点后指引使用首页「开始投屏」。
    func testUpdatedHotspotAndReachabilitySuggestionsMatchActualFlow() {
        let zh = CastCopy.chineseSimplified
        let en = CastCopy.english
        XCTAssertEqual(
            zh.reasonSuggestion(.phoneHasNoLocalNetwork),
            "请靠近车机后重试，CastLink 将自动连接车机热点。")
        XCTAssertEqual(
            en.reasonSuggestion(.phoneHasNoLocalNetwork),
            "Stay near the car and try again; CastLink will join the car’s hotspot automatically.")
        XCTAssertEqual(
            zh.reasonSuggestion(.receiverUnreachable),
            "请确认车机上的投屏应用已打开，然后重试。")
        XCTAssertEqual(
            en.reasonSuggestion(.receiverUnreachable),
            "Make sure the projection app is open on the car, then try again.")
        XCTAssertEqual(
            zh.reasonSuggestion(.phoneDidNotConnectOnHotspot),
            "车载界面尚未通过此方式连接成功。请关闭手机的个人热点，靠近车机后轻点「开始投屏」。")
        XCTAssertEqual(
            en.reasonSuggestion(.phoneDidNotConnectOnHotspot),
            "This way of connecting hasn’t worked yet. Turn off the phone’s Personal Hotspot, stay near the car, and tap Start Casting."
        )
    }

    /// 实验功能页脚须与诊断记录实际口径一致（记的是更改过默认设置的项目，而非所有开启项）。
    func testExperimentsFooterStatesNonDefaultItemsAreNoted() {
        XCTAssertEqual(
            CastCopy.chineseSimplified.experimentsFooter,
            "以下功能仍在测试，可能不稳定，也可能在后续版本中移除。更改过默认设置的项目会记入诊断信息。")
        XCTAssertEqual(
            CastCopy.english.experimentsFooter,
            "These features are still being tested. They may be unstable and may be removed in a later version. "
                + "Items changed from their defaults are noted in the diagnostics.")
    }

    /// 界面上不出现第三方的产品名、协议名、品牌名与车型名。名单 `Tools/ci/ui-names.txt`
    /// 与原型自检、`Tools/ci/ui-names.py` 共用；代码标识符形状的字面量（全小写、点分，如 `easyconn.reverse`）不算。
    /// 环境变量 `CASTLINK_UI_NAMES_EXTRA` 给了另一份名单的路径（不在仓库里的）就连它一起查；给了却读不了，这条不过。
    func testCopyHasNoThirdPartyNames() throws {
        let patterns = try thirdPartyNamePatterns()
        XCTAssertGreaterThan(patterns.count, 5)
        let literals = try stringLiterals(in: castCopySource())
        XCTAssertGreaterThan(literals.count, 300)
        let identifier = #"^[a-z0-9._:\-]+$"#
        for literal in literals where literal.range(of: identifier, options: .regularExpression) == nil {
            for name in thirdPartyNames(in: literal, patterns) {
                XCTFail("「\(literal)」里出现了第三方名称「\(name)」")
            }
        }
    }

    /// 设置的「投屏协议」一栏里第一种协议写它的协议名 EasyConn，所以这个名字不在名单里；
    /// 另一种车机协议只写简写 CL，名单上其余的名字照旧拦。
    func testTheProtocolNameIsShownAndTheOtherThirdPartyNamesAreStillCaught() throws {
        for copy in languages {
            XCTAssertEqual(copy.protocolShortName(SinkID("easyconn.reverse")), "EasyConn")
            XCTAssertEqual(copy.protocolShortName(SinkID("carlife")), "CL")
            XCTAssertTrue(copy.protocolExplanation.hasPrefix("EasyConn"))
        }
        let patterns = try thirdPartyNamePatterns()
        XCTAssertEqual(thirdPartyNames(in: "EasyConn：车机上的投屏应用（默认）。", patterns), [])
        for (text, name) in [
            ("亿连车机", "亿连"), ("亿联", "亿联"), ("CarLife 车机", "CarLife"), ("carplay", "CarPlay"),
            ("百度地图", "百度"), ("Baidu Maps", "Baidu"),
        ] {
            XCTAssertTrue(thirdPartyNames(in: text, patterns).contains(name), "「\(text)」里的「\(name)」没被拦住")
        }
    }

    /// 名单上的名字和各自的匹配式：中文按子串；含拉丁字母的按整词、不分大小写。
    /// 环境变量给了另一份名单就连它一起读。
    private func thirdPartyNamePatterns() throws -> [(name: String, pattern: String)] {
        func listed(_ text: String) -> [String] {
            text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        }
        var names = listed(try repositoryFile("Tools/ci/ui-names.txt"))
        if let extra = ProcessInfo.processInfo.environment["CASTLINK_UI_NAMES_EXTRA"], !extra.isEmpty {
            names += listed(try String(contentsOf: URL(fileURLWithPath: extra), encoding: .utf8))
        }
        return names.map { name in
            let escaped = NSRegularExpression.escapedPattern(for: name)
            let latin = name.range(of: "[A-Za-z]", options: .regularExpression) != nil
            return (name, latin ? "(?i)(?<![A-Za-z])\(escaped)(?![A-Za-z])" : escaped)
        }
    }

    private func thirdPartyNames(in text: String, _ patterns: [(name: String, pattern: String)]) -> [String] {
        patterns.filter { text.range(of: $0.pattern, options: .regularExpression) != nil }.map(\.name)
    }

    private func castCopySource() throws -> String {
        try repositoryFile("Sources/Presentation/CastCopy.swift")
    }

    private func repositoryFile(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// 源码里的字符串字面量（跳过注释行），插值换成「…」。
    private func stringLiterals(in source: String) throws -> [String] {
        let code = source.split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        let literal = try NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        return literal.matches(in: code, range: NSRange(code.startIndex..., in: code)).compactMap { match in
            Range(match.range(at: 1), in: code).map {
                code[$0].replacingOccurrences(
                    of: #"\\\((?:[^()]|\([^()]*\))*\)"#, with: "…", options: .regularExpression)
            }
        }
    }
}
