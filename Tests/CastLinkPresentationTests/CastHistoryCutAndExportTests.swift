import CastLinkAppCore
import CastLinkCore
import XCTest

@testable import CastLinkPresentation

/// 「一遍」投屏怎么从记录里切出来，和「导出本次记录」带哪些。
///
/// 下面几串记录的先后顺序参照真机日志的常见次序，时刻是编的：
/// - 启动时各记一次的那几笔记在「启动」那一条**前面**（配件证书早 12–273 毫秒）；
/// - 开投时先认网卡、读 Wi‑Fi、挑本机地址，各记一笔，然后才是 `cast.start`，前后一两毫秒。
final class CastHistoryCutAndExportTests: XCTestCase {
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

    private func launched(at seconds: Double) -> DiagnosticsRecord {
        var record = record(.launched, at: seconds)
        record.info = DiagnosticsInfo(
            app: "d4e5f6a · 2027-01-15 07:41", device: "iPhone0,0", system: "iOS 26.0",
            language: "zh-Hans",
            timeZone: "Asia/Shanghai")
        return record
    }

    /// 一次启动的开头：证书那几笔在「启动」那一条前面，设置、车机清单在后面。
    private func launch(at seconds: Double, identity: [(String, String)] = [("status", "imported")])
        -> [DiagnosticsRecord]
    {
        [
            note("link.local", at: seconds - 0.090, [("state", "present"), ("via", "en0")]),
            note("carplay.identity", at: seconds - 0.074, identity),
            note("carplay.audio.decoders", at: seconds - 0.020, [("opus48", "1")]),
            note("cast.identity", at: seconds - 0.010, [("status", "bundled")]),
            launched(at: seconds),
            record(.settings, at: seconds + 0.001),
            record(.receivers, at: seconds + 0.2),
        ]
    }

    /// 开投的那一串（认网卡 → Wi‑Fi → 本机地址 → `cast.start`）加上跟着的会话开始。
    private func castStart(at seconds: Double, n: Int, sink: String = "easyconn.reverse")
        -> [DiagnosticsRecord]
    {
        var started = record(.sessionStarted, at: seconds + 0.01)
        started.session = .init(
            peer: .init(
                sink: sink, id: "192.168.43.1:10930", name: "我的车", identity: nil, lastUsed: nil),
            source: "carplay.same-device", launch: "inApp")
        return [
            note("link.scope", at: seconds - 0.008, [("via", "en0")]),
            note("carplay.wifi_credentials", at: seconds - 0.002, [("status", "saved")]),
            note(
                "carplay.same_device.local_address", at: seconds - 0.001,
                [("kind", "wifi"), ("interface", "en0")]),
            note(
                "cast.start", at: seconds,
                [
                    ("n", "\(n)"), ("source", "carplay.same-device"), ("sink", sink),
                    ("peer", "192.168.43.1:10930"),
                ]),
            started,
        ]
    }

    /// 车载界面那一路从本机端口一直到出画面。`asks` 给 false 是手机自己先连进来、我们没发「请手机来连」那一句。
    private func ladder(from seconds: Double, asks: Bool = true) -> [DiagnosticsRecord] {
        var rows = [
            note("carplay.receiver.listening", at: seconds + 0.22, [("control", "7000")]),
            note("carplay.receiver.control", at: seconds + 0.25, [("event", "accepted"), ("conn", "1")]),
            note("carplay.receiver", at: seconds + 0.45, [("event", "callStarted"), ("call", "1")]),
            note("carplay.receiver", at: seconds + 0.46, [("event", "eventChannelOpened"), ("call", "1")]),
            note("carplay.same_device.advertised", at: seconds + 0.92, [("port", "7000")]),
            note(
                "carplay.bridge.started", at: seconds + 0.93,
                [("requestedType", "2"), ("connectionType", "2")]),
            note("carplay.iap2.linked", at: seconds + 1.04, [("session", "1")]),
            note("carplay.iap2.authenticated", at: seconds + 1.05),
            note("carplay.iap2.identified", at: seconds + 1.07),
            note("carplay.iap2.carplay_available", at: seconds + 1.12, [("transports", "2")]),
        ]
        if asks {
            rows.append(
                note("carplay.iap2.session_requested", at: seconds + 1.13, [("wifi", "1"), ("secured", "1")]))
        }
        rows += [
            note("carplay.receiver.setup", at: seconds + 1.20, [("asks", "110")]),
            note("carplay.receiver", at: seconds + 1.26, [("event", "videoStarted"), ("call", "1")]),
            note(
                "carplay.receiver.video", at: seconds + 1.27,
                [("event", "firstPicture"), ("kind", "keyframe")]),
        ]
        return rows
    }

