import CastLinkAppCore
import CastLinkCore
import XCTest

@testable import CastLinkPresentation

/// 设置 › 诊断信息 › 投屏记录：按投屏分开，车载界面那条路走到哪一步、停在哪一步。
final class CastHistoryTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!

    private func record(_ kind: DiagnosticsRecord.Kind, at seconds: Double) -> DiagnosticsRecord {
        DiagnosticsRecord(time: start + seconds, process: .app, kind: kind)
    }

    private func note(_ topic: String, at seconds: Double, _ fields: [(String, String)] = [])
        -> DiagnosticsRecord
    {
        var note = record(.note, at: seconds)
        note.note = .init(topic: topic, fields: fields.map { .init(name: $0.0, value: $0.1) })
        return note
    }

    private func castStart(at seconds: Double, source: String = "carplay.same-device") -> [DiagnosticsRecord]
    {
        var started = record(.sessionStarted, at: seconds + 0.01)
        started.session = .init(
            peer: .init(
                sink: "browser.receiver", id: "browser", name: "Browser", identity: nil, lastUsed: nil),
            source: source, launch: "inApp")
        return [
            note("cast.start", at: seconds, [("n", "1"), ("source", source), ("sink", "browser.receiver")]),
            started,
        ]
    }

    /// 典型失败样例之一：手机一路认了配件，就是没来连控制口。
    private var stuckAtControl: [DiagnosticsRecord] {
        [
            record(.launched, at: 0), note("carplay.identity", at: 0.2, [("status", "imported")]),
            // 真的次序：内容源造出来时就记本机地址，`cast.start` 在那之后。
            note("carplay.same_device.local_address", at: 9.99, [("kind", "wifi"), ("interface", "en0")]),
        ]
            + castStart(at: 10)
            + [
                note("carplay.receiver.listening", at: 10.2, [("control", "7000")]),
                note("carplay.same_device.advertised", at: 10.3, [("port", "7000")]),
                note("carplay.bridge.started", at: 10.5, [("requestedType", "2"), ("connectionType", "2")]),
                note("carplay.iap2.linked", at: 10.8, [("session", "1")]),
                note("carplay.iap2.authenticated", at: 11.2),
                note("carplay.iap2.identified", at: 11.5),
                note("carplay.iap2.carplay_available", at: 11.6, [("transports", "wifi")]),
                note("carplay.iap2.session_requested", at: 11.7),
                note(
                    "carplay.iap2.control_connect_timeout", at: 56.7, [("linked", "1"), ("requested", "1")]),
                note(
                    "cast.end", at: 56.9,
                    [
                        ("n", "1"), ("cause", "failed"), ("stage", "media"), ("reason", "contentDidNotStart"),
                        ("frames", "0"), ("afterMs", "46900"),
                    ]),
            ]
    }

    func testAStuckRunSaysWhereItStoppedWithTheCode() throws {
        let entries = chinese.castHistory(stuckAtControl, now: start + 60, timeZone: utc)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entry.title, "车机浏览器")
        XCTAssertTrue(entry.failed)
        XCTAssertEqual(entry.subtitle, "08:00 · 投屏内容未能开始")
        XCTAssertEqual(entry.detail.summary, "投屏内容未能开始 · 47 秒")
        XCTAssertEqual(Self.stopLine(entry.detail), "中止于：控制连接 · control_connect_timeout")
        XCTAssertEqual(entry.detail.stoppedAt, "中止于：控制连接 · 手机未发起连接", "屏幕上那一句写人话")

        let steps = entry.detail.steps
        XCTAssertEqual(steps.count, 16)
        XCTAssertEqual(steps.prefix(10).map(\.state), Array(repeating: .done, count: 10))
        XCTAssertEqual(steps[0].title, "MFi 证书", "启动时读的身份记在投屏之前，也算")
        XCTAssertEqual(steps[1].value, "Wi‑Fi", "先看是第几档")
        XCTAssertEqual(steps[4].value, "+0.5 秒")
        XCTAssertEqual(steps[10].title, "控制连接")
        XCTAssertEqual(steps[10].state, .failed)
        XCTAssertEqual(steps[10].value, "control_connect_timeout")
        XCTAssertEqual(steps.suffix(5).map(\.state), Array(repeating: .notReached, count: 5))
        XCTAssertEqual(entry.detail.rows.map(\.title), ["投屏内容", "结束", "画面帧数"])
        XCTAssertEqual(entry.detail.rows.map(\.value), ["车载界面", "投屏内容未能开始", "0"])
    }

    /// 精简的进度：十几步并成四段。准备连接带着「请求手机连接」那一步的时间和发没发 Wi‑Fi 信息；
    /// 过不去的那一段写人话和代号；后面的没到。细的步骤只在「查看日志」那一页。
    func testTheStepsFoldIntoFourStages() throws {
        let entry = try XCTUnwrap(chinese.castHistory(stuckAtControl, now: start + 60, timeZone: utc).first)
        let stages = entry.detail.stages
        XCTAssertEqual(stages.map(\.title), ["准备连接", "手机连接", "配对验证", "传输画面"])
        XCTAssertEqual(stages.map(\.state), [.done, .failed, .notReached, .notReached])
        XCTAssertEqual(stages[0].value, entry.detail.steps[9].value, "发没发 Wi‑Fi 信息在这一段上看得到")
        XCTAssertEqual(stages[1].explanation, "手机未发起连接")
        XCTAssertEqual(stages[1].value, "control_connect_timeout")
        XCTAssertFalse(entry.detail.logLines.isEmpty, "「查看日志」里有这一遍的每一条记录")
        XCTAssertEqual(
            CastPresentation(copy: .english).castHistory(stuckAtControl, now: start + 60, timeZone: utc)
                .first?
                .detail.stages.map(\.title),
            ["Preparation", "Phone Connection", "Pairing and Verification", "Picture"])

        let still = Array(stuckAtControl.prefix { $0.note?.topic != "carplay.iap2.control_connect_timeout" })
        let ongoing = try XCTUnwrap(chinese.castHistory(still, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(ongoing.detail.stages.map(\.state), [.done, .notReached, .notReached, .notReached])
        let other = try XCTUnwrap(
            chinese.castHistory(castStart(at: 0, source: "test.pattern"), now: start, timeZone: utc).first)
        XCTAssertEqual(other.detail.stages, [], "别的内容源没有这几段")
    }

    /// 同一次跑，内容源说得出原因时（`cast.end` 里的 reason 是那一项的名字）：「投屏记录」里写的是
    /// 「手机未能连接车载界面」，不再是笼统的「投屏内容未能开始」。停在哪一步那一行照旧。
    func testAStuckRunWhoseSourceToldWhySaysThatInsteadOfTheGeneralSentence() throws {
        let told = stuckAtControl.map { record -> DiagnosticsRecord in
            guard let note = record.note, note.topic == "cast.end" else { return record }
            var changed = record
            changed.note?.fields = note.fields.map { field in
                field.name == "reason" ? .init(name: "reason", value: "phoneDidNotConnect") : field
            }
            return changed
        }
        let entry = try XCTUnwrap(chinese.castHistory(told, now: start + 60, timeZone: utc).first)
        XCTAssertTrue(entry.failed)
        XCTAssertEqual(entry.subtitle, "08:00 · 手机未能连接车载界面")
        XCTAssertEqual(entry.detail.summary, "手机未能连接车载界面 · 47 秒")
        XCTAssertEqual(entry.detail.rows.map(\.value), ["车载界面", "手机未能连接车载界面", "0"])
        XCTAssertEqual(entry.detail.stoppedAt, "中止于：控制连接 · 手机未发起连接")
    }

    /// 控制器在 `cast.end` 里写的是失败原因的名字，这里按名字认回来：每一个原因都要认得回来，
    /// 认不回来的那一个在「投屏记录」里就只剩一个「失败」。
    func testEveryFailureReasonIsReadBackFromItsRecordedName() {
        for reason in CastFailure.Reason.allCases {
            XCTAssertEqual(CastCopy.failureReason(named: "\(reason)"), reason)
        }
        XCTAssertNil(CastCopy.failureReason(named: "notAReason"))
        XCTAssertNil(CastCopy.failureReason(named: ""))
    }

    /// 系统配件服务拒绝连接：中止在该步骤并记下原因。
    func testTheAccessoryServiceRefusingStopsThereWithItsReason() throws {
        let records =
            castStart(at: 0) + [
                note("carplay.same_device.local_address", at: 0.1, [("kind", "hotspot")]),
                note("carplay.receiver.listening", at: 0.2),
                note("carplay.same_device.advertised", at: 0.3),
                note(
                    "carplay.bridge.start_failed", at: 0.4,
                    [("reason", "connection_refused"), ("bridgeCode", "5")]),
            ]
        let entry = try XCTUnwrap(chinese.castHistory(records, now: start, timeZone: utc).first)
        XCTAssertEqual(Self.stopLine(entry.detail), "中止于：系统配件服务 · connection_refused")
        XCTAssertEqual(entry.detail.steps[1].value, "个人热点")
        XCTAssertEqual(entry.detail.steps[0].state, .notRecorded, "后面的做到了，这一步只是没有记录")
        XCTAssertEqual(entry.detail.steps[5].state, .notReached)
        XCTAssertEqual(entry.subtitle, "08:00 · 中止于：系统配件服务", "还没收尾，但这一步已经过不去了")
        XCTAssertTrue(entry.failed)
    }

    /// 停在哪一步、代号是什么，写成「中止于：步骤 · 代号」。屏幕上那一句写人话，代号在过不去的那一步的行里
    ///（见 `testAFailedStepSaysWhatHappenedInWords`），这里按那一行拼回来，对着代号查。
    private func stoppedAt(_ notes: [DiagnosticsRecord]) throws -> String? {
        let records = castStart(at: 0) + [note("carplay.bridge.started", at: 0.1)] + notes
        return Self.stopLine(
            try XCTUnwrap(chinese.castHistory(records, now: start, timeZone: utc).first).detail)
    }

    private static func stopLine(_ detail: CastHistoryDetail) -> String? {
        guard let stoppedAt = detail.stoppedAt else { return nil }
        guard let failed = detail.steps.first(where: { $0.state == .failed }) else { return stoppedAt }
        return "中止于：\(failed.title) · \(failed.value ?? "")"
    }

    /// 20 秒没走完：归到最后做到的里程碑的下一步——信里程碑、不信超时里的标志。
    func testAnAccessoryTimeoutGoesToTheStepAfterTheLastMilestone() throws {
        let timeout = note("carplay.iap2.session_start_timeout", at: 20, [("linked", "0")])
        XCTAssertEqual(
            try stoppedAt([timeout]), "中止于：配件链路 · session_start_timeout first_inbound=0", "系统一个字节都没回")
        XCTAssertEqual(
            try stoppedAt([note("carplay.bridge.first_inbound", at: 0.2), timeout]),
            "中止于：配件链路 · session_start_timeout", "回了、没建起来")
        XCTAssertEqual(
            try stoppedAt([note("carplay.iap2.linked", at: 1), timeout]), "中止于：配件认证 · session_start_timeout",
            "标志说没连上、里程碑说连上了：信里程碑")
        XCTAssertEqual(
            try stoppedAt([
                note("carplay.iap2.linked", at: 1), note("carplay.iap2.authenticated", at: 2), timeout,
            ]),
            "中止于：配件识别 · session_start_timeout")
    }

    /// iAP2 的失败原因：认得的按原因归，不固定在哪一步的归到最后做到的里程碑的下一步。
    func testAccessoryFailuresAreAttributedByReasonOrByTheLastMilestone() throws {
        XCTAssertEqual(
            try stoppedAt([
                note("carplay.iap2.linked", at: 1),
                note("carplay.iap2.failed", at: 2, [("reason", "malformed.missing_challenge")]),
            ]), "中止于：配件认证 · malformed.missing_challenge")
        XCTAssertEqual(
            try stoppedAt([
                note("carplay.iap2.linked", at: 1), note("carplay.iap2.authenticated", at: 2),
                note("carplay.iap2.identified", at: 3),
                note("carplay.iap2.failed", at: 4, [("reason", "malformed.control_length")]),
            ]), "中止于：手机车载界面就绪 · malformed.control_length")
    }

    /// 45 秒等到时手机已经连上了控制口：停在配对与验证，写那条超时；手机没来连才是停在控制连接。
    func testTheControlTimeoutIsPlacedByWhetherThePhoneCame() throws {
        XCTAssertEqual(
            try stoppedAt([
                note("carplay.iap2.session_requested", at: 1),
                note("carplay.receiver.control", at: 2, [("event", "accepted"), ("conn", "1")]),
                note(
                    "carplay.receiver.request", at: 2.1,
                    [("conn", "1"), ("path", "/pair-verify"), ("next", "expectM3")]),
                note("carplay.iap2.control_connect_timeout", at: 46, [("accepted", "1")]),
            ]), "中止于：配对与验证 · control_connect_timeout")
        XCTAssertEqual(
            try stoppedAt([
                note("carplay.iap2.session_requested", at: 1),
                note("carplay.iap2.control_connect_timeout", at: 46, [("accepted", "0")]),
            ]),
            "中止于：控制连接 · control_connect_timeout", "手机没来连")
        XCTAssertEqual(
            try stoppedAt([
                note("carplay.iap2.session_requested", at: 1),
                note("carplay.iap2.control_connect_timeout", at: 46, [("accepted", "1")]),
            ]),
            "中止于：配对与验证 · control_connect_timeout", "连上控制口的那条记录不在，超时自己说手机来过")
        XCTAssertEqual(
            try stoppedAt([
                note("carplay.receiver.control", at: 2, [("event", "accepted"), ("conn", "1")]),
                note(
                    "carplay.receiver.control", at: 2.3,
                    [("event", "ended"), ("conn", "1"), ("requests", "0"), ("why", "disconnected")]),
            ]), "中止于：配对与验证 · requests=0", "连上了一条请求没发就走")
    }

    /// 配对与验证过不去时的代号：按最后一条控制连接来判；501 只有是最后一条、随后断开时才算停下的原因。
    func testVerificationCodesUseTheLastConnectionAndPrecedence() throws {
        func accepted(_ conn: String, at seconds: Double) -> DiagnosticsRecord {
            note("carplay.receiver.control", at: seconds, [("event", "accepted"), ("conn", conn)])
        }
        func request(_ conn: String, _ path: String, at seconds: Double, _ more: [(String, String)] = [])
            -> DiagnosticsRecord
        {
            note("carplay.receiver.request", at: seconds, [("conn", conn), ("path", path)] + more)
        }
        func ended(_ conn: String, at seconds: Double, why: String) -> DiagnosticsRecord {
            note("carplay.receiver.control", at: seconds, [("event", "ended"), ("conn", conn), ("why", why)])
        }
        XCTAssertEqual(
            try stoppedAt([
                accepted("1", at: 2), ended("1", at: 2.1, why: "disconnected"),
                accepted("2", at: 3), request("2", "/auth-setup", at: 3.1, [("status", "501")]),
                ended("2", at: 3.2, why: "disconnected"),
            ]), "中止于：配对与验证 · /auth-setup 501", "先探一下口再正式来：看第 2 条连接")
        XCTAssertEqual(
            try stoppedAt([
                accepted("1", at: 2), request("1", "/auth-setup", at: 2.1, [("status", "501")]),
                request("1", "/pair-verify", at: 2.2, [("next", "failed")]),
                ended("1", at: 2.3, why: "disconnected"),
            ]), "中止于：配对与验证 · /pair-verify failed", "手机容忍 501 接着走，停在验证被拒")
        XCTAssertEqual(
            try stoppedAt([
                accepted("1", at: 2), request("1", "/pair-verify", at: 2.1, [("next", "failed")]),
                request("1", "/pair-setup", at: 2.2, [("next", "expectM3")]),
                ended("1", at: 2.3, why: "disconnected"),
            ]), "中止于：配对与验证 · disconnected", "验证被拒、重新配对到一半走了：只看最后一条带 next 的")
        XCTAssertEqual(
            try stoppedAt([
                accepted("1", at: 2), request("1", "/auth-setup", at: 2.1, [("status", "501")]),
                ended("1", at: 2.2, why: "refused SETUP /stream: 验证前收到 SETUP"),
            ]), "中止于：配对与验证 · refused SETUP /stream: 验证前收到 SETUP", "请求被拒、连接作废写 why")
    }

    /// 验证过了之后控制连接是我们断的：停下的那一步写上原因。真手机把配件认证排在
    /// 验证之后，应答器答不上时就是这一种；收尾那一句里错误域很长，代号写成短的、带着说明是哪一种错的码。
    func testARefusalAfterVerifyingIsWrittenOnTheStepItStoppedAt() throws {
        func control(_ event: String, _ conn: String, at seconds: Double, why: String? = nil)
            -> DiagnosticsRecord
        {
            let fields = [("event", event), ("conn", conn)] + (why.map { [("why", $0)] } ?? [])
            return note("carplay.receiver.control", at: seconds, fields)
        }
        func receiver(_ event: String, at seconds: Double) -> DiagnosticsRecord {
            note("carplay.receiver", at: seconds, [("event", event), ("call", "1")])
        }
        let unanswered = "refused POST /auth-setup: CarPlaySameDevice.CarPlayAuthSetupResponder.Failure"
        let verified = [control("accepted", "1", at: 2), receiver("callStarted", at: 2.5)]

        XCTAssertEqual(
            try stoppedAt(verified + [control("ended", "1", at: 2.6, why: unanswered + "#5")]),
            "中止于：事件通道 · /auth-setup refused #5", "验证之后配件认证没答上")
        XCTAssertEqual(
            try stoppedAt([
                control("accepted", "1", at: 2), control("ended", "1", at: 2.1, why: unanswered + "#4"),
            ]), "中止于：配对与验证 · /auth-setup refused #4", "排在配对之前的（早先的先后）代号一样写短的")
        for odd in ["", "#", "#1234", "#x"] {
            XCTAssertEqual(
                try stoppedAt(verified + [control("ended", "1", at: 2.6, why: unanswered + odd)]),
                "中止于：事件通道 · refused POST /auth-setup: CarPlaySameDev",
                "那一句里没有像样的码（\(odd)）：照旧留前 40 个字符")
        }
        // 没到验证通过就被拒的，「配对与验证」那一步已经写了原因：后面的步骤不再跟着标成过不去。
        let early =
            castStart(at: 0) + [
                control("accepted", "1", at: 2), control("ended", "1", at: 2.1, why: unanswered + "#4"),
            ]
        let steps = try XCTUnwrap(chinese.castHistory(early, now: start, timeZone: utc).first).detail.steps
        XCTAssertEqual(steps.filter { $0.state == .failed }.map(\.title), ["配对与验证"])
        XCTAssertEqual(
            try stoppedAt(
                verified + [
                    receiver("eventChannelOpened", at: 3),
                    control("ended", "1", at: 3.1, why: "unreadable: CryptoError#3"),
                ]), "中止于：请求画面和声音 · unreadable: CryptoError#3", "事件口开了之后才断的：写在下一步")

        XCTAssertEqual(
            try stoppedAt(verified + [control("ended", "1", at: 2.6, why: "disconnected")]), "中止于：事件通道",
            "手机自己走的不是我们断的：只说停在哪一步")
        XCTAssertEqual(
            try stoppedAt(
                verified + [
                    control("ended", "1", at: 2.6, why: unanswered + "#5"), control("accepted", "2", at: 3),
                ]), "中止于：事件通道", "手机又来了一条、还没收尾：按最后一条看，前一条被拒的不算")
    }

    /// 出了画面的那一遍，之后控制连接怎么断的都不改它的结果。
    func testARefusalAfterThePictureLeavesTheStepsAlone() throws {
        let records =
            castStart(at: 0) + [
                note("carplay.receiver.control", at: 2, [("event", "accepted"), ("conn", "1")]),
                note("carplay.receiver", at: 2.5, [("event", "callStarted"), ("call", "1")]),
                note("carplay.receiver", at: 3, [("event", "eventChannelOpened"), ("call", "1")]),
                note("carplay.receiver.setup", at: 3.2, [("asks", "110")]),
                note("carplay.receiver", at: 3.5, [("event", "videoStarted"), ("call", "1")]),
                note("carplay.receiver.video", at: 4, [("event", "firstPicture")]),
                note(
                    "carplay.receiver.control", at: 9,
                    [("event", "ended"), ("conn", "1"), ("why", "unreadable: CryptoError#3")]),
            ]
        let detail = try XCTUnwrap(chinese.castHistory(records, now: start, timeZone: utc).first).detail
        XCTAssertNil(detail.stoppedAt)
        XCTAssertFalse(detail.steps.contains { $0.state == .failed })
    }

    /// 两次投屏：头一次（手机连着 Wi‑Fi）卡住、开个人热点再点一次。本机地址记在 `cast.start` 前面，要归对那一次。
    func testTheAddressNoteBelongsToTheCastThatFollowsIt() throws {
        let records =
            [note("carplay.same_device.local_address", at: 9.99, [("kind", "wifi")])] + castStart(at: 10)
            + [note("cast.end", at: 56, [("n", "1"), ("cause", "failed"), ("reason", "contentDidNotStart")])]
            + [note("carplay.same_device.local_address", at: 59.99, [("kind", "hotspot")])]
            + castStart(at: 60)
        let entries = chinese.castHistory(records, now: start + 120, timeZone: utc)
        XCTAssertEqual(entries.map { $0.detail.steps[1].value }, ["个人热点", "Wi‑Fi"], "新的在前")
        XCTAssertTrue(
            entries.last?.detail.rawText.hasPrefix("-0.0 carplay.same_device.local_address kind=wifi")
                ?? false)
    }

    /// 别的几处过不去的代号：证书的原因取启动时那一条；iAP2 那边收场、识别被拒的参数号；
    /// 画面第一条就解不开、要了关键帧没来；事件通道没开不挡出画面，只算出了状况。
    func testOtherCodesComeFromWhereTheyAreRecorded() throws {
        let missing =
            [
                record(.launched, at: -5),
                note(
                    "carplay.identity", at: -4,
                    [("status", "missing"), ("problem", "certificate_key_mismatch")]),
            ] + castStart(at: 0) + [note("carplay.same_device.identity_missing", at: 0.1)]
        XCTAssertEqual(
            Self.stopLine(
                try XCTUnwrap(chinese.castHistory(missing, now: start, timeZone: utc).first).detail),
            "中止于：MFi 证书 · certificate_key_mismatch")
        let unreadable =
            [
                record(.launched, at: -5),
                note(
                    "carplay.identity", at: -4,
                    [("status", "unreadable"), ("source", "imported"), ("problem", "keychain_read_failed")]),
            ] + castStart(at: 0) + [note("carplay.same_device.identity_unreadable", at: 0.1)]
        XCTAssertEqual(
            Self.stopLine(
                try XCTUnwrap(chinese.castHistory(unreadable, now: start, timeZone: utc).first).detail),
            "中止于：MFi 证书 · keychain_read_failed")
        XCTAssertEqual(
            try stoppedAt([
                note("carplay.iap2.linked", at: 1), note("carplay.iap2.authenticated", at: 2),
                note("carplay.same_device.activator_ended", at: 3, [("reason", "transport_closed")]),
            ]), "中止于：配件识别 · transport_closed")
        XCTAssertEqual(
            try stoppedAt([
                note("carplay.iap2.linked", at: 1), note("carplay.iap2.authenticated", at: 2),
                note("carplay.iap2.failed", at: 3, [("reason", "id_rejected"), ("params", "7,12")]),
            ]), "中止于：配件识别 · id_rejected params=7,12")
        let videoUp = [
            note("carplay.receiver", at: 3, [("event", "callStarted")]),
            note("carplay.receiver.request", at: 3.5, [("method", "RECORD"), ("status", "200")]),
            note("carplay.receiver", at: 3.6, [("event", "videoStarted")]),
        ]
        XCTAssertEqual(
            try stoppedAt(
                videoUp + [
                    note(
                        "carplay.receiver.video", at: 4,
                        [("event", "ended"), ("why", "undecodable: crypto.tag")])
                ]), "中止于：第一帧画面 · undecodable: crypto.tag")
        XCTAssertEqual(
            try stoppedAt(videoUp + [note("carplay.receiver.keyframe", at: 9, [("outcome", "unanswered")])]),
            "中止于：第一帧画面 · keyframe unanswered")
        let records =
            castStart(at: 0) + videoUp + [note("carplay.receiver.video", at: 4, [("event", "firstPicture")])]
        let steps = try XCTUnwrap(chinese.castHistory(records, now: start, timeZone: utc).first).detail.steps
        XCTAssertEqual(steps[12].title, "事件通道")
        XCTAssertEqual(steps[12].state, .warning, "后面做到了它却没有：出了状况，不是没记录")
        XCTAssertEqual(steps[12].value, "not_opened")
    }

    /// 手机要配件认证、我们回 501 然后它走了：能给出明确的原因代号。
    func testTheExpectedAuthSetupRefusalIsNamed() throws {
        let records =
            castStart(at: 0) + [
                note("carplay.iap2.session_requested", at: 1),
                note("carplay.receiver.control", at: 2, [("event", "accepted"), ("conn", "1")]),
                note(
                    "carplay.receiver.request", at: 2.1,
                    [("conn", "1"), ("path", "/auth-setup"), ("status", "501")]),
                note("carplay.receiver.control", at: 2.2, [("event", "ended"), ("why", "disconnected")]),
            ]
        let entry = try XCTUnwrap(chinese.castHistory(records, now: start, timeZone: utc).first)
        XCTAssertEqual(entry.detail.steps[11].title, "配对与验证")
        XCTAssertEqual(entry.detail.steps[11].value, "/auth-setup 501")
    }

    /// 过不去的那一步：前面一句人话，代号放后面当次要文字；顶上那一句「停在」也写人话。
    func testAFailedStepSaysWhatHappenedInWords() throws {
        let records =
            castStart(at: 0) + [
                note("carplay.iap2.session_requested", at: 1),
                note("carplay.iap2.control_connect_timeout", at: 46, [("accepted", "0")]),
            ]
        let detail = try XCTUnwrap(chinese.castHistory(records, now: start + 60, timeZone: utc).first).detail
        let control = try XCTUnwrap(detail.steps.first { $0.state == .failed })
        XCTAssertEqual(control.title, "控制连接")
        XCTAssertEqual(control.explanation, "手机未发起连接")
        XCTAssertEqual(control.value, "control_connect_timeout")
        XCTAssertEqual(detail.stoppedAt, "中止于：控制连接 · 手机未发起连接")
        XCTAssertTrue(
            detail.steps.filter { $0.state == .done }.allSatisfy { $0.explanation == nil }, "做到的步骤不加话")
    }

    /// 「请求手机连接」那一步写上这一遍带没带保存的车机热点：连不上时头一件要知道的就是它。
    func testTheRequestStepSaysWhetherTheWiFiWasSent() throws {
        func requestValue(_ fields: [(String, String)]) throws -> String? {
            let records = castStart(at: 0) + [note("carplay.iap2.session_requested", at: 1.7, fields)]
            let detail = try XCTUnwrap(chinese.castHistory(records, now: start + 60, timeZone: utc).first)
                .detail
            return detail.steps.first { $0.title == "请求手机连接" }?.value
        }
        XCTAssertEqual(
            try requestValue([("wifi", "1"), ("secured", "1"), ("channel", "36")]), "+1.7 秒 · 已发送热点")
        XCTAssertEqual(
            try requestValue([("wifi", "1"), ("secured", "0"), ("channel", "36")]),
            "+1.7 秒 · 已发送热点（无密码）")
        XCTAssertEqual(try requestValue([("wifi", "0")]), "+1.7 秒 · 未发送热点")
        XCTAssertEqual(try requestValue([]), "+1.7 秒", "更早的记录没有这两项：只写时间")
    }

    /// App 先让手机重新连了一次 Wi‑Fi、手机才来连（自动重新关联）：「控制连接」那一步写上，不然五六秒看着像慢。
    /// 出过画面之后车载界面断开、源再请手机（`carplay.iap2.reconnect_started`）：投屏那几行数一下几次；
    /// 到点没回来的那一遍，「结束」写的是原因。
    func testTheHistorySaysWhenTheAppReconnectedWiFiOrThePhoneDropped() throws {
        func controlValue(_ notes: [DiagnosticsRecord]) throws -> String? {
            let records = castStart(at: 0) + notes
            let detail = try XCTUnwrap(chinese.castHistory(records, now: start + 60, timeZone: utc).first)
                .detail
            return detail.steps.first { $0.title == "控制连接" }?.value
        }
        let accepted = note("carplay.receiver.control", at: 5.2, [("event", "accepted"), ("conn", "1")])
        let rejoin = note("carplay.iap2.reassociate", at: 4.1, [("step", "rejoin")])
        XCTAssertEqual(try controlValue([rejoin, accepted]), "+5.2 秒 · 已重新连接 Wi‑Fi 一次")
        XCTAssertEqual(try controlValue([accepted]), "+5.2 秒")
        let lateRejoin = note("carplay.iap2.reassociate", at: 6, [("step", "rejoin")])
        XCTAssertEqual(try controlValue([accepted, lateRejoin]), "+5.2 秒", "手机先来了：不是那一下带来的")

        let dropped =
            castStart(at: 0) + [
                rejoin, accepted,
                note("cast.picture.first", at: 6, [("n", "1"), ("afterMs", "6000")]),
                note("carplay.iap2.reconnect_started", at: 60, [("round", "1")]),
                note("carplay.iap2.reconnect_started", at: 300, [("round", "1")]),
                note(
                    "cast.end", at: 331,
                    [
                        ("n", "1"), ("cause", "failed"), ("stage", "media"), ("reason", "phoneDidNotReturn"),
                        ("frames", "9000"), ("afterMs", "331000"),
                    ]),
            ]
        let entry = try XCTUnwrap(chinese.castHistory(dropped, now: start + 400, timeZone: utc).first)
        XCTAssertTrue(entry.failed)
        XCTAssertEqual(entry.detail.summary, "车载界面断开后未能重新连接 · 5 分 31 秒")
        let rows = Dictionary(uniqueKeysWithValues: entry.detail.rows.map { ($0.title, $0.value) })
        XCTAssertEqual(rows["车载界面断开"], "2 次")
        XCTAssertEqual(rows["结束"], "车载界面断开后未能重新连接")
        XCTAssertNil(rows["网络断开"], "监听没报过断：没有这一行")
    }

    /// 和车机断开后等了 2 分钟没连回来，自动收掉：不算失败，「结束」那一行说为什么。
    func testACastTheCarNeverCameBackToEndsWithoutFailing() throws {
        let ended =
            castStart(at: 0) + [
                note("cast.picture.first", at: 6, [("n", "1"), ("afterMs", "6000")]),
                note(
                    "cast.end", at: 300,
                    [
                        ("n", "1"), ("cause", "receiverDidNotReturn"), ("frames", "8000"),
                        ("afterMs", "300000"),
                    ]),
            ]
        let entry = try XCTUnwrap(chinese.castHistory(ended, now: start + 400, timeZone: utc).first)
        XCTAssertFalse(entry.failed)
        let rows = Dictionary(uniqueKeysWithValues: entry.detail.rows.map { ($0.title, $0.value) })
        XCTAssertEqual(rows["结束"], "车机未重新连接，已自动结束")
    }

    /// 出过画面之后手机没了本地网络、编排器停下来等网络（`link.waiting` 之后 Wi‑Fi 真掉了才记得到）：
    /// 投屏那几行数一下几次，排在「车载界面断开」前面。掉网先被发送报错发现的（`session.interrupted`，监听后来才报断）
    /// 没有 `link.lost`，一样要数；开始时就没有网络、等来了的那一次不算。
    func testTheHistoryCountsNetworkDropsBeforeInCarDrops() throws {
        let records =
            castStart(at: 0) + [
                note("link.waiting", at: 0.1), note("link.restored", at: 3),
                note("carplay.receiver.video", at: 6, [("event", "firstPicture")]),
                note("session.interrupted", at: 20, [("error", "closed"), ("failures", "1")]),
                note("link.waiting", at: 22.6), note("link.restored", at: 30),
                note("carplay.iap2.reconnect_started", at: 60, [("round", "1")]),
                note("link.lost", at: 61.5), note("link.waiting", at: 61.5),
                note(
                    "cast.end", at: 91,
                    [
                        ("n", "1"), ("cause", "failed"), ("stage", "media"), ("reason", "phoneDidNotReturn"),
                        ("frames", "3300"), ("afterMs", "91000"),
                    ]),
            ]
        let entry = try XCTUnwrap(chinese.castHistory(records, now: start + 100, timeZone: utc).first)
        let titles = entry.detail.rows.map(\.title)
        let rows = Dictionary(uniqueKeysWithValues: entry.detail.rows.map { ($0.title, $0.value) })
        XCTAssertEqual(rows["网络断开"], "2 次", "发送报错先发现的那次（没有 link.lost）也数；开头等网络的那次不数")
        XCTAssertEqual(rows["车载界面断开"], "1 次")
        XCTAssertEqual(
            try XCTUnwrap(titles.firstIndex(of: "网络断开")) + 1, titles.firstIndex(of: "车载界面断开"),
            "网络断开多半是车载界面断开的起因：紧排在它前面")
        let english = try XCTUnwrap(
            CastPresentation(copy: .english).castHistory(records, now: start + 100, timeZone: utc).first)
        XCTAssertTrue(english.detail.rows.contains { $0.title == "Network dropped" && $0.value == "2" })
    }

    /// 亿连待发队列整队清空的次数：逐次那一笔每段会话只记头 20 次，收场的总账里有全数，取大的。
    func testTheHistoryCountsHowOftenThePictureFellBehind() throws {
        func cleared(_ n: Int, at offset: Double) -> DiagnosticsRecord {
            note("easyconn.video.cleared", at: offset, [("n", "\(n)"), ("dropped", "30")])
        }
        let ending = note(
            "cast.end", at: 91,
            [("n", "1"), ("cause", "stoppedInApp"), ("frames", "5000"), ("afterMs", "91000")])
        let picture = note("carplay.receiver.video", at: 4, [("event", "firstPicture")])
        let few =
            castStart(at: 0) + [
                picture, cleared(1, at: 4.6), cleared(2, at: 5.3), cleared(3, at: 6.1), ending,
            ]
        let entry = try XCTUnwrap(chinese.castHistory(few, now: start + 100, timeZone: utc).first)
        XCTAssertTrue(entry.detail.rows.contains { $0.title == "画面滞后" && $0.value == "3 次" })

        let many =
            castStart(at: 0) + [picture] + (1...20).map { cleared($0, at: 4 + Double($0)) } + [
                note("easyconn.pulls", at: 90, [("pulls", "5000"), ("clears", "27")]), ending,
            ]
        let busy = try XCTUnwrap(chinese.castHistory(many, now: start + 100, timeZone: utc).first)
        XCTAssertTrue(busy.detail.rows.contains { $0.title == "画面滞后" && $0.value == "27 次" }, "超过 20 次按总账")

        let calm = castStart(at: 0) + [picture, note("easyconn.pulls", at: 90, [("clears", "0")]), ending]
        let quiet = try XCTUnwrap(chinese.castHistory(calm, now: start + 100, timeZone: utc).first)
        XCTAssertFalse(quiet.detail.rows.contains { $0.title == "画面滞后" }, "没清过就没有这一行")
    }

    /// 真手机的次序：验证 → 第一段 SETUP → 事件口 → RECORD → 几条命令 → 流的那一段 SETUP → 画面连接
    /// RECORD 答了、手机还没要流的那一遍，停在「请求画面和声音」。
    func testRecordAloneIsNotThePhoneAskingForPictureAndSound() throws {
        let upToRecord = [
            note("carplay.receiver", at: 3, [("event", "callStarted")]),
            note("carplay.receiver.setup", at: 3.1, [("asks", "ports"), ("eventPort", "7300")]),
            note("carplay.receiver", at: 3.2, [("event", "eventChannelOpened")]),
            note("carplay.receiver.request", at: 3.3, [("method", "RECORD"), ("status", "200")]),
            note(
                "carplay.receiver.request", at: 3.4,
                [("method", "POST"), ("path", "/command"), ("status", "200")]),
        ]
        XCTAssertEqual(try stoppedAt(upToRecord), "中止于：请求画面和声音")
        let streams = note("carplay.receiver.setup", at: 3.5, [("asks", "110"), ("granted", "110:7100")])
        let asked = upToRecord + [streams]
        XCTAssertEqual(try stoppedAt(asked), "中止于：画面连接")
        // 一路都没要（`none`）、正文读不出来（`notADictionary`）的那一段 SETUP 不算要了流。
        for odd in ["none", "notADictionary"] {
            let empty = upToRecord + [note("carplay.receiver.setup", at: 3.5, [("asks", odd)])]
            XCTAssertEqual(try stoppedAt(empty), "中止于：请求画面和声音", odd)
        }
        // 我们自己的假手机是先要流、后 RECORD：要了流就算，不等 RECORD。
        let ours = [
            note("carplay.receiver", at: 3, [("event", "callStarted")]),
            note("carplay.receiver.setup", at: 3.1, [("asks", "ports")]),
            note("carplay.receiver.setup", at: 3.2, [("asks", "110,100")]),
        ]
        XCTAssertEqual(try stoppedAt(ours), "中止于：画面连接")
    }

    func testACastThatReachedThePictureHasNoStopAndShowsItsTimes() throws {
        let reached =
            castStart(at: 0) + [
                note("carplay.receiver", at: 3, [("event", "callStarted")]),
                note("carplay.receiver.request", at: 3.5, [("method", "RECORD"), ("status", "200")]),
                note("carplay.receiver", at: 3.6, [("event", "videoStarted")]),
                note("carplay.receiver.video", at: 3.9, [("event", "firstPicture")]),
                note("cast.picture.first", at: 4, [("n", "1"), ("afterMs", "4000")]),
                note("cast.sound.first", at: 4.4, [("n", "1")]),
                note(
                    "cast.end", at: 192,
                    [("n", "1"), ("cause", "stoppedInApp"), ("frames", "11520"), ("afterMs", "192000")]),
            ]
        let entry = try XCTUnwrap(chinese.castHistory(reached, now: start + 86_400 * 2, timeZone: utc).first)
        XCTAssertFalse(entry.failed)
        XCTAssertNil(entry.detail.stoppedAt, "出了画面就不说停在哪")
        XCTAssertEqual(entry.detail.summary, "在 CastLink 中停止 · 3 分 12 秒")
        XCTAssertEqual(entry.subtitle, "1月15日 08:00 · 在 CastLink 中停止", "不是今天的写上日期")
        XCTAssertEqual(
            entry.detail.rows.map(\.title), ["投屏内容", "第一帧画面", "第一段声音", "结束", "画面帧数"])
        XCTAssertEqual(
            entry.detail.rows[1].value, "+4.0 秒",
            "写的是第一幅交到接收端的时刻（车上几时有画），不是手机的画面到我们手里的那一刻")
        XCTAssertEqual(entry.detail.steps.last?.state, .done)
        XCTAssertEqual(entry.detail.steps.last?.value, "+3.9 秒", "「第一帧画面」那一步照旧是车载界面自己记的第一帧图像")
        // 手机的画面在出、接收端却没接上的那一遍（没有 cast.picture.first）：这一行不写。
        let unseen = reached.filter { $0.note?.topic != "cast.picture.first" }
        let rows = try XCTUnwrap(chinese.castHistory(unseen, now: start + 86_400 * 2, timeZone: utc).first)
            .detail.rows
        XCTAssertEqual(rows.map(\.title), ["投屏内容", "第一段声音", "结束", "画面帧数"])
    }

    /// 车载界面交出的第一个画面单元是参数集、没有图像：只记了 `cast.picture.first` 不算出了画面。
    func testTheInCarParameterSetIsNotTheFirstPicture() throws {
        let records =
            castStart(at: 0) + [
                note("carplay.receiver", at: 3, [("event", "callStarted")]),
                note("carplay.receiver.request", at: 3.5, [("method", "RECORD"), ("status", "200")]),
                note("carplay.receiver", at: 3.6, [("event", "videoStarted")]),
                note("cast.picture.first", at: 3.7, [("n", "1"), ("bytes", "38")]),
            ]
        let entry = try XCTUnwrap(chinese.castHistory(records, now: start + 60, timeZone: utc).first)
        XCTAssertEqual(entry.detail.steps.last?.state, .notReached)
        XCTAssertEqual(entry.detail.stoppedAt, "中止于：第一帧画面")
        XCTAssertFalse(entry.detail.rows.map(\.title).contains("第一帧画面"))
    }

    func testNewestFirstAndAnAppRestartEndsTheCastInProgress() throws {
        let records =
            castStart(at: 0) + [record(.launched, at: 100)]
            + castStart(at: 200) + [note("cast.end", at: 260, [("n", "1"), ("cause", "stoppedInApp")])]
        let entries = chinese.castHistory(records, now: start + 300, timeZone: utc)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first?.subtitle, "08:03 · 在 CastLink 中停止")
        XCTAssertEqual(entries.last?.subtitle, "08:00 · 未正常结束")
        XCTAssertEqual(entries.map(\.failed), [false, true], "投着的时候 App 没了，这一次不算成")
        XCTAssertEqual(chinese.castHistory(records, now: start + 300, timeZone: utc, limit: 1).count, 1)
    }

    /// 下一次启动记的 `app.previous_exit`：说得出当时 App 在前台还是后台；编号对不上的不算。
    func testTheNextLaunchTellsWhetherTheAppWasInTheForeground() throws {
        func ended(_ state: String, number: String) -> String? {
            let records =
                castStart(at: 0) + [record(.foreground, at: 1), record(.launched, at: 100)]
                + [
                    note(
                        "app.previous_exit", at: 100.1,
                        [("unclean", "1"), ("during", "cast"), ("n", number), ("state", state)])
                ]
            return chinese.castHistory(records, now: start + 300, timeZone: utc).first?.subtitle
        }
        XCTAssertEqual(ended("foreground", number: "1"), "08:00 · 未正常结束（当时在前台）")
        XCTAssertEqual(ended("background", number: "1"), "08:00 · 未正常结束（当时在后台）")
        XCTAssertEqual(ended("unknown", number: "1"), "08:00 · 未正常结束")
        XCTAssertEqual(ended("foreground", number: "2"), "08:00 · 未正常结束", "说的是别的那一次")
        let english = CastPresentation(copy: .english)
        let records =
            castStart(at: 0) + [record(.launched, at: 100)]
            + [note("app.previous_exit", at: 100.1, [("n", "1"), ("state", "background")])]
        XCTAssertEqual(
            english.castHistory(records, now: start + 300, timeZone: utc).first?.subtitle
                .hasSuffix("Didn’t end normally (app was in the background)"), true)
    }

    func testRawTextKeepsTopicsAndFieldsForCopying() throws {
        let entry = try XCTUnwrap(chinese.castHistory(stuckAtControl, now: start + 60, timeZone: utc).first)
        let lines = entry.detail.rawText.split(separator: "\n").map(String.init)
        XCTAssertEqual(
            lines.first, "-0.0 carplay.same_device.local_address kind=wifi interface=en0", "记在开始之前的也复制进来")
        XCTAssertEqual(lines[1], "+0.0 cast.start n=1 source=carplay.same-device sink=browser.receiver")
        XCTAssertEqual(lines[2], "+0.0 [sessionStarted] sink=browser.receiver source=carplay.same-device")
        XCTAssertTrue(lines.contains("+46.7 carplay.iap2.control_connect_timeout linked=1 requested=1"))
        XCTAssertFalse(entry.detail.rawText.contains("carplay.identity"), "只复制这一次投屏这一段")
    }

    func testOtherContentHasNoInCarSteps() throws {
        let records =
            castStart(at: 0, source: "test.pattern") + [
                note("cast.end", at: 5, [("n", "1"), ("cause", "stoppedInApp")])
            ]
        let entry = try XCTUnwrap(chinese.castHistory(records, now: start, timeZone: utc).first)
        XCTAssertEqual(entry.detail.steps, [])
        XCTAssertNil(entry.detail.stoppedAt)
        XCTAssertFalse(entry.failed)
    }

    func testEnglish() throws {
        let english = CastPresentation(copy: .english)
        let entry = try XCTUnwrap(english.castHistory(stuckAtControl, now: start + 60, timeZone: utc).first)
        XCTAssertEqual(entry.title, "Car Browser")
        XCTAssertEqual(entry.detail.stoppedAt, "Stopped at: Control connection · The phone didn’t connect")
        XCTAssertEqual(entry.detail.steps[4].value, "+0.5 s")
    }

    /// 车机详情主屏「连接诊断 ›」行尾的一句概要：覆盖全部阶段结局且绝不外露英文错误代号。
    func testDiagnosticsSummaryCoversAllStageOutcomesWithoutErrorCodes() throws {
        let english = CastPresentation(copy: .english)

        // 1. 有阶段失败：说中止于该阶段名，不露英文代号，标异常色。
        let failedZh = try XCTUnwrap(
            chinese.castHistory(stuckAtControl, now: start + 60, timeZone: utc).first)
        XCTAssertEqual(failedZh.detail.diagnosticsSummary, "中止于：手机连接")
        XCTAssertTrue(failedZh.detail.diagnosticsFailed)
        XCTAssertFalse(failedZh.detail.diagnosticsSummary.contains("control_connect_timeout"))
        let failedEn = try XCTUnwrap(
            english.castHistory(stuckAtControl, now: start + 60, timeZone: utc).first)
        XCTAssertEqual(failedEn.detail.diagnosticsSummary, "Stopped at: Phone Connection")
        XCTAssertTrue(failedEn.detail.diagnosticsFailed)

        // 2. 仍在进行中：未报失败前显示「进行中」。
        let still = Array(stuckAtControl.prefix { $0.note?.topic != "carplay.iap2.control_connect_timeout" })
        let ongoingZh = try XCTUnwrap(chinese.castHistory(still, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(ongoingZh.detail.diagnosticsSummary, "进行中")
        XCTAssertFalse(ongoingZh.detail.diagnosticsFailed)
        let ongoingEn = try XCTUnwrap(english.castHistory(still, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(ongoingEn.detail.diagnosticsSummary, "In progress")
        XCTAssertFalse(ongoingEn.detail.diagnosticsFailed)

        // 3. 四段全部完成（到达第一帧画面）：显示「4 步正常」。
        let full =
            still + [
                note("carplay.receiver.control", at: 12.0, [("event", "accepted")]),
                note("carplay.receiver", at: 12.2, [("event", "callStarted")]),
                note("carplay.receiver", at: 12.3, [("event", "eventChannelOpened")]),
                note("carplay.receiver.request", at: 12.4, [("method", "RECORD"), ("status", "200")]),
                note("carplay.receiver", at: 12.5, [("event", "videoStarted")]),
                note("carplay.receiver.video", at: 12.6, [("event", "firstPicture")]),
                note("cast.picture.first", at: 12.7, [("n", "1"), ("afterMs", "2700")]),
            ]
        let normalZh = try XCTUnwrap(chinese.castHistory(full, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(normalZh.detail.stages.map(\.state), [.done, .done, .done, .done])
        XCTAssertEqual(normalZh.detail.diagnosticsSummary, "4 步正常")
        XCTAssertFalse(normalZh.detail.diagnosticsFailed)
        XCTAssertNil(normalZh.detail.stagesFooter)
        let normalEn = try XCTUnwrap(english.castHistory(full, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(normalEn.detail.diagnosticsSummary, "4 steps OK")
        // 英文里数是 1 时用单数（写成过 1 steps OK）。
        XCTAssertEqual(CastCopy.english.diagnosticsStagesNormal(1), "1 step OK")
        XCTAssertEqual(CastCopy.english.diagnosticsStagesNormal(2), "2 steps OK")
        XCTAssertEqual(CastCopy.chineseSimplified.diagnosticsStagesNormal(1), "1 步正常")
        XCTAssertFalse(normalEn.detail.diagnosticsFailed)
        XCTAssertNil(normalEn.detail.stagesFooter)

        // 4. 用户中途停止（已过准备连接，未报失败）：显示完成段数且不标红。
        let cancelled = still + [note("cast.end", at: 15, [("n", "1"), ("cause", "stoppedInApp")])]
        let cancelledZh = try XCTUnwrap(chinese.castHistory(cancelled, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(cancelledZh.detail.diagnosticsSummary, "完成 1/4 步")
        XCTAssertFalse(cancelledZh.detail.diagnosticsFailed)
        let cancelledEn = try XCTUnwrap(english.castHistory(cancelled, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(cancelledEn.detail.diagnosticsSummary, "1/4 steps done")
        XCTAssertFalse(cancelledEn.detail.diagnosticsFailed)

        // 5. 连接中途进程被重启截断（无具体阶段失败码，但本次投屏算失败）：显示完成段数并标异常色。
        let killed = still + [record(.launched, at: 20)]
        let killedZh = try XCTUnwrap(chinese.castHistory(killed, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(killedZh.detail.diagnosticsSummary, "完成 1/4 步")
        XCTAssertTrue(killedZh.detail.diagnosticsFailed)

        // 6. 非车载界面内容源（无四段）：退回本次投屏结果短句。
        let otherOk =
            castStart(at: 0, source: "test.pattern")
            + [note("cast.end", at: 5, [("n", "1"), ("cause", "stoppedInApp")])]
        let otherOkZh = try XCTUnwrap(chinese.castHistory(otherOk, now: start + 10, timeZone: utc).first)
        XCTAssertEqual(otherOkZh.detail.diagnosticsSummary, "在 CastLink 中停止")
        XCTAssertFalse(otherOkZh.detail.diagnosticsFailed)

        let otherFail =
            castStart(at: 0, source: "test.pattern")
            + [
                note(
                    "cast.end", at: 5,
                    [("n", "1"), ("cause", "failed"), ("reason", "contentDidNotStart")])
            ]
        let otherFailZh = try XCTUnwrap(chinese.castHistory(otherFail, now: start + 10, timeZone: utc).first)
        XCTAssertEqual(otherFailZh.detail.diagnosticsSummary, "投屏内容未能开始")
        XCTAssertTrue(otherFailZh.detail.diagnosticsFailed)
    }

    /// 回归用例（三种典型失败情形）：手机侧车载界面四段全绿，
    /// 但整次投屏最终失败收场时，「连接诊断 ›」行尾绝不写「4 步正常」，改写本次结果短句、标异常色，
    /// 并在二级页四段页脚说明四段只管手机侧启动过程。
    func testFailedCastWithFourGreenStagesReportsFailureNotNormal() throws {
        let english = CastPresentation(copy: .english)
        let still = Array(stuckAtControl.prefix { $0.note?.topic != "carplay.iap2.control_connect_timeout" })
        let fourGreenWithoutCastFirstPicture =
            still + [
                note("carplay.receiver.control", at: 14.3, [("event", "accepted")]),
                note("carplay.receiver", at: 14.5, [("event", "callStarted")]),
                note("carplay.receiver", at: 14.5, [("event", "eventChannelOpened")]),
                note("carplay.receiver.request", at: 14.5, [("method", "RECORD"), ("status", "200")]),
                note("carplay.receiver", at: 15.2, [("event", "videoStarted")]),
                note("carplay.receiver.video", at: 15.2, [("event", "firstPicture")]),
            ]

        // 1. 接收端地址不可达：先起源出了首帧但一帧未到车机，stage=link receiverUnreachable。
        let unreachableAtLink =
            fourGreenWithoutCastFirstPicture + [
                note(
                    "cast.end", at: 20.7,
                    [
                        ("n", "2"), ("cause", "failed"), ("stage", "link"),
                        ("reason", "receiverUnreachable"), ("frames", "0"), ("afterMs", "10748"),
                    ])
            ]
        let case1Zh = try XCTUnwrap(
            chinese.castHistory(unreachableAtLink, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(case1Zh.detail.stages.map(\.state), [.done, .done, .done, .done])
        XCTAssertEqual(case1Zh.detail.diagnosticsSummary, "无法访问车机")
        XCTAssertTrue(case1Zh.detail.diagnosticsFailed)
        XCTAssertEqual(case1Zh.detail.stagesFooter, CastCopy.chineseSimplified.historyStagesScopeFooter)
        let case1En = try XCTUnwrap(
            english.castHistory(unreachableAtLink, now: start + 30, timeZone: utc).first)
        XCTAssertEqual(case1En.detail.diagnosticsSummary, "The car can’t be reached")
        XCTAssertTrue(case1En.detail.diagnosticsFailed)
        XCTAssertEqual(case1En.detail.stagesFooter, CastCopy.english.historyStagesScopeFooter)

        // 2. 投屏中途断连重连失败：stage=media receiverUnreachable。
        let unreachableMidCast =
            fourGreenWithoutCastFirstPicture + [
                note("cast.picture.first", at: 15.3, [("n", "1"), ("afterMs", "999")]),
                note(
                    "cast.end", at: 490.1,
                    [
                        ("n", "1"), ("cause", "failed"), ("stage", "media"),
                        ("reason", "receiverUnreachable"), ("frames", "6224"), ("afterMs", "480106"),
                    ]),
            ]
        let case2Zh = try XCTUnwrap(
            chinese.castHistory(unreachableMidCast, now: start + 500, timeZone: utc).first)
        XCTAssertEqual(case2Zh.detail.stages.map(\.state), [.done, .done, .done, .done])
        XCTAssertEqual(case2Zh.detail.diagnosticsSummary, "无法访问车机")
        XCTAssertTrue(case2Zh.detail.diagnosticsFailed)
        XCTAssertEqual(case2Zh.detail.stagesFooter, CastCopy.chineseSimplified.historyStagesScopeFooter)

        // 3. 浏览器投屏中途手机断开重连超时：stage=media phoneDidNotReturn。
        let phoneDidNotReturn =
            fourGreenWithoutCastFirstPicture + [
                note("cast.picture.first", at: 15.3, [("n", "5"), ("afterMs", "923")]),
                note("carplay.iap2.reconnect_started", at: 3172.4, [("round", "1")]),
                note(
                    "carplay.iap2.control_reconnect_timeout", at: 3202.7,
                    [("rounds", "1"), ("accepted", "0")]),
                note(
                    "cast.end", at: 3202.8,
                    [
                        ("n", "5"), ("cause", "failed"), ("stage", "media"),
                        ("reason", "phoneDidNotReturn"), ("frames", "11093"), ("afterMs", "3192835"),
                    ]),
            ]
        let case3Zh = try XCTUnwrap(
            chinese.castHistory(phoneDidNotReturn, now: start + 3300, timeZone: utc).first)
        XCTAssertEqual(case3Zh.detail.stages.map(\.state), [.done, .done, .done, .done])
        XCTAssertEqual(case3Zh.detail.diagnosticsSummary, "车载界面断开后未能重新连接")
        XCTAssertTrue(case3Zh.detail.diagnosticsFailed)
        XCTAssertEqual(case3Zh.detail.stagesFooter, CastCopy.chineseSimplified.historyStagesScopeFooter)
    }
}
