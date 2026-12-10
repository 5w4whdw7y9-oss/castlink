import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 现场诊断记录：只记变了的东西；一次投屏从开始到结束都在；文件跨启动留一份；导出的文件格式。
final class DiagnosticsTests: XCTestCase {
    private static let info = DiagnosticsInfo(
        app: "0.1.0 (1)", device: "iPhone15,2", system: "iOS 26.1", language: "zh-Hans",
        timeZone: "Asia/Shanghai")

    /// 每次取一个往后 0.1 秒的时刻：记录的先后看得出来，又不依赖真实时间。
    private final class Ticks: @unchecked Sendable {
        private let lock = NSLock()
        private var next = Date(timeIntervalSince1970: 1_800_000_000)
        func now() -> Date {
            lock.withLock {
                defer { next += 0.1 }
                return next
            }
        }
    }

    private func kinds(_ store: InMemoryDiagnosticsStore) -> [DiagnosticsRecord.Kind] {
        store.records().map(\.kind)
    }

    // MARK: 记录器

    func testOnlyWhatChangedIsRecorded() async throws {
        let world = try await DemoWorld.freeze(at: .carNearby)
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        let snapshot = await world.controller.snapshot
        recorder.record(snapshot)
        XCTAssertEqual(kinds(store), [.receivers, .addresses, .settings, .source], "第一份快照：此刻的样子")
        let receivers = try XCTUnwrap(store.records().first?.receivers)
        XCTAssertTrue(receivers.contains { $0.name == "我的车" && $0.sink == "easyconn.reverse" })
        XCTAssertEqual(store.records()[1].addresses, ["172.20.10.1 bridge100", "192.168.1.23 en0"])

        recorder.record(snapshot)
        XCTAssertEqual(store.records().count, 4, "没变就不记")

        // 蜂窝、VPN 的地址不进诊断，只留类别和网卡名；局域网的照写，排查要用。
        var withCellular = snapshot
        withCellular.localAddresses += [
            LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 32),
            LocalAddress(interfaceName: "utun3", address: "10.8.0.2", prefixLength: 24),
        ]
        recorder.record(withCellular)
        XCTAssertEqual(
            store.records().last?.addresses,
            ["172.20.10.1 bridge100", "192.168.1.23 en0", "<cellular> pdp_ip0", "<vpn> utun3"])
    }

    /// 「投屏时传输声音」对下一次投屏生效：投着的时候拨了这一遍没变化，读诊断的人要看得出用户
    /// 拨过、几时拨的——设置那一条带着它，拨了再记一次。哪一遍照哪个值走看那一遍 `phase` 的 `audio`。
    func testTheSettingsRecordSaysWhetherAudioIsSentAndFlippingItIsRecorded() async throws {
        let world = try await DemoWorld.freeze(at: .carNearby)
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        func sendsAudio() -> [Bool?] {
            store.records().filter { $0.kind == .settings }.map { $0.settings?.sendsAudio }
        }

        recorder.record(await world.controller.snapshot)
        XCTAssertEqual(sendsAudio(), [true], "默认开着")
        var settings = await world.controller.snapshot.settings
        settings.sendsAudio = false
        await world.controller.updateSettings(settings)
        recorder.record(await world.controller.snapshot)
        XCTAssertEqual(sendsAudio(), [true, false], "拨关：再记一条")
        recorder.record(await world.controller.snapshot)
        XCTAssertEqual(sendsAudio(), [true, false], "没变就不记")

        // 缺省这一项时照读，是 nil。
        let minimal = Data(#"{"maxFrameRate":60,"resolution":"automatic"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(DiagnosticsRecord.Settings.self, from: minimal).sendsAudio)
    }

    /// 关着开的投，那一遍的 `phase` 记录里声音写 `off:leftToPhone`：读记录的人靠它知道这一遍的声音没经投屏走。
    /// 旧版的 `off:turnedOff` 是另一回事（接管了不发），现在不再记。
    func testACastThatLeftAudioToThePhoneSaysSoInItsPhaseRecords() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        var snapshot = await world.controller.snapshot
        XCTAssertNotNil(snapshot.session, "这一幕正投着")
        snapshot.session?.audio = .off(.leftToPhone)
        recorder.record(snapshot)
        let audio = store.records().filter { $0.kind == .phase }.compactMap { $0.phase?.audio }
        XCTAssertEqual(audio.last, "off:leftToPhone")
        // 本该带声音、手机却一路声音都没开的那一段：另一个词。
        snapshot.session?.audio = .off(.phoneSendsNone)
        recorder.record(snapshot)
        XCTAssertEqual(
            store.records().filter { $0.kind == .phase }.compactMap { $0.phase?.audio }.last,
            "off:phoneSendsNone")
        await world.controller.stopCasting()
    }

    /// 读诊断的人要能直接看到这一遍用的是哪种投屏协议，换了也要留下记录。记的是选定的那个
    /// 注册了的接收端的标识，不是存档里的原文。
    func testTheSettingsRecordNamesTheReceiverProtocolAndChangingItIsRecorded() async throws {
        let world = try await DemoWorld.freeze(at: .carNearby)
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        func protocols() -> [String?] {
            store.records().filter { $0.kind == .settings }.map { $0.settings?.receiverProtocol }
        }

        recorder.record(await world.controller.snapshot)
        XCTAssertEqual(protocols(), ["easyconn.reverse"], "没选过：注册的第一种")

        await world.controller.selectReceiverProtocol(SinkID("carlife"))
        recorder.record(await world.controller.snapshot)
        XCTAssertEqual(protocols(), ["easyconn.reverse", "carlife"])

        var tampered = await world.controller.snapshot
        tampered.settings.preferredReceiverProtocol = "存档里被改成了别的一段话"
        recorder.record(tampered)
        XCTAssertEqual(protocols(), ["easyconn.reverse", "carlife"], "存档里的原文不看，也就没有变化")
        let written = try store.records().map {
            String(decoding: try JSONEncoder().encode($0), as: UTF8.self)
        }
        XCTAssertFalse(written.contains { $0.contains("一段话") })

        let minimal = Data(#"{"maxFrameRate":30,"resolution":"automatic"}"#.utf8)
        XCTAssertNil(
            try JSONDecoder().decode(DiagnosticsRecord.Settings.self, from: minimal).receiverProtocol)
    }

    func testACastFromStartToStop() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        let stream = world.controller.snapshots
        let watcher = Task {
            for await snapshot in stream { recorder.record(snapshot) }
        }
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let rows = await world.controller.snapshot.receivers.rows
        await world.controller.cast(
            to: try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "easyconn.reverse" }))
        try await world.waitUntil("出画面") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
        try await waitUntil("记下出画面") { store.records().contains { $0.phase?.name == "streaming" } }
        await world.controller.stopCasting()
        try await waitUntil("记下结束") { store.records().contains { $0.kind == .sessionEnded } }
        watcher.cancel()

        let records = store.records()
        let started = try XCTUnwrap(records.first { $0.kind == .sessionStarted }?.session)
        XCTAssertEqual(started.peer.name, "我的车")
        XCTAssertEqual(started.source, "carplay.same-device", "演示世界的内容源顶的是车载界面的位置")
        XCTAssertEqual(started.launch, "inApp")
        let streaming = try XCTUnwrap(records.first { $0.phase?.name == "streaming" }?.phase)
        XCTAssertEqual(streaming.format, "1904x672@60 h264")
        let ended = try XCTUnwrap(records.last { $0.kind == .sessionEnded }?.ending)
        XCTAssertEqual(ended.cause, "stoppedInApp")
        XCTAssertNil(ended.failure)
        let order = records.map(\.kind)
        XCTAssertLessThan(
            try XCTUnwrap(order.firstIndex(of: .sessionStarted)),
            try XCTUnwrap(order.lastIndex(of: .sessionEnded)))
    }

    /// 接收端那头切走了、内容源在重新连 Wi‑Fi 或请手机连回来：阶段那一条带上，变了就再记一条（看不到手机屏幕时，
    /// 从记录里知道界面那几秒说的是什么）。只是连过了、这会儿没在忙的不记。
    func testThePhaseRecordCarriesPresenceAndWhatTheSourceIsDoing() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        for (activity, presence) in [
            (SourceActivity.idle, SinkPresence.presenting),
            (SourceActivity(isReconnectingWiFi: true, hasReconnectedWiFi: true), .presenting),
            (SourceActivity(hasReconnectedWiFi: true), .presenting),
            (SourceActivity(hasReconnectedWiFi: true, isRecallingPhone: true), .away),
            (SourceActivity(hasReconnectedWiFi: true), .away),
            (SourceActivity(hasReconnectedWiFi: true), .away),
        ] {
            session.sourceActivity = activity
            session.presence = presence
            snapshot.session = session
            recorder.record(snapshot)
        }
        let phases = store.records().compactMap(\.phase)
        XCTAssertEqual(phases.map(\.activity), [nil, "reconnectingWiFi", nil, "recallingPhone", nil])
        XCTAssertEqual(phases.map(\.presence), [nil, nil, nil, "away", "away"], "没变的不再记")
    }

    func testAFailureNeverSeenAsASessionIsStillRecorded() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        recorder.record(await world.controller.snapshot)
        let ended = try XCTUnwrap(store.records().first { $0.kind == .sessionEnded }?.ending, "快照只留最新一份也要记下")
        XCTAssertEqual(ended.cause, "failed")
        XCTAssertEqual(ended.peer.name, "我的车")
        XCTAssertEqual(ended.failure?.stage, "link")
        XCTAssertEqual(ended.failure?.reason, "receiverUnreachable")
        recorder.record(await world.controller.snapshot)
        XCTAssertEqual(store.records().filter { $0.kind == .sessionEnded }.count, 1, "同一次结束只记一回")
    }

    /// 启动时场景不活动（系统弹窗盖着、熄屏时点开）：记一条 inactive，这一段在记录里不再是空的。
    func testALaunchWhileTheSceneIsInactiveIsRecorded() {
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        recorder.launched(Self.info)
        recorder.launchedInactive()
        recorder.lifecycle(foreground: true)
        XCTAssertEqual(kinds(store), [.launched, .inactive, .foreground])
    }

    func testThroughputAndLifecycle() {
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store, now: Ticks().now)
        recorder.launched(Self.info)
        recorder.recordThroughput(.zero)
        recorder.lifecycle(foreground: false)
        XCTAssertEqual(kinds(store), [.launched, .throughput, .background])
        XCTAssertEqual(store.records().first?.info, Self.info)
        XCTAssertEqual(
            store.records()[1].throughput,
            .init(fps: 0, bps: 0, frames: 0, keyframes: 0, minFps: 0, samples: 1),
            "退到后台时补上没攒满的那一段")
        XCTAssertEqual(Set(store.records().map(\.process)), [.app])
    }

    // MARK: 记一笔（插件与编排器）

    private func discoverCar(_ world: DemoWorld) async throws -> ReceiverRow {
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let rows = await world.controller.snapshot.receivers.rows
        return try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "easyconn.reverse" })
    }

    func testANoteKeepsItsTopicAndTheOrderOfItsFields() throws {
        let store = InMemoryDiagnosticsStore()
        let notebook = DiagnosticsNotebook(store: store, now: Ticks().now)
        notebook.note("encoder.open", ["codec": "h264", "size": "1904x672", "fps": "30"])
        let record = try XCTUnwrap(store.records().first)
        XCTAssertEqual(record.kind, .note)
        XCTAssertEqual(record.process, .app)
        XCTAssertEqual(record.note?.topic, "encoder.open")
        XCTAssertEqual(record.note?.fields.map(\.name), ["codec", "size", "fps"], "按写的顺序")
        XCTAssertEqual(record.note?.fields.map(\.value), ["h264", "1904x672", "30"])
        let decoded = try JSONDecoder().decode(DiagnosticsRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded, record)
    }

    func testTheFileStoreTakesNotesFromManyThreadsWithoutLosingAny() throws {
        let store = FileDiagnosticsStore(directory: try temporaryDirectory(), name: "app")
        let notebook = DiagnosticsNotebook(store: store, now: Ticks().now)
        DispatchQueue.concurrentPerform(iterations: 4) { thread in
            // 每个线程一个主题：同一主题每次运行有条数上限（见 testANoisyTopicIsCappedPerRun）
            for index in 0..<50 {
                notebook.note("test.burst.\(thread)", ["thread": "\(thread)", "index": "\(index)"])
            }
        }
        let notes = store.records().compactMap(\.note)
        XCTAssertEqual(notes.count, 200, "写在队列上，读的时候等排着的写完")
        for thread in 0..<4 {
            let indices = notes.filter { $0.fields.first?.value == "\(thread)" }.compactMap {
                Int($0.fields[1].value)
            }
            XCTAssertEqual(indices, Array(0..<50), "同一个线程记的先后不乱")
        }
    }

    func testWhatPluginsNoteDuringACastLandsInTheRecord() async throws {
        let store = InMemoryDiagnosticsStore()
        let world = DemoWorld(
            clock: VirtualClock(), notes: DiagnosticsNotebook(store: store, now: Ticks().now))
        world.startCar()
        await world.controller.cast(to: try await discoverCar(world))
        try await world.waitUntil("出画面") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
        try await waitUntil("内容源记下打开的编码器") { store.records().contains { $0.note?.topic == "encoder.open" } }
        await world.controller.stopCasting()
        let opened = try XCTUnwrap(store.records().first { $0.note?.topic == "encoder.open" })
        XCTAssertEqual(opened.process, .app)
        XCTAssertFalse(try XCTUnwrap(opened.note).fields.isEmpty, "带着编码器的参数")
    }

    // MARK: 存储

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "castlink-diagnostics-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func record(_ kind: DiagnosticsRecord.Kind, at seconds: Double) -> DiagnosticsRecord {
        DiagnosticsRecord(
            time: Date(timeIntervalSince1970: 1_800_000_000 + seconds), process: .app, kind: kind)
    }

    func testFileStoreKeepsThePreviousRunInFront() throws {
        let directory = try temporaryDirectory()
        let first = FileDiagnosticsStore(directory: directory, name: "app")
        first.append(record(.launched, at: 0))
        first.append(record(.foreground, at: 1))
        first.flush()  // 上一次运行在下一次打开之前已经写完：进程都结束了

        let second = FileDiagnosticsStore(directory: directory, name: "app")
        second.append(record(.launched, at: 10))
        second.flush()
        XCTAssertEqual(second.records().map(\.kind), [.launched, .foreground, .launched], "上一次运行的在前")
        XCTAssertEqual(second.previousRunRecords().map(\.kind), [.launched, .foreground])
    }

    /// App 连着被重开几次（闪退后重开、排查时划掉重开）：往前几次的记录都还在，按先后排着。份数有个顶
    /// （`Retention.files`）：排到顶外面的最早那一次才被挤掉。「上一次运行」指的始终是紧挨着的那一次。
    func testFileStoreKeepsTheLastFewRunsAcrossRelaunches() throws {
        let directory = try temporaryDirectory()
        let retention = FileDiagnosticsStore.Retention(files: 2, bytes: 1_000_000, age: 3_600)
        let kept = 1 + retention.files  // 上一份 + 再往前的几份
        let runs = kept + 2
        for run in 1...runs {
            let store = FileDiagnosticsStore(directory: directory, name: "app", retention: retention)
            store.append(record(.launched, at: Double(run * 10)))
            store.append(record(.foreground, at: Double(run * 10 + 1)))
            store.flush()
        }
        let reader = FileDiagnosticsStore(
            directory: directory, name: "app", startsNewRun: false, retention: retention)
        let launches = reader.records().filter { $0.kind == .launched }.map(\.time)
        // 最后一次还在「这一次」那一份里；往前留着 kept 次；再早的一次没了。
        let expected = ((runs - kept)...runs).map { record(.launched, at: Double($0 * 10)).time }
        XCTAssertEqual(launches, expected, "从早到晚，最早的那一次被挤掉了")
        XCTAssertEqual(reader.records().count, expected.count * 2, "每一次的两条都在")
        let before = Double((runs - 1) * 10)
        XCTAssertEqual(
            reader.previousRunRecords().map(\.time),
            [record(.launched, at: before).time, record(.foreground, at: before + 1).time],
            "「上一次运行」是紧挨着的那一次")

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(
            names, ["app.jsonl", "app.previous.2.jsonl", "app.previous.3.jsonl", "app.previous.jsonl"])
    }

    /// 一次长投屏之后紧接着反复短时重开多次——原来事件那一路
    /// 只留四份、汇总那一路只留两份，头一回的记录就会被顶掉。现在按大小和时间留：一连串短的启动顶不掉它，
    /// 两路都是。
    func testAStringOfShortRelaunchesDoesNotPushOutTheLongRunBeforeThem() throws {
        let directory = try temporaryDirectory()
        let long = FileDiagnosticsStore(directory: directory, name: "app")
        long.append(record(.launched, at: 0))
        for second in 1...330 {
            long.append(record(second % 10 == 0 ? .throughput : .foreground, at: Double(second)))
        }
        long.flush()
        for run in 1...7 {
            let short = FileDiagnosticsStore(directory: directory, name: "app")
            short.append(record(.launched, at: Double(1_000 + run * 10)))
            short.append(record(.throughput, at: Double(1_000 + run * 10 + 1)))
            short.flush()
        }
        let reader = FileDiagnosticsStore(directory: directory, name: "app", startsNewRun: false)
        let all = reader.records()
        XCTAssertEqual(all.filter { $0.kind == .launched }.count, 8, "八次启动都在")
        XCTAssertEqual(all.first?.time, record(.launched, at: 0).time, "最前面是头一回那一次")
        XCTAssertEqual(all.filter { $0.kind == .foreground }.count, 297, "头一回那 5 分半的每一条都在")
        XCTAssertEqual(all.filter { $0.kind == .throughput }.count, 33 + 7, "汇总那一路也是：头一回的和后面七次的")
        XCTAssertEqual(all.map(\.time), all.map(\.time).sorted(), "各份按先后接起来")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        let numbered = (2...7).flatMap { ["app.periodic.previous.\($0).jsonl", "app.previous.\($0).jsonl"] }
        XCTAssertEqual(
            names,
            (["app.jsonl", "app.periodic.jsonl", "app.periodic.previous.jsonl", "app.previous.jsonl"]
                + numbered)
                .sorted())
    }

    /// 份数不是先撞线的那一条：连着 50 次一打开就划掉的短启动，合起来没多少字节，前面那一次
    /// 长的照样在——管事的是大小和时间。
    func testFiftyShortRelaunchesStillDoNotPushOutTheLongRun() throws {
        let directory = try temporaryDirectory()
        let long = FileDiagnosticsStore(directory: directory, name: "app")
        long.append(record(.launched, at: 0))
        for second in 1...100 { long.append(record(.foreground, at: Double(second))) }
        long.flush()
        for run in 1...50 {
            let short = FileDiagnosticsStore(directory: directory, name: "app")
            short.append(record(.launched, at: Double(1_000 + run * 10)))
            short.flush()
        }
        let all = FileDiagnosticsStore(directory: directory, name: "app", startsNewRun: false).records()
        XCTAssertEqual(all.filter { $0.kind == .launched }.count, 51, "五十一次启动都在")
        XCTAssertEqual(all.first?.time, record(.launched, at: 0).time, "最前面还是头一回那一次长的")
        XCTAssertEqual(all.filter { $0.kind == .foreground }.count, 100)
        XCTAssertEqual(all.map(\.time), all.map(\.time).sorted())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 51)
        XCTAssertGreaterThanOrEqual(FileDiagnosticsStore.Retention.events.files, 300, "编号留得够多，平常撞不到")
        XCTAssertGreaterThanOrEqual(FileDiagnosticsStore.Retention.periodic.files, 300)
    }

    /// 中间缺一份（上一回挪到一半进程没了，会留下一个没有文件的编号）：缺的那一格前后各份照常读、先后不变，再打开
    /// 时跟着往早挪；它后面更早的照样受大小的线管——不会因为中间断了一格就再也删不掉。
    func testAMissingFileInTheMiddleDoesNotShieldOlderOnesFromTheLimits() throws {
        let directory = try temporaryDirectory()
        func run(_ number: Int, retention: FileDiagnosticsStore.Retention) {
            let store = FileDiagnosticsStore(directory: directory, name: "app", retention: retention)
            store.append(record(.launched, at: Double(number * 10)))
            for index in 1...5 { store.append(record(.foreground, at: Double(number * 10 + index))) }
            store.flush()
        }
        func launches(_ retention: FileDiagnosticsStore.Retention) -> [Date] {
            FileDiagnosticsStore(directory: directory, name: "app", startsNewRun: false, retention: retention)
                .records().filter { $0.kind == .launched }.map(\.time)
        }
        func names() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        }
        func times(_ numbers: [Int]) -> [Date] { numbers.map { record(.launched, at: Double($0 * 10)).time } }
        let roomy = FileDiagnosticsStore.Retention(files: 400, bytes: 1_000_000, age: 3_600)
        for number in 1...6 { run(number, retention: roomy) }
        // 现在：这一次是第 6 次，上一份第 5 次，`.2`–`.5` 依次是第 4、3、2、1 次。删掉 `.3`，当成挪到一半留下的空格。
        try FileManager.default.removeItem(at: directory.appendingPathComponent("app.previous.3.jsonl"))
        XCTAssertEqual(launches(roomy), times([1, 2, 4, 5, 6]), "空格前后的都读得到，先后不变")

        run(7, retention: roomy)
        XCTAssertEqual(launches(roomy), times([1, 2, 4, 5, 6, 7]))
        XCTAssertEqual(
            try names(),
            [
                "app.jsonl", "app.previous.2.jsonl", "app.previous.3.jsonl", "app.previous.5.jsonl",
                "app.previous.6.jsonl", "app.previous.jsonl",
            ], "各份往早挪了一格，空格跟着挪到了 .4")

        // 顶收紧到「上一份 + 三份更早的」：这四份都在空格前面，放得下；空格后面的两份一加就超，得丢。
        let one = try XCTUnwrap(
            FileManager.default.attributesOfItem(
                atPath: directory.appendingPathComponent("app.previous.jsonl").path)[.size] as? Int)
        let tight = FileDiagnosticsStore.Retention(files: 400, bytes: 4 * one + one / 2, age: 3_600)
        run(8, retention: tight)
        XCTAssertEqual(launches(tight), times([4, 5, 6, 7, 8]), "空格后面那两次（第 1、2 次）丢了")
        XCTAssertEqual(
            try names(),
            [
                "app.jsonl", "app.previous.2.jsonl", "app.previous.3.jsonl", "app.previous.4.jsonl",
                "app.previous.jsonl",
            ])
    }

    /// 往前留的合起来有顶：超了从最早的丢，丢的总是最早的那一头；「上一份」总在。
    func testOlderRunsAreDroppedOldestFirstOnceTheyOutgrowTheByteBudget() throws {
        let directory = try temporaryDirectory()
        func run(_ number: Int, retention: FileDiagnosticsStore.Retention) {
            let store = FileDiagnosticsStore(directory: directory, name: "app", retention: retention)
            store.append(record(.launched, at: Double(number * 10)))
            for index in 1...5 { store.append(record(.foreground, at: Double(number * 10 + index))) }
            store.flush()
        }
        let roomy = FileDiagnosticsStore.Retention(files: 30, bytes: 1_000_000, age: 3_600)
        run(1, retention: roomy)
        let one = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("app.jsonl").path)[
                .size]
                as? Int)
        // 「上一份」加两份更早的放得下，第三份更早的放不下。
        let tight = FileDiagnosticsStore.Retention(files: 30, bytes: 3 * one + one / 2, age: 3_600)
        for number in 2...7 { run(number, retention: tight) }
        let reader = FileDiagnosticsStore(
            directory: directory, name: "app", startsNewRun: false, retention: tight)
        XCTAssertEqual(
            reader.records().filter { $0.kind == .launched }.map(\.time),
            [4, 5, 6, 7].map { record(.launched, at: Double($0 * 10)).time }, "留着最近的四次：这一次、上一份、再往前两份")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["app.jsonl", "app.previous.2.jsonl", "app.previous.3.jsonl", "app.previous.jsonl"])

        // 顶比一份还小：更早的一份不留，「上一份」照留。
        let none = FileDiagnosticsStore.Retention(files: 30, bytes: one / 2, age: 3_600)
        run(8, retention: none)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["app.jsonl", "app.previous.jsonl"])
        XCTAssertEqual(
            FileDiagnosticsStore(directory: directory, name: "app", startsNewRun: false, retention: none)
                .previousRunRecords().first?.time, record(.launched, at: 70).time)
    }

    /// 丢是从撞线的那一份起往早的一头全丢：中间丢了一份大的，比它更早的小的不能还留着（留着的记录中间就缺了一段，
    /// 读的人看不出来）。
    func testNothingOlderThanADroppedRunIsKept() throws {
        let directory = try temporaryDirectory()
        func run(_ number: Int, records: Int, retention: FileDiagnosticsStore.Retention) {
            let store = FileDiagnosticsStore(directory: directory, name: "app", retention: retention)
            store.append(record(.launched, at: Double(number * 100)))
            for index in 1..<records { store.append(record(.foreground, at: Double(number * 100 + index))) }
            store.flush()
        }
        let roomy = FileDiagnosticsStore.Retention(files: 30, bytes: 1_000_000, age: 3_600)
        run(1, records: 1, retention: roomy)
        let small = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("app.jsonl").path)[
                .size]
                as? Int)
        run(2, records: 20, retention: roomy)  // 大的一次
        run(3, records: 1, retention: roomy)
        // 这一回顶收紧到两份半小的：「上一份」（第 3 次，小）留着；第 2 次（大）一加就超，丢；第 1 次（小）单看放得下，
        // 可它比丢掉的那一份还早，也丢。
        let tight = FileDiagnosticsStore.Retention(files: 30, bytes: 2 * small + small / 2, age: 3_600)
        run(4, records: 1, retention: tight)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["app.jsonl", "app.previous.jsonl"])
        XCTAssertEqual(
            FileDiagnosticsStore(directory: directory, name: "app", startsNewRun: false, retention: tight)
                .records().filter { $0.kind == .launched }.map(\.time),
            [3, 4].map { record(.launched, at: Double($0 * 100)).time })
    }

    /// 太久没写过的不留（看文件最后一次写入的时刻）；「上一份」再久也留着——下次打开要读它判断上一次是怎么没的。
    func testRunsLastWrittenLongerAgoThanTheAgeLimitAreDropped() throws {
        let directory = try temporaryDirectory()
        let retention = FileDiagnosticsStore.Retention(files: 30, bytes: 1_000_000, age: 3_600)
        let started = Date()
        func run(_ number: Int, after seconds: TimeInterval) {
            let store = FileDiagnosticsStore(
                directory: directory, name: "app", retention: retention,
                now: { started.addingTimeInterval(seconds) })
            store.append(record(.launched, at: Double(number * 10)))
            store.flush()
        }
        func launches() -> [Date] {
            FileDiagnosticsStore(directory: directory, name: "app", startsNewRun: false, retention: retention)
                .records().filter { $0.kind == .launched }.map(\.time)
        }
        for number in 1...3 { run(number, after: 0) }
        XCTAssertEqual(
            launches(), [1, 2, 3].map { record(.launched, at: Double($0 * 10)).time }, "一小时之内的都留着")

        // 两小时之后再打开：第 3 次成了「上一份」，留着；第 1、2 次是两小时前写的，不留。
        run(4, after: 7_200)
        XCTAssertEqual(launches(), [3, 4].map { record(.launched, at: Double($0 * 10)).time })
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["app.jsonl", "app.previous.jsonl"])

        // 再打开一次：第 3 次从「上一份」挪到了更早的那一格，这回轮到它。
        run(5, after: 7_201)
        XCTAssertEqual(launches(), [4, 5].map { record(.launched, at: Double($0 * 10)).time })
    }

    /// 启动、阶段、失败那一路写满上限时也是往前挪一格：上一次运行的那一份还在，占的地方有界。
    func testEventFilesStayWithinTheirCapAndKeepThePreviousRun() throws {
        let directory = try temporaryDirectory()
        let retention = FileDiagnosticsStore.Retention(files: 30, bytes: 3 * 600, age: 3_600)
        let earlier = FileDiagnosticsStore(
            directory: directory, name: "app", maxBytes: 600, retention: retention)
        earlier.append(record(.launched, at: 0))
        earlier.flush()

        let store = FileDiagnosticsStore(
            directory: directory, name: "app", maxBytes: 600, retention: retention)
        // 写到正好挪过一回：这一次的前半段成了「上一份」，上一次运行的那一份往前挪了一格。
        var written = 0
        let pushedBack = directory.appendingPathComponent("app.previous.2.jsonl").path
        while !FileManager.default.fileExists(atPath: pushedBack) {
            guard written < 100 else { return XCTFail("600 字节的上限，写了 100 条上一次运行的那一份还没往前挪") }
            store.append(record(.foreground, at: Double(100 + written)))
            store.flush()
            written += 1
        }
        XCTAssertEqual(store.records().first?.kind, .launched, "上一次运行的那一条还在最前面")
        XCTAssertEqual(store.records().count, written + 1, "这一次写的一条没丢")

        for index in 0..<200 { store.append(record(.foreground, at: Double(1_000 + index))) }
        let all = store.records()
        XCTAssertEqual(all.last?.time, record(.foreground, at: 1_199).time, "最新的一定在")
        XCTAssertEqual(all.map(\.time), all.map(\.time).sorted(), "各份按先后接起来")
        let bytes = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .map { try Data(contentsOf: directory.appendingPathComponent($0)).count }.reduce(0, +)
        XCTAssertLessThanOrEqual(bytes, 600 + retention.bytes, "这一次的上限，加上往前留的顶")
        XCTAssertGreaterThan(bytes, 2 * 600, "往前留着不止一份（不然这条量不出顶）")
    }

    func testFileStoreStaysWithinItsCap() throws {
        let directory = try temporaryDirectory()
        let retention = FileDiagnosticsStore.Retention(files: 30, bytes: 2 * 600, age: 3_600)
        let store = FileDiagnosticsStore(
            directory: directory, name: "app", maxBytes: 600, maxPeriodicBytes: 600,
            periodicRetention: retention)
        for index in 0..<100 { store.append(record(.throughput, at: Double(index))) }
        let kept = store.records()
        XCTAssertLessThan(kept.count, 100)
        XCTAssertEqual(kept.last?.time, record(.throughput, at: 99).time, "最新的一定在")
        XCTAssertEqual(kept.map(\.time), kept.map(\.time).sorted(), "各份按先后接起来")
        let bytes = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .map { try Data(contentsOf: directory.appendingPathComponent($0)).count }.reduce(0, +)
        XCTAssertLessThanOrEqual(bytes, 600 + retention.bytes, "这一次的上限，加上往前留的顶")
        XCTAssertGreaterThan(bytes, 2 * 600, "汇总那一路往前也留着不止一份")
    }

    // MARK: 发送速率落盘是 10 秒一条的汇总，连接记录不会被它挤掉

    func testThroughputIsWrittenAsTenSecondSummaries() {
        let store = InMemoryDiagnosticsStore()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = start
        let recorder = DiagnosticsRecorder(store: store, now: { clock })
        var frames = Array(repeating: 30, count: 25)
        frames[13] = 5
        for (second, reading) in readings(frames).enumerated() {
            clock = start + Double(second)
            recorder.recordThroughput(reading)
        }
        recorder.lifecycle(foreground: false)

        let summaries = store.records().compactMap(\.throughput)
        XCTAssertEqual(summaries.map(\.samples), [10, 10, 5], "每 10 秒一条，退到后台时补上没攒满的那段")
        XCTAssertEqual(summaries.map(\.fps), [30, 27.5, 30])
        XCTAssertEqual(summaries.map(\.minFps), [30, 5, 30], "卡了的那一秒看得出来")
        XCTAssertEqual(summaries.map(\.frames), [300, 575, 725], "累计帧数到每段末尾")
        XCTAssertEqual(store.records().last?.kind, .background)
    }

    func testTenHoursOfThroughputLeaveTheConnectionRecords() throws {
        let directory = try temporaryDirectory()
        let store = FileDiagnosticsStore(
            directory: directory, name: "app", maxBytes: 20_000, maxPeriodicBytes: 20_000)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = start
        let recorder = DiagnosticsRecorder(store: store, now: { clock })
        recorder.launched(Self.info)
        store.append(record(.sessionStarted, at: 1))
        store.append(record(.phase, at: 2))
        let reading = readings([30])[0]
        for second in 0..<36_000 {
            clock = start + 3 + Double(second)
            recorder.recordThroughput(reading)
        }
        store.flush()

        let kept = store.records()
        XCTAssertEqual(
            kept.prefix(3).map(\.kind), [.launched, .sessionStarted, .phase], "10 小时的发送速率之后，开头的连接记录还在")
        let summaries = kept.filter { $0.kind == .throughput }
        XCTAssertGreaterThan(summaries.count, 100)
        XCTAssertLessThan(summaries.count, 3_600, "汇总那一路按自己的上限滚动")
        XCTAssertEqual(summaries.last?.time, start + 3 + 35_990, "最新的一段在")
    }

    func testFreeTextIsCutBeforeItIsWritten() throws {
        let store = FileDiagnosticsStore(directory: try temporaryDirectory(), name: "app")
        var ended = record(.sessionEnded, at: 1)
        let peer = DiagnosticsRecord.Peer(
            sink: "easyconn.reverse", id: "1", name: "我的车", identity: nil, lastUsed: nil)
        let detail = String(repeating: "错", count: 5_000)
        ended.ending = .init(
            peer: peer, source: "carplay.same-device", cause: "failed",
            failure: .init(stage: "link", reason: "receiverUnreachable", detail: detail))
        var note = record(.note, at: 2)
        note.note = .init(
            topic: "encoder.failure",
            fields: [.init(name: "description", value: String(repeating: "编码器 ", count: 1_000))])
        store.append(ended)
        store.append(note)

        let kept = store.records()
        let written = try XCTUnwrap(kept.first?.ending?.failure?.detail)
        XCTAssertEqual(written.count, FileDiagnosticsStore.freeTextLimit)
        XCTAssertTrue(written.hasSuffix("…"))
        XCTAssertEqual(kept.last?.note?.fields.first?.value.count, FileDiagnosticsStore.freeTextLimit)
        XCTAssertEqual(kept.first?.ending?.peer.name, "我的车", "短的原样")
    }

    /// 落盘前兜底去敏：源头漏进来的 PEM、`pin=` 的值、成串的十六进制，写进文件之前就换掉，
    /// 文件里一个字节都找不到；平常的文字原样留着。
    func testSecretsThatSlipThroughNeverReachTheFile() throws {
        let directory = try temporaryDirectory()
        let store = FileDiagnosticsStore(directory: directory, name: "app")
        let hex = "0123456789abcdef0123456789abcdef"
        var ended = record(.sessionEnded, at: 1)
        ended.ending = .init(
            peer: .init(sink: "easyconn.reverse", id: "1", name: "我的车", identity: nil, lastUsed: nil),
            source: "carplay.same-device", cause: "failed",
            failure: .init(stage: "handshake", reason: "unknown", detail: "auth failed pin=3939 with \(hex)"))
        var note = record(.note, at: 2)
        note.note = .init(
            topic: "carplay.identity",
            fields: [
                .init(
                    name: "chain",
                    value: "-----BEGIN CERTIFICATE-----\nMIIBszCCAVmgAwIBAgIU\n-----END CERTIFICATE-----"),
                .init(name: "status", value: "missing"),
            ])
        var found = record(.receivers, at: 3)
        found.issues = ["carlife": "unavailable: token=\(hex)"]
        store.append(ended)
        store.append(note)
        store.append(found)

        let kept = store.records()
        let detail = try XCTUnwrap(kept.first?.ending?.failure?.detail)
        XCTAssertTrue(detail.hasPrefix("auth failed pin="), detail)
        XCTAssertFalse(detail.contains("3939"), detail)
        XCTAssertFalse(detail.contains(hex), detail)
        XCTAssertEqual(kept.first?.ending?.peer.name, "我的车")
        let fields = try XCTUnwrap(kept.dropFirst().first?.note?.fields)
        XCTAssertFalse(fields[0].value.contains("BEGIN"), fields[0].value)
        XCTAssertFalse(fields[0].value.contains("MIIB"), fields[0].value)
        XCTAssertEqual(fields[1].value, "missing", "平常的值原样")
        XCTAssertFalse(kept.last?.issues?["carlife"]?.contains(hex) ?? true)

        store.flush()
        let file = try String(contentsOf: directory.appendingPathComponent("app.jsonl"), encoding: .utf8)
        for leaked in ["3939", hex, "BEGIN CERTIFICATE", "MIIBszCCAVmgAwIBAgIU"] {
            XCTAssertFalse(file.contains(leaked), "文件里不该有「\(leaked)」")
        }
    }

    /// 「记一笔」的字段名字和值分开存：名字是口令一类的（`password`、`ssid`、`setupPIN`……），值再短也整个不要
    /// ——值单独去敏时看不到名字，短的口令认不出来。别的字段照旧。
    func testANoteFieldNamedLikeASecretNeverKeepsItsValue() throws {
        let directory = try temporaryDirectory()
        let store = FileDiagnosticsStore(directory: directory, name: "app")
        var note = record(.note, at: 1)
        note.note = .init(
            topic: "carplay.wifi_credentials",
            fields: [
                .init(name: "password", value: "zq7-短口令"), .init(name: "ssid", value: "MyHomeNet"),
                .init(name: "setupPIN", value: "3939"), .init(name: "wifi", value: "1"),
                .init(name: "status", value: "unreadable"),
            ])
        store.append(note)

        let fields = try XCTUnwrap(store.records().first?.note?.fields)
        XCTAssertEqual(fields.map(\.name), ["password", "ssid", "setupPIN", "wifi", "status"], "名字都留着")
        XCTAssertEqual(
            fields.map(\.value), ["<redacted>", "<redacted>", "<redacted>", "1", "unreadable"])
        store.flush()
        let file = try String(contentsOf: directory.appendingPathComponent("app.jsonl"), encoding: .utf8)
        for leaked in ["zq7", "短口令", "MyHomeNet", "3939"] {
            XCTAssertFalse(file.contains(leaked), "文件里不该有「\(leaked)」")
        }
    }

    /// 下面那条用例里填的主机，不该在文件和导出里出现的那几截。
    private static let outsideHosts = [
        "203.0.113", "example.org", "my-car", "100.64.1.2", "2001:db8", "198.51.100", "office", "my car",
    ]

    /// 接收端的标识是 `主机:端口`：手动连接时那个主机是用户自己填的。公网地址、运营商的地址、域名、
    /// 带着端口号的电脑名字不留原文，写成 `<non-lan>:端口`（名字是同一串的一起换）；局域网里才有的地址和
    /// 固定的标识（都不带端口号）原样留着，排查要用。
    func testAPeerAddressOutsideTheLocalNetworkNeverReachesTheFile() throws {
        let directory = try temporaryDirectory()
        let store = FileDiagnosticsStore(directory: directory, name: "app")
        func peer(_ id: String, name: String? = nil) -> DiagnosticsRecord.Peer {
            .init(sink: "easyconn.reverse", id: id, name: name ?? id, identity: nil, lastUsed: nil)
        }
        let outside = [
            "203.0.113.7:7000", "car.example.org:7000", "my-car.local:10930", "100.64.1.2:7000",
            "[2001:db8::1]:7000", "198.51.100.9", "car.example.org:http", "203.0.113.7:x/y",
            "car.example.org:123456", "office-macbook:10930", "car:7000", "my car:7000",
            "[office-macbook]:7000",
            "[fe80::1]office.example.org", "[2001:db8::1]", "[office-macbook]",
        ]
        let inside = [
            "192.168.43.77:10930", "10.0.0.42:7000", "172.20.10.1:7000", "169.254.3.4:7000", "127.0.0.1:7000",
            "[fe80::1]:7000", "[fe80::1]", "fe80::1", "::1", "bluetooth", "browser-receiver", "carlife:auto",
            "1",
        ]
        var found = record(.receivers, at: 1)
        found.receivers = (outside + inside).map { peer($0) }
        var started = record(.sessionStarted, at: 2)
        started.session = .init(
            peer: peer("203.0.113.7:7000"), source: "carplay.same-device", launch: "inApp")
        var ended = record(.sessionEnded, at: 3)
        ended.ending = .init(
            peer: peer("car.example.org:7000", name: "我的车 2.0"), source: "carplay.same-device",
            cause: "stopped",
            failure: nil)
        var note = record(.note, at: 4)
        note.note = .init(
            topic: "cast.start",
            fields: [
                .init(name: "peer", value: "203.0.113.7:7000"),
                .init(name: "source", value: "carplay.same-device"),
            ])
        var local = record(.note, at: 5)
        local.note = .init(topic: "cast.start", fields: [.init(name: "peer", value: "192.168.43.77:10930")])
        for record in [found, started, ended, note, local] { store.append(record) }

        let kept = store.records()
        XCTAssertEqual(
            kept[0].receivers?.prefix(outside.count).map(\.id),
            [
                "<non-lan>:7000", "<non-lan>:7000", "<non-lan>:10930", "<non-lan>:7000", "<non-lan>:7000",
                "<non-lan>", "<non-lan>", "<non-lan>", "<non-lan>", "<non-lan>:10930", "<non-lan>:7000",
                "<non-lan>:7000", "<non-lan>:7000", "<non-lan>", "<non-lan>", "<non-lan>",
            ])
        XCTAssertEqual(
            kept[0].receivers?.prefix(outside.count).map(\.name),
            kept[0].receivers?.prefix(outside.count).map(\.id),
            "名字和标识是同一串的一起换")
        XCTAssertEqual(kept[0].receivers?.dropFirst(outside.count).map(\.id), inside, "局域网里的地址、固定的标识原样")
        XCTAssertEqual(kept[0].receivers?.dropFirst(outside.count).map(\.name), inside)
        XCTAssertEqual(kept[1].session?.peer.id, "<non-lan>:7000")
        XCTAssertEqual(kept[2].ending?.peer.id, "<non-lan>:7000")
        XCTAssertEqual(kept[2].ending?.peer.name, "我的车 2.0", "名字是另起的：照旧留着")
        XCTAssertEqual(kept[3].note?.fields.map(\.value), ["<non-lan>:7000", "carplay.same-device"])
        XCTAssertEqual(kept[4].note?.fields.map(\.value), ["192.168.43.77:10930"])

        store.flush()
        let file = try String(contentsOf: directory.appendingPathComponent("app.jsonl"), encoding: .utf8)
        for leaked in Self.outsideHosts {
            XCTAssertFalse(file.contains(leaked), "文件里不该有「\(leaked)」")
        }

        // 只在内存里的存储落的时候没有那一步：导出的出口照样换；换过的再过一遍不变。
        let memory = InMemoryDiagnosticsStore()
        for record in [found, started, ended, note, local] { memory.append(record) }
        let exportedAt = Date(timeIntervalSince1970: 1_800_000_010)
        let bundle = DiagnosticsBundle(exportedAt: exportedAt, info: Self.info, stores: [memory])
        let fromFile = DiagnosticsBundle(exportedAt: exportedAt, info: Self.info, stores: [store])
        XCTAssertEqual(bundle.records, fromFile.records)
        XCTAssertEqual(fromFile.records, kept)
        let text = try XCTUnwrap(String(data: try bundle.encoded(), encoding: .utf8))
        for leaked in Self.outsideHosts {
            XCTAssertFalse(text.contains(leaked), "导出里不该有「\(leaked)」")
        }
    }

    /// 接收端另起的名字里嵌着地址的（按地址找到的车机就叫「车机（地址）」）：和标识一个规矩，局域网外的地址
    /// 不留原文，局域网里的留着；不是地址的数字原样。
    func testAnAddressInsideAReceiversNameIsTreatedLikeItsIdentifier() throws {
        let directory = try temporaryDirectory()
        let store = FileDiagnosticsStore(directory: directory, name: "app")
        let names: [(given: String, kept: String)] = [
            ("CarLife 车机 203.0.113.9", "CarLife 车机 <non-lan>"),
            ("车机（198.51.100.4）", "车机（<non-lan>）"),
            ("在 100.64.1.2:7000 上，见 203.0.113.7.", "在 <non-lan>:7000 上，见 <non-lan>."),
            ("CarLife 车机 192.168.43.77", "CarLife 车机 192.168.43.77"),
            ("车机（10.0.0.42）", "车机（10.0.0.42）"),
            ("我的车 2.0", "我的车 2.0"),
            ("固件 1.2.3.4.5", "固件 1.2.3.4.5"),
            ("批次 2026.12.08.1", "批次 2026.12.08.1"),
        ]
        var found = record(.receivers, at: 1)
        found.receivers = names.enumerated().map { index, name in
            .init(sink: "carlife", id: "\(index)", name: name.given, identity: nil, lastUsed: nil)
        }
        store.append(found)
        XCTAssertEqual(store.records()[0].receivers?.map(\.name), names.map(\.kept))

        store.flush()
        let file = try String(contentsOf: directory.appendingPathComponent("app.jsonl"), encoding: .utf8)
        let outside = ["203.0.113", "198.51.100", "100.64.1.2"]
        for leaked in outside { XCTAssertFalse(file.contains(leaked), "文件里不该有「\(leaked)」") }

        // 导出的出口照样换；落盘时换过的再过一遍不变。
        let memory = InMemoryDiagnosticsStore()
        memory.append(found)
        let exportedAt = Date(timeIntervalSince1970: 1_800_000_010)
        let bundle = DiagnosticsBundle(exportedAt: exportedAt, info: Self.info, stores: [memory])
        let fromFile = DiagnosticsBundle(exportedAt: exportedAt, info: Self.info, stores: [store])
        XCTAssertEqual(bundle.records.first?.receivers?.map(\.name), names.map(\.kept))
        XCTAssertEqual(fromFile.records.first?.receivers?.map(\.name), names.map(\.kept))
    }

    /// 本机地址那几行落盘前再判一次：记录器写的时候已经把不该写的地址换成类别了，这里兜的是别处写的和旧文件里的。
    /// 蜂窝或隧道网卡上的地址、不在私有地址段里的、认不出是地址的，都进不了文件和导出；该留的原样留着。
    func testAnAddressRowThatShouldNotBeWrittenNeverReachesTheFile() throws {
        let directory = try temporaryDirectory()
        let store = FileDiagnosticsStore(directory: directory, name: "app")
        var rows = record(.addresses, at: 1)
        rows.addresses = [
            "192.168.1.23 en0", "172.20.10.1 bridge100", "169.254.3.4 en0", "127.0.0.1 lo0", "192.168.1.24",
            "<cellular> pdp_ip0", "<vpn> utun3", "<public> en2", "<public>",
            "10.12.13.14 pdp_ip0", "10.8.0.2 utun3", "203.0.113.7 en0", "100.64.1.2 en0", "203.0.113.8",
            "2001:db8::1 en0", "car.example.org en0", "192.168.1.2 en0 password=hunter2",
        ]
        store.append(rows)
        let expected = [
            "192.168.1.23 en0", "172.20.10.1 bridge100", "169.254.3.4 en0", "127.0.0.1 lo0", "192.168.1.24",
            "<cellular> pdp_ip0", "<vpn> utun3", "<public> en2", "<public>",
            "<cellular> pdp_ip0", "<vpn> utun3", "<public> en0", "<public> en0", "<public>",
            "<public> en0", "<public> en0", "192.168.1.2 en0 password=<redacted>",
        ]
        XCTAssertEqual(store.records()[0].addresses, expected)

        store.flush()
        let file = try String(contentsOf: directory.appendingPathComponent("app.jsonl"), encoding: .utf8)
        let outside = [
            "10.12.13.14", "10.8.0.2", "203.0.113", "100.64.1.2", "2001:db8", "example.org", "hunter2",
        ]
        for leaked in outside { XCTAssertFalse(file.contains(leaked), "文件里不该有「\(leaked)」") }

        // 只在内存里的存储落的时候没有那一步：导出的出口照样换；换过的再过一遍不变。
        let memory = InMemoryDiagnosticsStore()
        memory.append(rows)
        let exportedAt = Date(timeIntervalSince1970: 1_800_000_010)
        let bundle = DiagnosticsBundle(exportedAt: exportedAt, info: Self.info, stores: [memory])
        XCTAssertEqual(bundle.records.first?.addresses, expected)
        let fromFile = DiagnosticsBundle(exportedAt: exportedAt, info: Self.info, stores: [store])
        XCTAssertEqual(fromFile.records.first?.addresses, expected, "落盘时换过的，导出时再过一遍不变")
        let text = try XCTUnwrap(String(data: try bundle.encoded(), encoding: .utf8))
        for leaked in outside { XCTAssertFalse(text.contains(leaked), "导出里不该有「\(leaked)」") }
    }

    /// 导出的出口再去敏一遍：只在内存里的存储落的时候没有那一步，导出的文件里照样不能有。
    /// 写文件的存储已经做过一遍，再做一遍不变。
    func testExportSanitisesWhatAStoreDidNot() throws {
        let memory = InMemoryDiagnosticsStore()
        var ended = record(.sessionEnded, at: 1)
        ended.ending = .init(
            peer: .init(sink: "easyconn.reverse", id: "1", name: "我的车", identity: nil, lastUsed: nil),
            source: "carplay.same-device", cause: "failed",
            failure: .init(stage: "handshake", reason: "unknown", detail: "auth failed pin=3939"))
        var note = record(.note, at: 2)
        note.note = .init(
            topic: "test.note",
            fields: [.init(name: "password", value: "zq7x"), .init(name: "status", value: "ok")])
        memory.append(ended)
        memory.append(note)
        XCTAssertEqual(memory.records().first?.ending?.failure?.detail, "auth failed pin=3939", "内存里的没去敏")

        let exportedAt = Date(timeIntervalSince1970: 1_800_000_010)
        let bundle = DiagnosticsBundle(exportedAt: exportedAt, info: Self.info, stores: [memory])
        XCTAssertEqual(bundle.records.first?.ending?.failure?.detail, "auth failed pin=<redacted>")
        XCTAssertEqual(bundle.records.last?.note?.fields.map(\.value), ["<redacted>", "ok"])
        let text = try XCTUnwrap(String(data: try bundle.encoded(), encoding: .utf8))
        XCTAssertFalse(text.contains("3939"))
        XCTAssertFalse(text.contains("zq7x"))

        let file = FileDiagnosticsStore(directory: try temporaryDirectory(), name: "app")
        file.append(ended)
        file.append(note)
        let fromFile = DiagnosticsBundle(exportedAt: exportedAt, info: Self.info, stores: [file])
        XCTAssertEqual(fromFile.records, file.records(), "已经去敏过的再过一遍不变")
        XCTAssertEqual(fromFile.records, bundle.records, "两种存储导出来一样")
    }

    /// 读真机诊断时按值查的代号和错误写法，落盘去敏之后一字不差：
    /// 兜底只遮秘密，不能把读诊断要找的那些值也遮掉。
    func testCodesTheReadingTableLooksUpSurviveTheFile() throws {
        let store = FileDiagnosticsStore(directory: try temporaryDirectory(), name: "app")
        let codes = [
            "certificate_key_mismatch", "transport.address_in_use", "control_connect_timeout",
            "malformed.link_decode", "signer.certificate_chain", "pictureBeforeParameterSets",
            "eventChannelOpened", "callStarted", "expectM3", "private.x963", "certificate.p7b",
            "NSPOSIXErrorDomain#61", "ProtocolError.timedOut(等车机应答)", "CarPlaySameDeviceError.未导入配件身份文件",
        ]
        var note = record(.note, at: 1)
        note.note = .init(
            topic: "carplay.identity",
            fields: codes.enumerated().map { .init(name: "value\($0.offset)", value: $0.element) })
        store.append(note)

        XCTAssertEqual(store.records().first?.note?.fields.map(\.value), codes)
    }

    func testANoisyTopicIsCappedWithinOneCast() {
        let store = InMemoryDiagnosticsStore()
        let notebook = DiagnosticsNotebook(store: store)
        for index in 0..<(DiagnosticsNotebook.perTopicLimit + 70) {
            notebook.record(DiagnosticNote("easyconn.heartbeat", ["n": "\(index)"]))
        }
        notebook.record(DiagnosticNote("encoder.open"))

        let topics = store.records().compactMap(\.note?.topic)
        XCTAssertEqual(topics.filter { $0 == "easyconn.heartbeat" }.count, DiagnosticsNotebook.perTopicLimit)
        XCTAssertEqual(topics.filter { $0 == "diagnostics.topicLimit" }.count, 1, "超出上限时说一声")
        XCTAssertEqual(topics.last, "encoder.open", "别的主题照常记")
    }

    /// 一次运行里投好几遍：每一遍都要记十来笔的主题，后面几遍照样记得全。额度是每开始一次投屏从头数的——
    /// 原来整次运行合起来数，每遍 10 笔的主题投到第 6 遍就一笔都没有了。
    func testEveryCastInARunGetsItsOwnBudgetPerTopic() {
        let store = InMemoryDiagnosticsStore()
        let notebook = DiagnosticsNotebook(store: store)
        for cast in 1...8 {
            notebook.record(DiagnosticNote("cast.start", ["n": "\(cast)"]))
            for message in 0..<10 {
                notebook.record(DiagnosticNote("carplay.iap2.msg", ["cast": "\(cast)", "i": "\(message)"]))
            }
            notebook.record(DiagnosticNote("cast.end", ["n": "\(cast)"]))
        }
        let notes = store.records().compactMap(\.note)
        let perCast = Dictionary(
            grouping: notes.filter { $0.topic == "carplay.iap2.msg" },
            by: { $0.fields.first { $0.name == "cast" }?.value ?? "?" })
        let expected = Dictionary(uniqueKeysWithValues: (1...8).map { ("\($0)", 10) })
        XCTAssertEqual(perCast.mapValues(\.count), expected, "八遍各十笔，一笔不缺")
        XCTAssertEqual(notes.filter { $0.topic == "diagnostics.topicLimit" }.count, 0)
        XCTAssertEqual(notes.filter { $0.topic == "cast.start" }.count, 8)
    }

    /// 一遍里记疯了的主题，在那一遍里照样封顶、说一声；下一遍开始它又有额度，再疯再封顶、再说一声。
    func testATopicCappedInOneCastIsRecordedAgainInTheNext() {
        let store = InMemoryDiagnosticsStore()
        let notebook = DiagnosticsNotebook(store: store)
        let limit = DiagnosticsNotebook.perTopicLimit
        for cast in 1...2 {
            notebook.record(DiagnosticNote("cast.start", ["n": "\(cast)"]))
            for _ in 0..<(limit + 30) { notebook.record(DiagnosticNote("easyconn.heartbeat")) }
        }
        let topics = store.records().compactMap(\.note?.topic)
        XCTAssertEqual(topics.filter { $0 == "easyconn.heartbeat" }.count, limit * 2)
        XCTAssertEqual(topics.filter { $0 == "diagnostics.topicLimit" }.count, 2, "每一遍各说一声")
    }

    /// 兜底的数要比各处自己的额度宽：车载界面的控制口每条连接最多记 96 笔请求，同一遍里连了两条都要记得下。
    func testTheBackstopIsWiderThanWhatTheControlJournalMayRecordForTwoConnections() {
        let store = InMemoryDiagnosticsStore()
        let notebook = DiagnosticsNotebook(store: store)
        notebook.record(DiagnosticNote("cast.start", ["n": "1"]))
        for index in 0..<(2 * 96) {
            notebook.record(DiagnosticNote("carplay.receiver.request", ["i": "\(index)"]))
        }
        let topics = store.records().compactMap(\.note?.topic)
        XCTAssertEqual(topics.filter { $0 == "carplay.receiver.request" }.count, 2 * 96)
        XCTAssertEqual(topics.filter { $0 == "diagnostics.topicLimit" }.count, 0)
    }

    /// 还没开始过投屏时记的（启动时的那些）自成一段，同样封顶；第一次投屏开始之后从头数。
    func testNotesBeforeTheFirstCastHaveTheirOwnBudget() {
        let store = InMemoryDiagnosticsStore()
        let notebook = DiagnosticsNotebook(store: store)
        let limit = DiagnosticsNotebook.perTopicLimit
        for _ in 0..<(limit + 5) { notebook.record(DiagnosticNote("carplay.control_service")) }
        notebook.record(DiagnosticNote("cast.start", ["n": "1"]))
        for _ in 0..<3 { notebook.record(DiagnosticNote("carplay.control_service")) }
        let topics = store.records().compactMap(\.note?.topic)
        XCTAssertEqual(topics.filter { $0 == "carplay.control_service" }.count, limit + 3)
        XCTAssertEqual(topics.filter { $0 == "diagnostics.topicLimit" }.count, 1)
    }

    /// 用真的计量器造每秒一个的读数：第 i 秒发 `frames[i]` 帧；窗口 1 秒，读数里的帧率就是这一秒发的帧数。
    private func readings(_ frames: [Int]) -> [ThroughputMeter.Reading] {
        var meter = ThroughputMeter(window: .seconds(1))
        return frames.enumerated().map { second, count in
            let start = Int64(second) * 1_000_000_000
            for index in 0..<count {
                let at = Instant(nanos: start + Int64(index) * (1_000_000_000 / Int64(count)))
                meter.record(bytes: 1_000, keyframe: index == 0, at: at)
            }
            return meter.reading(at: Instant(nanos: start + 999_999_999))
        }
    }

    // MARK: 导出

    func testExportMergesSeveralStoresByTime() throws {
        let app = InMemoryDiagnosticsStore()
        let other = InMemoryDiagnosticsStore()
        app.append(record(.launched, at: 0))
        app.append(record(.background, at: 5))
        other.append(record(.sessionStarted, at: 3))

        let bundle = DiagnosticsBundle(
            exportedAt: Date(timeIntervalSince1970: 1_800_000_010), info: Self.info, stores: [app, other])
        XCTAssertEqual(bundle.records.map(\.kind), [.launched, .sessionStarted, .background])
        let data = try bundle.encoded()
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("\"format\" : \"castlink-diagnostics\""))
        XCTAssertTrue(text.contains("\"time\" : \"2027-01-15T08:00:03.000Z\""), "带毫秒的 ISO 8601")
        XCTAssertTrue(text.contains("\"process\" : \"app\""))
        XCTAssertEqual(
            DiagnosticsBundle.fileName(
                at: Date(timeIntervalSince1970: 1_800_000_010),
                timeZone: try XCTUnwrap(TimeZone(identifier: "UTC"))),
            "castlink-diagnostics-20270115-080010.json")
    }

    /// `Resources/diagnostics-sample.json` 是这段固定记录导出的样子：导出文件的格式就钉在这份样例上，读这种文件的
    /// 工具拿同一份样例对着。改了导出格式就用 `CASTLINK_UPDATE_FIXTURES=1 swift test --filter DiagnosticsTests`
    /// 重新生成，读它的工具跟着改。
    func testTheSampleFixtureMatchesTheExportFormat() throws {
        let store = InMemoryDiagnosticsStore()
        let ticks = Ticks()
        func add(_ kind: DiagnosticsRecord.Kind, _ fill: (inout DiagnosticsRecord) -> Void) {
            var record = DiagnosticsRecord(time: ticks.now(), process: .app, kind: kind)
            fill(&record)
            store.append(record)
        }
        let car = DiagnosticsRecord.Peer(
            sink: "easyconn.reverse", id: "192.168.43.77:10930", name: "我的车", identity: "HU-0001",
            lastUsed: nil)
        add(.launched) { $0.info = Self.info }
        add(.addresses) { $0.addresses = ["172.20.10.1 bridge100"] }
        add(.settings) {
            $0.settings = .init(
                maxFrameRate: 30, resolution: "automatic",
                preferredSource: nil)
        }
        add(.source) { $0.source = "carplay.same-device" }
        add(.receivers) {
            var listed = car
            listed.lastUsed = true
            $0.receivers = [listed]
        }
        add(.sessionStarted) {
            $0.session = .init(peer: car, source: "carplay.same-device", launch: "inApp")
        }
        add(.background) { _ in }
        add(.phase) { $0.phase = .init(name: "connecting", reconnects: 0) }
        add(.phase) {
            $0.phase = .init(
                name: "streaming", format: "1904x672@30 h264", reconnects: 0, audio: "off:sourceHasNone")
        }
        add(.note) {
            $0.note = .init(
                topic: "encoder.open",
                fields: [.init(name: "codec", value: "h264"), .init(name: "size", value: "1904x672")])
        }
        for fps in [29.5, 30, 12, 0.5] {
            add(.throughput) {
                $0.throughput = .init(fps: fps, bps: fps * 140_000, frames: Int(fps * 10), keyframes: 1)
            }
        }
        let refused = DiagnosticsRecord.Failure(
            stage: "media", reason: "receiverUnreachable", detail: "refused")
        add(.phase) { $0.phase = .init(name: "reconnecting", attempt: 1, cause: refused, reconnects: 0) }
        add(.issues) { $0.issues = ["easyconn.reverse": "unavailable: dns-sd stopped"] }
        add(.sessionEnded) {
            $0.ending = .init(peer: car, source: "carplay.same-device", cause: "failed", failure: refused)
        }
        let bundle = DiagnosticsBundle(
            exportedAt: Date(timeIntervalSince1970: 1_800_000_060), info: Self.info, stores: [store])
        let encoded = try bundle.encoded()

        // 样例放在这个用例自己的目录里，照源文件的位置找：重新生成时要写回源码树，编译产物里的那一份写了没用。
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Resources/diagnostics-sample.json")
        if ProcessInfo.processInfo.environment["CASTLINK_UPDATE_FIXTURES"] == "1" {
            try encoded.write(to: fixture)
        }
        let stored = try Data(contentsOf: fixture)
        XCTAssertEqual(
            String(data: stored, encoding: .utf8), String(data: encoded, encoding: .utf8),
            "导出格式变了：重新生成 Resources/diagnostics-sample.json，读这种文件的工具跟着改")
    }
}