    private func castEnd(at seconds: Double, n: Int, cause: String = "stoppedInApp") -> [DiagnosticsRecord] {
        [
            note(
                "cast.end", at: seconds,
                [("n", "\(n)"), ("cause", cause), ("frames", "10"), ("afterMs", "5000")]),
            record(.sessionEnded, at: seconds + 0.003),
            note("carplay.same_device.stopped", at: seconds + 0.02, [("reason", "explicit_stop")]),
        ]
    }

    private func history(_ records: [DiagnosticsRecord]) -> [CastHistoryEntry] {
        chinese.castHistory(records, now: start + 10_000, timeZone: utc)
    }

    private func topics(_ records: [DiagnosticsRecord]) -> [String] {
        records.map { $0.note?.topic ?? "[\($0.kind)]" }
    }

    // MARK: 启动时记的那几笔

    func testWhatWasNotedJustBeforeTheLaunchRecordBelongsToThatLaunch() throws {
        // 证书那一笔记在「启动」那一条前面 74 毫秒（真机日志均为此先后次序）：这一次启动的头一遍读得到它。
        let good = launch(at: 0) + castStart(at: 30, n: 1) + ladder(from: 30) + castEnd(at: 40, n: 1)
        let certificate = try XCTUnwrap(history(good).first?.detail.steps.first)
        XCTAssertEqual(certificate.state, .done, "原来碰到「启动」那一条就把攒的清掉，这一步在真记录上一直是「未记录」")

        // 证书有毛病的那一遍：该写具体原因的地方不再只剩笼统的 identity_missing。
        let broken =
            launch(at: 0, identity: [("status", "missing"), ("problem", "certificate_key_mismatch")])
            + castStart(at: 30, n: 1)
            + [note("carplay.same_device.identity_missing", at: 30.05)]
            + [note("cast.end", at: 30.06, [("n", "1"), ("cause", "failed"), ("reason", "identityMissing")])]
        let stage = try XCTUnwrap(history(broken).first?.detail.stages.first)
        XCTAssertEqual(stage.state, .failed)
        XCTAssertEqual(stage.value, "certificate_key_mismatch")
    }

    func testOnlyStartupNotesWithinAFewSecondsBeforeTheLaunchRecordAreTakenIn() throws {
        // 上一次启动里没收尾的那一遍，后面跟着新进程的记录：新进程在「启动」前记的那几笔不算上一遍的；
        // 上一遍自己最后记的（不是启动时记的那几种）留在上一遍。
        let earlier = launch(at: 0) + castStart(at: 30, n: 1) + ladder(from: 30)
        let tail = [note("easyconn.pulls", at: 99.5, [("pulls", "9")])]
        let again = launch(at: 100, identity: [("status", "missing"), ("problem", "missing_file")])
        let entries = history(earlier + tail + again)
        let cut = try XCTUnwrap(entries.first)
        XCTAssertTrue(cut.detail.rawText.contains("easyconn.pulls"), "上一遍自己的记录还在它名下")
        XCTAssertFalse(cut.detail.rawText.contains("missing_file"), "新进程的证书那一笔不落在上一遍名下")
        XCTAssertFalse(cut.detail.rawText.contains("carplay.audio.decoders"))
        XCTAssertEqual(cut.detail.steps.first?.state, .done, "上一遍认的是它自己那一次启动的证书")

        // 早了不止 `startupLead` 秒的不算这一次启动的（那是上一个进程很久以前记的）。
        let stale = [note("carplay.identity", at: -30, [("status", "missing"), ("problem", "missing_file")])]
        let late =
            stale + [launched(at: 0)] + castStart(at: 30, n: 1) + ladder(from: 30) + castEnd(at: 40, n: 1)
        XCTAssertEqual(history(late).first?.detail.steps.first?.state, .notRecorded)
        XCTAssertEqual(CastHistoryParser.startupLead, 5)
        // 不是启动时记的那几种，挨着「启动」也不收。
        let other = [
            note("easyconn.pulls", at: -0.05, [("pulls", "9")]),
            note("carplay.identity", at: -0.04, [("status", "imported")]),
        ]
        let casts = CastHistoryParser.casts(in: other + [launched(at: 0)] + castStart(at: 30, n: 1))
        XCTAssertEqual(casts.first.map { topics($0.launchRecords) }, ["carplay.identity", "[launched]"])
    }

