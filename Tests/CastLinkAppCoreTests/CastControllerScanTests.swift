import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 首页「扫描整个网段」：一台车机都没浏览到时，用户点一下，在手机所在的网段里找一遍
/// （`CastController.scanForReceivers()`）。不点不找。点一下就是整个网段（带进度、可以停），没有先找一小圈、
/// 没找到再点一下的那一步。
///
/// 接收端是真的亿连宿（找哪些地址、怎么找是它的事，细的在 `EasyConnProbingTests`），车机是仿真的；网络在内存
/// 里，时间是虚拟时钟。手机连着车机的热点（`192.168.43.20/24`），车机不广播自己。
final class CastControllerScanTests: XCTestCase {
    private static let car = "192.168.43.1"
    private static let carEndpoint = "192.168.43.1:10930"
    /// 车机在握手里报的编号，和照它算出来的、它在局域网上宣告时用的那个身份（仿真里成套的一份）。
    private static let carNumber = VirtualCarIdentity.wagon.serial
    private static let carIdentity = VirtualCarIdentity.wagon.announcedHUID

    /// 包在内存网络外面的一层：记下连出去连的是哪个端点；可以让某个端点上的连接卡住（既不成功也不失败），
    /// 直到发起它的任务被取消。拿它把一遍「找」停在半路。
    private final class StallingFabric: TransportFabric, @unchecked Sendable {
        private let inner: InMemoryFabric
        private let lock = NSLock()
        private var connects: [String] = []
        private var stalledEndpoints: Set<String> = []
        private var stallsAllBut: Set<String>?
        private var stalled = 0

        init(_ inner: InMemoryFabric) { self.inner = inner }

        var attempts: [String] { lock.withLock { connects } }
        var stalledNow: Int { lock.withLock { stalled } }
        func stall(_ endpoint: String) { lock.withLock { _ = stalledEndpoints.insert(endpoint) } }
        func unstall(_ endpoint: String) { lock.withLock { _ = stalledEndpoints.remove(endpoint) } }
        /// 每个端点上的连接都卡住（`except` 里的照常）。
        func stallEverything(except: Set<String> = []) { lock.withLock { stallsAllBut = except } }

        func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
            try inner.listen(on: endpoint)
        }