    // MARK: 开投前那一串

    func testWhatWasNotedRightBeforeCastStartBelongsToThatCast() throws {
        let first = launch(at: 0) + castStart(at: 30, n: 1) + ladder(from: 30) + castEnd(at: 40, n: 1)
        // 上一遍收场之后：放开网卡（那是上一遍的）、别的记录、再开一遍。
        let between = [
            note("link.scope", at: 40.5, [("via", "any")]),
            note("ble.scan", at: 50, [("state", "started")]),
        ]
        let entries = history(
            first + between + castStart(at: 60, n: 2) + ladder(from: 60) + castEnd(at: 70, n: 2))
        let (second, earlier) = (try XCTUnwrap(entries.first), try XCTUnwrap(entries.last))
        let head = second.detail.rawText.split(separator: "\n").prefix(4).map(String.init)
        XCTAssertEqual(
            head.map { $0.split(separator: " ").dropFirst().joined(separator: " ") },
            [
                "link.scope via=en0", "carplay.wifi_credentials status=saved",
                "carplay.same_device.local_address kind=wifi interface=en0",
                "cast.start n=2 source=carplay.same-device sink=easyconn.reverse peer=192.168.43.1:10930",
            ], "认网卡、带的 Wi‑Fi、本机地址都记在 cast.start 前面，算这一遍的")
        XCTAssertTrue(head[0].hasPrefix("-"), "记在开始之前的偏移是负的：\(head[0])")
        XCTAssertFalse(earlier.detail.rawText.contains("cast.start n=2 "))
        XCTAssertEqual(
            earlier.detail.rawText.components(separatedBy: "carplay.wifi_credentials").count - 1, 1,
            "后一遍开投前那一串不挂在前一遍尾巴上")
        XCTAssertTrue(earlier.detail.rawText.contains("link.scope via=any"), "放开网卡是前一遍的事")
        XCTAssertTrue(earlier.detail.rawText.contains("ble.scan"), "中间隔着别的：归正在的这一遍")

        // 放开网卡的那一笔紧挨在后一遍开投那一串前面（中间什么都没隔）：它还是前一遍的，往前收到它就停。
        let released = [note("link.scope", at: 59.9, [("via", "any")])]
        let adjacent = CastHistoryParser.casts(in: first + released + castStart(at: 60, n: 2))
        XCTAssertEqual(adjacent.count, 2)
        XCTAssertEqual(adjacent[0].notes.last?.topic, "link.scope")
        XCTAssertEqual(adjacent[0].notes.last?["via"], "any")
        XCTAssertEqual(adjacent[1].notes.first?["via"], "en0")
    }

    func testTheBluetoothOpenedCastTakesItsOwnOpeningNotes() throws {
        // 蓝牙那一行点开的那一遍：控制器开投的头一笔、只认新网络、当场算断着，都在 cast.start 前面
        // （先后照仿真里蓝牙一键开投的用例打出来的）。
        func opened(down afterMs: String) -> [DiagnosticsRecord] {
            launch(at: 0) + [
                note("ble.connect", at: 27, [("state", "started")]),
                note("ble.connect", at: 29.4, [("state", "granted"), ("answer", "join")]),
                note("ble.cast.stage", at: 29.98, [("stage", "joining_wifi"), ("joinLimitMs", "30000")]),
                note("link.scope", at: 29.985, [("via", "new")]),
                note("link.local", at: 29.988, [("state", "down"), ("afterMs", afterMs)]),
                note("carplay.wifi_credentials", at: 29.99, [("status", "bluetooth")]),
                note(
                    "cast.start", at: 30,
                    [("n", "1"), ("source", "carplay.same-device"), ("peer", "bluetooth")]),
                note("ble.connect", at: 30.01, [("state", "handed")]),
            ]
        }
        let cast = try XCTUnwrap(CastHistoryParser.casts(in: opened(down: "0")).first)
        XCTAssertEqual(
            topics(cast.records),
            [
                "ble.cast.stage", "link.scope", "link.local", "carplay.wifi_credentials", "cast.start",
                "ble.connect",
            ])
        // 平常报断的那一笔（afterMs 是两三千）不是开投时当场记的：不收，连同它前面的都留在外头。
        let usual = try XCTUnwrap(CastHistoryParser.casts(in: opened(down: "2600")).first)
        XCTAssertEqual(topics(usual.records).prefix(2), ["carplay.wifi_credentials", "cast.start"])
        // 别的阶段（比如没开投的那一笔 not_taken）不是哪一遍的开头。
        XCTAssertFalse(
            CastHistoryParser.isRecordedBeforeStart(note("ble.cast.stage", at: 1, [("stage", "not_taken")])))
        XCTAssertFalse(
            CastHistoryParser.isRecordedBeforeStart(note("carplay.identity", at: 1, [("status", "imported")]))
        )
        XCTAssertTrue(
            CastHistoryParser.isRecordedBeforeStart(
                note("carplay.identity", at: 1, [("status", "imported"), ("source", "imported")])))
    }

    // MARK: 手机自己先连进来的那一遍

    func testAStageWhoseLastStepLeftNoRecordIsDoneOnceLaterStepsWereReached() throws {
        // 实测中可见：自动连的那一遍开投后 0.25 秒手机的控制连接就进来了，我们没发「请手机来连」那一句
        // （没有 carplay.iap2.session_requested），整场持续投屏。原来「准备连接」那一段因此不算做完，概要写
        // 「完成 3/4 步」。
        let rows =
            launch(at: 0) + castStart(at: 30, n: 1) + ladder(from: 30, asks: false) + castEnd(at: 2450, n: 1)
        let detail = try XCTUnwrap(history(rows).first?.detail)
        XCTAssertEqual(detail.stages.map(\.state), [.done, .done, .done, .done])
        XCTAssertEqual(detail.diagnosticsSummary, "4 步正常")
        XCTAssertFalse(detail.diagnosticsFailed)
        XCTAssertEqual(detail.stages.first?.value, "+1.1 秒", "写这一段里最后做到的那一步（手机车载界面就绪）")
        XCTAssertEqual(detail.steps.first { $0.title == "请求手机连接" }?.state, .notRecorded)

        // 请了的那一遍照旧写「请求手机连接」那一步的时间和带没带 Wi‑Fi。
        let asked = launch(at: 0) + castStart(at: 30, n: 1) + ladder(from: 30) + castEnd(at: 2450, n: 1)
        XCTAssertEqual(history(asked).first?.detail.stages.first?.value, "+1.1 秒 · 已发送热点")
        // 后面还没做到的时候，没请就是没走到：这一段不算做完。
        let early = launch(at: 0) + castStart(at: 30, n: 1) + Array(ladder(from: 30, asks: false).prefix(1))
        XCTAssertEqual(history(early).first?.detail.stages.first?.state, .inProgress)
    }

    // MARK: 导出本次记录