        func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
            try await connect(to: endpoint, route: .any)
        }

        func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
            let stalls = lock.withLock { () -> Bool in
                connects.append(endpoint.id)
                let stalls =
                    stallsAllBut.map { !$0.contains(endpoint.id) } ?? stalledEndpoints.contains(endpoint.id)
                guard stalls else { return false }
                stalled += 1
                return true
            }
            if stalls {
                defer { lock.withLock { stalled -= 1 } }
                while !Task.isCancelled { try? await Task.sleep(nanoseconds: 2_000_000) }
                throw CancellationError()
            }
            return try await inner.connect(to: endpoint, route: route)
        }
    }

    /// 一种会应要求找、但答得慢的接收端：每一遍的进度、答复由用例放行；叫它的任务被取消了它也不理——拿它摆
    /// 「停掉的那一遍的话迟到了」。
    private final class SlowScanningSink: ProjectionSink, ReceiverScanning, @unchecked Sendable {
        static let sinkID = SinkID("slow-scanning")
        private let lock = NSLock()
        private var rounds:
            [(
                reach: ReceiverScanReach, progress: @Sendable (ReceiverScanProgress) -> Void,
                answer: AsyncStream<ReceiverScanOutcome>.Continuation
            )] = []

        var id: SinkID { Self.sinkID }
        var capabilities: SinkCapabilities {
            SinkCapabilities(
                codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, wantsAudio: false,
                sendsInput: false)
        }

        func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { _ in } }

        func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
            throw CancellationError()
        }

        func scanForReceivers(
            _ reach: ReceiverScanReach, progress: @escaping @Sendable (ReceiverScanProgress) -> Void
        ) async -> ReceiverScanOutcome {
            let (answers, answer) = AsyncStream<ReceiverScanOutcome>.makeStream()
            lock.withLock { rounds.append((reach, progress, answer)) }
            // 等答复的那一段放在另起的任务里：叫的那一头被取消了，这里照等不误（答复迟到）。
            let waiting = Task { () -> ReceiverScanOutcome in
                for await outcome in answers { return outcome }
                return ReceiverScanOutcome(notScanned: .cancelled)
            }
            return await waiting.value
        }

        /// 到现在为止被叫过的每一遍各是多大的范围。
        var asked: [ReceiverScanReach] { lock.withLock { rounds.map(\.reach) } }

        func report(_ round: Int, tried: Int, total: Int, found: Int = 0) {
            lock.withLock { rounds[round].progress }(
                ReceiverScanProgress(tried: tried, total: total, found: found))
        }

        func answer(_ round: Int, _ outcome: ReceiverScanOutcome) {
            let answer = lock.withLock { rounds[round].answer }
            answer.yield(outcome)
            answer.finish()
        }
    }

    /// 造内容源时带着的那几样（`SourceRequest`）：按哪一把键查这台接收端的东西、它上次说的有没有麦克风。
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [(key: String, microphone: Bool?)] = []
        var keys: [String] { lock.withLock { made.map(\.key) } }
        var microphones: [Bool?] { lock.withLock { made.map(\.microphone) } }
        func add(_ request: SourceRequest) {
            lock.withLock { made.append((request.receiverKey, request.receiverHasMicrophone)) }
        }
    }

    /// 数被叫了几回。
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var times = 0
        var value: Int { lock.withLock { times } }
        func add() { lock.withLock { times += 1 } }
    }

    private struct Rig {
        let clock = VirtualClock()
        let wire: InMemoryFabric
        let fabric: StallingFabric
        let directory = InMemoryServiceDirectory()
        let addresses = VirtualLocalAddresses([
            LocalAddress(interfaceName: "en0", address: "192.168.43.20", prefixLength: 24)
        ])
        let notes = RecordingNotes()
        let captures = CaptureBox()
        let requests = Requests()
        let runtime: RuntimeEnv
        let controller: CastController
        let slow = SlowScanningSink()

        /// - Parameter store: 控制器的键值存储（用例要先往里摆东西时给）。
        /// - Parameter adjust: 控制器建起来之前再改一改它的环境。
        init(
            store: InMemoryKeyValueStore = InMemoryKeyValueStore(),
            adjust: (inout CastEnvironment) -> Void = { _ in }
        ) {
            wire = InMemoryFabric(clock: clock)
            fabric = StallingFabric(wire)
            runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, serviceBrowser: directory,
                videoEncoders: SyntheticVideoEncoderFactory(), localAddresses: addresses, notes: notes)
            let (captures, requests) = (self.captures, self.requests)
            let sink = EasyConnReverseSink(
                handshakeTimeoutNanos: World.unreachableHandshakeLimit, audioCushion: nil,
                inviteStepTimeout: nil)
            let source = SourceOption(
                id: TestScreenSource.sourceID,
                makeFor: { request in
                    requests.add(request)
                    return captures.makeSource()
                })
            var environment = CastEnvironment(
                runtime: runtime, sinks: [sink, SelfSizedSink(), slow], sources: [source], store: store,
                localAddresses: addresses)
            adjust(&environment)
            controller = CastController(environment)
        }

        /// 起一台不广播自己的车机（只在邀请口上听着）。
        /// - Parameter reportsItsNumber: 握手里报不报自己的编号。报的（默认，实车这样）连上之后控制器照编号
        ///   认成那台真车；不报的从头到尾没有身份。
        @discardableResult
        func startCar(
            at address: String = CastControllerScanTests.car, reportsItsNumber: Bool = true
        ) -> VirtualEasyConnCar {
            let car = VirtualEasyConnCar(
                inviteEndpoint: TransportEndpoint(host: address, port: 10930), width: 1908, height: 672,
                pullCount: 50, enforceFirstFrameCheck: true, reconnectable: true,
                reportedHUID: reportsItsNumber ? CastControllerScanTests.carNumber : nil)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire))
            return car
        }

        /// `cast.scan` 记了哪几笔（用时那一项去掉：虚拟时钟上它是 0）。
        var scans: [String] {
            notes.notes(about: "cast.scan").map { note in
                note.fields.filter { $0.name != "ms" }.map { "\($0.name)=\($0.value)" }
                    .joined(separator: " ")
            }
        }

        var rounds: Int { notes.notes(about: "easyconn.probe.round").count }

        func scan() async -> ReceiverScan? { await controller.snapshot.receiverScan }

        /// 点一下，整个网段找完、一台没找到（内存网络里没人听的地址当场拒绝，不用拨钟）。
        func scanFindsNothing() async throws {
            let controller = self.controller
            await controller.scanForReceivers()
            try await waitUntil("整个网段找完了，没找到") {
                await controller.snapshot.receiverScan
                    == .finished(.wholeNetwork, tried: 253, found: 0)
            }
        }
    }

    // MARK: 蓝牙起的那一次投屏里，浏览不出声时自己试连

    /// 蓝牙起的那一次投屏，手机在车机的网上，车机不广播自己（它的宣告没到，等邀请的那个口照样开着）：3 秒浏览
    /// 没报，控制器叫真的亿连宿去试连车机多半在的地址——只那一个地址、只建连接——报上来一台没有身份的车机，
    /// 接着照常连它、出画面。握手里它报了自己的编号：这一次投的从此认成那台真车（地址不变）。整条是真的宿
    /// 对着仿真的车机走的。
    func testACastStartedOverBluetoothFindsASilentCarByTryingWhereItShouldBe() async throws {
        let rig = Rig { $0.allowsBluetoothCast = true }
        rig.startCar()
        let controller = rig.controller
        await controller.startDiscovery()
        let mark = rig.clock.scheduledCount
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机",
            wifi: CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12"),
            via: SinkID("easyconn.reverse"))
        XCTAssertEqual(taken, .taken)
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothProbeAfter)
        XCTAssertTrue(armed, "在找车机：起试连的那只闹钟挂上了")
        XCTAssertEqual(rig.fabric.attempts, [], "3 秒之内一个地址都不碰")

        rig.clock.advance(by: CastController.bluetoothProbeAfter)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }

        let notes = rig.notes
        let stages: @Sendable () -> [String] = {
            notes.notes(about: "ble.cast.stage").map { note in
                note.fields.map { $0.name == "stage" ? $0.value : "\($0.name)=\($0.value)" }.joined(
                    separator: " ")
            }
        }
        XCTAssertTrue(stages().contains("probe_started afterMs=3000 round=1"), "\(stages())")
        XCTAssertTrue(stages().contains("car_located afterMs=3000 by=probe"), "\(stages())")
        // 试连那一遍怎么收的也记一笔。连上那一个车机就找到了、试连当场被收掉，这一遍多半记的是「被收掉」——
        // 被收掉的那一问答回来不带数（`tried=0 found=0 why=cancelled`）；赶在收掉之前试完的是试了 1 个、连得上 1 个。
        try await waitUntil("试连那一遍收了场") { stages().contains { $0.hasPrefix("probe_finished") } }
        let finished = try XCTUnwrap(stages().first { $0.hasPrefix("probe_finished") })
        XCTAssertTrue(
            [
                "probe_finished tried=0 found=0 why=cancelled afterMs=3000 round=1",
                "probe_finished tried=1 found=1 afterMs=3000 round=1",
            ].contains(finished), finished)
        // 接收端那一头自己的那一笔只在试完了的时候记（被收掉的那一遍不记）；记了的话是这一种范围、只这一个地址。
        if let round = rig.notes.notes(about: "easyconn.probe.round").first {
            XCTAssertEqual(round["reach"], "likely")
            XCTAssertEqual(round["tried"], Self.carEndpoint)
        }
        XCTAssertEqual(rig.fabric.attempts.first, Self.carEndpoint, "头一条连接就是试连网段的第一个地址")
        XCTAssertEqual(
            Set(rig.fabric.attempts.map { $0.split(separator: ":")[0] }), [Substring(Self.car)],
            "从头到尾只碰过车机那一个地址")
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.id, Self.carEndpoint)
        // 试连到的那一台没有身份；握手里它报了编号，照编号认成那台真车——身份是它在局域网上宣告时用的那一个。
        XCTAssertEqual(snapshot.session?.peer.identity, Self.carIdentity)
        XCTAssertEqual(snapshot.session?.peer.origin, .announced)
        XCTAssertEqual(
            snapshot.receivers.rows.map(\.peer.origin), [.probed], "清单里试连到的那一行照旧没有身份")
        XCTAssertNil(snapshot.receiverScan, "首页「扫描整个网段」那一组不跟着动")
        XCTAssertEqual(rig.scans, [], "不记成用户点的那一种扫描")
        await controller.stopCasting()
    }

    // MARK: 不点不找

    /// 开始找车机、时间过去、回过前台：没人点「扫描整个网段」，一个地址都没去连，记录里没有这件事。快照说这一种
    /// 协议找得了（界面照它给按钮）；换成找不了的那一种协议就不给。
    func testNothingIsScannedUntilTheUserAsks() async throws {
        let rig = Rig()
        rig.startCar()
        await rig.controller.startDiscovery()
        rig.clock.advance(by: .seconds(60))
        await rig.controller.applicationWillEnterForeground()
        try await Task.sleep(nanoseconds: 50_000_000)
        var snapshot = await rig.controller.snapshot
        XCTAssertTrue(snapshot.scansForReceivers)
        XCTAssertNil(snapshot.receiverScan)
        XCTAssertEqual(snapshot.receivers.rows.count, 0)
        XCTAssertEqual(rig.fabric.attempts, [], "没人点：没去连任何地址")
        XCTAssertEqual(rig.scans, [])
        XCTAssertEqual(rig.rounds, 0)

        await rig.controller.selectReceiverProtocol(SelfSizedSink.sinkID)
        snapshot = await rig.controller.snapshot
        XCTAssertFalse(snapshot.scansForReceivers, "这一种协议的接收端不会应要求找")
        await rig.controller.scanForReceivers()
        XCTAssertEqual(rig.scans, ["state=not_taken reason=unsupported"])
        XCTAssertEqual(rig.fabric.attempts, [])
    }

    // MARK: 点了找一遍

    /// 点一下：找一遍整个网段，车机进了清单（来源是探测到的），快照说找完了、试了 253 个、连得上 1 个；只找这一遍。
    /// 点它照平常那样投得上。
    func testAScanListsACarThatDoesNotAnnounceItselfAndItCanBeCastTo() async throws {
        let rig = Rig()
        rig.startCar()
        await rig.controller.startDiscovery()

        await rig.controller.scanForReceivers()
        try await waitUntil("找完了") {
            await rig.controller.snapshot.receiverScan
                == .finished(.wholeNetwork, tried: 253, found: 1)
        }
        try await waitUntil("车机进了清单") { await rig.controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await rig.controller.snapshot.receivers.rows.first)
        XCTAssertEqual(row.peer.id, Self.carEndpoint)
        XCTAssertEqual(row.peer.origin, .probed)
        XCTAssertEqual(
            rig.scans,
            [
                "state=started by=user reach=wholeNetwork",
                "state=finished reach=wholeNetwork tried=253 found=1",
            ])
        XCTAssertNotNil(rig.notes.notes(about: "cast.scan").last?["ms"])
        XCTAssertEqual(rig.rounds, 1)

        rig.clock.advance(by: .seconds(60))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(rig.rounds, 1, "只找那一遍")

        await rig.controller.cast(to: row)
        try await waitUntil("投上了") { isStreaming(await rig.controller.snapshot) }
        let casting = await rig.controller.snapshot
        XCTAssertNil(casting.receiverScan, "开投了：上一遍的结果不留")
        await rig.controller.stopCasting()
    }

    /// 没找到：快照说找完了、试了 253 个、连得上 0 个（界面写「未扫描到车机。」，按钮照旧），清单还是空的。重新
    /// 开始找车机（回前台之类）上一遍的结果不留——再点又是一遍整个网段，车机这时起来了就找到。
    func testAScanThatFindsNothingSaysSoAndCanBeRepeated() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()

        try await rig.scanFindsNothing()
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.receivers.rows.count, 0)

        await rig.controller.startDiscovery()
        snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.receiverScan, "重新开始找：上一遍的结果不留")

        rig.startCar()
        await rig.controller.scanForReceivers()
        try await waitUntil("再点一次找到了") {
            await rig.controller.snapshot.receiverScan
                == .finished(.wholeNetwork, tried: 253, found: 1)
        }
        XCTAssertEqual(
            rig.scans,
            [
                "state=started by=user reach=wholeNetwork",
                "state=finished reach=wholeNetwork tried=253 found=0",
                "state=started by=user reach=wholeNetwork",
                "state=finished reach=wholeNetwork tried=253 found=1",
            ])
    }

    // MARK: 点一下就是整个网段

    /// 每一下点的都是整个网段，不看上一遍怎样收的场：没找过、没找到、找到过、停掉了，都一样。
    /// （接收端是答得慢的替身，看它每一遍被叫的是多大的范围。）
    func testEveryTapScansTheWholeNetworkWhateverTheLastScanSaid() async throws {
        let rig = Rig()
        let slow = rig.slow
        await rig.controller.selectReceiverProtocol(SlowScanningSink.sinkID)
        await rig.controller.startDiscovery()

        await rig.controller.scanForReceivers()
        try await waitUntil("头一遍叫到了") { slow.asked.count == 1 }
        slow.answer(0, ReceiverScanOutcome(tried: 253, found: 0))
        try await waitUntil("没找到") {
            await rig.scan() == .finished(.wholeNetwork, tried: 253, found: 0)
        }

        await rig.controller.scanForReceivers()
        try await waitUntil("第二遍叫到了") { slow.asked.count == 2 }
        slow.answer(1, ReceiverScanOutcome(tried: 253, found: 1))
        try await waitUntil("找到过") {
            await rig.scan() == .finished(.wholeNetwork, tried: 253, found: 1)
        }

        await rig.controller.scanForReceivers()
        try await waitUntil("第三遍叫到了") { slow.asked.count == 3 }
        await rig.controller.stopScanningForReceivers()

        await rig.controller.scanForReceivers()
        try await waitUntil("停了之后第四遍叫到了") { slow.asked.count == 4 }
        slow.answer(3, ReceiverScanOutcome(tried: 1, found: 0))
        try await waitUntil("答了试过 1 个") {
            await rig.scan() == .finished(.wholeNetwork, tried: 1, found: 0)
        }

        await rig.controller.scanForReceivers()
        try await waitUntil("第五遍叫到了") { slow.asked.count == 5 }
        XCTAssertEqual(slow.asked, Array(repeating: ReceiverScanReach.wholeNetwork, count: 5))
        XCTAssertEqual(
            rig.scans.filter { $0.hasPrefix("state=started") },
            Array(repeating: "state=started by=user reach=wholeNetwork", count: 5))
        await rig.controller.stopScanningForReceivers()
    }

    /// 车机不在多半在的那个地址上：点一下，整个网段 253 个地址都试，车机进了清单；头一批里就有车机多半在的那个
    /// 地址（它在的话最先找到）。再点又是一遍整个网段。
    func testOneTapScansTheWholeNetwork() async throws {
        let rig = Rig()
        rig.startCar(at: "192.168.43.57")
        await rig.controller.startDiscovery()

        await rig.controller.scanForReceivers()
        try await waitUntil("整个网段找完了") {
            await rig.scan() == .finished(.wholeNetwork, tried: 253, found: 1)
        }
        // 「找完了」和「那一台进了清单」是两条路上来的，谁先到不一定：等它进了清单再读那一行。
        try await waitUntil("车机进了清单") { await rig.controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await rig.controller.snapshot.receivers.rows.first)
        XCTAssertEqual(row.peer.id, "192.168.43.57:10930")
        XCTAssertEqual(row.peer.origin, .probed)
        let swept = rig.fabric.attempts
        XCTAssertEqual(swept.count, 253)
        XCTAssertEqual(Set(swept), Set((1...254).filter { $0 != 20 }.map { "192.168.43.\($0):10930" }))
        XCTAssertTrue(swept.prefix(16).contains(Self.carEndpoint), "头一批里就有车机多半在的那个地址")
        XCTAssertEqual(
            rig.scans,
            [
                "state=started by=user reach=wholeNetwork",
                "state=finished reach=wholeNetwork tried=253 found=1",
            ])

        await rig.controller.scanForReceivers()
        XCTAssertEqual(rig.scans[2], "state=started by=user reach=wholeNetwork", "再点又是一遍整个网段")
    }

    /// 一台没找到：快照说找完了、连得上 0 个（界面写「未扫描到车机。」，按钮照旧）；时间过去不自己再找；再点又是
    /// 一遍整个网段。
    func testAfterFindingNothingTheNextTapScansTheWholeNetworkAgain() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        try await rig.scanFindsNothing()
        XCTAssertEqual(rig.fabric.attempts.count, 253)
        rig.clock.advance(by: .seconds(120))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.fabric.attempts.count, 253, "没找到也不自己再找")
        XCTAssertEqual(rig.rounds, 1)

        try await rig.scanFindsNothing()
        XCTAssertEqual(rig.fabric.attempts.count, 506)
        XCTAssertEqual(
            rig.scans,
            [
                "state=started by=user reach=wholeNetwork",
                "state=finished reach=wholeNetwork tried=253 found=0",
                "state=started by=user reach=wholeNetwork",
                "state=finished reach=wholeNetwork tried=253 found=0",
            ])
    }

    /// 整个网段找着的时候快照带进度（已经试了几个 / 一共几个，16 个一批）；用户点「停止扫描」、退到后台、
    /// 点了停止投屏、重新开始找：当场停——快照里那一项清掉（按钮回到「扫描整个网段」）、卡着的连接取消、后面的批
    /// 不起，记一笔试到第几个、为什么停的。再点又是一遍整个网段。
    func testTheWholeNetworkScanReportsProgressAndStopsAtOnce() async throws {
        let stops: [(String, @Sendable (CastController) async -> Void)] = [
            ("user", { await $0.stopScanningForReceivers() }),
            ("background", { await $0.applicationDidEnterBackground() }),
            ("stop", { await $0.stopCasting() }),
            ("search", { await $0.startDiscovery() }),
        ]
        for (why, stop) in stops {
            let rig = Rig()
            rig.fabric.stallEverything()
            await rig.controller.startDiscovery()
            let (fabric, clock) = (rig.fabric, rig.clock)

            let mark = clock.scheduledCount
            await rig.controller.scanForReceivers()
            try await waitUntil("\(why)：头一批起了，进度 0 / 253") {
                await rig.scan() == .scanning(.wholeNetwork, tried: 0, total: 253) && fabric.stalledNow == 16
            }
            let passed = await clock.advance(past: .seconds(1), armedSince: mark)
            XCTAssertTrue(passed.armed, "\(why)：头一批至多等 1 秒")
            try await waitUntil("\(why)：进度 16 / 253，第二批起了") {
                await rig.scan() == .scanning(.wholeNetwork, tried: 16, total: 253)
                    && fabric.attempts.count == 32
            }
            await rig.controller.scanForReceivers()
            XCTAssertEqual(rig.scans.last, "state=not_taken reason=scanning", "\(why)：正找着再点不另起")

            await stop(rig.controller)
            var scan = await rig.scan()
            XCTAssertNil(scan, "\(why)：当场停")
            XCTAssertEqual(
                rig.scans.last, "state=stopped why=\(why) reach=wholeNetwork tried=16 of=253 found=0", why)
            try await waitUntil("\(why)：卡着的连接都取消了，时钟上不留定时器") {
                fabric.stalledNow == 0 && clock.pendingCount == 0
            }
            clock.advance(by: .seconds(30))
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(fabric.attempts.count, 32, "\(why)：后面的批没起")
            scan = await rig.scan()
            XCTAssertNil(scan, "\(why)：迟到的进度、结果不再改快照")
            XCTAssertEqual(rig.rounds, 0, "\(why)：没找完的那一遍不记成一遍")

            if why == "user" {
                let before = rig.scans.count
                await rig.controller.scanForReceivers()
                XCTAssertEqual(
                    rig.scans[before], "state=started by=user reach=wholeNetwork", "停过：再点又是一遍整个网段")
            }
        }
    }

    /// 整个网段找到一半就连上了一台：它当场进清单，不等找完（快照这时还说正在找）。点它开投：那一遍停下，
    /// 记 `why=cast`。（那时连得上几个是另一条路报来的，和它进清单谁先到没有准，这里不看那个数；看数的在
    /// `testLateWordFromAStoppedScanDoesNotTouchTheOneStartedAfterIt`。）
    func testACarFoundByTheWholeNetworkScanIsListedBeforeTheScanEnds() async throws {
        let rig = Rig()
        rig.startCar(at: "192.168.43.5")
        rig.fabric.stallEverything(except: ["192.168.43.5:10930"])
        await rig.controller.startDiscovery()

        await rig.controller.scanForReceivers()
        try await waitUntil("车机进了清单；这一批还没完，还在找") {
            let now = await rig.controller.snapshot
            return now.receivers.rows.count == 1
                && now.receiverScan == .scanning(.wholeNetwork, tried: 0, total: 253)
        }
        let row = try unwrap(await rig.controller.snapshot.receivers.rows.first)
        XCTAssertEqual(row.peer.id, "192.168.43.5:10930")

        await rig.controller.cast(to: row)
        try await waitUntil("投上了") { isStreaming(await rig.controller.snapshot) }
        let stopped = try unwrap(rig.scans.last)
        XCTAssertTrue(
            stopped.hasPrefix("state=stopped why=cast reach=wholeNetwork tried=0 of=253 found="), stopped)
        let fabric = rig.fabric
        try await waitUntil("卡着的连接都取消了") { fabric.stalledNow == 0 }
        await rig.controller.stopCasting()
    }

    /// 停掉的那一遍迟到的进度、答复，不改之后新起的那一遍；同一遍里往回走的进度也不理。（接收端是一个答得慢的
    /// 替身：每一遍的进度和答复由用例放行。）
    func testLateWordFromAStoppedScanDoesNotTouchTheOneStartedAfterIt() async throws {
        let rig = Rig()
        let slow = rig.slow
        await rig.controller.selectReceiverProtocol(SlowScanningSink.sinkID)
        await rig.controller.startDiscovery()
        await rig.controller.scanForReceivers()
        try await waitUntil("头一遍叫到了") { slow.asked == [.wholeNetwork] }
        slow.report(0, tried: 16, total: 253, found: 1)
        try await waitUntil("进度 16 / 253") {
            await rig.scan() == .scanning(.wholeNetwork, tried: 16, total: 253)
        }
        slow.report(0, tried: 0, total: 253)
        try await Task.sleep(nanoseconds: 30_000_000)
        var scan = await rig.scan()
        XCTAssertEqual(scan, .scanning(.wholeNetwork, tried: 16, total: 253), "往回走的进度不理")

        await rig.controller.stopScanningForReceivers()
        XCTAssertEqual(
            rig.scans.last, "state=stopped why=user reach=wholeNetwork tried=16 of=253 found=1",
            "停的那一下记的是报来的最后一个数")
        await rig.controller.scanForReceivers()
        try await waitUntil("停了之后新起的一遍叫到了") { slow.asked == [.wholeNetwork, .wholeNetwork] }
        let before = rig.scans
        XCTAssertEqual(before.last, "state=started by=user reach=wholeNetwork")
        // 停掉的那一遍的话这才到。
        slow.report(0, tried: 32, total: 253, found: 1)
        slow.answer(0, ReceiverScanOutcome(tried: 253, found: 1))
        try await Task.sleep(nanoseconds: 50_000_000)
        scan = await rig.scan()
        XCTAssertEqual(scan, .scanning(.wholeNetwork, tried: 0, total: 0), "新起的那一遍照旧在找")
        XCTAssertEqual(rig.scans, before, "迟到的话不另记")

        slow.answer(1, ReceiverScanOutcome(tried: 253, found: 0))
        try await waitUntil("新起的那一遍自己答了才算完") {
            await rig.scan() == .finished(.wholeNetwork, tried: 253, found: 0)
        }
    }

    // MARK: 扫描到的车机认不出是哪一台

    /// 扫描找到的车机没有身份、认不出是哪一台：同一种协议里别的没有身份的车机（手填地址的、广播里不带
    /// 标识的）配的屏幕 DPI 不拿给它用；投它、在它身上改，也不往那一份共用的里写——界面上对它说的
    /// 就是「按车机保存的设置对其不生效」。手填地址的那一台照旧用共用的那一份。
    ///
    /// 这一台握手里也不报自己的编号：从头到尾认不出。报了编号的见下一条。
    func testACarFoundByScanningTakesNothingKeptForOtherCarsAndKeepsNothingItself() async throws {
        let rig = Rig()
        rig.startCar(reportsItsNumber: false)
        let controller = rig.controller
        await controller.startDiscovery()
        await controller.scanForReceivers()
        try await waitUntil("车机进了清单") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        XCTAssertEqual(row.peer.origin, .probed)
        // 手填地址的那一种：没有身份，同一种协议共用一份。它配了屏幕 DPI 160。
        let typed = DiscoveredPeer(
            id: "192.168.43.9:10930", name: "192.168.43.9:10930", sinkID: row.peer.sinkID)
        let shared = ReceiverInterfaceSize.key(for: typed)
        let own = ReceiverInterfaceSize.key(for: row.peer)
        XCTAssertNotEqual(own, shared)
        await controller.setInterfaceSize(.dotsPerInch(160), for: typed)
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.interfaceSizes, [shared: ReceiverInterfaceSize(choice: .dotsPerInch(160))])
        let kept = snapshot

        await controller.cast(to: row)
        try await waitUntil("投上了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.requests.keys, [own], "造内容源时带的是它自己的那一把键：照它查不到别的车机存的热点")
        await controller.stopCasting()
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.interfaceSizes, kept.interfaceSizes, "出画面时的像素没记进共用的那一份")

        await controller.setInterfaceSize(.dotsPerInch(202), for: row.peer)
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.interfaceSizes, kept.interfaceSizes, "在它身上改屏幕 DPI：不记")
        let said = rig.notes.notes(about: "receiver.not_kept").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(said, ["what=dpi why=scanned"], "不记的那一下留一笔")
        let after = await controller.snapshot
        XCTAssertNil(after.lastReceiver, "认不出是哪一台：不留上次连接")
    }

    /// 扫描找到的车机在握手里报了自己的编号：投上之后照编号认成那台真车——出画面时的像素记在它自己名下、
    /// 留上次连接；同一种协议里没有身份的那一份共用的还是不碰。造内容源是在握手之前，那时还认不出：带的是
    /// 扫描到的那一把键，查不到别的车机存的东西。
    func testAScannedCarThatSaysWhoItIsAtTheHandshakeIsKeptAsThatCar() async throws {
        let rig = Rig()
        rig.startCar()
        let controller = rig.controller
        await controller.startDiscovery()
        await controller.scanForReceivers()
        try await waitUntil("车机进了清单") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        XCTAssertEqual(row.peer.origin, .probed)
        let typed = DiscoveredPeer(
            id: "192.168.43.9:10930", name: "192.168.43.9:10930", sinkID: row.peer.sinkID)
        let shared = ReceiverInterfaceSize.key(for: typed)
        let scanned = ReceiverInterfaceSize.key(for: row.peer)
        let real = ReceiverInterfaceSize.key(sinkID: row.peer.sinkID.raw, identity: Self.carIdentity)
        await controller.setInterfaceSize(.dotsPerInch(160), for: typed)

        await controller.cast(to: row)
        try await waitUntil("投上了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.requests.keys, [scanned], "造内容源时还认不出：带的是扫描到的那一把键")
        let casting = await controller.snapshot
        XCTAssertEqual(casting.session?.peer.id, row.peer.id, "地址不变")
        XCTAssertEqual(casting.session?.peer.identity, Self.carIdentity, "握手里报了编号：认成那台真车")
        XCTAssertEqual(casting.lastReceiver?.identity, Self.carIdentity, "出了画面：留上次连接")
        await controller.stopCasting()

        let snapshot = await controller.snapshot
        XCTAssertEqual(
            snapshot.interfaceSizes[shared], ReceiverInterfaceSize(choice: .dotsPerInch(160)),
            "没有身份的那一份共用的没被碰")
        XCTAssertNotNil(snapshot.interfaceSizes[real]?.pixelWidth, "出画面时的像素记在它自己名下")
        XCTAssertNil(snapshot.interfaceSizes[real]?.choice)
        XCTAssertEqual(Set(snapshot.interfaceSizes.keys), [shared, real])
    }

    /// 上次用的那一台不在列表里、名下没存着热点，用户点它的「开始投屏」：经蓝牙向车机要热点。这时正扫描着的
    /// 那一遍当场停——向车机要热点的这几秒不该还在逐个地址探。
    func testAskingTheCarForItsHotspotStopsTheScan() async throws {
        let store = InMemoryKeyValueStore()
        XCTAssertTrue(
            ReceiverMemory(store: store).remember(
                DiscoveredPeer(
                    id: Self.carEndpoint, name: "车机", sinkID: SlowScanningSink.sinkID, identity: "HU-0001")))
        let asked = Count()
        let rig = Rig(store: store) { environment in
            environment.allowsBluetoothCast = true
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in false }, askCar: { asked.add() })
        }
        await rig.controller.selectReceiverProtocol(SlowScanningSink.sinkID)
        await rig.controller.startDiscovery()
        await rig.controller.scanForReceivers()
        try await waitUntil("那一遍叫到了") { rig.slow.asked == [.wholeNetwork] }

        await rig.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("向车机要了") { asked.value == 1 }
        XCTAssertEqual(rig.notes.notes(about: "cast.join").last?["state"], "ask_car")
        XCTAssertEqual(rig.scans.last, "state=stopped why=cast reach=wholeNetwork tried=0 of=0 found=0")
        let scan = await rig.scan()
        XCTAssertNil(scan, "那一遍停了")
    }

    /// 没找到之后手机换了网络：那个「没找到」是原来那个网络里的，不算数了——快照里清掉（页脚那一句不留），再点是
    /// 在新网络里的一遍。地址表变了、没人来说的，点的那一下自己看出来。
    func testAfterTheNetworkChangesTheLastResultIsDroppedAndTheNextTapScansTheNewNetwork() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        try await rig.scanFindsNothing()
        XCTAssertTrue(rig.fabric.attempts.allSatisfy { $0.hasPrefix("192.168.43.") })

        rig.addresses.set([LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)])
        await rig.controller.refreshLocalAddresses()
        var scan = await rig.scan()
        XCTAssertNil(scan, "换了网络：上一遍的结果不留")
        try await rig.scanFindsNothing()
        XCTAssertEqual(rig.fabric.attempts.count, 506)
        XCTAssertTrue(
            rig.fabric.attempts.dropFirst(253).allSatisfy { $0.hasPrefix("192.168.1.") }, "在新网络里找")

        rig.addresses.set([LocalAddress(interfaceName: "en0", address: "192.168.7.23", prefixLength: 24)])
        scan = await rig.scan()
        XCTAssertEqual(
            scan, .finished(.wholeNetwork, tried: 253, found: 0), "前提：没人来说网络换了，上一遍的结果还在")
        try await rig.scanFindsNothing()
        XCTAssertEqual(rig.fabric.attempts.count, 759)
        XCTAssertTrue(
            rig.fabric.attempts.dropFirst(506).allSatisfy { $0.hasPrefix("192.168.7.") },
            "没人来说网络换了：点的那一下自己看出来，在当时的网络里找")
    }

    // MARK: 停得下来

    /// 找到一半（一个地址既不通也不拒绝）：快照说正在找；这时再点不另起。点「停止扫描」/ 退到后台 / 点了停止
    /// 投屏 / 重新开始找，当场停——快照里那一项清掉、卡着的连接取消、记一笔为什么停的，迟到的结果不再改快照。
    func testAScanInFlightStopsAtOnce() async throws {
        let stops: [(String, @Sendable (CastController) async -> Void)] = [
            ("user", { await $0.stopScanningForReceivers() }),
            ("background", { await $0.applicationDidEnterBackground() }),
            ("stop", { await $0.stopCasting() }),
            ("search", { await $0.startDiscovery() }),
        ]
        for (why, stop) in stops {
            let rig = Rig()
            rig.fabric.stall(Self.carEndpoint)
            await rig.controller.startDiscovery()
            await rig.controller.scanForReceivers()
            let fabric = rig.fabric
            try await waitUntil("\(why)：正卡在那个地址上，进度 0 / 253") {
                await rig.scan() == .scanning(.wholeNetwork, tried: 0, total: 253) && fabric.stalledNow == 1
            }
            await rig.controller.scanForReceivers()
            XCTAssertEqual(
                rig.scans, ["state=started by=user reach=wholeNetwork", "state=not_taken reason=scanning"],
                why)

            await stop(rig.controller)
            var snapshot = await rig.controller.snapshot
            XCTAssertNil(snapshot.receiverScan, "\(why)：当场停")
            XCTAssertEqual(
                rig.scans.last, "state=stopped why=\(why) reach=wholeNetwork tried=0 of=253 found=0", why)
            try await waitUntil("\(why)：卡着的那次连接被取消了") { fabric.stalledNow == 0 }
            try await Task.sleep(nanoseconds: 30_000_000)
            snapshot = await rig.controller.snapshot
            XCTAssertNil(snapshot.receiverScan, "\(why)：迟到的结果不再改快照")
            XCTAssertEqual(rig.scans.count, 3, "\(why)：停掉的那一遍不另记「找完了」")
            XCTAssertEqual(rig.clock.pendingDelays, [], "\(why)：时钟上不留定时器")
        }
    }

    /// 正找着的时候开投了（这里是按地址投另一台）：那一遍当场停，记 `why=cast`——这个宿连着的时候不去碰别的
    /// 地址。
    func testACastStartingStopsTheScan() async throws {
        let rig = Rig()
        rig.startCar(at: "192.168.43.77")
        rig.fabric.stall(Self.carEndpoint)
        await rig.controller.startDiscovery()
        await rig.controller.scanForReceivers()
        let fabric = rig.fabric
        try await waitUntil("正卡在那个地址上，进度 0 / 253") {
            await rig.scan() == .scanning(.wholeNetwork, tried: 0, total: 253) && fabric.stalledNow == 1
        }

        let elsewhere = DiscoveredPeer(
            id: "192.168.43.77:10930", name: "手填的", sinkID: SinkID("easyconn.reverse"))
        await rig.controller.cast(to: ReceiverRow(peer: elsewhere, isLastUsed: false))
        try await waitUntil("投上了") { isStreaming(await rig.controller.snapshot) }
        XCTAssertEqual(
            rig.scans,
            [
                "state=started by=user reach=wholeNetwork",
                "state=stopped why=cast reach=wholeNetwork tried=0 of=253 found=0",
            ])
        try await waitUntil("卡着的那次连接被取消了") { fabric.stalledNow == 0 }

        // 投着的时候点不动。
        await rig.controller.scanForReceivers()
        XCTAssertEqual(rig.scans.last, "state=not_taken reason=casting")
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.receiverScan)
        await rig.controller.stopCasting()
    }

    /// App 在后台时不找（没有用户在点；也不在后台去探别人的网络）。
    func testNothingIsScannedInTheBackground() async throws {
        let rig = Rig()
        rig.startCar()
        await rig.controller.startDiscovery()
        await rig.controller.applicationDidEnterBackground()
        await rig.controller.scanForReceivers()
        XCTAssertEqual(rig.scans, ["state=not_taken reason=background"])
        XCTAssertEqual(rig.fabric.attempts, [])
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.receiverScan)
    }

    // MARK: 界面和组合根（只在 Mac 上编，这里拿源码文字钉着）

    /// 首页那一组照展示层给的画（转圈的那一行、按钮、页脚），按钮叫的是视图模型的两个入口；视图模型的入口叫的
    /// 是控制器的 `scanForReceivers()` / `stopScanningForReceivers()`。**全 App 只有这一处叫它**——没有哪一处
    /// 自己去找（自动连、回前台、启动参数都不找；找多大的范围也不由界面说）。组合根里原来那个开关和调试参数
    /// 都没了。
    func testTheAppOnlyScansWhenTheButtonIsTapped() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func text(_ file: String) throws -> String {
            try String(contentsOf: repository.appendingPathComponent(file), encoding: .utf8)
        }
        let home = try text("Sources/AppUI/Views/HomeView.swift")
        for wired in [
            "if let scan = cars.scan {",
            "if let progress = scan.progress {\n                    HStack(spacing: 12) {\n"
                + "                        ProgressView()\n"
                + "                        Text(progress).foregroundStyle(.secondary)",
            "if let title = scan.button, let tap = scan.tap {\n                    Button {\n"
                + "                        switch tap {\n"
                + "                        case .scan: model.scanForCars()\n"
                + "                        case .stop: model.stopScanningForCars()\n",
            "case .scan: Label(title, systemImage: \"magnifyingglass\")",
            "case .stop: Text(title).frame(maxWidth: .infinity)",
            "if let footer = scan.footer {\n                    Text(footer)",
        ] {
            XCTAssertTrue(home.contains(wired), "HomeView.swift 里没有 \(wired)")
        }
        let model = try text("Sources/AppUI/CastViewModel.swift")
        for wired in [
            "public func scanForCars() {\n        let controller = self.controller\n"
                + "        actions.send { await controller.scanForReceivers() }",
            "public func stopScanningForCars() {\n        let controller = self.controller\n"
                + "        actions.send { await controller.stopScanningForReceivers() }",
        ] {
            XCTAssertTrue(model.contains(wired), "CastViewModel.swift 里没有 \(wired)")
        }

        // 叫的地方各只有一处：界面的按钮 → 视图模型 → 控制器。
        func count(_ needle: String, in files: [String]) throws -> Int {
            try files.reduce(0) { $0 + (try text($1)).components(separatedBy: needle).count - 1 }
        }
        let appUI = [
            "Sources/AppUI/Views/HomeView.swift", "Sources/AppUI/CastViewModel.swift",
            "Sources/AppUI/Views/CastDetailView.swift", "Sources/AppUI/Views/CastLinkRootView.swift",
            "App/CastLinkApp/CastLinkApp.swift", "App/CastLinkApp/LiveEnvironment.swift",
        ]
        XCTAssertEqual(try count("scanForReceivers()", in: appUI), 1)
        XCTAssertEqual(try count("scanForCars()", in: appUI), 2, "定义一处、首页的按钮一处")
        XCTAssertEqual(try count("stopScanningForReceivers()", in: appUI), 1)
        XCTAssertEqual(try count("stopScanningForCars()", in: appUI), 2, "定义一处、首页的按钮一处")
        XCTAssertEqual(try count("wholeNetwork", in: appUI), 0, "找多大的范围界面不说：控制器那一头点一下就是整个网段")

        let environment = try text("App/CastLinkApp/LiveEnvironment.swift")
        for gone in ["probesWhenNoCarIsAnnounced", "CastLinkProbeCars", "probeCars", "probesCars"] {
            XCTAssertFalse(environment.contains(gone), "LiveEnvironment.swift 里还有 \(gone)")
        }
    }

    /// 已经浏览到车机了再点（界面这时不给按钮；万一点到）：接收端种类那一头不去找，快照里不留「找完了」。
    func testAScanWhenACarIsAlreadyListedDoesNotProbe() async throws {
        let rig = Rig()
        rig.startCar()
        rig.directory.publish(
            ServiceInstance(
                id: carServiceID, addresses: [Self.car], port: 49850,
                txt: ["ec_name": "车机甲", "port": "10930", "huid": "HU-0001"]))
        await rig.controller.startDiscovery()
        try await waitUntil("车机在清单里") { await rig.controller.snapshot.receivers.rows.count == 1 }

        await rig.controller.scanForReceivers()
        try await waitUntil("答了") { rig.scans.count == 2 }
        XCTAssertEqual(
            rig.scans,
            [
                "state=started by=user reach=wholeNetwork",
                "state=not_scanned reach=wholeNetwork why=alreadyFound tried=0 found=0",
            ])
        XCTAssertEqual(rig.fabric.attempts, [], "没去连")
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.receiverScan)
    }
}