    func testExportingOneCastKeepsItsLaunchHeaderTheLeadInAndItsOwnRecords() throws {
        var rows = launch(at: 0)
        rows += [note("ble.scan", at: 20, [("state", "started")])]
        rows += castStart(at: 30, n: 1) + ladder(from: 30) + castEnd(at: 40, n: 1)
        rows += [
            note("ble.scan", at: 100, [("state", "finished")]),  // 离下一遍开投 200 秒：不带
            note("ble.connect", at: 270, [("state", "started")]),  // 30 秒前点的蓝牙连接：带
            note("ble.connect", at: 285, [("state", "failed"), ("reason", "noNetworkGiven")]),
        ]
        rows += castStart(at: 300, n: 2) + ladder(from: 300) + castEnd(at: 310, n: 2)
        rows += [
            record(.throughput, at: 305),
            note("cast.auto.held", at: 311, [("why", "user")]),  // 收场后 1 秒：带
            note("ble.scan", at: 500, [("state", "started")]),  // 收场后 190 秒：不带
        ]
        rows += castStart(at: 600, n: 3) + ladder(from: 600)

        let entries = history(rows)
        let second = try XCTUnwrap(entries.first { $0.detail.rawText.contains("cast.start n=2 ") })
        XCTAssertEqual(second.detail.started, start + 300)
        let kept = chinese.castExport(rows, startedAt: second.detail.started)
        XCTAssertEqual(kept.map(\.time), kept.map(\.time).sorted(), "按时间排好")
        let names = topics(kept)
        // 这一次启动开头那一段：证书那几笔、启动那一条（版本、机型）、设置、车机清单。
        XCTAssertEqual(
            Array(names.prefix(7)),
            [
                "link.local", "carplay.identity", "carplay.audio.decoders", "cast.identity", "[launched]",
                "[settings]",
                "[receivers]",
            ])
        XCTAssertEqual(kept.first { $0.kind == .launched }?.info?.device, "iPhone0,0")
        // 开投前两分钟以内的（前一遍收场之后的那一段）：蓝牙点连接、没成的那一回在里面。
        XCTAssertEqual(Array(names[7..<9]), ["ble.connect", "ble.connect"])
        XCTAssertEqual(kept[8].note?.fields.last?.value, "noNetworkGiven")
        // 然后是这一遍自己，从开投前那一串起。
        XCTAssertEqual(
            Array(names[9..<13]),
            ["link.scope", "carplay.wifi_credentials", "carplay.same_device.local_address", "cast.start"])
        XCTAssertEqual(names.filter { $0 == "cast.start" }.count, 1, "别的遍不带")
        XCTAssertEqual(names.filter { $0 == "cast.end" }.count, 1)
        XCTAssertTrue(names.contains("[throughput]"), "这一遍的发送速率汇总带着")
        XCTAssertEqual(names.last, "cast.auto.held", "收场之后两分钟以内的带着，再往后的不带")
        XCTAssertFalse(
            kept.contains { $0.time == start + 100 || $0.time == start + 500 || $0.time == start + 20 })
        XCTAssertEqual(CastHistoryParser.exportMargin, 120)
        XCTAssertEqual(CastHistoryParser.exportStartup, 10)

        // 这一次启动的头一遍：开投前那一段在启动之后、头一遍之前的记录里（20 秒时那一笔离开投 10 秒）。
        let first = try XCTUnwrap(entries.first { $0.detail.rawText.contains("cast.start n=1 ") })
        let opening = topics(chinese.castExport(rows, startedAt: first.detail.started))
        XCTAssertEqual(Array(opening[7..<9]), ["ble.scan", "link.scope"])
        XCTAssertEqual(opening.last, "ble.scan", "收场后 60 秒的那一笔（100 秒时）带着")
        XCTAssertEqual(opening.filter { $0 == "cast.start" }.count, 1)

        // 同一次启动里紧挨着的两遍：后一遍开投前两分钟够得着启动之后、头一遍之前的那一段，可那一段在前一遍前面，
        // 不是后一遍的事——后一遍只带前一遍收场之后的。
        var close = launch(at: 0) + [note("ble.scan", at: 20, [("state", "started")])]
        close += castStart(at: 30, n: 1) + ladder(from: 30) + castEnd(at: 40, n: 1)
        close += [note("ble.connect", at: 50, [("state", "started")])]
        close += castStart(at: 60, n: 2) + ladder(from: 60) + castEnd(at: 70, n: 2)
        let near = topics(chinese.castExport(close, startedAt: start + 60))
        XCTAssertEqual(Array(near[7..<10]), ["carplay.same_device.stopped", "ble.connect", "link.scope"])
        XCTAssertFalse(near.contains("ble.scan"))

        // 没收场的那一遍（还在投、或者记录到这里为止）：后面的都带。
        let third = try XCTUnwrap(entries.first { $0.detail.rawText.contains("cast.start n=3 ") })
        XCTAssertEqual(
            topics(chinese.castExport(rows, startedAt: third.detail.started)).last, "carplay.receiver.video")
        // 认不出是哪一遍（那一遍的记录已经不在了）：给空的。
        XCTAssertEqual(chinese.castExport(rows, startedAt: start + 301), [])
    }

    func testExportingOneCastDoesNotReachIntoAnotherLaunch() throws {
        // 上一次启动的最后一遍、这一次启动的头一遍：后一遍带的是它自己这一次启动的开头，不带上一次启动的东西。
        var rows = launch(at: 0) + castStart(at: 30, n: 1) + ladder(from: 30) + castEnd(at: 40, n: 1)
        rows += [note("ble.scan", at: 41, [("state", "started")])]
        rows += launch(at: 50, identity: [("status", "missing"), ("problem", "missing_file")])
        rows += castStart(at: 60, n: 1) + ladder(from: 60) + castEnd(at: 70, n: 1)
        let kept = chinese.castExport(rows, startedAt: start + 60)
        XCTAssertEqual(kept.filter { $0.kind == .launched }.map(\.time), [start + 50])
        XCTAssertFalse(topics(kept).contains("ble.scan"), "上一次启动里前一遍尾巴上的不带")
        XCTAssertEqual(
            kept.first { $0.note?.topic == "carplay.identity" }?.note?.fields.last?.value, "missing_file")
        XCTAssertEqual(topics(kept).filter { $0 == "cast.start" }.count, 1)
        // 前一遍在同一次启动里、却没有收场那一条的（被后一遍顶掉的）：分不出它到哪为止，开投前那一段不带。
        var superseded =
            launch(at: 0) + castStart(at: 30, n: 1) + [note("ble.scan", at: 35, [("state", "started")])]
        superseded += castStart(at: 60, n: 2) + ladder(from: 60) + castEnd(at: 70, n: 2)
        XCTAssertFalse(topics(chinese.castExport(superseded, startedAt: start + 60)).contains("ble.scan"))
    }

    func testTheOneCastFileIsAnOrdinaryBundleNamedAfterWhenTheCastStarted() throws {
        let rows = launch(at: 0) + castStart(at: 30, n: 1) + ladder(from: 30) + castEnd(at: 40, n: 1)
        let info = try XCTUnwrap(rows.first { $0.kind == .launched }?.info)
        let kept = chinese.castExport(rows, startedAt: start + 30)
        let bundle = DiagnosticsBundle(exportedAt: start + 100, info: info, records: kept)
        let read = try DiagnosticsBundle.decoded(from: bundle.encoded())
        XCTAssertEqual(read.format, "castlink-diagnostics")
        XCTAssertEqual(read.version, 1)
        XCTAssertEqual(topics(read.records), topics(kept), "和「导出全部」同一种文件：读回来一条不差")
        XCTAssertEqual(read.records.map(\.note), kept.map(\.note))
        XCTAssertEqual(read.info, info)
        // 文件名：导出时刻后面跟着那一遍开始的钟点，到秒（一分钟里连点几遍的不重名）。
        XCTAssertEqual(
            DiagnosticsBundle.fileName(at: start + 100, castStartedAt: start + 30, timeZone: utc),
            "castlink-diagnostics-20270115-080140-cast-080030.json")
        XCTAssertEqual(
            DiagnosticsBundle.fileName(at: start + 100, timeZone: utc),
            "castlink-diagnostics-20270115-080140.json")
    }
}
