import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

// MARK: 测试替身

/// 手机此刻连着哪个 Wi‑Fi，以及每个 Wi‑Fi 真正的密码。车载界面的替身照它判这一次来不来连。
private final class Phone: @unchecked Sendable {
    private let lock = NSLock()
    private var network: String?
    private let passwords = ["home": "home-pass-1", "Car-AP": "car-pass-12"]
    private var holding = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    func join(_ name: String?) { lock.withLock { network = name } }

    /// 之后没成的那几种不当场见分晓：车载界面的替身停在「还没出画面」上，等 `releaseVerdicts()` 才结束
    /// （真机上手机要折腾十几秒才说得出为什么没连上）。
    func holdVerdicts() { lock.withLock { holding = true } }

    func releaseVerdicts() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            defer { parked = [] }
            return parked
        }
        waiting.forEach { $0.resume() }
    }

    /// 有几个内容源正停在「还没见分晓」上。
    var verdictsHeld: Int { lock.withLock { parked.count } }

    /// 带着这一组 Wi‑Fi 请手机**去连**那个网络（蓝牙一键开投的那一种），会怎样收场；nil 是连上了、出画面。
    /// 密码对就连得上（手机从此在那个网络上），不对就连不上。
    func verdictAfterBeingAskedToJoin(_ wifi: CarWiFiCredentials?) -> ContentSourceEnding? {
        guard let wifi else { return .phoneDidNotConnect }
        guard wifi.password == passwords[wifi.networkName] else { return .wifiCredentialsFailed }
        join(wifi.networkName)
        return nil
    }

    /// 手机现在连着哪个网络。
    var joined: String? { lock.withLock { network } }

    private var nextStartFailsSaying: ContentSourceEnding?

    /// 下一个被请去带手机连 Wi‑Fi 的内容源起不来、说是这个原因；再下一个照常。真的车载界面有自己的早判时限：
    /// 车机的热点起得慢，它先判了「名称对不上」，手机随后才连上。
    func failTheNextStart(saying ending: ContentSourceEnding) {
        lock.withLock { nextStartFailsSaying = ending }
    }

    func takeTheStartFailure() -> ContentSourceEnding? {
        lock.withLock {
            defer { nextStartFailsSaying = nil }
            return nextStartFailsSaying
        }
    }

    private var holdingStops = false
    private var parkedStops: [CheckedContinuation<Void, Never>] = []

    /// 之后内容源收尾收得慢：`stop()` 停着，等 `releaseStops()`（真的车载界面收尾要挂断手机、关几个口）。
    func holdStops() { lock.withLock { holdingStops = true } }

    func releaseStops() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holdingStops = false
            defer { parkedStops = [] }
            return parkedStops
        }
        waiting.forEach { $0.resume() }
    }

    /// 有几个内容源正停在收尾上。
    var stopsHeld: Int { lock.withLock { parkedStops.count } }

    func untilStopsAreReleased() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proceed = lock.withLock { () -> Bool in
                guard holdingStops else { return true }
                parkedStops.append(continuation)
                return false
            }
            if proceed { continuation.resume() }
        }
    }

    func untilVerdictsAreReleased() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proceed = lock.withLock { () -> Bool in
                guard holding else { return true }
                parked.append(continuation)
                return false
            }
            if proceed { continuation.resume() }
        }
    }

    /// 带着这一组 Wi‑Fi 请手机来连，会怎样收场；nil 是连上了、出画面。和真机上看到的三种一样：没带——手机
    /// 不来连；名称不是手机现在连着的那个——手机被带离现在的网络；密码不对——连不上。
    func verdict(with wifi: CarWiFiCredentials?) -> ContentSourceEnding? {
        let current = lock.withLock { network }
        guard let wifi else { return .phoneDidNotConnect }
        guard wifi.networkName == current else { return .wifiNameMismatch }
        guard wifi.password == passwords[wifi.networkName] else { return .wifiCredentialsFailed }
        return nil
    }
}

/// 车载界面内容源的替身：造的时候拿到这一次要带的 Wi‑Fi，起来的那一刻照手机的情形要么出一幅画面、一直开着
/// （被要关键帧就再出一幅），要么一幅没出就结束，并说得出为什么。和真的一样声明「启动之后画面才来」：出了
/// 画面才算正在投、才记成「上次用的」；投给记着画面格式的接收端时不等它连上就先起。
private final class ScriptedCarInterface: ProjectionSource, @unchecked Sendable {
    static let sourceID = SourceID("scenario.car-interface")
    let id = ScriptedCarInterface.sourceID
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false,
        firstPictureComesLater: true)
    let wifi: CarWiFiCredentials?
    /// 这一次要先请手机去连那个 Wi‑Fi（`SourceRequest.joinsWiFiFirst`）。
    let joinsWiFiFirst: Bool
    private let phone: Phone
    private let lock = NSLock()
    private var continuation: AsyncStream<MediaFrame>.Continuation?
    private var ending: ContentSourceEnding?
    private var stops = 0

    init(wifi: CarWiFiCredentials?, phone: Phone, joinsWiFiFirst: Bool = false) {
        self.wifi = wifi
        self.phone = phone
        self.joinsWiFiFirst = joinsWiFiFirst
    }

    var isStopped: Bool { lock.withLock { stops > 0 } }
    /// `start` 被叫过几回（起来了的、没起来的都算）。
    var startsTried: Int { lock.withLock { starts } }
    private var starts = 0

    /// 没起来（用例让它这样的那一回）。
    struct DidNotStart: Error {}

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        if joinsWiFiFirst, let saying = phone.takeTheStartFailure() {
            lock.withLock {
                ending = saying
                starts += 1
            }
            throw DidNotStart()
        }
        lock.withLock { starts += 1 }
        let verdict = joinsWiFiFirst ? phone.verdictAfterBeingAskedToJoin(wifi) : phone.verdict(with: wifi)
        lock.withLock { ending = verdict }
        let phone = self.phone
        return AsyncStream { made in
            lock.withLock { continuation = made }
            guard verdict == nil else {
                // 没成：平常当场结束；用例让手机「折腾一阵」的时候等它放行。
                Task {
                    await phone.untilVerdictsAreReleased()
                    made.finish()
                }
                return
            }
            made.yield(.video(Self.keyframe))
        }
    }

    private static var keyframe: VideoFrame {
        VideoFrame(
            codec: .h264, annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: 0), ptsNanos: 0,
            keyframe: true)
    }

    func endingBeforeFirstPicture() async -> ContentSourceEnding? { lock.withLock { ending } }

    func inject(_ event: InputEvent) async {
        guard case .keyframeRequest = event else { return }
        // 手机没连上来的那几种（`ending` 不是 nil）要不来画面：没有手机可要。
        let open = lock.withLock { ending == nil ? continuation : nil }
        _ = open?.yield(.video(Self.keyframe))
    }

    func stop() async {
        await phone.untilStopsAreReleased()
        let open = lock.withLock { () -> AsyncStream<MediaFrame>.Continuation? in
            stops += 1
            return continuation
        }
        open?.finish()
    }

    private var activityListener: (@Sendable (SourceActivity) -> Void)?

    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        lock.withLock { activityListener = onChange }
    }

    /// 手机的控制口连进来了（真的车载界面在那一下报 `SourceActivity.phoneHasConnected`）。用例叫：平常那几条
    /// 不叫它——它们摆的是「内容源没说，靠网卡换了地址看出来」。
    func thePhoneConnects() { says(SourceActivity(phoneHasConnected: true)) }

    /// 内容源报一声别的。
    func says(_ activity: SourceActivity) { lock.withLock { activityListener }?(activity) }
}

/// 两台接收端：家里的测试台和车上的车机。谁在发现里、谁连得上，由用例拨。
private final class TwoReceiverSink: ProjectionSink, @unchecked Sendable {
    static let sinkID = SinkID("scenario")
    static let bench = DiscoveredPeer(
        id: "192.0.2.10:10930", name: "测试台", sinkID: sinkID, identity: "HU-BENCH")
    static let car = DiscoveredPeer(id: "192.168.43.1:10930", name: "车机", sinkID: sinkID, identity: "HU-CAR")

    let id = TwoReceiverSink.sinkID
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 60, wantsAudio: false, sendsInput: false)

    private let lock = NSLock()
    private var listeners: [AsyncThrowingStream<PeerEvent, any Error>.Continuation] = []
    private var online: [DiscoveredPeer] = []
    private var connected: [String] = []
    private var refusing = false
    private var asksToStop = false
    private var identityAtHandshake: String?
    private var microphoneAtHandshake: Bool?

    /// 之后连上的每一条会话，接收端都在握手里报这个身份（没人宣告、试连到的那一台靠它认是哪一台），连同它
    /// 有没有麦克风。
    func reportsAtHandshake(identity: String?, hasMicrophone: Bool? = nil) {
        lock.withLock {
            identityAtHandshake = identity
            microphoneAtHandshake = hasMicrophone
        }
    }

    /// 依次连成的是哪几台（接收端的身份）。
    var connects: [String] { lock.withLock { connected } }

    /// 这台接收端上线了：出现在发现里，也连得上。
    func appear(_ peer: DiscoveredPeer) {
        let all = lock.withLock { () -> [AsyncThrowingStream<PeerEvent, any Error>.Continuation] in
            online.append(peer)
            return listeners
        }
        for listener in all { listener.yield(.appeared(peer)) }
    }

    /// 这台接收端下线了：从发现里消失，也连不上了。
    func disappear(_ peer: DiscoveredPeer) {
        let all = lock.withLock { () -> [AsyncThrowingStream<PeerEvent, any Error>.Continuation] in
            online.removeAll { $0.id == peer.id }
            return listeners
        }
        for listener in all { listener.yield(.disappeared(id: peer.id)) }
    }

    /// 这台接收端够不着了，可发现那一头没说它下线（手机换了网络，旧网络里的那一行还留在表里）。重新开始找
    /// 的时候它不会再被报上来。
    func vanishSilently(_ peer: DiscoveredPeer) {
        lock.withLock { online.removeAll { $0.id == peer.id } }
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        AsyncThrowingStream { continuation in
            let now = lock.withLock { () -> [DiscoveredPeer] in
                listeners.append(continuation)
                return online
            }
            for peer in now { continuation.yield(.appeared(peer)) }
        }
    }

    /// 从此露着面的也连不上（连的那一下当场被拒）：列表里照样有它。
    func refuseConnects() { lock.withLock { refusing = true } }

    /// 又连得上了。
    func acceptConnects() { lock.withLock { refusing = false } }

    /// 下一次去连它的那一下，它说「请停下」（握手途中接收端要求停：不是失败）。
    func askToStopOnTheNextConnect() { lock.withLock { asksToStop = true } }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let stops = lock.withLock { () -> Bool in
            defer { asksToStop = false }
            return asksToStop
        }
        if stops { throw ReceiverAskedToStop() }
        let reachable = lock.withLock { () -> Bool in
            guard !refusing, online.contains(where: { $0.id == peer.id }) else { return false }
            connected.append(peer.identity ?? peer.id)
            return true
        }
        guard reachable else { throw TransportError.refused }
        return lock.withLock {
            Session(receiverIdentity: identityAtHandshake, receiverHasMicrophone: microphoneAtHandshake)
        }
    }

    private struct Session: SinkSession {
        let negotiated = NegotiatedFormat(
            width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: false)
        let inputEvents = AsyncStream<InputEvent> { _ in }
        var receiverIdentity: String?
        var receiverHasMicrophone: Bool?
        func send(_ frame: MediaFrame) async throws {}
        func teardown() async {}
    }

    // 应要求「找一遍」的那一手（`ReceiverScanning`）：用例说这一遍试连得上谁、还是一直没有结果。
    private var scanned: [ReceiverScanReach] = []
    private var scansCancelled = 0
    private var probeReaches: DiscoveredPeer?
    private var probeHangs = false
    private var probeAnswers: ReceiverScanOutcome?

    /// 到现在为止被叫去找过的每一遍各是多大的范围。
    var scans: [ReceiverScanReach] { lock.withLock { scanned } }
    /// 其中被取消的有几遍。
    var cancelledScans: Int { lock.withLock { scansCancelled } }
    /// 浏览不报它，可它等邀请的那个口连得上：有人来试连就找得到它（来源 `.probed`，没有身份）。
    func reachableByProbingOnly(_ peer: DiscoveredPeer) { lock.withLock { probeReaches = peer } }
    /// 试连一直没有结果，直到来叫的任务被取消。
    func probesHang() { lock.withLock { probeHangs = true } }
    /// 没去试：照这个答。
    func probesAnswer(_ outcome: ReceiverScanOutcome) { lock.withLock { probeAnswers = outcome } }
}

extension TwoReceiverSink: ReceiverScanning {
    func scanForReceivers(
        _ reach: ReceiverScanReach, progress: @escaping @Sendable (ReceiverScanProgress) -> Void
    ) async -> ReceiverScanOutcome {
        let (reaches, hangs, answers) = lock.withLock {
            () -> (DiscoveredPeer?, Bool, ReceiverScanOutcome?) in
            scanned.append(reach)
            return (probeReaches, probeHangs, probeAnswers)
        }
        if let answers { return answers }
        if hangs {
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            lock.withLock { scansCancelled += 1 }
            return ReceiverScanOutcome(notScanned: .cancelled)
        }
        guard let reaches else { return ReceiverScanOutcome(tried: 1, found: 0) }
        appear(reaches)
        return ReceiverScanOutcome(tried: 1, found: 1)
    }
}

/// 另一种投屏协议：什么都找不到、谁也连不上。只为让用例能「换投屏协议」。
private final class IdleSink: ProjectionSink, @unchecked Sendable {
    static let sinkID = SinkID("scenario.idle")
    let id = IdleSink.sinkID
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 60, wantsAudio: false, sendsInput: false)

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        AsyncThrowingStream { _ in }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        throw TransportError.refused
    }
}

/// 记下保活被叫了哪几样。
private final class KeepAliveLog: CastKeepAlive, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    var calls: [String] { lock.withLock { entries } }
    func castWillStart() async { lock.withLock { entries.append("willStart") } }
    func castDidEnd() async { lock.withLock { entries.append("didEnd") } }
    func appDidEnterBackgroundWhileCasting() async -> Bool { true }
    func appWillEnterForegroundWhileCasting() async {}
}

/// 每造一个内容源记一笔：是为哪一台造的、带的是哪一组 Wi‑Fi。
private final class Made: @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [(receiver: String, source: ScriptedCarInterface)] = []

    func add(_ receiver: String, _ source: ScriptedCarInterface) {
        lock.withLock { sources.append((receiver, source)) }
    }
    var count: Int { lock.withLock { sources.count } }
    var last: (receiver: String, source: ScriptedCarInterface)? { lock.withLock { sources.last } }
}

/// 包着虚拟时钟：读数照旧；`holdsBack` 给的那一种时长的定时器挂上了不响，回调留在这里由用例自己叫
/// （`fire`）。拿它摆两种先后：App 被系统挂起过，回来的那一下定时器还没轮到、别的事先到了；定时器已经响了、
/// 那一下还在路上的时候被撤掉（撤不回来，迟到的那一下照样会到）。
private final class ClockWithALateTimer: TimeSource, @unchecked Sendable {
    let inner: VirtualClock
    let holdsBack: TimeSpan?
    private let lock = NSLock()
    private var held: [@Sendable () -> Void] = []

    init(inner: VirtualClock, holdsBack: TimeSpan?) {
        self.inner = inner
        self.holdsBack = holdsBack
    }

    private struct Never: CancelToken {
        func cancel() {}
    }

    func now() -> Instant { inner.now() }

    func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
        guard after == holdsBack else { return inner.schedule(after: after, work) }
        lock.withLock { held.append(work) }
        return Never()
    }

    /// 压着没响的定时器有几个（撤掉的也算：撤不回来）。
    var heldCount: Int { lock.withLock { held.count } }

    /// 第 `index` 个压着的定时器现在响。
    func fire(_ index: Int) { lock.withLock { held[index] }() }
}

/// 内存里的一项钥匙串。
private final class Keychain: @unchecked Sendable {
    private let lock = NSLock()
    private var item: Data?

    var storage: CarWiFiSecretStorage {
        CarWiFiSecretStorage(
            read: { [self] in lock.withLock { item } },
            write: { [self] data in lock.withLock { item = data } },
            delete: { [self] in lock.withLock { item = nil } })
    }
}

/// 这个文件里几条场景共用的世界：一部手机、两台接收端、一份 Wi‑Fi 金库、真的控制器和编排器。
private struct ScenarioRig: Sendable {
    let clock = VirtualClock()
    let link = VirtualConnectivityMonitor(initial: .up)
    let notes = RecordingNotes()
    let phone = Phone()
    let sink = TwoReceiverSink()
    let keepAlive = KeepAliveLog()
    let made = Made()
    let vault: CarWiFiVault
    let controller: CastController
    /// 给了 `lateTimer` 时，压着没响的那几个定时器在它手里。
    let lateTimers: ClockWithALateTimer

    let bench = ReceiverInterfaceSize.key(for: TwoReceiverSink.bench)
    let car = ReceiverInterfaceSize.key(for: TwoReceiverSink.car)

    /// - Parameters:
    ///   - lateTimer: 给了它，这么长的定时器挂上了不响（见 `ClockWithALateTimer`）。
    ///   - localAddresses: 本机地址从哪来（控制器处理每一条发现事件时都会读一次）；不给就是没有这一项。
    ///   - secondProtocol: 另注册一种投屏协议（`IdleSink`），好让用例换过去。
    init(
        lateTimer: TimeSpan? = nil, localAddresses: (any LocalAddressProvider)? = nil,
        secondProtocol: Bool = false
    ) {
        let (notes, phone, made) = (self.notes, self.phone, self.made)
        let clock = ClockWithALateTimer(inner: self.clock, holdsBack: lateTimer)
        lateTimers = clock
        let vault = CarWiFiVault(storage: Keychain().storage, notes: notes)
        self.vault = vault
        // 和 App 的组合根一样：造内容源的那一刻按这一次的接收端读它名下的 Wi‑Fi。
        let option = SourceOption(
            id: ScriptedCarInterface.sourceID,
            makeFor: { request in
                let wifi = CarWiFiForCast.credentials(for: request.receiverKey, in: vault, notes: notes)
                let source = ScriptedCarInterface(wifi: wifi, phone: phone)
                made.add(request.receiverKey, source)
                return source
            })
        controller = CastController(
            CastEnvironment(
                runtime: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: self.clock),
                    connectivity: link, notes: notes),
                sinks: secondProtocol ? [sink, IdleSink()] : [sink], sources: [option],
                store: InMemoryKeyValueStore(), localAddresses: localAddresses, keepAlive: keepAlive))
    }

    func snapshot() async -> CastSnapshot { await controller.snapshot }

    /// 列表里现在是哪几台（身份）。
    func listed() async -> [String] {
        await controller.snapshot.receivers.rows.compactMap(\.peer.identity)
    }

    func row(_ peer: DiscoveredPeer) async throws -> ReceiverRow {
        try unwrap(await controller.snapshot.receivers.rows.first { $0.peer.identity == peer.identity })
    }

    var starts: [DiagnosticNote] { notes.notes(about: "cast.start") }
    var ends: [DiagnosticNote] { notes.notes(about: "cast.end") }
    /// 每次投屏读 Wi‑Fi 记下的那一笔，依次是什么。
    var lookups: [String?] { notes.notes(about: "carplay.wifi_credentials").map { $0["status"] } }

    func waitUntilStreaming() async throws {
        let controller = self.controller
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
    }

    /// 等到这是第 `count` 次结束，没有在投的。
    func waitUntilEnded(_ count: Int) async throws {
        let (controller, notes) = (self.controller, self.notes)
        try await waitUntil("第 \(count) 次投屏结束了") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && notes.notes(about: "cast.end").count == count
        }
    }

    /// 投着的时候人走了，没点停止：手机离开这个 Wi‑Fi，这台接收端也从发现里消失。等满两分钟。
    func walkAwayWithoutStopping(from peer: DiscoveredPeer, endings count: Int) async throws {
        phone.join(nil)
        link.set(.down)
        sink.disappear(peer)
        let controller = self.controller
        try await waitUntil("在等网络回来，这台也不在列表里了") {
            let snapshot = await controller.snapshot
            guard case .waitingForLink? = snapshot.session?.phase else { return false }
            return snapshot.receivers.rows.isEmpty
        }
        clock.advance(by: .milliseconds(119_999))
        await settle()
        let waiting = await controller.snapshot
        XCTAssertNotNil(waiting.session, "差 1 毫秒满两分钟：还在等")
        clock.advance(by: .milliseconds(1))
        try await waitUntilEnded(count)
    }

    /// 让出去好多轮：有不该来的东西的话，这会儿它就来了。
    func settle() async {
        for _ in 0..<300 { await Task.yield() }
    }
}

/// 控制器发出去的每一份快照，照先后。
private final class Recorded: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [CastSnapshot] = []
    private var task: Task<Void, Never>?

    init(_ snapshots: AsyncStream<CastSnapshot>) {
        task = Task { [weak self] in
            for await snapshot in snapshots { self?.lock.withLock { self?.all.append(snapshot) } }
        }
    }

    var snapshots: [CastSnapshot] { lock.withLock { all } }
    func cancel() { task?.cancel() }
}

// MARK: 没成之后隔一会儿自动再试

/// 一次投屏没成之后「隔一会儿自动再试」（`CastController.considerRetrying`）：哪几种原因再试、隔多久、试几次、
/// 等的时候快照里说什么、什么时候到此为止。内容源和接收端是替身，控制器、编排器是真的，钟是虚拟的。
/// 试投到点换到蓝牙的那一种在 `BluetoothOneTapCastScenarioTests`。
final class AutoRetryScenarioTests: XCTestCase {
    private typealias Rig = ScenarioRig
    private static let car = TwoReceiverSink.car

    /// 控制器发出去的快照里最新的那一份。
    private final class Published: @unchecked Sendable {
        private let lock = NSLock()
        private var last: CastSnapshot?
        private var task: Task<Void, Never>?

        init(_ snapshots: AsyncStream<CastSnapshot>) {
            task = Task { [weak self] in
                for await snapshot in snapshots { self?.lock.withLock { self?.last = snapshot } }
            }
        }

        var latest: CastSnapshot? { lock.withLock { last } }
        func cancel() { task?.cancel() }
    }

    private func retries(_ rig: Rig) -> [String] {
        rig.notes.notes(about: "cast.retry").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    private func by(_ rig: Rig) -> [String?] { rig.starts.map { $0["by"] } }

    private func waiting(_ seconds: Int, done: Int) -> AutoRetry {
        AutoRetry(peer: Self.car, step: .waiting(secondsLeft: seconds), retriesDone: done, limit: 3)
    }

    /// 这台车以前投成过（是「上次用的」，名下存着热点），用户停的。之后车机那一头连不上了（连的那一下被拒）；
    /// 用户点它：以「无法访问车机」没成——过一会儿可能就好的那一种。到这里一共开投过两次、收场两次。
    private func tappedAndCouldNotReachTheCar(_ rig: Rig) async throws {
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()
        rig.sink.refuseConnects()
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilEnded(2)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable, "前提：没成的原因是连不上车机")
    }

    /// 哪几种原因过一会儿可能自己就好（再试），别的都不试。动这张表之前先想清楚：热点对不上的那几种每试一次
    /// 手机就被踢下车机的网络一次，绝不能进来。
    func testWhichFailuresMayPassByThemselves() {
        let retried = CastFailure.Reason.allCases.filter(\.mayPassByItself)
        XCTAssertEqual(
            retried,
            [
                .receiverUnreachable, .receiverNotResponding, .receiverDidNotCallBack, .connectionLost,
                .phoneDidNotConnect, .stalledAfterPhoneConnected, .phoneDidNotReturn,
            ])
        for wifi in [
            CastFailure.Reason.wifiNameMismatch, .wifiCredentialsFailed, .wifiRejoinTimedOut,
            .wifiRejoinedWithoutConnection,
        ] {
            XCTAssertFalse(wifi.mayPassByItself, "\(wifi)")
        }
    }

    /// 没成之后「这一台不自动连」按到用户动手的只有这几种：要他先做点什么才好得了的。别的都只按十分钟。动这张
    /// 表之前先想清楚：进来的那一种，App 挂着的话第二天上车也不自动连；自己会再试的那几种不能在里面。
    func testWhichFailuresHoldAutoConnectUntilTheUserActs() {
        XCTAssertEqual(
            CastFailure.Reason.allCases.filter(\.holdsAutoConnectUntilTheUserActs),
            [
                .receiverNotActivated, .identityRejected, .identityMissing, .identityUnreadable,
                .wifiNameMismatch, .wifiCredentialsFailed,
            ])
        for reason in CastFailure.Reason.allCases where reason.mayPassByItself {
            XCTAssertFalse(reason.holdsAutoConnectUntilTheUserActs, "\(reason)")
        }
    }

    /// 界面上那个秒数往上取整：还剩 0.2 秒写 1，不写 0。
    func testTheSecondsLeftAreRoundedUp() {
        XCTAssertEqual(CastController.wholeSeconds(5_000_000_000), 5)
        XCTAssertEqual(CastController.wholeSeconds(4_000_000_001), 5)
        XCTAssertEqual(CastController.wholeSeconds(1), 1)
        XCTAssertEqual(CastController.wholeSeconds(0), 0)
        XCTAssertEqual(CastController.wholeSeconds(-3), 0)
    }

    /// 没成的原因是「过一会儿可能就好」的：隔 5 秒、15 秒、30 秒各自动再试一次（都是自动的投屏），每一次没成
    /// 都记着已经试过几次；三次都不成，到此为止——留下最后没成的那一次，这一台歇十分钟：这期间它在网络上再
    /// 露面也不连；满了十分钟它再露面，照旧自动连（原先一直按到用户点、或者 App 重开）。
    func testAFailureThatMayPassIsTriedAgainThreeTimesAndThenTheCarRestsForTenMinutes() async throws {
        XCTAssertEqual(CastController.autoRetryDelays, [.seconds(5), .seconds(15), .seconds(30)])
        XCTAssertEqual(CastController.autoRetryLimit, 3)
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry, waiting(5, done: 0))
        XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 0)

        rig.clock.advance(by: .milliseconds(4_999))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 2, "差 1 毫秒到 5 秒：还没试")
        rig.clock.advance(by: .milliseconds(1))
        try await rig.waitUntilEnded(3)
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry, waiting(15, done: 1))
        XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 1)

        rig.clock.advance(by: .milliseconds(14_999))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 3, "差 1 毫秒到 15 秒")
        rig.clock.advance(by: .milliseconds(1))
        try await rig.waitUntilEnded(4)
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry, waiting(30, done: 2))

        rig.clock.advance(by: .milliseconds(29_999))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 4, "差 1 毫秒到 30 秒")
        rig.clock.advance(by: .milliseconds(1))
        try await rig.waitUntilEnded(5)
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.autoRetry, "三次都试过了：到此为止")
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable, "留下最后没成的那一次")
        XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 3)
        XCTAssertEqual(by(rig), ["user", "user", "auto", "auto", "auto"])
        XCTAssertEqual(
            retries(rig),
            [
                "state=scheduled n=1 of=3 afterMs=5000 why=receiverUnreachable",
                "state=started n=1 via=cast waitedMs=5000",
                "state=scheduled n=2 of=3 afterMs=15000 why=receiverUnreachable",
                "state=started n=2 via=cast waitedMs=15000",
                "state=scheduled n=3 of=3 afterMs=30000 why=receiverUnreachable",
                "state=started n=3 via=cast waitedMs=30000",
                "state=gave_up why=exhausted tried=3",
            ])

        // 之后不再试；十分钟之内它在网络上再露面也不自动连（差 1 秒满十分钟的那一下也不连）。
        rig.sink.acceptConnects()
        for wait in [TimeSpan.seconds(300), .seconds(299)] {
            rig.clock.advance(by: wait)
            rig.sink.disappear(Self.car)
            try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
            rig.sink.appear(Self.car)
            try await waitUntil("又在列表里") { await rig.listed() == ["HU-CAR"] }
            await rig.settle()
            XCTAssertEqual(rig.starts.count, 5, "试完了：歇着，不自动连")
        }

        // 满了十分钟（从这一轮收场算起）它再露面：歇够了，照旧自动连。
        rig.clock.advance(by: .seconds(1))
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
        rig.sink.appear(Self.car)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(by(rig).last, "auto")
        XCTAssertEqual(rig.starts.count, 6)
        let released = rig.notes.notes(about: "cast.auto.released").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(released, ["by=time after=failed afterMs=600000"])
        await rig.controller.stopCasting()
    }

    /// 试完了歇着的那十分钟里用户自己点：照样投，不用等。
    func testATapDuringTheTenMinuteRestCastsAtOnce() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        for (wait, ended) in [(TimeSpan.seconds(5), 3), (.seconds(15), 4), (.seconds(30), 5)] {
            rig.clock.advance(by: wait)
            try await rig.waitUntilEnded(ended)
        }
        XCTAssertEqual(retries(rig).last, "state=gave_up why=exhausted tried=3")
        rig.sink.acceptConnects()
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        XCTAssertEqual(by(rig).last, "user")
        await rig.controller.stopCasting()
    }

    /// 等着再试的时候，快照里的秒数每秒跳一次（界面看到的那一份也是）；到点起的那一遍是一次平常的投屏，那时
    /// 快照里没有「App 正自己接着办」那一段。
    func testWhileWaitingTheSnapshotCountsDownEverySecondAndTheRetryItselfIsAnOrdinaryCast() async throws {
        let rig = Rig()
        let published = Published(rig.controller.snapshots)
        defer { published.cancel() }
        try await tappedAndCouldNotReachTheCar(rig)
        let five = waiting(5, done: 0)
        try await waitUntil("界面看到：5 秒后再试") { published.latest?.autoRetry == five }
        for left in [4, 3, 2, 1] {
            rig.clock.advance(by: .seconds(1))
            let expected = waiting(left, done: 0)
            try await waitUntil("界面看到：还有 \(left) 秒") { published.latest?.autoRetry == expected }
            XCTAssertEqual(rig.starts.count, 2)
        }
        XCTAssertEqual(
            rig.clock.pendingDelays.filter { $0 == .seconds(1) }, [.seconds(1)],
            "写着 1 的时候不再挂跳秒的那一只：剩下的只有到点的")
        // 再试的这一遍连得上了，可手机迟迟不出画面：它是一次平常的「正在连接」。
        rig.sink.acceptConnects()
        try rig.vault.clear(for: rig.car)
        rig.phone.holdVerdicts()
        rig.clock.advance(by: .seconds(1))
        let controller = rig.controller
        try await waitUntil("到点：再试的那一遍开始了") { await controller.snapshot.session != nil }
        try await waitUntil("界面看到：有一次投屏，没有那一段") {
            published.latest.map { $0.session != nil && $0.autoRetry == nil } == true
        }
        XCTAssertEqual(by(rig), ["user", "user", "auto"])
        rig.phone.releaseVerdicts()
        try await rig.waitUntilEnded(3)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertEqual(snapshot.autoRetry, waiting(15, done: 1), "这一遍也没成（手机没来连）：接着数下一次")
        let fifteen = waiting(15, done: 1)
        try await waitUntil("界面也看到") { published.latest?.autoRetry == fifteen }
        await rig.controller.stopCasting()
    }

    /// 再试的那一遍投上了：这一轮到此结束，记一笔试了几次；出了画面，试之前按着的也放开。
    func testARetryThatGetsAPictureEndsTheRound() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        rig.clock.advance(by: .seconds(5))
        try await rig.waitUntilEnded(3)
        rig.sink.acceptConnects()
        rig.clock.advance(by: .seconds(15))
        try await rig.waitUntilStreaming()
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(by(rig), ["user", "user", "auto", "auto"])
        XCTAssertEqual(
            retries(rig).suffix(2), ["state=started n=2 via=cast waitedMs=15000", "state=succeeded tried=2"])
        // 之后钟再走多久都没有第三次。
        rig.clock.advance(by: .seconds(120))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 4)
        await rig.controller.stopCasting()
    }

    /// 等着再试的时候用户点了「停止投屏」：这一轮作废，到点什么都不发生。
    func testStoppingWhileWaitingCallsTheRoundOff() async throws {
        let rig = Rig()
        let published = Published(rig.controller.snapshots)
        defer { published.cancel() }
        try await tappedAndCouldNotReachTheCar(rig)
        try await waitUntil("界面看到：等着再试") { published.latest?.autoRetry != nil }
        XCTAssertEqual(
            rig.clock.pendingDelays.filter { $0 == .seconds(5) || $0 == .seconds(1) }.sorted {
                $0.nanos < $1.nanos
            },
            [.seconds(1), .seconds(5)], "前提：跳秒的那一只、到点的那一只都挂着")
        await rig.controller.stopCasting()
        var snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.autoRetry)
        try await waitUntil("界面也看到：那一段收起来了") { published.latest.map { $0.autoRetry == nil } == true }
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable, "没成的那一次还在：等用户点「重试」")
        XCTAssertEqual(
            rig.clock.pendingDelays.filter { $0 == .seconds(5) || $0 == .seconds(1) }, [], "两只闹钟都撤了")
        rig.clock.advance(by: .seconds(120))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 2, "点了停止：不再试")
        XCTAssertEqual(retries(rig).last, "state=cancelled why=stop tried=0")
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
    }

    /// 这台车以前投成过；人走了没点停止（不是人工断开）。它再出现时自动连上，可车机那一头连不上：没成，排上
    /// 5 秒后自动再试——这一轮是自动连起的头。
    private func autoConnectedAndCouldNotReachTheCar(_ rig: Rig) async throws {
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        try await rig.walkAwayWithoutStopping(from: Self.car, endings: 1)
        rig.sink.refuseConnects()
        rig.phone.join("Car-AP")
        rig.link.set(.up)
        rig.sink.appear(Self.car)
        try await rig.waitUntilEnded(2)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(by(rig), ["user", "auto"], "前提：没成的这一次是自动连的")
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable, "前提")
        XCTAssertEqual(snapshot.autoRetry, waiting(5, done: 0), "前提：排上了自动再试")
    }

    /// 这一台的「自动连接」从开拨到关：自动连起头的那一轮当场取消，到点什么都不发生（原先排着的那一下照样
    /// 自己投起来）。
    func testSwitchingAutoConnectOffCallsOffARoundThatAutoConnectBegan() async throws {
        let rig = Rig()
        try await autoConnectedAndCouldNotReachTheCar(rig)
        await rig.controller.setCarAutoConnect(false, for: rig.car)
        var snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.autoRetry, "那一段当场收起来")
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable, "没成的那一次还在")
        XCTAssertEqual(retries(rig).last, "state=cancelled why=switched_off tried=0")
        XCTAssertEqual(
            rig.clock.pendingDelays.filter { $0 == .seconds(5) || $0 == .seconds(1) }, [], "两只闹钟都撤了")
        rig.clock.advance(by: .seconds(120))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 2, "开关关了：不再自己试")
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
    }

    /// 用户自己点起头的那一轮不归开关管：关了开关，到点照旧再试。
    func testSwitchingAutoConnectOffLeavesARoundTheUserBeganAlone() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        await rig.controller.setCarAutoConnect(false, for: rig.car)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry, waiting(5, done: 0), "他点的那一次的后续：照旧等着再试")
        rig.clock.advance(by: .seconds(5))
        try await rig.waitUntilEnded(3)
        XCTAssertEqual(by(rig), ["user", "user", "auto"])
        XCTAssertEqual(retries(rig).filter { $0.hasPrefix("state=cancelled") }, [])
        await rig.controller.stopCasting()
    }

    /// 自动连起头的那一轮里，再试的那一遍正投着的时候把开关关了：正投着的不动；它也没成，不再接着试。
    func testSwitchingAutoConnectOffWhileARetryIsCastingLetsItFinishAndStopsThere() async throws {
        let rig = Rig()
        try await autoConnectedAndCouldNotReachTheCar(rig)
        // 再试的这一遍连得上了，可手机迟迟不出画面：它正投着。
        rig.sink.acceptConnects()
        try rig.vault.clear(for: rig.car)
        rig.phone.holdVerdicts()
        rig.clock.advance(by: .seconds(5))
        let controller = rig.controller
        try await waitUntil("到点：再试的那一遍开始了") { await controller.snapshot.session != nil }
        await controller.setCarAutoConnect(false, for: rig.car)
        let casting = await rig.snapshot()
        XCTAssertNotNil(casting.session, "正投着的不动")
        rig.phone.releaseVerdicts()
        try await rig.waitUntilEnded(3)
        let ended = await rig.snapshot()
        XCTAssertEqual(ended.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertNil(ended.autoRetry, "开关关着：这一遍也没成，不再接着试")
        XCTAssertEqual(retries(rig).last, "state=gave_up why=switched_off tried=1")
        rig.clock.advance(by: .seconds(120))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 3)
    }

    /// 到点时那一台不在清单里、正等着它出现的时候点停止：当场收掉，等它的那只闹钟撤了；它随后出现、钟再走
    /// 两分钟都不再试，也不自动连。
    func testStoppingWhileSearchingForTheCarCallsTheRoundOff() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
        rig.clock.advance(by: .seconds(5))
        let controller = rig.controller
        try await waitUntil("到点：它不在，等它出现") {
            await controller.snapshot.autoRetry?.step == .searchingForCar
        }
        let timersBefore = rig.clock.pendingCount
        await controller.stopCasting()
        let stopped = await rig.snapshot()
        XCTAssertNil(stopped.autoRetry)
        XCTAssertNil(stopped.session)
        XCTAssertEqual(rig.clock.pendingCount, timersBefore - 1, "等它的那只闹钟撤了")
        XCTAssertEqual(retries(rig).last, "state=cancelled why=stop tried=0")
        rig.sink.acceptConnects()
        rig.sink.appear(Self.car)
        try await waitUntil("它出现了") { await rig.listed() == ["HU-CAR"] }
        rig.clock.advance(by: .seconds(120))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 2, "停了之后不再自己起")
    }

    /// 再试的那一遍正连着（还没出画面）点停止：这一遍收掉、那一轮作废；车机一直在清单里，钟再走五分钟也不再试。
    func testStoppingDuringTheRetriedCastCallsTheRoundOff() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        rig.sink.acceptConnects()
        try rig.vault.clear(for: rig.car)
        rig.phone.holdVerdicts()
        rig.clock.advance(by: .seconds(5))
        let controller = rig.controller
        try await waitUntil("到点：再试的那一遍开始了") { await controller.snapshot.session != nil }
        await controller.stopCasting()
        rig.phone.releaseVerdicts()
        let stopped = await rig.snapshot()
        XCTAssertNil(stopped.session)
        XCTAssertNil(stopped.autoRetry)
        XCTAssertEqual(stopped.lastEnding?.cause, .stoppedInApp)
        XCTAssertEqual(retries(rig).last, "state=cancelled why=stop tried=1")
        for _ in 0..<300 {
            rig.clock.advance(by: .seconds(1))
            await rig.settle()
        }
        XCTAssertEqual(rig.starts.count, 3, "停了之后不再自己起")
    }

    /// 等着再试的时候点了停止，随后车机从清单里闪一下（下线、两秒后又出现——没成之后它常这样）：点过停止就
    /// 算数，App 不自己再投，钟再走两分钟也不一轮一轮接着试；记一笔为什么没连。
    private func stoppedWhileWaitingAndThenTheCarFlickers(_ rig: Rig) async throws {
        rig.clock.advance(by: .seconds(2))
        await rig.controller.stopCasting()
        let before = rig.starts.count
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
        rig.clock.advance(by: .seconds(2))
        rig.sink.appear(Self.car)
        try await waitUntil("又在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertEqual(rig.starts.count, before, "点过停止：它闪一下，App 不自己投")
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(rig.notes.notes(about: "cast.auto.skipped").last?["why"], "stopped", "记了为什么没连")
        for _ in 0..<120 {
            rig.clock.advance(by: .seconds(1))
            await rig.settle()
        }
        snapshot = await rig.snapshot()
        XCTAssertEqual(rig.starts.count, before, "又过了两分钟：还是没有自己投")
        XCTAssertNil(snapshot.session)
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(retries(rig).last, "state=cancelled why=stop tried=0", "没有新的一轮")
    }

    /// 没成的原因是「无法访问车机」（不在「根本没开始成、那一台不自动连」的那几种里：拦着它的只有那一下停止）。
    func testAfterAStopWhileWaitingTheCarFlickeringIsNotCastToWhenItCouldNotBeReached() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        let waitingToRetry = await rig.snapshot()
        XCTAssertEqual(waitingToRetry.autoRetry, waiting(5, done: 0), "前提：等着再试")
        try await stoppedWhileWaitingAndThenTheCarFlickers(rig)
    }

    /// 没成的原因是「手机没有来连」（属于没开始成的那几种）：一样。
    func testAfterAStopWhileWaitingTheCarFlickeringIsNotCastToWhenThePhoneDidNotConnect() async throws {
        let rig = Rig()
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()
        try rig.vault.clear(for: rig.car)
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilEnded(2)
        let waitingToRetry = await rig.snapshot()
        XCTAssertEqual(waitingToRetry.lastFailure?.reason, .phoneDidNotConnect, "前提")
        XCTAssertEqual(waitingToRetry.autoRetry, waiting(5, done: 0), "前提：等着再试")
        try await stoppedWhileWaitingAndThenTheCarFlickers(rig)
    }

    /// 「停止算数」只跟着用户点的那一下停止：之后用户自己点投，照常投；这一次不是用户停的（人走了没点停止，
    /// 等满两分钟自己收的场），车机再出现照旧自动连，不用等十分钟。
    func testATapAfterAStopCastsAsUsualAndAnEndingThatIsNotAStopLetsTheCarBeAutoConnectedAgain() async throws
    {
        let rig = Rig()
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()

        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        XCTAssertEqual(by(rig), ["user", "user"], "停止之后用户点投：照常")

        try await rig.walkAwayWithoutStopping(from: Self.car, endings: 2)
        rig.phone.join("Car-AP")
        rig.link.set(.up)
        rig.sink.appear(Self.car)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(by(rig), ["user", "user", "auto"], "不是用户停的：它再出现照旧自动连")
        XCTAssertEqual(rig.notes.notes(about: "cast.auto.skipped").filter { $0["why"] == "stopped" }.count, 0)
        await rig.controller.stopCasting()
    }

    /// 满了十分钟、重新上了膛，「点过停止」就翻篇了。之后用户换了一下投屏协议又换回来（那一下退膛：换协议不
    /// 自己投），车机下线再出现照旧自动连——不再照「点过停止」拦着。
    func testOnceTheStopHasRunOutALaterProtocolSwitchIsNotTreatedAsAStop() async throws {
        let rig = Rig(secondProtocol: true)
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }

        // 十分钟后（App 一直在前台）在界面上重新找一遍（车机不在）：重新上膛。
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        await rig.controller.startDiscovery()
        XCTAssertEqual(rig.notes.notes(about: "cast.auto.rearmed").map { $0["why"] }, ["idle"])

        // 换一下协议又换回来：退膛，车机出现不自己投——这不是「点过停止」。
        await rig.controller.selectReceiverProtocol(IdleSink.sinkID)
        await rig.controller.selectReceiverProtocol(TwoReceiverSink.sinkID)
        rig.sink.appear(Self.car)
        try await waitUntil("车机在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 1, "刚换过协议：不自己投")
        XCTAssertEqual(rig.notes.notes(about: "cast.auto.skipped").filter { $0["why"] == "stopped" }.count, 0)

        // 它下线再出现：照旧自动连。
        rig.sink.disappear(Self.car)
        try await waitUntil("车机又不在了") { await rig.listed().isEmpty }
        rig.sink.appear(Self.car)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(by(rig), ["user", "auto"])
        await rig.controller.stopCasting()
    }

    /// 等着再试的时候用户自己点了「重试」：马上试（是用户的），原来那一轮作废；这一遍又没成，次数从头算。
    func testATapWhileWaitingStartsAtOnceAndTheCountBeginsAgain() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        rig.clock.advance(by: .seconds(5))
        try await rig.waitUntilEnded(3)
        let before = await rig.snapshot()
        XCTAssertEqual(before.autoRetry, waiting(15, done: 1))

        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilEnded(4)
        XCTAssertEqual(by(rig), ["user", "user", "auto", "user"])
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry, waiting(5, done: 0), "又没成：从第 1 次数起")
        XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 0)
        XCTAssertEqual(
            retries(rig).suffix(2),
            [
                "state=cancelled why=user tried=1",
                "state=scheduled n=1 of=3 afterMs=5000 why=receiverUnreachable",
            ])
        await rig.controller.stopCasting()
    }

    /// 「再试也一样」的原因不试：热点名称对不上——立刻停下，记一笔为什么没试；钟走多久、车机在网络上来回几次，
    /// 都没有第二次（每试一次手机就被踢下车机的网络一次）。再试的中途碰上这一种，那一轮也到此为止。
    func testAFailureThatWouldOnlyRepeatIsNotRetried() async throws {
        let rig = Rig()
        try rig.vault.save(networkName: "Car-AP-Typo", password: nil, for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilEnded(1)
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .wifiNameMismatch)
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(retries(rig), ["state=not_tried why=reason reason=wifiNameMismatch"])
        XCTAssertEqual(
            rig.clock.pendingDelays.filter { $0 == .seconds(5) || $0 == .seconds(1) }, [], "没挂再试的闹钟")
        for _ in 1...3 {
            rig.clock.advance(by: .seconds(60))
            rig.sink.disappear(Self.car)
            try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
            rig.sink.appear(Self.car)
            try await waitUntil("又在列表里") { await rig.listed() == ["HU-CAR"] }
            await rig.settle()
        }
        XCTAssertEqual(rig.starts.count, 1, "热点填错：不转圈")

        // 再试的中途碰上这一种。
        let midway = Rig()
        try await tappedAndCouldNotReachTheCar(midway)
        midway.sink.acceptConnects()
        try midway.vault.save(networkName: "Car-AP-Typo", password: nil, for: midway.car)
        midway.clock.advance(by: .seconds(5))
        try await midway.waitUntilEnded(3)
        snapshot = await midway.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .wifiNameMismatch)
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 1)
        XCTAssertEqual(retries(midway).last, "state=gave_up why=reason reason=wifiNameMismatch tried=1")
        midway.clock.advance(by: .seconds(120))
        await midway.settle()
        XCTAssertEqual(midway.starts.count, 3)
    }

    /// 到点时那一台不在清单里（没成的那一下它常从清单里消失一两秒）：快照里说在等它出现，它一出现就试；等满
    /// 30 秒还没出现，这一轮到此为止。
    func testACarThatIsNotListedWhenTheRetryIsDueIsWaitedForUpToThirtySeconds() async throws {
        XCTAssertEqual(CastController.autoRetryCarWait, .seconds(30))
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
        rig.clock.advance(by: .seconds(5))
        let controller = rig.controller
        try await waitUntil("到点：它不在，等它出现") {
            await controller.snapshot.autoRetry?.step == .searchingForCar
        }
        var snapshot = await rig.snapshot()
        XCTAssertEqual(
            snapshot.autoRetry, AutoRetry(peer: Self.car, step: .searchingForCar, retriesDone: 0, limit: 3))
        XCTAssertEqual(rig.starts.count, 2)
        XCTAssertEqual(retries(rig).last, "state=waiting_for_car n=1 limitMs=30000")
        rig.clock.advance(by: .seconds(12))
        rig.sink.appear(Self.car)
        try await rig.waitUntilEnded(3)
        XCTAssertEqual(by(rig).last, "auto")
        XCTAssertEqual(retries(rig).suffix(2).first, "state=started n=1 via=cast waitedMs=17000")
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry, waiting(15, done: 1))

        // 等满 30 秒没等到。
        rig.sink.disappear(Self.car)
        try await waitUntil("又不在了") { await rig.listed().isEmpty }
        rig.clock.advance(by: .seconds(15))
        try await waitUntil("到点：又在等它") { await controller.snapshot.autoRetry?.step == .searchingForCar }
        rig.clock.advance(by: .milliseconds(29_999))
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry?.step, .searchingForCar, "差 1 毫秒到 30 秒：还在等")
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("等满了：到此为止") { await controller.snapshot.autoRetry == nil }
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable)
        XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 1)
        XCTAssertEqual(retries(rig).last, "state=gave_up why=car_gone tried=1")
        rig.sink.appear(Self.car)
        try await waitUntil("它后来出现了") { await rig.listed() == ["HU-CAR"] }
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 3, "已经到此为止：不再试，也不自动连")
    }

    /// 正等着那一台出现的时候 App 退到后台：那只闹钟撤掉，在后台等多久都不算数；回到前台从头等一个时限。
    func testWaitingForTheCarPausesInTheBackgroundAndStartsOverInTheForeground() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
        rig.clock.advance(by: .seconds(5))
        let controller = rig.controller
        try await waitUntil("到点：它不在，等它出现") {
            await controller.snapshot.autoRetry?.step == .searchingForCar
        }
        rig.clock.advance(by: .seconds(20))
        await rig.controller.applicationDidEnterBackground()
        XCTAssertEqual(retries(rig).last, "state=paused")
        XCTAssertEqual(rig.clock.pendingDelays.filter { $0 == .seconds(10) }, [], "等它的那只闹钟撤了")
        rig.clock.advance(by: .seconds(60))
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry?.step, .searchingForCar, "在后台：不到此为止")

        await rig.controller.applicationWillEnterForeground()
        XCTAssertEqual(retries(rig).last, "state=resumed")
        rig.clock.advance(by: .milliseconds(29_999))
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry?.step, .searchingForCar, "回到前台从头等：差 1 毫秒到 30 秒")
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("等满了：到此为止") { await controller.snapshot.autoRetry == nil }
        XCTAssertEqual(retries(rig).last, "state=gave_up why=car_gone tried=0")
    }

    /// 自动再试的那一轮在的时候，「上次用的出现就自动连」不另连一次：等着的那 5 秒里车机从清单里消失又出现，
    /// 不提前开投——到点才试，次数照数。
    func testTheCarReappearingWhileWaitingIsNotAutoConnectedAheadOfTheRetry() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        // 一秒一秒拨：跳秒的那只闹钟是响一下才挂下一只的，一口气拨两秒，第二下响不响看它挂得多快。
        let controller = rig.controller
        for left in [4, 3] {
            rig.clock.advance(by: .seconds(1))
            let expected = waiting(left, done: 0)
            try await waitUntil("还有 \(left) 秒") { await controller.snapshot.autoRetry == expected }
        }
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
        rig.sink.appear(Self.car)
        try await waitUntil("又在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 2, "还没到点：不提前连")
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry, waiting(3, done: 0))
        rig.clock.advance(by: .seconds(3))
        try await rig.waitUntilEnded(3)
        XCTAssertEqual(retries(rig).suffix(2).first, "state=started n=1 via=cast waitedMs=5000")
        await rig.controller.stopCasting()
    }

    /// App 退到后台：不试（闹钟撤掉）；回到前台接着办——已经过了点的，车机重新报上来就试。在后台没成的那一次
    /// 不起这一轮。
    func testNothingIsRetriedInTheBackgroundAndItGoesOnInTheForeground() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        await rig.controller.applicationDidEnterBackground()
        XCTAssertEqual(
            rig.clock.pendingDelays.filter { $0 == .seconds(5) || $0 == .seconds(1) }, [],
            "退到后台：到点的那一只、跳秒的那一只都撤了")
        XCTAssertEqual(retries(rig).last, "state=paused")
        rig.clock.advance(by: .seconds(60))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 2, "在后台：不试")
        let away = await rig.snapshot()
        XCTAssertNotNil(away.autoRetry, "那一轮还在")

        await rig.controller.applicationWillEnterForeground()
        try await rig.waitUntilEnded(3)
        XCTAssertEqual(by(rig).last, "auto")
        XCTAssertTrue(retries(rig).contains("state=resumed"))
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry, waiting(15, done: 1))
        await rig.controller.stopCasting()

        // 没到点就回来：接着数剩下的。
        let early = Rig()
        try await tappedAndCouldNotReachTheCar(early)
        early.clock.advance(by: .seconds(2))
        await early.controller.applicationDidEnterBackground()
        await early.controller.applicationWillEnterForeground()
        let back = await early.snapshot()
        XCTAssertEqual(back.autoRetry, waiting(3, done: 0))
        early.clock.advance(by: .seconds(3))
        try await early.waitUntilEnded(3)
        await early.controller.stopCasting()

        // 在后台没成的：不起这一轮。
        let hidden = Rig()
        try hidden.vault.save(networkName: "Car-AP", password: "car-pass-12", for: hidden.car)
        hidden.phone.join("Car-AP")
        hidden.sink.appear(Self.car)
        await hidden.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await hidden.listed() == ["HU-CAR"] }
        let row = try await hidden.row(Self.car)
        hidden.sink.refuseConnects()
        await hidden.controller.applicationDidEnterBackground()
        await hidden.controller.cast(to: row)
        try await hidden.waitUntilEnded(1)
        let failed = await hidden.snapshot()
        XCTAssertNil(failed.autoRetry)
        XCTAssertEqual(retries(hidden), ["state=not_tried why=background"])
    }

    /// 再试的那一遍投着的时候 App 退到了后台、在后台没成：那一轮不因此作废——下一次照样排上，可表停着（不挂
    /// 闹钟、不试）；回到前台接着办，已经过了点的，车机重新报上来就试。
    func testARetryThatFailsInTheBackgroundKeepsTheRoundForWhenTheAppIsBack() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        // 再试的这一遍连得上了，可手机迟迟不来连；投着的时候用户切走了。
        rig.sink.acceptConnects()
        try rig.vault.clear(for: rig.car)
        rig.phone.holdVerdicts()
        rig.clock.advance(by: .seconds(5))
        let controller = rig.controller
        try await waitUntil("到点：再试的那一遍开始了") { await controller.snapshot.session != nil }
        await rig.controller.applicationDidEnterBackground()
        rig.phone.releaseVerdicts()
        try await rig.waitUntilEnded(3)
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertEqual(snapshot.autoRetry, waiting(15, done: 1), "那一轮还在：下一次排上了")
        XCTAssertEqual(
            retries(rig).suffix(2),
            ["state=scheduled n=2 of=3 afterMs=15000 why=phoneDidNotConnect", "state=paused"])
        XCTAssertEqual(
            rig.clock.pendingDelays.filter { $0 == .seconds(15) || $0 == .seconds(1) }, [], "在后台：不挂闹钟")
        rig.clock.advance(by: .seconds(60))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 3, "在后台：不试")

        await rig.controller.applicationWillEnterForeground()
        try await rig.waitUntilEnded(4)
        XCTAssertEqual(by(rig), ["user", "user", "auto", "auto"])
        XCTAssertTrue(retries(rig).contains("state=resumed"))
        XCTAssertTrue(retries(rig).contains { $0.hasPrefix("state=started n=2 via=cast") })
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry, waiting(30, done: 2))
        await rig.controller.stopCasting()
    }

    /// 那一轮管的只是没成的那一台。等着再试的时候，上次用的**另一台**下线又回来：照旧自动连它（不自动连的只是
    /// 没成的那一台），那一轮让开——到点不再试原来那一台。
    func testTheLastUsedReceiverComingBackIsAutoConnectedAndARoundForAnotherOneGivesWay() async throws {
        let rig = Rig()
        // 测试台投成过、用户停的：它是「上次用的」。
        try rig.vault.save(networkName: "home", password: "home-pass-1", for: rig.bench)
        rig.phone.join("home")
        rig.sink.appear(TwoReceiverSink.bench)
        await rig.controller.startDiscovery()
        try await waitUntil("测试台出现在列表里") { await rig.listed() == ["HU-BENCH"] }
        await rig.controller.cast(to: try await rig.row(TwoReceiverSink.bench))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()
        // 另一台（车机）没填热点，点它，手机没来连：过一会儿可能就好的那一种，等着再试。
        rig.sink.appear(Self.car)
        try await waitUntil("两台都在列表里") { await rig.listed().count == 2 }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilEnded(2)
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertEqual(snapshot.autoRetry, waiting(5, done: 0))

        rig.sink.disappear(TwoReceiverSink.bench)
        try await waitUntil("测试台不在列表里了") { await rig.listed() == ["HU-CAR"] }
        rig.sink.appear(TwoReceiverSink.bench)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(by(rig), ["user", "user", "auto"])
        XCTAssertEqual(
            retries(rig),
            [
                "state=scheduled n=1 of=3 afterMs=5000 why=phoneDidNotConnect",
                "state=cancelled why=auto_connect tried=0",
            ])
        rig.clock.advance(by: .seconds(60))
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-BENCH", "投着的还是测试台")
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(rig.starts.count, 3, "那一轮让开了：到点不试车机")
        await rig.controller.stopCasting()
    }

    /// 这一轮从头一次没成到收掉，订着的人收到的每一份快照里，要么有一次投屏在走、要么有「App 正自己接着办」那一段：
    /// 界面不会在中间看到一份「没成、等你点重试」又马上变回去。没成的那一份里就带着「几秒后再试」；到点开始
    /// 再试的那一份里，那一段没了、投屏已经在。试完了的那一份才两样都没有，带着「已经再试过 3 次」。
    func testEverySnapshotDuringARoundSaysWhatIsGoingOn() async throws {
        let rig = Rig()
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        let row = try await rig.row(Self.car)
        await rig.controller.cast(to: row)
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()
        rig.sink.refuseConnects()
        let recorded = Recorded(rig.controller.snapshots)
        defer { recorded.cancel() }
        try await waitUntil("订上了：先到的是此刻的那一份") { recorded.snapshots.count >= 1 }

        await rig.controller.cast(to: row)
        try await rig.waitUntilEnded(2)
        for (done, (wait, ended)) in [(5, 3), (15, 4), (30, 5)].enumerated() {
            // 订着的人手里只留最新的一份：等这一段「等着再试」的到了再拨钟，不然慢一拍就整段都看不到。
            try await waitUntil("界面看到：等着第 \(done + 1) 次再试") {
                recorded.snapshots.contains { $0.autoRetry?.retriesDone == done }
            }
            rig.clock.advance(by: .seconds(Int64(wait)))
            try await rig.waitUntilEnded(ended)
        }
        try await waitUntil("试完了的那一份到了") {
            recorded.snapshots.last.map { $0.session == nil && $0.autoRetry == nil } == true
        }
        // 从头一份带着「等着再试」的起算。订着的人手里只留最新的一份，中间的会漏：下面只说看到的每一份都对，
        // 不说每一份都看得到。
        let during = Array(recorded.snapshots.drop { $0.autoRetry == nil })
        let over = try XCTUnwrap(during.firstIndex { $0.session == nil && $0.autoRetry == nil })
        XCTAssertEqual(during[over].lastEnding?.automaticRetries, 3, "头一份两样都没有的：是试完了的那一份")
        XCTAssertEqual(during[over].lastFailure?.reason, .receiverUnreachable)
        XCTAssertTrue(during[over...].allSatisfy { $0.session == nil && $0.autoRetry == nil })
        // 没成的那几份里就带着「几秒后再试」。
        let failed = during[..<over].filter { $0.session == nil }
        XCTAssertTrue(failed.allSatisfy { $0.lastFailure != nil && $0.autoRetry != nil })
        XCTAssertEqual(
            Set(failed.compactMap { $0.autoRetry?.retriesDone }), [0, 1, 2], "三段等着再试的都看得到")
    }

    /// 不再试的各是为什么（记录里的那个词）。蓝牙里暂定的那一台没有身份，可再试时照清单里那一台认，不算
    /// 「认不出」。
    func testWhatIsNotRetriedAndWhy() {
        func why(
            _ reason: CastFailure.Reason, _ peer: DiscoveredPeer = AutoRetryScenarioTests.car,
            background: Bool = false, movedOn: Bool = false
        ) -> String? {
            CastController.whyNotRetried(reason, peer: peer, inBackground: background, userMovedOn: movedOn)
        }
        XCTAssertNil(why(.receiverUnreachable))
        XCTAssertEqual(why(.wifiCredentialsFailed), "reason")
        XCTAssertEqual(why(.carNotFound), "reason", "车都不在：试也白试")
        let browser = DiscoveredPeer(
            id: "192.0.2.5:8080", name: "车机浏览器", sinkID: SinkID("browser.receiver"), identity: "B-1")
        XCTAssertEqual(why(.receiverUnreachable, browser), "browser")
        let typed = DiscoveredPeer(
            id: "192.0.2.77:10930", name: "192.0.2.77:10930", sinkID: TwoReceiverSink.sinkID)
        XCTAssertEqual(why(.receiverUnreachable, typed), "no_identity")
        let provisional = DiscoveredPeer(
            id: "bluetooth", name: "车机", sinkID: TwoReceiverSink.sinkID, origin: .bluetooth)
        XCTAssertNil(why(.receiverUnreachable, provisional))
        XCTAssertEqual(why(.receiverUnreachable, background: true), "background")
        XCTAssertEqual(why(.receiverUnreachable, movedOn: true), "superseded")
        XCTAssertEqual(
            why(.wifiNameMismatch, browser, background: true, movedOn: true), "reason",
            "先说原因")
    }

    /// 等着再试的时候用户在设置里把「上次用的」忘掉了：控制器自己接着办的到此为止，到点不试——不然刚忘掉的
    /// 车没有人点又被连上。
    func testForgettingTheLastUsedCarWhileWaitingCallsTheRoundOff() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        let deleted = await rig.controller.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: Self.car))
        XCTAssertTrue(deleted)
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertNil(snapshot.lastReceiver, "前提：已删除")
        XCTAssertEqual(retries(rig).last, "state=cancelled why=deleted tried=0")
        rig.clock.advance(by: .seconds(60))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 2, "到点不试")
    }

    /// 等着再试的时候，用户另说了要投哪一台（存好热点接着重试的那一种，`castWhenListed`）：自动再试的那一轮
    /// 作废，到点不试；之后只有用户要的那一次。
    func testAskingToCastWhenListedWhileWaitingCallsTheRoundOff() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
        await rig.controller.castWhenListed(Self.car)
        var snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .waiting)
        XCTAssertEqual(retries(rig).last, "state=cancelled why=user tried=0")
        rig.clock.advance(by: .seconds(5))
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.autoRetry, "到点也不试：那一轮已经作废")
        rig.sink.acceptConnects()
        rig.sink.appear(Self.car)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(by(rig), ["user", "user", "user"])
        await rig.controller.stopCasting()
    }

    /// 等着再试的时候用户在设置里换了投屏协议：那一轮作废（那一台是原来那一种协议的）。
    func testSwitchingTheProtocolWhileWaitingCallsTheRoundOff() async throws {
        let rig = Rig(secondProtocol: true)
        try await tappedAndCouldNotReachTheCar(rig)
        await rig.controller.selectReceiverProtocol(IdleSink.sinkID)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.selectedReceiverProtocol, IdleSink.sinkID, "前提：换成了")
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(retries(rig).last, "state=cancelled why=protocol tried=0")
        rig.clock.advance(by: .seconds(60))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 2)
    }

    /// 再试的那一遍，车机自己说「请停下」（握手途中接收端要求停，不算失败）：这一轮到此为止，不接着试。
    func testARetryThatTheCarAsksToStopEndsTheRound() async throws {
        let rig = Rig()
        try await tappedAndCouldNotReachTheCar(rig)
        rig.sink.acceptConnects()
        rig.sink.askToStopOnTheNextConnect()
        rig.clock.advance(by: .seconds(5))
        try await rig.waitUntilEnded(3)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverAskedToStop)
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(retries(rig).last, "state=gave_up why=ended_otherwise tried=1")
        rig.clock.advance(by: .seconds(120))
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 3)
    }

    /// 手填的地址没有身份、之后在清单里认不出是不是它：不自动再试。
    func testAManuallyEnteredAddressIsNotRetried() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        try await rig.controller.cast(toHost: "192.0.2.77", port: 10930, via: TwoReceiverSink.sinkID)
        try await rig.waitUntilEnded(1)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable)
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(retries(rig), ["state=not_tried why=no_identity"])
    }
}

// MARK: 用例

/// 「真实的一晚上」从头走到尾：家里投测试台 → 出门没点停止 → 车上是一台新车机
/// （没记 Wi‑Fi）→ 填错名称 → 改对 → 出画 → 下车没点停止 → 两分钟自动结束 → 回家连上家里 Wi‑Fi、测试台
/// 重新出现 → 第二天再上车。每一步核四件事：该不该自动连、用的是哪一台的 Wi‑Fi、结束算不算失败、保活停没停。
///
/// 内容源和接收端是替身（车载界面的替身照「带的 Wi‑Fi 对不对得上手机此刻连着的」决定出不出画面，和真机上
/// 看到的三种收场一样）；控制器、编排器、Wi‑Fi 的金库和「按这一台读」是真的。界面那一层（没记过 Wi‑Fi 时把
/// 「开始」换成「设置 Wi‑Fi」）不在这里。
final class AnEveningScenarioTests: XCTestCase {
    private typealias Rig = ScenarioRig

    func testAnEveningFromHomeToTheCarAndBack() async throws {
        let rig = Rig()
        let (bench, car) = (TwoReceiverSink.bench, TwoReceiverSink.car)
        let home = CarWiFiCredentials(networkName: "home", password: "home-pass-1")
        let hotspot = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")

        // —— 在家：测试台在线，它名下存着家里的 Wi‑Fi。点它，出画面。——
        try rig.vault.save(networkName: home.networkName, password: home.password, for: rig.bench)
        rig.phone.join("home")
        rig.sink.appear(bench)
        await rig.controller.startDiscovery()
        try await waitUntil("测试台出现在列表里") { await rig.listed() == ["HU-BENCH"] }
        await rig.controller.cast(to: try await rig.row(bench))
        try await rig.waitUntilStreaming()
        XCTAssertEqual(rig.made.last?.receiver, rig.bench, "内容源是为测试台造的")
        XCTAssertEqual(rig.made.last?.source.wifi, home, "带的是测试台名下那一份")
        XCTAssertEqual(rig.lookups, ["saved"])
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user"])
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastReceiver?.identity, "HU-BENCH")

        // —— 出门，没点停止：两分钟后自己结束，不算失败，内容停、保活停。——
        let atHome = try XCTUnwrap(rig.made.last?.source)
        try await rig.walkAwayWithoutStopping(from: bench, endings: 1)
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertNil(snapshot.lastFailure, "人走了：不算失败")
        XCTAssertEqual([rig.ends[0]["cause"], rig.ends[0]["why"]], ["receiverDidNotReturn", "limit"])
        try await waitUntil("内容源停了") { atHome.isStopped }
        let keepAlive = rig.keepAlive
        try await waitUntil("保活停了") { keepAlive.calls == ["willStart", "didEnd"] }

        // —— 上车：手机连上车机热点，车机出现。它是新的——不自动连（上次用的是测试台），名下没有 Wi‑Fi。——
        rig.phone.join("Car-AP")
        rig.link.set(.up)
        rig.sink.appear(car)
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "新车机：不自动连")
        XCTAssertEqual(rig.starts.count, 1)
        XCTAssertNil(rig.vault.summaries()[rig.car], "这台没记过 Wi‑Fi")
        XCTAssertEqual(rig.vault.summaries()[rig.bench]?.networkName, "home")

        // 界面在这里会把「开始」换成「设置 Wi‑Fi」。绕过它直接投的话：这台没记过就不带——不拿测试台的去试——
        // 手机不来连，这一次以失败结束、说得出原因。
        await rig.controller.cast(to: try await rig.row(car))
        try await rig.waitUntilEnded(2)
        XCTAssertEqual(rig.made.last?.receiver, rig.car)
        XCTAssertNil(rig.made.last?.source.wifi, "没记过：不带，不拿测试台的去试")
        XCTAssertEqual(rig.lookups, ["saved", "none"])
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertEqual(snapshot.failedPeer?.identity, "HU-CAR")

        // —— 给这台车填 Wi‑Fi，名称填错了（不是手机现在连着的那个）：当场以「名称对不上」失败。——
        try rig.vault.save(networkName: "Car-AP-Typo", password: hotspot.password, for: rig.car)
        await rig.controller.cast(to: try await rig.row(car))
        try await rig.waitUntilEnded(3)
        XCTAssertEqual(rig.made.last?.source.wifi?.networkName, "Car-AP-Typo", "带的是这台车名下刚存的那一份")
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .wifiNameMismatch)
        XCTAssertTrue(snapshot.lastFailure?.reason.meansCastNeverStarted == true)
        XCTAssertEqual([rig.ends[2]["cause"], rig.ends[2]["reason"]], ["failed", "wifiNameMismatch"])
        XCTAssertEqual(snapshot.lastReceiver?.identity, "HU-BENCH", "没出过画面：上次用的还是测试台")
        try await waitUntil("每一次没成的也都把保活停了") {
            keepAlive.calls == ["willStart", "didEnd", "willStart", "didEnd", "willStart", "didEnd"]
        }

        // —— 改对（存好之后界面会自动重试，这里再投一次）：出画面。测试台名下的那一份没动。——
        try rig.vault.save(networkName: hotspot.networkName, password: nil, for: rig.car)
        await rig.controller.cast(to: try await rig.row(car))
        try await rig.waitUntilStreaming()
        XCTAssertEqual(rig.made.last?.source.wifi, hotspot, "密码不动：还是刚才填的那个")
        XCTAssertEqual(rig.lookups, ["saved", "none", "saved", "saved"])
        XCTAssertEqual(try rig.vault.credentials(for: rig.bench), home, "测试台的那一份没动：各管各的")
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastReceiver?.identity, "HU-CAR", "出了画面：上次用的换成车机")
        XCTAssertNil(snapshot.lastEnding)

        // —— 到地方下车，没点停止：两分钟后自己结束，不算失败。——
        let inTheCar = try XCTUnwrap(rig.made.last?.source)
        try await rig.walkAwayWithoutStopping(from: car, endings: 4)
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertEqual(snapshot.lastEnding?.peer.identity, "HU-CAR")
        XCTAssertNil(snapshot.lastFailure)
        try await waitUntil("内容源停了") { inTheCar.isStopped }
        try await waitUntil("保活停了") { keepAlive.calls.count == 8 && keepAlive.calls.last == "didEnd" }

        // —— 回家：手机连上家里的 Wi‑Fi，测试台重新出现。上次用的是车机：不自动连测试台。——
        let connectsSoFar = rig.sink.connects
        XCTAssertEqual(connectsSoFar.first, "HU-BENCH")
        XCTAssertEqual(connectsSoFar.last, "HU-CAR")
        rig.phone.join("home")
        rig.link.set(.up)
        rig.sink.appear(bench)
        try await waitUntil("测试台又出现在列表里") { await rig.listed() == ["HU-BENCH"] }
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "上次用的是车机：测试台出现不自动连")
        XCTAssertEqual(rig.starts.count, 4)
        XCTAssertEqual(rig.sink.connects, connectsSoFar, "没有去连谁")

        // —— 第二天上车：手机连上车机热点，车机出现——它是上次用的、下线过：自动连上，带的是它自己的那一份。——
        rig.sink.disappear(bench)
        rig.phone.join("Car-AP")
        rig.sink.appear(car)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(rig.starts.count, 5)
        XCTAssertEqual(rig.starts.last?["by"], "auto")
        XCTAssertEqual(rig.made.last?.receiver, rig.car)
        XCTAssertEqual(rig.made.last?.source.wifi, hotspot)
        XCTAssertEqual(rig.sink.connects, connectsSoFar + ["HU-CAR"])

        // 这一次用户自己点了停止：是他停的；车机还在列表里，不会马上又自动连回去。
        await rig.controller.stopCasting()
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(rig.starts.count, 5, "用户停的：不自动连回去")
        XCTAssertEqual(
            rig.ends.map { $0["cause"] },
            ["receiverDidNotReturn", "failed", "failed", "receiverDidNotReturn", "stoppedInApp"])
    }

    /// 回家之后手机连上了家里的 Wi‑Fi，而车上那一次没点停止、还没到两分钟：网络回来了，可车机连不上——按现有退避
    /// 持续重连直到两分钟期限（不在 8 次额度处提前收场），到点以「车机没有再连回来」收场、不算失败；测试台出现也不自动连。
    func testComingHomeBeforeTheTwoMinutesAreUpStillEndsWithoutAFailure() async throws {
        let rig = Rig()
        let (bench, car) = (TwoReceiverSink.bench, TwoReceiverSink.car)
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        try rig.vault.save(networkName: "home", password: "home-pass-1", for: rig.bench)
        rig.phone.join("Car-AP")
        rig.sink.appear(car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(car))
        try await rig.waitUntilStreaming()

        // 下车进门：手机离开车机热点，随即连上家里的 Wi‑Fi（网络一断一通），车机不在了，测试台在。
        let leftAt = rig.clock.now()
        rig.phone.join(nil)
        rig.link.set(.down)
        rig.sink.disappear(car)
        let controller = rig.controller
        try await waitUntil("在等网络回来") {
            guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        rig.clock.advance(by: .seconds(20))
        let back = rig.clock.scheduledCount
        rig.phone.join("home")
        rig.link.set(.up)
        rig.sink.appear(bench)
        // 一次次去连车机都被拒：跨过原 8 次额度（约 23 秒）仍在重连，直到距离开车机热点满两分钟才收。
        var beyondOldCap = ReconnectPolicy()
        beyondOldCap.maxReconnects = 9
        await rig.clock.passEveryBackoff(of: beyondOldCap, since: back)
        await rig.settle()
        let stillActive = await controller.snapshot.session
        XCTAssertNotNil(stillActive, "跨过旧 8 次上限仍在等满两分钟")
        let remaining = leftAt.nanos + CastController.receiverReturnLimit.nanos - rig.clock.now().nanos
        rig.clock.advance(by: TimeSpan(nanos: remaining))
        let notes = rig.notes
        try await waitUntil("等满两分钟期限，这一次结束了") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && notes.notes(about: "cast.end").count == 1
        }
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertNil(snapshot.lastFailure, "出过画面之后只是连不上了：不算失败")
        let ended = try XCTUnwrap(rig.ends.first)
        XCTAssertEqual([ended["cause"], ended["why"]], ["receiverDidNotReturn", "limit"])
        let waited = try XCTUnwrap(ended["waitedMs"].flatMap { Int($0) })
        XCTAssertEqual(waited, 120_000, "从离开车机热点算起等满两分钟")
        let keepAlive = rig.keepAlive
        try await waitUntil("保活停了") { keepAlive.calls == ["willStart", "didEnd"] }

        await rig.settle()
        let later = await rig.snapshot()
        XCTAssertNil(later.session, "测试台在列表里，但上次用的是车机：不自动连")
        XCTAssertEqual(rig.starts.count, 1)
        XCTAssertEqual(rig.sink.connects, ["HU-CAR"])
    }
}

/// 改好 Wi‑Fi、点保存接着重试的那一下，车机不在列表里：填错 Wi‑Fi 的那一次把
/// 手机踢下了车机的网络，车机跟着从列表里没了，原来的「重试」没有目标、什么都不做。现在控制器记着要投的是
/// 哪一台（`castWhenListed`），等它重新出现就开投，最多等 60 秒。
///
/// 时序参照实测记录中的典型节奏：点开始 → 1.7 秒 Wi‑Fi 没了 → 4.3 秒判断线
/// → 16–18 秒这一次结束 → 结束之后 22–25 秒 Wi‑Fi 回来 → 再过不到 2 秒车机又在列表里；若 Wi‑Fi 长时间
/// （例如数分钟后）才回来则触发等待超时。
final class RetryAfterWiFiSaveScenarioTests: XCTestCase {
    private typealias Rig = ScenarioRig
    private static let car = TwoReceiverSink.car

    /// 新车机，名下存着填错的 Wi‑Fi 名称；投它，照实车的时序以「名称对不上」失败，车机也不在列表里了。
    /// 返回时钟停在这一次结束的那一刻。
    private func failWithAWrongNetworkName(_ rig: Rig) async throws {
        try rig.vault.save(networkName: "Car-AP-Typo", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.phone.holdVerdicts()
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(Self.car))
        let (phone, controller) = (rig.phone, rig.controller)
        try await waitUntil("内容源起来了，手机在折腾") { phone.verdictsHeld == 1 }

        // 1.7 秒：手机被带离车机的网络；4.3 秒：判了断线，车机也从列表里没了。
        rig.clock.advance(by: .milliseconds(1700))
        rig.phone.join(nil)
        rig.clock.advance(by: .milliseconds(2600))
        rig.link.set(.down)
        rig.sink.disappear(Self.car)
        try await waitUntil("在等网络回来，车机不在列表里了") {
            let snapshot = await controller.snapshot
            guard case .waitingForLink? = snapshot.session?.phase else { return false }
            return snapshot.receivers.rows.isEmpty
        }
        // 16 秒：内容源说得出原因了，这一次以失败结束。
        rig.clock.advance(by: .milliseconds(11_700))
        rig.phone.releaseVerdicts()
        try await rig.waitUntilEnded(1)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .wifiNameMismatch)
        XCTAssertEqual(snapshot.failedPeer?.identity, "HU-CAR")
        XCTAssertTrue(snapshot.receivers.rows.isEmpty, "失败的那一台不在列表里：原来的「重试」没有目标")
        XCTAssertNil(snapshot.awaitedReceiver)
    }

    private var awaits: (Rig) -> [String] {
        { rig in
            rig.notes.notes(about: "cast.await").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
    }

    /// 改好、存好、重试：这时车机不在列表里——记着它等；Wi‑Fi 回来、车机重新出现的那一下自动开投，带的是
    /// 刚存的那一份，出画面。
    func testTheRetryAfterSavingWaitsForTheCarAndCastsWhenItReappears() async throws {
        XCTAssertEqual(CastController.receiverReappearLimit, .seconds(60))
        let rig = Rig()
        try await failWithAWrongNetworkName(rig)
        let failed = try unwrap(await rig.snapshot().failedPeer)

        // 结束之后 10 秒：用户改好了名称，点保存——界面接着重试。
        rig.clock.advance(by: .seconds(10))
        try rig.vault.save(networkName: "Car-AP", password: nil, for: rig.car)
        await rig.controller.castWhenListed(failed)
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver, AwaitedReceiver(peer: failed, state: .waiting))
        XCTAssertNil(snapshot.session, "没有目标可投：先等着，不是什么都不做，也不是去连一个不在的地址")
        XCTAssertEqual(snapshot.lastFailure?.reason, .wifiNameMismatch, "上一次为什么失败还在")
        XCTAssertEqual(rig.starts.count, 1)

        // 结束之后 22.5 秒：手机自己连回了车机的 Wi‑Fi；再过 1.7 秒车机又在列表里——地址换了，身份没变。
        rig.clock.advance(by: .milliseconds(12_500))
        rig.phone.join("Car-AP")
        rig.link.set(.up)
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .waiting, "网络回来了、车机还没出现：接着等")
        XCTAssertEqual(rig.starts.count, 1)
        rig.clock.advance(by: .milliseconds(1700))
        let moved = DiscoveredPeer(
            id: "192.168.43.7:10930", name: "车机", sinkID: TwoReceiverSink.sinkID, identity: "HU-CAR")
        rig.sink.appear(moved)

        try await rig.waitUntilStreaming()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.awaitedReceiver)
        XCTAssertNil(snapshot.lastEnding, "开始了新的一次：上一次的失败收掉")
        XCTAssertEqual(snapshot.session?.peer.id, "192.168.43.7:10930", "投的是它现在的地址")
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user", "user"], "是用户点的那一下的后续")
        XCTAssertEqual(rig.made.last?.receiver, rig.car)
        XCTAssertEqual(
            rig.made.last?.source.wifi, CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12"),
            "带的是刚存的那一份")
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=appeared waitedMs=14200"])
        XCTAssertEqual(snapshot.lastReceiver?.identity, "HU-CAR")
    }

    /// 等了 60 秒车机仍未出现（例如 Wi‑Fi 数分钟后才回来）：到点，快照里留着「到点了」；之后它再出现
    /// 不自动投，只是那一行可以点了。
    func testAfterSixtySecondsTheWaitIsOverAndALateCarIsNotCastAutomatically() async throws {
        let rig = Rig()
        try await failWithAWrongNetworkName(rig)
        let failed = try unwrap(await rig.snapshot().failedPeer)
        try rig.vault.save(networkName: "Car-AP", password: nil, for: rig.car)
        await rig.controller.castWhenListed(failed)

        rig.clock.advance(by: .milliseconds(59_999))
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .waiting, "差 1 毫秒满 60 秒：还在等")
        rig.clock.advance(by: .milliseconds(1))
        let controller = rig.controller
        try await waitUntil("到点了") { await controller.snapshot.awaitedReceiver?.state == .timedOut }
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.peer.identity, "HU-CAR")
        XCTAssertEqual(snapshot.lastFailure?.reason, .wifiNameMismatch)

        rig.clock.advance(by: .seconds(180))
        rig.phone.join("Car-AP")
        rig.link.set(.up)
        rig.sink.appear(Self.car)
        try await waitUntil("车机又在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "到点之后才出现：不自动投")
        XCTAssertNil(snapshot.awaitedReceiver, "那一行现在可以点了：「到点了」收掉")
        XCTAssertEqual(rig.starts.count, 1)
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=timed_out"])

        // 用户自己点它：照常投，带的是改好的那一份。
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        XCTAssertEqual(rig.made.last?.source.wifi?.networkName, "Car-AP")
    }

    /// 到了点、定时器的那一下还没轮到（App 被挂起过，回来时车机先被重新找到）：照样按到点算，不自动投。
    func testACarFoundAfterTheSixtySecondsIsNotCastEvenBeforeTheTimerHasFired() async throws {
        let rig = Rig(lateTimer: CastController.receiverReappearLimit)
        try await failWithAWrongNetworkName(rig)
        let failed = try unwrap(await rig.snapshot().failedPeer)
        try rig.vault.save(networkName: "Car-AP", password: nil, for: rig.car)
        await rig.controller.castWhenListed(failed)

        rig.clock.advance(by: .seconds(60))
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .waiting, "定时器没响：还记着在等")
        rig.phone.join("Car-AP")
        rig.link.set(.up)
        rig.sink.appear(Self.car)
        try await waitUntil("车机又在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "已经过了 60 秒：不自动投")
        XCTAssertNil(snapshot.awaitedReceiver)
        XCTAssertEqual(rig.starts.count, 1)
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=timed_out"])
    }

    /// 上一回的 60 秒已经响了、那一下还在路上，用户又存了一次（重新等）：迟到的那一下不能把新的这一回判成
    /// 「到点了」。
    func testALateTimerFromAnEarlierWaitDoesNotEndTheNewOne() async throws {
        let rig = Rig(lateTimer: CastController.receiverReappearLimit)
        try await failWithAWrongNetworkName(rig)
        let failed = try unwrap(await rig.snapshot().failedPeer)
        await rig.controller.castWhenListed(failed)
        rig.clock.advance(by: .seconds(59))
        await rig.controller.castWhenListed(failed)
        XCTAssertEqual(rig.lateTimers.heldCount, 2)

        rig.lateTimers.fire(0)
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .waiting, "前一回的定时器迟到：新的这一回接着等")
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=cancelled", "status=waiting"])

        rig.lateTimers.fire(1)
        let controller = rig.controller
        try await waitUntil("新的这一回自己的定时器响了：到点") {
            await controller.snapshot.awaitedReceiver?.state == .timedOut
        }
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.peer.identity, "HU-CAR")
    }

    /// 正等着车机的时候用户点了另一台，上一次投屏收尾收得慢，这工夫里车机出现了：投的是用户刚点的那一台，
    /// 车机不来抢这一下点按。
    func testATapOnAnotherReceiverIsNotStolenByTheAwaitedOneAppearingMeanwhile() async throws {
        let rig = Rig()
        let third = DiscoveredPeer(
            id: "192.0.2.11:10930", name: "另一台", sinkID: TwoReceiverSink.sinkID, identity: "HU-THIRD")
        for key in [rig.bench, rig.car, ReceiverInterfaceSize.key(for: third)] {
            try rig.vault.save(networkName: "home", password: "home-pass-1", for: key)
        }
        rig.phone.join("home")
        rig.sink.appear(TwoReceiverSink.bench)
        rig.sink.appear(third)
        await rig.controller.startDiscovery()
        try await waitUntil("两台都在列表里") { await rig.listed().count == 2 }
        await rig.controller.cast(to: try await rig.row(TwoReceiverSink.bench))
        try await rig.waitUntilStreaming()
        // 投着测试台的时候叫它等车机（车机不在列表里）。
        await rig.controller.castWhenListed(Self.car)
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .waiting)

        rig.phone.holdStops()
        let (controller, phone) = (rig.controller, rig.phone)
        let row = try await rig.row(third)
        let tap = Task { await controller.cast(to: row) }
        // （停它的不止一处：控制器收尾时停一次，编排器被取消时自己也停一次。）
        try await waitUntil("测试台那一次在收尾，收得慢") { phone.stopsHeld >= 1 }
        rig.sink.appear(Self.car)
        try await waitUntil("车机出现在列表里") { await rig.listed().contains("HU-CAR") }
        await rig.settle()
        rig.phone.releaseStops()
        await tap.value

        try await rig.waitUntilStreaming()
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-THIRD", "投的是用户刚点的那一台")
        XCTAssertNil(snapshot.awaitedReceiver)
        XCTAssertEqual(rig.sink.connects, ["HU-BENCH", "HU-THIRD"], "车机没有被连过")
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=cancelled"])
    }

    /// 投着测试台、等着车机；车机出现的那一刻用户正好点了停止，而且他的「停止」排在了「去投车机」那个任务的
    /// 前面：停止算数，不去投车机。原来「去投车机」是到了那个任务里才占位的，排在后面反而盖掉前面的停止——
    /// 用户点了停止，却又投上了。
    ///
    /// 「排在前面」是这样摆出来的：控制器处理车机出现的那条事件时先读一次本机地址，再决定去投；用例在读地址
    /// 的那一下把「停止」排进去，它就先于控制器随后才另起的那个任务。
    ///
    /// 排进去的那个任务要**当场排在控制器自己的队里**：读地址的那一下就在控制器里面（`assumeIsolated` 成立），
    /// 在那里面起的任务跟着控制器走、起的那一刻就排上了，随后控制器另起的那个排在它后面。原来在那一下里直接
    /// 起一个不跟着谁的任务：它得先在别的线程上跑起来、再去排控制器的队，机器一忙就可能排到后面去——那就成了
    /// 「先投了车机、再被停下」，下面核的两句都不成立（挤着跑 160 遍撞到过 1 遍；两种先后产品都是对的，
    /// 是用例没摆成它要的那一种）。
    func testAStopThatGetsInJustAheadOfCastingTheAwaitedReceiverStillWins() async throws {
        let addresses = AddressesThatRunAHook()
        let rig = Rig(localAddresses: addresses)
        for key in [rig.bench, rig.car] {
            try rig.vault.save(networkName: "home", password: "home-pass-1", for: key)
        }
        rig.phone.join("home")
        rig.sink.appear(TwoReceiverSink.bench)
        let controller = rig.controller
        await controller.startDiscovery()
        try await waitUntil("测试台在列表里") { await rig.listed().count == 1 }
        await controller.cast(to: try await rig.row(TwoReceiverSink.bench))
        try await rig.waitUntilStreaming()
        await controller.castWhenListed(Self.car)
        let waiting = await rig.snapshot()
        XCTAssertEqual(waiting.awaitedReceiver?.state, .waiting, "前提——投着测试台，等着车机")

        let stopped = Raised()
        addresses.onNextRead {
            controller.assumeIsolated { controller in
                // （写明任务的类型：不写的话外面这一层的返回值跟着它推，Mac 上的编译器说有歧义。）
                let _: Task<Void, Never> = Task {
                    // 这个任务是跟着控制器走的（头一步就在控制器的队里），不然「排在前面」不成立：核一下。
                    controller.preconditionIsolated()
                    await controller.stopCasting()
                    stopped.raise()
                }
            }
        }
        rig.sink.appear(Self.car)
        try await waitUntil("用户的停止办完了") { stopped.isRaised }
        try await waitUntil("车机出现在列表里") { await rig.listed().contains("HU-CAR") }
        await rig.settle()

        XCTAssertEqual(
            rig.notes.notes(about: "cast.await").map { $0["status"] }, ["waiting", "appeared"],
            "前提——停止是在「车机出现了、决定去投」的那一下排进去的，不是更早")
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "停止算数：没有在投的")
        XCTAssertEqual(rig.sink.connects, ["HU-BENCH"], "车机没有被连过")
        XCTAssertEqual(rig.starts.count, 1, "没有开始第二次投屏")
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
    }

    /// 它就在列表里的时候：和点它一样，当场投，不留「等着」。
    func testAReceiverThatIsListedIsCastAtOnce() async throws {
        let rig = Rig()
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }

        await rig.controller.castWhenListed(Self.car)
        try await rig.waitUntilStreaming()
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.awaitedReceiver)
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user"])
        XCTAssertTrue(awaits(rig).isEmpty, "没有等过")
    }

    /// 等的中途用户改了主意：点了「不等了」、点了停止、点了另一台——都不再等，60 秒的定时器撤掉，那一台之后
    /// 出现也不投。
    func testTheWaitIsCalledOffByStoppingOrByCastingAnotherReceiver() async throws {
        for way in ["stopWaiting", "stopCasting", "castAnother"] {
            let rig = Rig()
            try await failWithAWrongNetworkName(rig)
            let failed = try unwrap(await rig.snapshot().failedPeer)
            try rig.vault.save(networkName: "Car-AP", password: nil, for: rig.car)
            try rig.vault.save(networkName: "home", password: "home-pass-1", for: rig.bench)
            let timersBefore = rig.clock.pendingCount
            await rig.controller.castWhenListed(failed)
            XCTAssertEqual(rig.clock.pendingCount, timersBefore + 1, way)

            switch way {
            case "stopWaiting":
                await rig.controller.stopWaitingForReceiver()
            case "stopCasting":
                await rig.controller.stopCasting()
            default:
                rig.phone.join("home")
                rig.link.set(.up)
                rig.sink.appear(TwoReceiverSink.bench)
                try await waitUntil("测试台出现在列表里") { await rig.listed() == ["HU-BENCH"] }
                await rig.controller.cast(to: try await rig.row(TwoReceiverSink.bench))
                try await rig.waitUntilStreaming()
            }
            var snapshot = await rig.snapshot()
            XCTAssertNil(snapshot.awaitedReceiver, way)
            if way != "castAnother" {
                // （改投另一台的那一种，新的投屏自己会挂别的定时器，数不出来；它的撤没撤看下面「到点也不变」。）
                XCTAssertEqual(rig.clock.pendingCount, timersBefore, "\(way)：60 秒的定时器撤掉了")
            }
            XCTAssertEqual(awaits(rig), ["status=waiting", "status=cancelled"], way)

            let startsBefore = rig.starts.count
            rig.link.set(.up)
            rig.sink.appear(Self.car)
            try await waitUntil("\(way)：车机又在列表里") { await rig.listed().contains("HU-CAR") }
            await rig.settle()
            snapshot = await rig.snapshot()
            XCTAssertEqual(rig.starts.count, startsBefore, "\(way)：那一台出现也不投")
            XCTAssertNil(snapshot.awaitedReceiver, way)
            rig.clock.advance(by: .seconds(61))
            await rig.settle()
            snapshot = await rig.snapshot()
            XCTAssertNil(snapshot.awaitedReceiver, "\(way)：过了 60 秒也不会冒出「到点了」")
            XCTAssertEqual(awaits(rig), ["status=waiting", "status=cancelled"], way)
            await rig.controller.stopCasting()
        }
    }

    /// 再点一次保存重试（又改了一次）：从这一下重新等 60 秒，前一次的定时器撤掉——不会前一次到点把后一次
    /// 判成「到点了」。
    func testAskingAgainRestartsTheSixtySeconds() async throws {
        let rig = Rig()
        try await failWithAWrongNetworkName(rig)
        let failed = try unwrap(await rig.snapshot().failedPeer)
        let timersBefore = rig.clock.pendingCount
        await rig.controller.castWhenListed(failed)
        rig.clock.advance(by: .seconds(40))
        await rig.controller.castWhenListed(failed)
        XCTAssertEqual(rig.clock.pendingCount, timersBefore + 1, "定时器只有后一次的")

        rig.clock.advance(by: .seconds(40))
        await rig.settle()
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .waiting, "离后一次才 40 秒")
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=cancelled", "status=waiting"])
        rig.clock.advance(by: .seconds(20))
        let controller = rig.controller
        try await waitUntil("到点了") { await controller.snapshot.awaitedReceiver?.state == .timedOut }
    }

    /// 等着的这一台正好也是「上次用的」、下线过（两头都想投它）：它出现时只开一次投屏，记成用户点的。
    func testWhenTheAwaitedReceiverIsAlsoTheLastUsedItIsCastOnce() async throws {
        let rig = Rig()
        // 先正常投一次车机、出画面：它成了「上次用的」。
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()
        // 再投一次，这回名称被改错了：失败，车机下线（「出现就自动连」重新上膛）。这一次内容源是先起的（车机
        // 的画面格式记着），它当场就说得出「名称对不上」、这一次跟着收场；编排器那时候还没走到去连车机的话，
        // 就一下都不去连（`SessionCoordinator.connect`：已经被取消了的不连）——连没连过看谁快。下面要数「三次
        // 各连了一次」，所以让内容源等车机连上了再见分晓。
        try rig.vault.save(networkName: "Car-AP-Typo", password: nil, for: rig.car)
        rig.phone.holdVerdicts()
        await rig.controller.cast(to: try await rig.row(Self.car))
        let (phone, sink) = (rig.phone, rig.sink)
        try await waitUntil("内容源起来了、还没见分晓；车机连上了") {
            phone.verdictsHeld == 1 && sink.connects.count == 2
        }
        rig.phone.releaseVerdicts()
        try await rig.waitUntilEnded(2)
        rig.phone.join(nil)
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed().isEmpty }
        let failed = try unwrap(await rig.snapshot().failedPeer)

        try rig.vault.save(networkName: "Car-AP", password: nil, for: rig.car)
        await rig.controller.castWhenListed(failed)
        rig.clock.advance(by: .seconds(20))
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        try await rig.waitUntilStreaming()
        await rig.settle()
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user", "user", "user"], "只开了一次，记成用户点的")
        XCTAssertEqual(rig.made.last?.source.wifi?.networkName, "Car-AP", "带的是改好的那一份")
        XCTAssertEqual(rig.sink.connects, ["HU-CAR", "HU-CAR", "HU-CAR"], "三次投屏各连了一次")
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=appeared waitedMs=20000"])
    }

    /// 「上次用的车机出现就自动连」碰上填错的 Wi‑Fi：失败的那一次把手机踢下车机的网络，车机下线、二十来秒后
    /// 又出现——再自动连一次只会带着同一份错的 Wi‑Fi 再把手机踢下去一次，没完没了。所以没开始成的那一次之后，
    /// 这台再出现不自动连，直到用户自己动手（点它，或者改好 Wi‑Fi 点保存）。
    func testAFailedStartIsNotRetriedAutomaticallyEachTimeTheCarReappears() async throws {
        let rig = Rig()
        // 这台车以前投成过（是「上次用的」），用户停的。
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()
        // 之后这台名下的 Wi‑Fi 名称不对了（车机改了热点名，或者用户改错了）。用户点它：以「名称对不上」失败。
        try rig.vault.save(networkName: "Car-AP-Typo", password: nil, for: rig.car)
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilEnded(2)
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user", "user"])

        // 手机被踢下网络、车机下线；二十来秒后手机自己连回去、车机又出现。来回三次。
        for round in 1...3 {
            rig.phone.join(nil)
            rig.sink.disappear(Self.car)
            try await waitUntil("第 \(round) 回：车机不在列表里了") { await rig.listed().isEmpty }
            rig.clock.advance(by: .seconds(24))
            rig.phone.join("Car-AP")
            rig.sink.appear(Self.car)
            try await waitUntil("第 \(round) 回：车机又在列表里") { await rig.listed() == ["HU-CAR"] }
            await rig.settle()
        }
        XCTAssertEqual(
            rig.starts.map { $0["by"] }, ["user", "user"],
            "没开始成的那一次之后不自动再试：每试一次手机都被踢下网络一次")
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .wifiNameMismatch, "失败的说法还在，等用户去改")

        // 用户改好、点保存接着重试：照常投成；之后「出现就自动连」恢复原样。
        try rig.vault.save(networkName: "Car-AP", password: nil, for: rig.car)
        await rig.controller.castWhenListed(try unwrap(snapshot.failedPeer))
        try await rig.waitUntilStreaming()
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user", "user", "user"])
        rig.phone.join(nil)
        rig.link.set(.down)
        rig.sink.disappear(Self.car)
        let controller = rig.controller
        try await waitUntil("车机下线，这一次在等网络") {
            guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        rig.clock.advance(by: .seconds(121))
        try await rig.waitUntilEnded(3)
        rig.phone.join("Car-AP")
        rig.link.set(.up)
        rig.sink.appear(Self.car)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(rig.starts.last?["by"], "auto", "投成过之后下线再出现：照旧自动连")
    }

    /// 正等着车机重新出现的时候，上次用的另一台（测试台）下线又出现了（「出现就自动连」上着膛）：不自动连它
    /// ——用户明说了要投的是车机，这一下不能被抢走，车机那一头的等待也不能被顺手作废。车机出现时照样投车机。
    func testTheLastUsedReceiverAppearingDoesNotHijackTheWait() async throws {
        let rig = Rig()
        // 测试台投成过、用户停的：它是「上次用的」，还在列表里。
        try rig.vault.save(networkName: "home", password: "home-pass-1", for: rig.bench)
        rig.phone.join("home")
        rig.sink.appear(TwoReceiverSink.bench)
        await rig.controller.startDiscovery()
        try await waitUntil("测试台出现在列表里") { await rig.listed() == ["HU-BENCH"] }
        await rig.controller.cast(to: try await rig.row(TwoReceiverSink.bench))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()
        // 车机：填错 Wi‑Fi 失败、下线；改好点保存，等它重新出现。
        try rig.vault.save(networkName: "Car-AP-Typo", password: "car-pass-12", for: rig.car)
        rig.sink.appear(Self.car)
        try await waitUntil("两台都在列表里") { await rig.listed().count == 2 }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilEnded(2)
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在列表里了") { await rig.listed() == ["HU-BENCH"] }
        let failed = try unwrap(await rig.snapshot().failedPeer)
        try rig.vault.save(networkName: "Car-AP", password: nil, for: rig.car)
        await rig.controller.castWhenListed(failed)

        // 这工夫里测试台下线又出现（它是上次用的，这一下「出现就自动连」本来算数）：不自动连，接着等车机。
        rig.sink.disappear(TwoReceiverSink.bench)
        try await waitUntil("测试台也不在列表里了") { await rig.listed().isEmpty }
        rig.sink.appear(TwoReceiverSink.bench)
        try await waitUntil("测试台又在列表里") { await rig.listed() == ["HU-BENCH"] }
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "正等着车机：不自动连上次用的那一台")
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .waiting, "车机那一头的等待还在")
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user", "user"])

        // 车机出现：投车机。
        rig.clock.advance(by: .seconds(20))
        rig.phone.join("Car-AP")
        rig.sink.appear(Self.car)
        try await rig.waitUntilStreaming()
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user", "user", "user"])
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=appeared waitedMs=20000"])
    }

    /// 等到了点之后（不再自动投那一台了），上次用的那一台下一次再出现（点过停止，满了十分钟）：照旧自动连。
    func testAfterTheWaitTimesOutTheLastUsedReceiverIsAutoConnectedAsBefore() async throws {
        let rig = Rig()
        try rig.vault.save(networkName: "home", password: "home-pass-1", for: rig.bench)
        rig.phone.join("home")
        rig.sink.appear(TwoReceiverSink.bench)
        await rig.controller.startDiscovery()
        try await waitUntil("测试台出现在列表里") { await rig.listed() == ["HU-BENCH"] }
        await rig.controller.cast(to: try await rig.row(TwoReceiverSink.bench))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()

        // 等一台不在列表里的车机，等到了点。
        await rig.controller.castWhenListed(Self.car)
        rig.clock.advance(by: .seconds(60))
        let controller = rig.controller
        try await waitUntil("到点了") { await controller.snapshot.awaitedReceiver?.state == .timedOut }

        rig.sink.disappear(TwoReceiverSink.bench)
        try await waitUntil("测试台不在列表里了") { await rig.listed().isEmpty }
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        rig.sink.appear(TwoReceiverSink.bench)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user", "auto"])
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-BENCH")
        XCTAssertNil(snapshot.awaitedReceiver, "开始了一次投屏：「到点了」收掉")
    }

    /// 正等着的时候点了「取消」：算人工断开。上次用的那一台随后出现——十分钟之内不自动连（原先照「上次用的
    /// 出现就连」自己投起来，刚说了不投）；满了十分钟它再出现，照旧自动连。
    func testCancellingTheWaitHoldsAutoConnectOffForTenMinutes() async throws {
        let rig = Rig()
        try rig.vault.save(networkName: "home", password: "home-pass-1", for: rig.bench)
        rig.phone.join("home")
        rig.sink.appear(TwoReceiverSink.bench)
        await rig.controller.startDiscovery()
        try await waitUntil("测试台出现在列表里") { await rig.listed() == ["HU-BENCH"] }
        await rig.controller.cast(to: try await rig.row(TwoReceiverSink.bench))
        try await rig.waitUntilStreaming()
        // 人走了没点停止，等满两分钟自己收的场：不是人工断开，测试台再出现本来是照旧自动连的。
        try await rig.walkAwayWithoutStopping(from: TwoReceiverSink.bench, endings: 1)

        // 等一台不在列表里的车机，等着的时候点了「取消」。
        await rig.controller.castWhenListed(Self.car)
        let waiting = await rig.snapshot()
        XCTAssertEqual(waiting.awaitedReceiver?.state, .waiting, "前提：正等着")
        await rig.controller.stopWaitingForReceiver()
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=cancelled"])

        // 上次用的那一台回来了：不连，记了为什么。
        rig.phone.join("home")
        rig.link.set(.up)
        rig.sink.appear(TwoReceiverSink.bench)
        try await waitUntil("测试台又在列表里") { await rig.listed() == ["HU-BENCH"] }
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "刚点了取消：不自动连")
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user"])
        let skipped = rig.notes.notes(about: "cast.auto.skipped").map { [$0["why"], $0["after"]] }
        XCTAssertEqual(skipped, [["stopped", "cancel"]])

        // 满了十分钟它再出现：照旧自动连。
        rig.sink.disappear(TwoReceiverSink.bench)
        try await waitUntil("测试台不在列表里了") { await rig.listed().isEmpty }
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        rig.sink.appear(TwoReceiverSink.bench)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user", "auto"])
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-BENCH")
        let released = rig.notes.notes(about: "cast.auto.released").map { [$0["by"], $0["after"]] }
        XCTAssertEqual(released, [["time", "cancel"]])
        await rig.controller.stopCasting()
    }

    /// 「没开始成之后不自动连」只管没开始成的那一台：车机那一次没成，上次用的另一台（测试台）之后下线再
    /// 出现，照旧自动连。
    func testTheHoldOffAfterAFailedStartOnlyAppliesToThatReceiver() async throws {
        let rig = Rig()
        // 测试台投成过、用户停的：它是「上次用的」，还在列表里。
        try rig.vault.save(networkName: "home", password: "home-pass-1", for: rig.bench)
        rig.phone.join("home")
        rig.sink.appear(TwoReceiverSink.bench)
        await rig.controller.startDiscovery()
        try await waitUntil("测试台出现在列表里") { await rig.listed() == ["HU-BENCH"] }
        await rig.controller.cast(to: try await rig.row(TwoReceiverSink.bench))
        try await rig.waitUntilStreaming()
        await rig.controller.stopCasting()
        // 另一台（车机）没填 Wi‑Fi，投一次没开始成。
        rig.sink.appear(Self.car)
        try await waitUntil("两台都在列表里") { await rig.listed().count == 2 }
        await rig.controller.cast(to: try await rig.row(Self.car))
        try await rig.waitUntilEnded(2)
        let failed = await rig.snapshot()
        XCTAssertEqual(failed.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertEqual(failed.failedPeer?.identity, "HU-CAR")

        // 测试台下线再出现——它是上次用的：照旧自动连（不自动连的只是没开始成的那一台）。
        rig.sink.disappear(TwoReceiverSink.bench)
        try await waitUntil("测试台不在列表里了") { await rig.listed() == ["HU-CAR"] }
        rig.sink.appear(TwoReceiverSink.bench)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(rig.starts.map { $0["by"] }, ["user", "user", "auto"])
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-BENCH")
    }

    /// App 被挂起过（去系统设置里待了一分多钟）再回前台：到点的定时器那一下还没轮到，回前台的那一刻就按
    /// 到点算——界面不再写「正在等」，随后重新找到的车机也不自动投。
    func testComingBackToTheForegroundAfterTheSixtySecondsEndsTheWaitAtOnce() async throws {
        let rig = Rig(lateTimer: CastController.receiverReappearLimit)
        try await failWithAWrongNetworkName(rig)
        let failed = try unwrap(await rig.snapshot().failedPeer)
        try rig.vault.save(networkName: "Car-AP", password: nil, for: rig.car)
        await rig.controller.castWhenListed(failed)
        await rig.controller.applicationDidEnterBackground()

        // 还没到点就回来：照样等着。
        rig.clock.advance(by: .seconds(40))
        await rig.controller.applicationWillEnterForeground()
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .waiting, "才 40 秒：回来照样等")
        XCTAssertEqual(awaits(rig), ["status=waiting"])

        // 再出去，过了点才回来。
        await rig.controller.applicationDidEnterBackground()
        rig.clock.advance(by: .seconds(20))
        await rig.controller.applicationWillEnterForeground()
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.awaitedReceiver?.state, .timedOut, "回前台的那一刻就是到点")
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=timed_out"])

        rig.phone.join("Car-AP")
        rig.link.set(.up)
        rig.sink.appear(Self.car)
        try await waitUntil("车机又在列表里") { await rig.listed() == ["HU-CAR"] }
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "到点之后出现的：不自动投")
        XCTAssertEqual(rig.starts.count, 1)
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=timed_out"], "不重复记")
    }

    /// 没在找接收端的时候叫它：顺手开始找（不然它永远不会出现）。
    func testWaitingStartsDiscoveryWhenItIsNotRunning() async throws {
        let rig = Rig()
        try rig.vault.save(networkName: "Car-AP", password: "car-pass-12", for: rig.car)
        rig.phone.join("Car-AP")
        // 发现从没开过；车机其实在线。
        rig.sink.appear(Self.car)
        await rig.controller.castWhenListed(Self.car)
        try await rig.waitUntilStreaming()
        XCTAssertEqual(awaits(rig), ["status=waiting", "status=appeared waitedMs=0"])
    }
}

/// 蓝牙上听到的车机一键开投，控制器这一半（`CastEnvironment.allowsBluetoothCast` 默认为 false，由 App 组合根打开，
/// 入口是首页「蓝牙听到车机」那一组）：蓝牙里拿到了车机热点的名称和密码，手机此刻连着家里的 Wi‑Fi、还开着个人热点。拿一台暂定的
/// 接收端开投 → 内容源先起、带着这一组 Wi‑Fi 请手机去连 → 只认新连上的网络 → 在新网络上找到车机、换成它
/// → 出画面 → 这一组 Wi‑Fi 记到那台车机名下。
///
/// 连通性用的是真的 `LocalLinkMonitor`（网卡脚本化）；蓝牙那一段不在这里（它交给控制器的就是名字和一组 Wi‑Fi）。
final class BluetoothOneTapCastScenarioTests: XCTestCase {
    private static let homeWiFi = LocalAddress(
        interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
    private static let carWiFi = LocalAddress(
        interfaceName: "en0", address: "192.168.43.230", prefixLength: 24)
    private static let hotspot = LocalAddress(
        interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
    private static let car = TwoReceiverSink.car
    private static let fromTheCar = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")

    /// 控制器说「这台车机存了新的热点」的那几回（`CastEnvironment.onCarWiFiSaved`）：哪一台、什么名称。
    private final class SavedCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        var all: [String] { lock.withLock { calls } }
        func add(_ receiver: String, _ name: String) { lock.withLock { calls.append("\(receiver) \(name)") } }
    }

    /// 写得慢的库：`save` 等用例放行才往真的那个库里写（别的原样转过去）。看「存成的那一下」和别的事谁先谁后。
    private final class SlowStore: CarWiFiStore, @unchecked Sendable {
        private let vault: CarWiFiVault
        private let (gate, opener) = AsyncStream<Void>.makeStream()

        init(_ vault: CarWiFiVault) { self.vault = vault }

        func release() { opener.yield() }
        func summaries() async -> [String: CarWiFiSummary] { vault.summaries() }
        func credentials(for receiver: String) async throws -> CarWiFiCredentials? {
            try vault.credentials(for: receiver)
        }
        func save(networkName: String, password: String?, for receiver: String) async throws {
            for await _ in gate { break }
            try vault.save(networkName: networkName, password: password, for: receiver)
        }
        func clear(for receiver: String) async throws { try vault.clear(for: receiver) }
    }

    /// 控制器发出去的快照里最新的那一份（界面看到的就是发出去的，不是控制器手里的）。
    private final class Published: @unchecked Sendable {
        private let lock = NSLock()
        private var last: CastSnapshot?
        private var task: Task<Void, Never>?

        init(_ snapshots: AsyncStream<CastSnapshot>) {
            task = Task { [weak self] in
                for await snapshot in snapshots { self?.lock.withLock { self?.last = snapshot } }
            }
        }

        var latest: CastSnapshot? { lock.withLock { last } }
        func cancel() { task?.cancel() }
    }

    /// 蓝牙连接器的替身，只接控制器自己去叫的那个口子（`HotspotFlow.askCarAndWait`）：被叫了记一笔，停着等用例说
    /// 这一回怎么收的场（真的那一头连车机、问热点要几秒）。车机给了热点的：带着它回控制器开投，答「交出去了」；
    /// 没要到的：答为什么。
    private final class ScriptedBluetoothAsk: @unchecked Sendable {
        enum Ending: Sendable {
            case gives(CarWiFiCredentials)
            /// 把热点交给投屏，可这一回先不收场——它的回话迟到的那一种；之后说 `answersLate` 它才回来。
            case givesAndAnswersLater(CarWiFiCredentials)
            case answersLate
            case fails(BluetoothCarConnection.Failure)
            /// 没起来、或者中途被收了（已经有一回在办、另一次投屏开始了……）：不算没成。
            case callsOff
        }

        private let lock = NSLock()
        private weak var controller: CastController?
        /// 每一回各有自己的一条：先后两回都没收场的时候，说得清哪一句是给哪一回的。
        private var endings: [AsyncStream<Ending>.Continuation] = []

        var asks: Int { lock.withLock { endings.count } }
        /// 已经收了场（`ask()` 返回了）的有几回。「那一头收场之后什么都不该发生」的用例先等到它，再看。
        var answered: Int { lock.withLock { returned } }
        private var returned = 0
        func attach(_ controller: CastController) { lock.withLock { self.controller = controller } }

        /// 第 `number` 回（从 1 起）这样收场；不给就是最近起的那一回。
        func ends(_ how: Ending, ask number: Int? = nil) {
            let ending = lock.withLock { number.map { endings[$0 - 1] } ?? endings.last }
            ending?.yield(how)
        }

        func ask() async -> BluetoothCarAskOutcome {
            defer { lock.withLock { returned += 1 } }
            let (mine, ending) = AsyncStream<Ending>.makeStream()
            let controller = lock.withLock { () -> CastController? in
                endings.append(ending)
                return self.controller
            }
            var answer: BluetoothCarCastAnswer?
            for await how in mine {
                switch how {
                case .fails(let failure):
                    return .failed(failure)
                case .gives(let wifi):
                    answer = await controller?.castToCarHeardOverBluetooth(
                        named: "车机", wifi: wifi, via: TwoReceiverSink.sinkID)
                    return answer == .taken ? .handed : .failed(.interrupted)
                case .givesAndAnswersLater(let wifi):
                    answer = await controller?.castToCarHeardOverBluetooth(
                        named: "车机", wifi: wifi, via: TwoReceiverSink.sinkID)
                case .answersLate:
                    return answer == .taken ? .handed : .failed(.interrupted)
                case .callsOff:
                    return .calledOff
                }
            }
            return .calledOff
        }
    }

    /// 用例说了算的配件证书：此刻是什么情形、被问过几回。
    private final class Identity: @unchecked Sendable {
        private let lock = NSLock()
        private var status = AccessoryIdentityStatus.bundled
        private var asked = 0
        var reads: Int { lock.withLock { asked } }
        func set(_ status: AccessoryIdentityStatus) { lock.withLock { self.status = status } }
        func read() -> AccessoryIdentityStatus {
            lock.withLock {
                asked += 1
                return status
            }
        }
    }

    /// 用例说了算的一个开关：此刻蓝牙里听不听得到车机。
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isHeard: Bool { lock.withLock { value } }
        func set(_ heard: Bool) { lock.withLock { value = heard } }
    }

    private struct Rig: Sendable {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let phone = Phone()
        let sink = TwoReceiverSink()
        let made = Made()
        let saved = SavedCalls()
        /// 给了 `autoAsks` 才会被叫：控制器不等用户点、自己经蓝牙向车机要的那几回。
        let bluetooth = ScriptedBluetoothAsk()
        /// 给了 `flow` 才会被问：此刻蓝牙里听不听得到车机（`HotspotFlow.carIsHeard`）。默认听不到。
        let heard = Heard()
        /// 控制器说「经蓝牙要到热点的那一次，在那个网络上找到了这台车机」的那几声（`bluetoothCarLocated`）。
        let located = SavedCalls()
        /// 给了 `flow` 才会被叫：控制器说「经蓝牙向车机要热点」的那几回（`HotspotFlow.askCar`）。
        let asks = SavedCalls()
        /// 给了 `flow` 才会被叫：控制器说「要着的那一回停掉」的那几回（`HotspotFlow.stopAsking`）。
        let stops = SavedCalls()
        /// 给了 `flow` 才会记：控制器对蓝牙那一头说的「App 在前台了」（`HotspotFlow.appIsInFront`）和「去要」
        /// （`askCar`），照先后。
        let said = SavedCalls()
        /// 给了 `flow` 才会被叫：控制器每回经蓝牙去要之前说的「这一回只连哪一台」（`HotspotFlow.aim`）——记的是
        /// 那一台设备的摘要，不点名的记 `anyone`。
        let aims = SavedCalls()
        /// 控制器说「开投了」「这一次投屏收场了」的那几声（`CastEnvironment.castBegan` / `castEnded`），按先后。
        let hooks = SavedCalls()
        let addresses = VirtualLocalAddresses([homeWiFi, hotspot])
        let monitor: LocalLinkMonitor
        let vault: CarWiFiVault
        /// 给了 `slowSaves` 才有：控制器往库里存要等它放行。
        let slow: SlowStore?
        let controller: CastController

        /// - Parameter flow: 接上新的连接流程（`CastEnvironment.hotspotFlow`，和 App 的组合根一样从库里问），控制器
        ///   也读得到手机此刻的地址（看手机在不在车机的网段上、个人热点开没开）。
        /// - Parameter withoutVault: 组合根没把热点库交给控制器（`CastEnvironment.carWiFi` 空着）。
        /// - Parameter autoAsks: 连「等它收了场才回来」的那个口子也接上（`HotspotFlow.askCarAndWait`；要先给 `flow`）。
        /// - Parameter blocksAutoConnect: 组合根说这一台现在点开始不能直接投、为什么（`autoConnectBlocker`）。
        /// - Parameter scans: 运行环境给了本机地址表——接收端种类应要求「找一遍」的那一手才用得上（App 里是给了的）。
        /// - Parameter secondProtocol: 另有一种投屏协议可选（设置里换得了）。
        /// - Parameter identity: 配件证书此刻的情形由用例说（`CastEnvironment.accessoryIdentity`）。
        init(
            enabled: Bool = true, slowSaves: Bool = false, flow: Bool = false,
            store: InMemoryKeyValueStore? = nil, withoutVault: Bool = false, autoAsks: Bool = false,
            blocksAutoConnect: String? = nil, scans: Bool = false, listsCars: Bool = false,
            secondProtocol: Bool = false, identity: (@Sendable () -> AccessoryIdentityStatus)? = nil
        ) {
            let (notes, phone, made, clock) = (self.notes, self.phone, self.made, self.clock)
            let monitor = LocalLinkMonitor(addresses: addresses, clock: clock, notes: notes)
            self.monitor = monitor
            let vault = CarWiFiVault(storage: Keychain().storage, notes: notes)
            self.vault = vault
            // 和 App 的组合根要做的一样：这一次带了临时的 Wi‑Fi 就用它（覆盖值），不查存着的。
            let option = SourceOption(
                id: ScriptedCarInterface.sourceID,
                makeFor: { request in
                    let wifi = CarWiFiForCast.credentials(
                        for: request.receiverKey, in: vault, forThisCast: request.wifiForThisCast,
                        notes: notes)
                    let source = ScriptedCarInterface(
                        wifi: wifi, phone: phone, joinsWiFiFirst: request.joinsWiFiFirst)
                    made.add(request.receiverKey, source)
                    return source
                })
            var environment = CastEnvironment(
                runtime: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                    connectivity: monitor, localAddresses: scans ? addresses : nil, notes: notes),
                sinks: secondProtocol ? [sink, IdleSink()] : [sink], sources: [option],
                store: store ?? InMemoryKeyValueStore(), localAddresses: flow ? addresses : nil)
            environment.allowsBluetoothCast = enabled
            environment.accessoryIdentity = identity
            if flow {
                var askCarAndWait: (@Sendable () async -> BluetoothCarAskOutcome)?
                if autoAsks { askCarAndWait = { [bluetooth] in await bluetooth.ask() } }
                environment.hotspotFlow = CarWiFiForCast.hotspotFlow(
                    vault: vault, override: nil, castsOverWiFi: { _ in true },
                    aim: { [aims] aim in
                        let strictly = aim?.mayStandIn == false ? " strictly" : ""
                        aims.add("only", (aim?.only.device ?? "anyone") + strictly)
                    },
                    askCar: { [asks, said] in
                        asks.add("car", "asked")
                        said.add("car", "asked")
                    },
                    stopAsking: { [stops] in stops.add("car", "stop") }, askCarAndWait: askCarAndWait,
                    carIsHeard: { [heard] in heard.isHeard },
                    appIsInFront: { [said] in said.add("app", "in front") })
            }
            let slow = slowSaves ? SlowStore(vault) : nil
            self.slow = slow
            if !withoutVault { environment.carWiFi = slow ?? vault }
            environment.onCarWiFiSaved = { [saved] receiver, name in saved.add(receiver, name) }
            environment.castBegan = { [hooks] in hooks.add("cast", "began") }
            environment.castEnded = { [hooks] in hooks.add("cast", "ended") }
            environment.bluetoothCarLocated = { [located] receiver in located.add(receiver, "located") }
            if let blocksAutoConnect { environment.autoConnectBlocker = { _, _ in blocksAutoConnect } }
            // 首页那张车机清单给这一种协议拼（App 的组合根是这样接的）。
            if listsCars { environment.carListProtocols = [BluetoothOneTapCastScenarioTests.car.sinkID] }
            controller = CastController(environment)
            bluetooth.attach(controller)
        }

        func snapshot() async -> CastSnapshot { await controller.snapshot }
        /// 每一次开投是谁起的（`cast.start by=`）。
        var starts: [String?] { notes.notes(about: "cast.start").map { $0["by"] } }
        /// 试投的那几笔，不带是第几次。
        var probes: [String] {
            notes.notes(about: "cast.probe").map { note in
                note.fields.filter { $0.name != "n" }.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        /// 自动再试的那几笔（`cast.retry`）。
        var retries: [String] {
            notes.notes(about: "cast.retry").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        /// 控制器自己经蓝牙向车机要的那几笔。
        var autoAsks: [String] {
            notes.notes(about: "cast.auto.ask").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        var stages: [String] {
            notes.notes(about: "ble.cast.stage").map { note in
                note.fields.map { $0.name == "stage" ? $0.value : "\($0.name)=\($0.value)" }.joined(
                    separator: " ")
            }
        }
        var scopes: [String] { notes.notes(about: "link.scope").compactMap { $0["via"] } }
        var ends: [DiagnosticNote] { notes.notes(about: "cast.end") }

        /// 手机连上了车机的 Wi‑Fi（内容源请它去连的）：网卡换到车机的网段。
        func phoneArrivesOnTheCarWiFi() {
            addresses.set([carWiFi, hotspot])
            monitor.recheck()
        }

        func settle() async {
            for _ in 0..<300 { await Task.yield() }
        }
    }

    /// 组合根没把热点库交给控制器（`CastEnvironment.carWiFi` 空着——真 App 里漏过这一行）：蓝牙里拿到的那一组没处存。
    /// 照样投，可要记一笔 `ble.cast.saved ok=0 why=no_store`，不能一声不吭：不记的话记录里什么都没有，看不出是
    /// 没走到「存」那一步、还是走到了没处存。
    func testWithoutAVaultTheHotspotFromTheCarIsNotSavedAndThatIsNoted() async throws {
        let rig = Rig(withoutVault: true)
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let (controller, phone, notes) = (rig.controller, rig.phone, rig.notes)
        await controller.startDiscovery()
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("请手机去连；在等车机的网络") {
            guard phone.joined == Self.fromTheCar.networkName else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("网络来了，在找车机") { rig.stages.last?.hasPrefix("wifi_joined") == true }
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }

        let saved = notes.notes(about: "ble.cast.saved").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(saved, ["ok=0 why=no_store"], "没处存：记一笔，只记一笔（找到车机的那一下）")
        XCTAssertEqual(rig.vault.summaries(), [:])
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.carWiFiSaves, 0)
        await controller.stopCasting()
    }

    /// 在车机的网上找到的是一台「扫描整个网段」找到的车机（没有身份、认不出是哪一台）：照样投，可车机在蓝牙里给的
    /// 热点不往它名下记——记了就会被下一台扫描到的拿去用。记一笔 `ble.cast.saved ok=0 why=scanned`；库里没多
    /// 东西，也没人被告知「存了」。
    func testTheHotspotFromTheCarIsNotSavedUnderACarFoundByScanning() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let (controller, phone, notes) = (rig.controller, rig.phone, rig.notes)
        await controller.startDiscovery()
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("请手机去连；在等车机的网络") {
            guard phone.joined == Self.fromTheCar.networkName else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("网络来了，在找车机") { rig.stages.last?.hasPrefix("wifi_joined") == true }
        rig.sink.appear(
            DiscoveredPeer(id: Self.car.id, name: "车机", sinkID: TwoReceiverSink.sinkID, origin: .probed))
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }

        let saved = notes.notes(about: "ble.cast.saved").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(saved, ["ok=0 why=scanned"])
        XCTAssertEqual(rig.vault.summaries(), [:])
        XCTAssertEqual(rig.saved.all, [], "没存：不说「这台车机存了新的热点」")
        XCTAssertEqual(rig.located.all, [], "认不出是哪一台：也不告诉蓝牙那一头")
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.carWiFiSaves, 0)
        await controller.stopCasting()
    }

    /// 蓝牙那一种投屏开投时还不知道是哪一台车机（内容源先起、后找车机）：屏幕 DPI 读不到它名下配的。
    /// **这是现在的样子，不是该有的样子**——这一版只把它记下来：找到的车机名下配的和这一次用的不一样，记一笔
    /// `ble.cast.unapplied`（不带是哪一台、配的多少）；一样的（都没配）不记。
    func testWhatTheCarKeepsIsNotUsedByACastStartedOverBluetoothAndThatIsNoted() async throws {
        let unapplied = { (rig: Rig) in
            rig.notes.notes(about: "ble.cast.unapplied").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        // 车机名下什么都没配：这一次用的（默认的）和它的一样，不记。
        let plain = Rig()
        defer { plain.monitor.stop() }
        try await castOverBluetoothAndFindTheCar(plain)
        XCTAssertEqual(unapplied(plain), [])
        await plain.controller.stopCasting()

        // 给这台车机单独配了屏幕 DPI，再从蓝牙开投、找到的正是它。
        let rig = Rig()
        defer { rig.monitor.stop() }
        await rig.controller.setInterfaceSize(.dotsPerInch(160), for: Self.car)
        try await castOverBluetoothAndFindTheCar(rig)
        XCTAssertEqual(unapplied(rig), ["n=1 what=dpi"])
        // 现在的样子：造内容源时带的是暂定那一台的键（没有身份的共用那一把）。
        XCTAssertEqual(rig.made.last?.receiver, "\(TwoReceiverSink.sinkID.raw)|")
        for secret in ["HU-CAR", "160"] {
            XCTAssertFalse(unapplied(rig).joined().contains(secret), secret)
        }
        await rig.controller.stopCasting()
    }

    /// 从家里的 Wi‑Fi 上经蓝牙开投、手机连上车机的热点、在上面找到车机、出了画面。
    private func castOverBluetoothAndFindTheCar(_ rig: Rig) async throws {
        rig.phone.join("home")
        let (controller, phone) = (rig.controller, rig.phone)
        await controller.startDiscovery()
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("请手机去连；在等车机的网络") {
            guard phone.joined == Self.fromTheCar.networkName else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("网络来了，在找车机") { rig.stages.last?.hasPrefix("wifi_joined") == true }
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
    }

    func testFromHomeWiFiToACastOnTheCarWithItsWiFiSavedUnderTheRealCar() async throws {
        XCTAssertEqual(CastController.bluetoothJoinLimit, .seconds(30))
        XCTAssertEqual(CastController.bluetoothLocateLimit, .seconds(20))
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let (controller, phone, made) = (rig.controller, rig.phone, rig.made)
        // 家里的测试台在列表里（手机这时在家里的 Wi‑Fi 上）。
        rig.sink.appear(TwoReceiverSink.bench)
        await controller.startDiscovery()
        try await waitUntil("测试台在列表里") { await controller.snapshot.receivers.rows.count == 1 }

        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken, "这一次投屏开始了")
        // 内容源先起来了（不等接收端），带的是蓝牙里拿到的那一组，手机被请去连车机的 Wi‑Fi；连接收端的那一头
        // 在等车机的网络（家里的 Wi‑Fi 和个人热点都不算）。两头各走各的，谁先到说不准：两样都等到。
        try await waitUntil("内容源先起来、请手机去连；在等车机的网络") {
            guard phone.joined == "Car-AP" else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.origin, .bluetooth, "这时候是暂定的那一台")
        XCTAssertEqual(snapshot.session?.peer.name, "蓝牙里听到的车机")
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar)
        XCTAssertEqual(made.last?.source.joinsWiFiFirst, true)
        XCTAssertEqual(rig.sink.connects, [], "还没去连谁")

        // 4 秒后手机在车机的网络上了（测试台够不着了，可没人说它下线：旧的那一行还在表里）；再过 1 秒车机在
        // 这个网络上被找到。找到的得是车机，不能是表里留着的测试台。
        rig.clock.advance(by: .seconds(4))
        rig.sink.vanishSilently(TwoReceiverSink.bench)
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("网络来了，在找车机") { rig.stages.last == "wifi_joined afterMs=4000" }
        rig.clock.advance(by: .seconds(1))
        rig.sink.appear(Self.car)

        // 在车机给的那个网络上找到车机的那一下，那一组 Wi‑Fi 就记到它名下了，不等出画面：这一次要是在出画面
        // 之前没成，首页留下的是真的那一台，名下没有 Wi‑Fi 会叫人去填——而热点是车机刚在蓝牙里给的。
        let savedAtOnce = rig.notes
        try await waitUntil("找到车机的那一下就记了") {
            savedAtOnce.notes(about: "ble.cast.saved").count == 1
        }
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR", "这一次投屏的接收端换成了网络上找到的那一台")
        XCTAssertEqual(snapshot.session?.peer.origin, .announced)
        XCTAssertEqual(rig.sink.connects, ["HU-CAR"])
        XCTAssertEqual(made.count, 1, "先起的那一个接上了，没有重起")
        XCTAssertEqual(
            rig.stages,
            [
                "joining_wifi joinLimitMs=30000 locateLimitMs=20000", "wifi_joined afterMs=4000",
                "car_located afterMs=1000 by=browse",
            ], "开头那一笔带着这一版的两个时限")
        XCTAssertEqual(rig.scopes, ["new", "en0"])
        XCTAssertEqual(snapshot.lastReceiver?.identity, "HU-CAR", "「上次用的」记的是真的那一台")

        // 出了画面：那一组 Wi‑Fi 记到真车机名下；暂定的那一台名下什么都没有。
        let (vault, notes) = (rig.vault, rig.notes)
        let carKey = ReceiverInterfaceSize.key(for: Self.car)
        try await waitUntil("Wi‑Fi 记下了") { notes.notes(about: "ble.cast.saved").count == 1 }
        XCTAssertEqual(notes.notes(about: "ble.cast.saved").first?["ok"], "1")
        XCTAssertEqual(try vault.credentials(for: carKey), Self.fromTheCar)
        XCTAssertEqual(vault.summaries().keys.sorted(), [carKey])
        // 蓝牙那一头也被告知了一声：找到的是哪台车机（它拿这一声记一笔核对）。
        XCTAssertEqual(rig.located.all, ["\(carKey) located"])

        // 之后就是一次平常的投屏：停得掉，放开网卡。
        await controller.stopCasting()
        XCTAssertEqual(rig.scopes, ["new", "en0", "any"])
        XCTAssertEqual(rig.ends.map { $0["cause"] }, ["stoppedInApp"])
    }

    /// 30 秒里手机没连上车机的 Wi‑Fi（系统不肯连、密码不对连不上……）：这一次以失败结束，内容源停了，什么都
    /// 没记。家里的 Wi‑Fi 一直在也不算数。
    func testWhenThePhoneNeverArrivesOnTheCarWiFiTheCastFailsAndNothingIsSaved() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let controller = rig.controller
        let asked = rig.clock.scheduledCount
        await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: CarWiFiCredentials(networkName: "Car-AP", password: "wrong"),
            via: TwoReceiverSink.sinkID)
        let made = rig.made
        try await waitUntil("内容源起来过") { made.count == 1 }
        try await waitUntil("在等车机的网络") {
            guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        // 等手机连上车机 Wi‑Fi 的那只时限：等它挂上（快照里「在等网络」那一下比它早），正好拨过它。
        let notes = rig.notes
        await rig.clock.pass(ControllerLimits.bluetoothJoin, armedSince: asked, "等手机连上车机的 Wi‑Fi，只等到时限")
        try await waitUntil("这一次投屏结束了") { notes.notes(about: "cast.end").count == 1 }
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertNotNil(snapshot.lastFailure, "算失败")
        XCTAssertEqual(rig.ends.first?["afterMs"], "30000", "等满了 30 秒，到时限就收")
        XCTAssertEqual(rig.sink.connects, [])
        XCTAssertTrue(rig.vault.summaries().isEmpty, "没出画面：什么都不记")
        XCTAssertTrue(notes.notes(about: "ble.cast.saved").isEmpty)
        // 暂定的那一台（蓝牙上听到的、还没在网络上找到）名下不存「不自动连」：列表里永远不会有它。
        XCTAssertTrue(notes.notes(about: "cast.auto.held").isEmpty)
        XCTAssertEqual(snapshot.autoConnectHolds, [:])
        try await waitUntil("内容源停了") { made.last?.source.isStopped == true }
        XCTAssertEqual(rig.scopes, ["new", "any"])
    }

    /// 点的时候手机本来就连在车机的热点上（用户自己的车、记过的网，系统早就自动连上了），只是车机还没在网络上
    /// 露面：系统不会为一个已经连着的网络再连一次，「新连上的网络」等不来。车机一在网络上出现就认出来——
    /// 不干等 30 秒，照常找到它、连、出画面、记下 Wi‑Fi。钟一下都没拨。
    func testWhenThePhoneIsAlreadyOnTheCarWiFiTheCastGoesAheadOnceTheCarShowsUpThere() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("Car-AP")
        rig.phoneArrivesOnTheCarWiFi()
        let (controller, made) = (rig.controller, rig.made)
        await controller.startDiscovery()
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("内容源先起来了；在等网络——此刻连着的不算") {
            guard made.count == 1 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(rig.scopes, ["new"])
        XCTAssertEqual(rig.stages, ["joining_wifi joinLimitMs=30000 locateLimitMs=20000"])

        // 车机在网络上露面了（蓝牙里请过它，投屏那一头这才起来）：它就在手机现在连着的网上。
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        XCTAssertEqual(snapshot.session?.peer.origin, .announced)
        XCTAssertEqual(rig.sink.connects, ["HU-CAR"])
        XCTAssertEqual(made.count, 1, "先起的那一个接上了，没有重起")
        XCTAssertEqual(
            rig.stages,
            [
                "joining_wifi joinLimitMs=30000 locateLimitMs=20000", "already_on_car_wifi afterMs=0",
                "wifi_joined afterMs=0", "car_located afterMs=0 by=browse",
            ], "认出来「本来就在车机的网上」记一笔，之后和连上新网络的那一种一样")
        XCTAssertEqual(rig.scopes, ["new", "en0"])

        // 出了画面：那一组 Wi‑Fi 记到车机名下。之后是一次平常的投屏。
        let (vault, notes) = (rig.vault, rig.notes)
        try await waitUntil("Wi‑Fi 记下了") { notes.notes(about: "ble.cast.saved").count == 1 }
        XCTAssertEqual(notes.notes(about: "ble.cast.saved").first?["ok"], "1")
        XCTAssertEqual(try vault.credentials(for: ReceiverInterfaceSize.key(for: Self.car)), Self.fromTheCar)
        await controller.stopCasting()
        XCTAssertEqual(rig.scopes, ["new", "en0", "any"])
        XCTAssertEqual(rig.ends.map { $0["cause"] }, ["stoppedInApp"])
    }

    /// 先起的内容源早早放弃了（真的车载界面有自己的早判时限：车机的热点起得慢，它先判了「Wi‑Fi 名称对不上」），
    /// 手机随后才连上车机的网、车机也找到了：这一次不因此判失败——新起一个内容源接着投。平常的投屏里这两种
    /// 原因是「再试也一样」、当场结束；蓝牙这一种 Wi‑Fi 是车机刚给的，不这样。
    func testAnEarlySourceThatGaveUpOnTheWiFiTooSoonDoesNotFailACastThatThenGetsThere() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        rig.phone.failTheNextStart(saying: .wifiNameMismatch)
        let (controller, made) = (rig.controller, rig.made)
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("先起的那一个试过了、没起来；这一次还在等网络") {
            guard made.count == 1, made.last?.source.startsTried == 1 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }

        // 手机这才连上车机的网（系统自己连上的），车机在这个网上。
        rig.phone.join("Car-AP")
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("网络来了，在找车机") { rig.stages.last == "wifi_joined afterMs=0" }
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(made.count, 2, "先起的那一个用不上：新起了一个")
        XCTAssertEqual(rig.sink.connects, ["HU-CAR"])
        XCTAssertEqual(
            rig.notes.notes(about: "cast.source.attach").map { [$0["outcome"], $0["reason"]] },
            [["restarted", "failed"]], "是新起，不是放弃")
        await controller.stopCasting()
        XCTAssertEqual(rig.ends.map { $0["cause"] }, ["stoppedInApp"])
    }

    /// 等的工夫里列表里先冒出来一台别的网络里留下的（和手机哪一块网卡都不同网段，随后够不着了、那一行还留着），
    /// 再是车机：前一台不认，轮到车机照样认——不因为排在前面的那一台不算数，就不看后面的。
    func testAStaleReceiverListedAheadOfTheCarDoesNotKeepTheCarFromBeingRecognised() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("Car-AP")
        rig.phoneArrivesOnTheCarWiFi()
        let (controller, made) = (rig.controller, rig.made)
        await controller.startDiscovery()
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("内容源先起来了；在等网络") {
            guard made.count == 1 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        rig.sink.appear(TwoReceiverSink.bench)
        try await waitUntil("别处的那一台在列表里了") { await controller.snapshot.receivers.rows.count == 1 }
        XCTAssertEqual(
            rig.stages, ["joining_wifi joinLimitMs=30000 locateLimitMs=20000"], "它不在手机现在的网上：不认")
        rig.sink.vanishSilently(TwoReceiverSink.bench)

        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.sink.connects, ["HU-CAR"], "连的是车机")
        XCTAssertEqual(
            Array(rig.stages.prefix(2)),
            ["joining_wifi joinLimitMs=30000 locateLimitMs=20000", "already_on_car_wifi afterMs=0"])
        await controller.stopCasting()
    }

    /// 手机本来就在车机的热点上，车机在这一次开始之前就已经在列表里（它在「用户点了」和「蓝牙里拿到热点」
    /// 之间露的面——开始时就在的不算「新出现」，上面那一条认不出来）：内容源说手机连进来了，网络就算到位，
    /// 不干等 30 秒——照常找到车机、连、出画面。钟一下都没拨。
    func testOnceThePhoneConnectsTheNetworkIsInPlaceEvenIfTheCarWasListedBeforeTheCastBegan() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("Car-AP")
        rig.phoneArrivesOnTheCarWiFi()
        let (controller, made) = (rig.controller, rig.made)
        rig.sink.appear(Self.car)
        await controller.startDiscovery()
        try await waitUntil("它在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("内容源先起来了；在等网络——此刻连着的不算，列表里原有的也不算") {
            guard made.count == 1 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(rig.stages, ["joining_wifi joinLimitMs=30000 locateLimitMs=20000"])
        XCTAssertEqual(rig.sink.connects, [])

        try XCTUnwrap(made.last).source.thePhoneConnects()
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        XCTAssertEqual(rig.sink.connects, ["HU-CAR"])
        XCTAssertEqual(made.count, 1, "先起的那一个接上了，没有重起")
        XCTAssertEqual(
            rig.stages,
            [
                "joining_wifi joinLimitMs=30000 locateLimitMs=20000", "phone_connected afterMs=0",
                "wifi_joined afterMs=0", "car_located afterMs=0 by=browse",
            ], "手机连进来了记一笔，之后和连上新网络的那一种一样")
        XCTAssertEqual(rig.scopes, ["new", "any", "en0"], "先是哪一块都算，找到车机之后认定它那一块")
        await controller.stopCasting()
        XCTAssertEqual(rig.ends.map { $0["cause"] }, ["stoppedInApp"])
    }

    /// 手机在车机的热点上、也连进来了，可车机一直没在网络上露面（车机上的投屏应用没开）：不再等满 30 秒说
    /// 「手机没有可用的网络」——网是到位了的；找车机找满 20 秒，以「连不上车机」结束。
    func testWhenThePhoneConnectsButTheCarNeverShowsUpTheCastEndsSayingTheCarWasNotFound() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("Car-AP")
        rig.phoneArrivesOnTheCarWiFi()
        let (controller, made, clock) = (rig.controller, rig.made, rig.clock)
        await controller.startDiscovery()
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("内容源先起来了；在等网络") {
            guard made.count == 1 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        let mark = clock.scheduledCount
        try XCTUnwrap(made.last).source.thePhoneConnects()
        let armed = await clock.newTimer(since: mark, lasting: CastController.bluetoothLocateLimit)
        XCTAssertTrue(armed, "网络到位了：开始找车机，挂上了找它的时限")
        XCTAssertEqual(
            rig.stages,
            [
                "joining_wifi joinLimitMs=30000 locateLimitMs=20000", "phone_connected afterMs=0",
                "wifi_joined afterMs=0",
            ])

        clock.advance(by: CastController.bluetoothLocateLimit)
        let notes = rig.notes
        try await waitUntil("找满了：这一次投屏结束了") { notes.notes(about: "cast.end").count == 1 }
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(
            snapshot.lastEnding?.failure?.reason, .receiverUnreachable, "说的是没找到车机，不是手机没有网络")
        XCTAssertEqual(rig.stages.last, "fallback reason=car_not_found afterMs=20000 asked=1")
        XCTAssertEqual(rig.ends.first?["afterMs"], "20000", "20 秒，不是 30 秒")
        XCTAssertEqual(rig.sink.connects, [])
    }

    /// 网络已经等到了（网卡换了地址看出来的）之后内容源才说手机连进来了：这一声不再算数——不多记一笔，判通断
    /// 认定的那块网卡也不动。
    func testThePhoneConnectingAfterTheNetworkWasAlreadyJoinedChangesNothing() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let (controller, made) = (rig.controller, rig.made)
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("内容源先起来了；在等网络") {
            guard made.count == 1 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("网络来了，在找车机") { rig.stages.last == "wifi_joined afterMs=0" }
        XCTAssertEqual(rig.scopes, ["new", "en0"])

        try XCTUnwrap(made.last).source.thePhoneConnects()
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(
            rig.stages,
            [
                "joining_wifi joinLimitMs=30000 locateLimitMs=20000", "wifi_joined afterMs=0",
                "car_located afterMs=0 by=browse",
            ], "没有 `phone_connected`：网络是等来的")
        XCTAssertEqual(rig.scopes, ["new", "en0"], "认定的还是等来的那块网卡")
        await controller.stopCasting()
    }

    /// 蓝牙给的那一组 Wi‑Fi 在车机给的网络上找到车机的那一下就记到它名下，不等出画面：这一次
    /// 要是在出画面之前没成、被停了，首页留下的是真的那一台——名下已经有 Wi‑Fi，不会叫人去「设置车机热点」
    /// （热点是车机刚在蓝牙里给的）。还没找到车机的时候什么都不记。
    ///
    /// **存成的那一下界面要知道**：库里的东西不在快照里，界面手里那一份是自己读来放着的
    /// ——快照里 `carWiFiSaves` 加一，它看到这个数变了就重读；同一下照「用户在表单里存了一遍」那样说一声
    /// （`onCarWiFiSaved`：放开「名称对不上」的按住、清掉记着的旧网段）。
    func testTheWiFiTheCarGaveIsSavedOnceTheCarIsLocatedBeforeAnyPicture() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let (controller, made, notes, vault) = (rig.controller, rig.made, rig.notes, rig.vault)
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("内容源先起来了；在等网络") {
            guard made.count == 1 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertTrue(vault.summaries().isEmpty, "还没找到车机：什么都没记")
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("网络来了，在找车机") { rig.stages.last == "wifi_joined afterMs=0" }
        XCTAssertTrue(notes.notes(about: "ble.cast.saved").isEmpty, "连上了网、还没找到车机：不记")
        let before = await controller.snapshot.carWiFiSaves
        XCTAssertEqual(before, 0)
        XCTAssertEqual(rig.saved.all, [])

        // 车机在那个网络上露面了，可连不上它（连的那一下被拒）：这一次出不了画面。
        rig.sink.refuseConnects()
        rig.sink.appear(Self.car)
        try await waitUntil("找到车机了") { rig.stages.last == "car_located afterMs=0 by=browse" }
        try await waitUntil("那一组 Wi‑Fi 记下了，快照里那个数跟着加了一") {
            await controller.snapshot.carWiFiSaves == 1
        }
        let snapshot = await controller.snapshot
        XCTAssertFalse(isStreaming(snapshot), "前提：还没出画面")
        XCTAssertEqual(notes.notes(about: "ble.cast.saved").map { $0["ok"] }, ["1"])
        let carKey = ReceiverInterfaceSize.key(for: Self.car)
        XCTAssertEqual(try vault.credentials(for: carKey), Self.fromTheCar)
        XCTAssertEqual(vault.summaries().keys.sorted(), [carKey])
        XCTAssertEqual(rig.saved.all, ["\(carKey) Car-AP"], "照表单里存了一遍那样说一声：是哪一台、什么名称")
        await controller.stopCasting()
        let after = await controller.snapshot.carWiFiSaves
        XCTAssertEqual(after, 1, "只加这一回")
    }

    /// 存成的那一下控制器自己发一份快照。那时候可能已经没有别的事会发了——这一次投屏早收场了，库这才写完（真的
    /// 那个库是钥匙串）——界面等的就是这一份：不发的话，一直在前台的用户看到的首页停在「尚未设置」上，直到下一件
    /// 别的事发生。
    func testSavingPublishesASnapshotOfItsOwnEvenWhenTheCastIsAlreadyOver() async throws {
        let rig = Rig(slowSaves: true)
        defer { rig.monitor.stop() }
        defer { rig.slow?.release() }
        rig.phone.join("home")
        let (controller, made, notes) = (rig.controller, rig.made, rig.notes)
        let published = Published(controller.snapshots)
        defer { published.cancel() }
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("内容源先起来了；在等网络") {
            guard made.count == 1 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        rig.phoneArrivesOnTheCarWiFi()
        rig.sink.refuseConnects()
        rig.sink.appear(Self.car)
        try await waitUntil("找到了车机、连不上它：这一次收场了，界面也看到了") {
            guard let seen = published.latest else { return false }
            return seen.session == nil && seen.failedPeer?.id == Self.car.id
        }
        XCTAssertEqual(published.latest?.carWiFiSaves, 0, "库还没写完")
        XCTAssertTrue(notes.notes(about: "ble.cast.saved").isEmpty)

        rig.slow?.release()
        try await waitUntil("库写完了：发出去的快照里那个数加了一") { published.latest?.carWiFiSaves == 1 }
        XCTAssertEqual(notes.notes(about: "ble.cast.saved").map { $0["ok"] }, ["1"])
        XCTAssertNil(published.latest?.session, "别的没变")
    }

    /// 蓝牙里车机给的那一组**没有密码**、而这台车机名下已经存着带密码的：不盖掉——
    /// 盖掉的话下一次投这台车带出去的是空密码，系统不认。记一笔 `ble.cast.saved ok=0 why=kept`；界面那一头
    /// 不用动（快照里那个数不加、不说「存了新的」）。别的三种照存：名下没存过的（有没有密码都存）、名下存着而
    /// 车机给的带密码的（换成车机给的）。
    func testAnOpenNetworkFromTheCarDoesNotReplaceASavedOneWithAPassword() async throws {
        let carKey = ReceiverInterfaceSize.key(for: Self.car)
        let open = CarWiFiCredentials(networkName: "Car-AP", password: "")
        let typed = CarWiFiCredentials(networkName: "Car-AP", password: "typed-by-hand")
        let cases: [(saved: CarWiFiCredentials?, given: CarWiFiCredentials, kept: Bool)] = [
            (typed, open, true), (nil, open, false), (typed, Self.fromTheCar, false),
            (open, open, false),
        ]
        for (saved, given, kept) in cases {
            let rig = Rig()
            defer { rig.monitor.stop() }
            rig.phone.join("home")
            let (controller, made, notes, vault) = (rig.controller, rig.made, rig.notes, rig.vault)
            if let saved {
                try vault.save(networkName: saved.networkName, password: saved.password, for: carKey)
            }
            let taken = await controller.castToCarHeardOverBluetooth(
                named: "蓝牙里听到的车机", wifi: given, via: TwoReceiverSink.sinkID)
            XCTAssertEqual(taken, .taken)
            try await waitUntil("内容源先起来了；在等网络") {
                guard made.count == 1 else { return false }
                return await controller.snapshot.session?.phase == .waitingForLink
            }
            rig.phoneArrivesOnTheCarWiFi()
            rig.sink.refuseConnects()
            rig.sink.appear(Self.car)
            try await waitUntil("找到车机了，存不存有了结果") { notes.notes(about: "ble.cast.saved").count == 1 }
            let said = try XCTUnwrap(notes.notes(about: "ble.cast.saved").first)
            let what = "存着 \(saved?.password ?? "没有")、车机给 \(given.password)"
            if kept {
                XCTAssertEqual([said["ok"], said["why"]], ["0", "kept"], what)
                XCTAssertEqual(try vault.credentials(for: carKey), saved, "\(what)：存着的那一条原样")
                let saves = await controller.snapshot.carWiFiSaves
                XCTAssertEqual(saves, 0, what)
                XCTAssertEqual(rig.saved.all, [], what)
            } else {
                XCTAssertEqual([said["ok"], said["why"]], ["1", nil], what)
                try await waitUntil("快照里那个数加了一") { await controller.snapshot.carWiFiSaves == 1 }
                XCTAssertEqual(try vault.credentials(for: carKey), given, "\(what)：换成车机给的")
            }
            await controller.stopCasting()
        }
    }

    /// 内容源没说手机连进来了的时候（那一声还没到、或者这个内容源不会说）：开始的那一刻已经在列表里的那一台
    /// 不算「新出现的」——点之前就在的，不是蓝牙里听到的那台车机刚冒出来（首页是清单空着才出蓝牙那一组的）。
    /// 照旧等手机连上车机的网络，等满 30 秒以「手机没有可用的网络」结束。
    func testAReceiverAlreadyListedWhenTheCastBeganIsNotTakenForTheCarShowingUp() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("Car-AP")
        rig.phoneArrivesOnTheCarWiFi()
        let (controller, made, clock) = (rig.controller, rig.made, rig.clock)
        rig.sink.appear(Self.car)
        await controller.startDiscovery()
        try await waitUntil("它在列表里") { await controller.snapshot.receivers.rows.count == 1 }

        let mark = clock.scheduledCount
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("内容源先起来了；在等网络") {
            guard made.count == 1 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        let armed = await clock.newTimer(since: mark, lasting: CastController.bluetoothJoinLimit)
        XCTAssertTrue(armed, "等网络的时限挂上了")
        // 列表又动了一下（另一台出现在别的网段上：和手机哪一块网卡都不同网段，也不算）。
        rig.sink.appear(TwoReceiverSink.bench)
        try await waitUntil("另一台也在列表里了") { await controller.snapshot.receivers.rows.count == 2 }
        // 内容源说了别的（它让手机重新连过一次 Wi‑Fi），没说手机连进来了：也不算网络到位。
        let reconnected = SourceActivity(hasReconnectedWiFi: true)
        try XCTUnwrap(made.last).source.says(reconnected)
        try await waitUntil("控制器收到了内容源说的") {
            await controller.snapshot.session?.sourceActivity == reconnected
        }
        XCTAssertEqual(rig.stages, ["joining_wifi joinLimitMs=30000 locateLimitMs=20000"])
        XCTAssertEqual(rig.scopes, ["new"])

        clock.advance(by: CastController.bluetoothJoinLimit)
        let notes = rig.notes
        try await waitUntil("等满了：这一次投屏结束了") { notes.notes(about: "cast.end").count == 1 }
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastEnding?.failure?.reason, .phoneHasNoLocalNetwork)
        XCTAssertEqual(rig.sink.connects, [], "没去连谁")
        XCTAssertEqual(rig.stages, ["joining_wifi joinLimitMs=30000 locateLimitMs=20000"])
    }

    /// 来问「车机在网络上是哪一台」的那个任务被取消了：这一问当场放手、答「没有」，那只 10 秒的闹钟撤掉，
    /// 也不记「没找到」。平常没有这条路——取消来问的任务的是收场那一步，那一步自己会来叫停这一问；这里直接
    /// 来问一次、再把问的任务取消，钉的是「哪天有一条路只取消、不经过收场，这里也不白等到点」
    /// （钟不走的用例里那是一直等下去）。
    func testAnAskerOfWhereTheCarIsThatGetsCancelledIsLetGoAtOnce() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let (controller, phone, clock) = (rig.controller, rig.phone, rig.clock)
        await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        try await waitUntil("手机被请去连") { phone.joined == "Car-AP" }
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("在找车机") { rig.stages.last == "wifi_joined afterMs=0" }
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.stages.last, "car_located afterMs=0 by=browse")

        // 车机从网络上不见了（没人说它下线）：再来问一次的话找不到它，这一问会等着。
        rig.sink.vanishSilently(Self.car)
        let (mark, timersBefore) = (clock.scheduledCount, clock.pendingCount)
        let asking = Task { await controller.locateTheCarOnItsWiFi(castNumber: 1) }
        let armed = await clock.newTimer(since: mark, lasting: CastController.bluetoothLocateLimit)
        XCTAssertTrue(armed, "这一问在等：找车机的那只闹钟挂上了")
        // 两只：到点的那一只，和浏览迟迟不报时起试连的那一只（紧跟着挂的：等它也挂上再数）。
        let probeArmed = await clock.newTimer(since: mark, lasting: CastController.bluetoothProbeAfter)
        XCTAssertTrue(probeArmed)
        XCTAssertEqual(clock.pendingCount, timersBefore + 2)
        XCTAssertEqual(rig.stages.last, "wifi_joined afterMs=0")

        asking.cancel()
        let answer = try await withTimeout("被取消的那一问当场有了答复", seconds: 5) { await asking.value }
        XCTAssertNil(answer, "答的是「没有」")
        let snapshot = await controller.snapshot
        XCTAssertEqual(clock.pendingCount, timersBefore, "那只 10 秒的闹钟撤了")
        XCTAssertEqual(rig.stages.last, "wifi_joined afterMs=0", "被取消的不记「没找到」")
        XCTAssertTrue(isStreaming(snapshot), "这一次投屏照旧投着")
        await controller.stopCasting()
    }

    /// 手机连上了车机的 Wi‑Fi，可 20 秒里没在网络上找到车机（车机上的投屏应用没开着）：以「连不上车机」结束，
    /// 记一笔没找到；什么都不存。
    func testWhenTheCarIsNotFoundOnItsWiFiTheCastFailsAfterTwentySeconds() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let (controller, phone) = (rig.controller, rig.phone)
        await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        try await waitUntil("手机被请去连") { phone.joined == "Car-AP" }
        rig.clock.advance(by: .seconds(3))
        let mark = rig.clock.scheduledCount
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("在找车机") { rig.stages.last == "wifi_joined afterMs=3000" }
        // 「记了 wifi_joined」不等于「找车机的那只 20 秒闹钟挂上了」：控制器是先记这一笔、再重新开始找、再挂闹钟。
        // 看到记录就拨钟的话，机器一忙钟就拨在了闹钟挂上之前，那只闹钟从拨到一半的时刻算起，这一次投屏到
        // 到点时结束不了（门禁里红过：等满 30 秒，钟上那只闹钟还剩 1 / 3 / 6 / 9.999 秒不等）。等它挂上再拨。
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothLocateLimit)
        XCTAssertTrue(armed, "找车机的那只 20 秒闹钟挂上了")

        rig.clock.advance(by: .milliseconds(19_999))
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertNotNil(snapshot.session, "差 1 毫秒满 20 秒：还在找")
        rig.clock.advance(by: .milliseconds(1))
        let notes = rig.notes
        try await waitUntil("这一次投屏结束了") { notes.notes(about: "cast.end").count == 1 }
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable)
        XCTAssertEqual(rig.stages.last, "fallback reason=car_not_found afterMs=20000 asked=1")
        XCTAssertEqual(rig.sink.connects, [])
        XCTAssertTrue(rig.vault.summaries().isEmpty)
        let made = rig.made
        try await waitUntil("先起的内容源停了") { made.last?.source.isStopped == true }
    }

    // MARK: 连上了车机的网，服务浏览却不出声

    /// 蓝牙起的这一次到了「连上了车机的网、在等车机在网络上露面」那一段，找车机的那两只闹钟（到点的、起试连的）
    /// 都挂上了。
    private func lookingForTheCar(_ rig: Rig) async throws {
        rig.phone.join("home")
        let (controller, phone) = (rig.controller, rig.phone)
        await controller.startDiscovery()
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("手机被请去连") { phone.joined == "Car-AP" }
        let mark = rig.clock.scheduledCount
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("在找车机") { rig.stages.last == "wifi_joined afterMs=0" }
        // 记了那一笔不等于闹钟挂上了（先记、再重新开始找、再挂）：等挂上再拨钟。
        let limit = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothLocateLimit)
        let probe = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothProbeAfter)
        XCTAssertTrue(limit && probe, "找车机的两只闹钟挂上了")
    }

    /// 试连到的那一台：没有身份，名字是地址（接收端种类那一头给的）。
    private static let carByProbing = DiscoveredPeer(
        id: TwoReceiverSink.car.id, name: "车机（192.168.43.1）", sinkID: TwoReceiverSink.sinkID,
        origin: .probed)

    /// 车机的宣告没到（它那一头有时没绑到热点那块网卡上），可它等邀请的那个口开着：连上网满 3 秒服务浏览还没报，
    /// 控制器自己对它多半在的那几个地址试连一遍——只那几个地址——连得上就当找到了，接着投，不再起下一遍。原先
    /// 只能干等满 20 秒说连不上。试连到的那一台没有身份：照「扫描找到的车机」的规矩，车机给的热点不往它名下记、
    /// 也不记成上次用的那一台。
    func testWhenBrowsingStaysSilentTheLikelyAddressesAreTriedAndTheCastGoesOn() async throws {
        XCTAssertEqual(CastController.bluetoothProbeAfter, .seconds(3))
        let rig = Rig(scans: true)
        defer { rig.monitor.stop() }
        rig.sink.reachableByProbingOnly(Self.carByProbing)
        try await lookingForTheCar(rig)
        let controller = rig.controller

        rig.clock.advance(by: .milliseconds(2_999))
        await rig.settle()
        XCTAssertEqual(rig.sink.scans, [], "差 1 毫秒满 3 秒：不试")
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }

        XCTAssertEqual(rig.sink.scans, [.likely], "只试多半在的那几个；头一遍就连上了，只这一遍")
        XCTAssertEqual(
            rig.stages.filter { !$0.hasPrefix("probe_finished") }.suffix(2),
            ["probe_started afterMs=3000 round=1", "car_located afterMs=3000 by=probe"])
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.id, Self.car.id)
        XCTAssertEqual(snapshot.session?.peer.origin, .probed)
        XCTAssertEqual(rig.sink.connects, [Self.car.id], "连的就是试连到的那个地址")
        // 没有身份：不记成上次用的，热点不往它名下记。
        XCTAssertNil(snapshot.lastReceiver)
        let saved = rig.notes.notes(about: "ble.cast.saved").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(saved, ["ok=0 why=scanned"])
        XCTAssertTrue(rig.vault.summaries().isEmpty)
        rig.clock.advance(by: CastController.bluetoothLocateLimit)
        await rig.settle()
        XCTAssertEqual(rig.sink.scans, [.likely], "找到了：之后不再试")
        await controller.stopCasting()
    }

    private static let heardCar = BluetoothCarHeard(
        device: "sha256:0a1b2c3d", advertisement: "sha256:11223344", name: "车机")

    /// 用过一次的车机，蓝牙那一头记着它的记号；之后手机回了家，人工停止过了十分钟。
    private func usedTheCarOnceAndItsBluetoothMarksAreKept(_ rig: Rig, in store: InMemoryKeyValueStore)
        async throws
    {
        store.set(
            try JSONEncoder().encode(
                BluetoothCarMarks(
                    advertisement: Self.heardCar.advertisement, device: Self.heardCar.device)),
            forKey: BluetoothCarConnector.marksKeyPrefix + ReceiverInterfaceSize.key(for: Self.car))
        try await usedTheCarOnceThenWentHome(rig)
    }

    /// 蓝牙里听到了一台认得出的用过的车机、它的「自动连接」开着：不等人点，控制器自己经蓝牙向它要热点、带着去
    /// 连、投——记录里这一次的起头是 `heard`。人工停止之后的十分钟里听到它不自己去；认不出是哪一台的也不去。
    func testACarHeardOverBluetoothThatIsRecognisedIsCastToWithoutATap() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(flow: true, store: store, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceAndItsBluetoothMarksAreKept(rig, in: store)
        let (controller, made) = (rig.controller, rig.made)
        let key = ReceiverInterfaceSize.key(for: Self.car)

        // 刚人工停止过：十分钟里听到它不自己去。
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(Self.heardCar))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 0, "人工断开后的十分钟里不自动")
        let held = await rig.snapshot()
        XCTAssertEqual(held.cars.map(\.id), [key])
        XCTAssertEqual(held.cars.first?.found, .bluetooth, "认出来了：并在它那一行")

        // 满了十分钟，又听到它：自己去要。
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("控制器自己经蓝牙向车机要了") { rig.bluetooth.asks == 1 }
        XCTAssertEqual(rig.autoAsks, ["state=started why=heard"])
        XCTAssertEqual(
            rig.aims.all, ["only sha256:0a1b2c3d strictly"],
            "点名连认出来的那一台，旁边另有一台也不连它；自己去的这一回不许退到认不出的")
        let asking = await rig.snapshot()
        XCTAssertEqual(asking.autoRetry?.step, .askingCarOverBluetooth)
        // 办着的时候又听到它：不另起一回。
        await controller.bluetoothListening(.heard(Self.heardCar))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 1)

        let before = made.count
        rig.clock.advance(by: .seconds(5))
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("带着车机给的热点请手机去连") { made.count == before + 1 }
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar)
        XCTAssertEqual(rig.starts.last, "heard", "这一次是蓝牙听到起的头")
        let joining = await rig.snapshot()
        XCTAssertEqual(joining.cars.map(\.id), [key], "还是一行")
        guard case .joiningHotspot(_, _, .fromBluetooth)? = joining.cars.first?.activity
        else { return XCTFail("挂在它那一行：\(joining.cars.map(\.activity))") }
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        try await waitUntil("蓝牙那一头答了") { rig.autoAsks.count == 2 }
        XCTAssertEqual(rig.autoAsks.last, "state=ended outcome=handed afterMs=5000")
        await controller.stopCasting()
    }

    /// 自己去要、蓝牙那一头没要到，原因是要人先做点什么的那一种（配对没完成）：不自己再试；车机还在广播，可
    /// 十分钟里不再因为听到它自己去要，满了十分钟再听到才去。它的「自动连接」关着的：听到也不去。
    func testAHeardCarThatCouldNotBeAskedIsLeftAloneForTenMinutes() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(flow: true, store: store, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceAndItsBluetoothMarksAreKept(rig, in: store)
        let controller = rig.controller
        let key = ReceiverInterfaceSize.key(for: Self.car)
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)

        await controller.bluetoothListening(.partBegan)
        let another = BluetoothCarHeard(
            device: "sha256:ffff0000", advertisement: "sha256:eeee0000", name: "别的")
        await controller.bluetoothListening(.heard(another))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 0, "认不出是哪一台的不自动")
        await controller.setCarAutoConnect(false, for: key)
        await controller.bluetoothListening(.heard(Self.heardCar))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 0, "它的「自动连接」关着")
        await controller.setCarAutoConnect(true, for: key)

        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("自己去要了") { rig.bluetooth.asks == 1 }
        rig.bluetooth.ends(.fails(.pairingNotCompleted))
        try await waitUntil("没要到") { rig.autoAsks.count == 2 }
        await rig.settle()
        let failed = await rig.snapshot()
        XCTAssertNil(failed.autoRetry)
        XCTAssertEqual(rig.retries, [], "要人先做点什么的原因：不起自动再试的那一轮")

        await controller.bluetoothListening(.heard(Self.heardCar))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 1, "没要到之后的十分钟里不再因为听到它去要")
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("满了十分钟：又去要了") { rig.bluetooth.asks == 2 }
        rig.bluetooth.ends(.callsOff)
    }

    /// 蓝牙里听到它、控制器自己正向它要热点的时候，把这一台的「自动连接」关了：那一回当场不算数、蓝牙那一头
    /// 叫停（原先关了开关那一头照旧要着，要到了回来就投）；之后又听到它也不去。
    func testSwitchingAutoConnectOffWhileAHeardCarIsBeingAskedCallsItOff() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(flow: true, store: store, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceAndItsBluetoothMarksAreKept(rig, in: store)
        let controller = rig.controller
        let key = ReceiverInterfaceSize.key(for: Self.car)
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("控制器自己经蓝牙向车机要了") { rig.bluetooth.asks == 1 }
        let asking = await rig.snapshot()
        XCTAssertEqual(asking.autoRetry?.step, .askingCarOverBluetooth, "前提：正要着")
        let stops = rig.stops.all.count

        await controller.setCarAutoConnect(false, for: key)
        let off = await rig.snapshot()
        XCTAssertNil(off.autoRetry, "那一段当场收起来")
        XCTAssertEqual(rig.stops.all.count, stops + 1, "要着的那一头叫停")
        rig.bluetooth.ends(.callsOff)
        try await waitUntil("那一头收了场") { rig.autoAsks.count == 2 }
        await controller.bluetoothListening(.heard(Self.heardCar))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 1, "开关关着：又听到它也不去")
        let after = await rig.snapshot()
        XCTAssertNil(after.session)
        XCTAssertEqual(rig.starts.count, 1, "没有另起一次投屏")
    }

    /// 用过的车机（蓝牙那一头记着它的记号）不在跟前有十分钟了；回到车上，蓝牙里听到它，控制器自己去要。
    private func theCarIsHeardAndAskedByItself(_ rig: Rig, in store: InMemoryKeyValueStore) async throws {
        try await usedTheCarOnceAndItsBluetoothMarksAreKept(rig, in: store)
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        await rig.controller.bluetoothListening(.partBegan)
        await rig.controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("控制器自己经蓝牙向车机要了") { rig.bluetooth.asks == 1 }
    }

    /// 蓝牙里听到一台该自己去连的车机、配件证书却拿不出来：不每听到一声就重读一遍证书（车机一秒里广播好几
    /// 次），隔几秒才再看一眼；头一眼读出来变了，快照跟着发。看出来拿得出来了，照常自己去要。
    func testTheIdentityIsNotRereadOnEveryAdvertisementWhileItCannotBeRead() async throws {
        let store = InMemoryKeyValueStore()
        let identity = Identity()
        let rig = Rig(
            flow: true, store: store, autoAsks: true, listsCars: true, identity: { identity.read() })
        defer { rig.monitor.stop() }
        try await usedTheCarOnceAndItsBluetoothMarksAreKept(rig, in: store)
        let controller = rig.controller
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        let published = Published(controller.snapshots)
        defer { published.cancel() }
        identity.set(.unreadable)
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("头一眼读出来拿不出来：快照跟着发") {
            published.latest?.accessoryIdentity == .unreadable
        }
        let looked = identity.reads
        for _ in 0..<5 { await controller.bluetoothListening(.heard(Self.heardCar)) }
        XCTAssertEqual(identity.reads, looked, "紧跟着的几声不重读")
        XCTAssertEqual(rig.bluetooth.asks, 0)

        // 隔够了再看一眼：读出来又变了（清单没变），快照也跟着发。
        rig.clock.advance(by: CastController.identityRereadForAHeardCar)
        identity.set(.missing)
        await controller.bluetoothListening(.heard(Self.heardCar))
        XCTAssertEqual(identity.reads, looked + 1, "隔够了：再看一眼")
        try await waitUntil("读出来变了：快照跟着发") { published.latest?.accessoryIdentity == .missing }
        XCTAssertEqual(rig.bluetooth.asks, 0)

        rig.clock.advance(by: CastController.identityRereadForAHeardCar)
        identity.set(.bundled)
        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("拿得出来了：自己经蓝牙向车机要") { rig.bluetooth.asks == 1 }
        rig.bluetooth.ends(.callsOff)
    }

    /// 带着热点去连的那一次：手机（重新）连上了车机的热点，车机没在网络上露面，找满 20 秒，这一次没成。
    private func thePhoneJoinsTheCarWiFiAndNoCarIsFound(_ rig: Rig) async throws {
        let (controller, notes) = (rig.controller, rig.notes)
        try await waitUntil("在等手机连上车机的热点") {
            await controller.snapshot.session?.phase == .waitingForLink
        }
        let ended = notes.notes(about: "cast.end").count
        let mark = rig.clock.scheduledCount
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothLocateLimit)
        XCTAssertTrue(armed, "手机连上了：找车机的那只 20 秒闹钟挂上了")
        rig.clock.advance(by: CastController.bluetoothLocateLimit)
        try await waitUntil("没找到车机：这一次没成") { notes.notes(about: "cast.end").count == ended + 1 }
    }

    /// 蓝牙里听到它、自己去要，没要到——听到了连不上、整件事到点了、半路断了，这三种过一会儿可能就好：和
    /// 投屏没成是同一轮、同一个数，隔 5 / 15 / 30 秒各再要一遍，连同头一回最多 4 回。它不在局域网的清单里也
    /// 照要（原先没要到这一段当场就完了，要人再点）。4 回都没要到：这一轮到此为止，车机还在广播，十分钟里
    /// 不再因为听到它去要。
    func testAHeardCarThatCouldNotBeAskedForAPassingReasonIsAskedAgainUpToFourTimes() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(flow: true, store: store, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        try await theCarIsHeardAndAskedByItself(rig, in: store)
        let controller = rig.controller

        let reasons: [BluetoothCarConnection.Failure] = [.carNotReached, .timedOut, .interrupted]
        for (index, seconds) in [5, 15, 30].enumerated() {
            rig.bluetooth.ends(.fails(reasons[index]))
            try await waitUntil("没要到：等着再要") {
                await controller.snapshot.autoRetry?.step == .waiting(secondsLeft: seconds)
            }
            let waiting = await rig.snapshot()
            XCTAssertEqual(waiting.autoRetry?.retriesDone, index)
            XCTAssertEqual(waiting.autoRetry?.peer.identity, "HU-CAR", "等着再试的是它那一行")
            XCTAssertTrue(waiting.receivers.rows.isEmpty, "前提：它不在局域网的清单里")
            // 等着的时候又听到它：不另起一回。
            await controller.bluetoothListening(.heard(Self.heardCar))
            await rig.settle()
            XCTAssertEqual(rig.bluetooth.asks, index + 1)
            rig.clock.advance(by: .seconds(Int64(seconds)))
            try await waitUntil("到点：再要一遍") { rig.bluetooth.asks == index + 2 }
            let asking = await rig.snapshot()
            XCTAssertEqual(asking.autoRetry?.step, .askingCarOverBluetooth)
            XCTAssertEqual(asking.autoRetry?.retriesDone, index + 1)
        }
        XCTAssertEqual(
            rig.aims.all, Array(repeating: "only sha256:0a1b2c3d strictly", count: 4),
            "每一回都点名连认出来的那一台；蓝牙里听到起头的这一轮是控制器自己去的，再要的那几回也不许退到认不出的")
        XCTAssertEqual(rig.autoAsks.filter { $0 == "state=started why=heard" }.count, 4)

        rig.bluetooth.ends(.fails(.carNotReached))
        try await waitUntil("第 4 回也没要到：这一轮到此为止") { await controller.snapshot.autoRetry == nil }
        XCTAssertEqual(
            rig.retries,
            [
                "state=scheduled n=1 of=3 afterMs=5000 why=bluetooth reason=carNotReached",
                "state=started n=1 via=bluetooth waitedMs=5000",
                "state=scheduled n=2 of=3 afterMs=15000 why=bluetooth reason=timedOut",
                "state=started n=2 via=bluetooth waitedMs=15000",
                "state=scheduled n=3 of=3 afterMs=30000 why=bluetooth reason=interrupted",
                "state=started n=3 via=bluetooth waitedMs=30000",
                "state=gave_up why=exhausted tried=3",
            ])
        XCTAssertEqual(rig.starts.count, 1, "一次投屏都没有起")

        await controller.bluetoothListening(.heard(Self.heardCar))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 4, "这一轮到头之后的十分钟里不再因为听到它去要")
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("满了十分钟：又去要了") { rig.bluetooth.asks == 5 }
        rig.bluetooth.ends(.callsOff)
    }

    /// 头一回没要到、再要的那一回要到了、出了画面：这一台「听到它先不自己去」的那一格跟着清掉。之后人没点
    /// 停止下了车（等车机等满两分钟收场），十分钟里又回到车上，蓝牙里听到它照样自己去要——原先那一格留着，
    /// 要等到头一回没要到之后满十分钟。
    func testACarAskedAgainThatGotAPictureIsAskedByItselfTheNextTimeItIsHeard() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(flow: true, store: store, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        try await theCarIsHeardAndAskedByItself(rig, in: store)
        let (controller, made, notes) = (rig.controller, rig.made, rig.notes)
        rig.bluetooth.ends(.fails(.carNotReached))
        try await waitUntil("没要到：等着再要") {
            await controller.snapshot.autoRetry?.step == .waiting(secondsLeft: 5)
        }
        rig.clock.advance(by: .seconds(5))
        try await waitUntil("到点：再要一遍") { rig.bluetooth.asks == 2 }
        let before = made.count
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("带着车机给的热点请手机去连") { made.count == before + 1 }
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.retries.last, "state=succeeded tried=1")

        // 没点停止，人下了车：手机离了车机的网，车机不在清单里了；等满两分钟这一次自己收场。
        let ended = notes.notes(about: "cast.end").count
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.sink.disappear(Self.car)
        rig.clock.advance(by: .milliseconds(2_500))
        try await waitUntil("在等网络回来，车机也不在清单里了") {
            let snapshot = await controller.snapshot
            guard case .waitingForLink? = snapshot.session?.phase else { return false }
            return snapshot.receivers.rows.isEmpty
        }
        rig.clock.advance(by: .seconds(120))
        try await waitUntil("等满两分钟：收场") { notes.notes(about: "cast.end").count == ended + 1 }
        XCTAssertEqual(rig.ends.last?["cause"], "receiverDidNotReturn")

        // 离头一回没要到才两分多钟：又听到它，照样自己去要。
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("又听到它：自己去要") { rig.bluetooth.asks == 3 }
        rig.bluetooth.ends(.callsOff)
    }

    /// 带着原因按着的那一台（上一次热点名称对不上），用户没点它那一行，是从「蓝牙里听到的车机」那一组连上
    /// 去的：这一次投的先是暂定的那一台（开投时放开的是暂定那一台的键，不是它的）。在网络上认出是它、出了
    /// 画面：它名下按着的那一项跟着放开，快照里没了，记一笔 `cast.auto.released by=picture`。
    ///
    /// 组合根没把热点库交给控制器的那一种摆法：车机给的热点没处存。存得下的话，找到它、存下新热点的那一下
    /// 就先照「存了新的 Wi‑Fi」放开了（`by=wifi`），轮不到出画面这一句。
    func testAPictureFromACarReleasesWhatWasHeldWithAReasonForIt() async throws {
        let rig = Rig(flow: true, withoutVault: true)
        defer { rig.monitor.stop() }
        try await castToTheCarOnce(rig)
        let (controller, phone) = (rig.controller, rig.phone)
        let key = ReceiverInterfaceSize.key(for: Self.car)
        let released = { rig.notes.notes(about: "cast.auto.released").map { $0["by"] } }

        // 手机连到了别的网上；用户点它那一行：带着存着的热点去投，名称对不上，没成——这一台带着原因按着。
        phone.join("home")
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("名称对不上：没成") {
            await controller.snapshot.lastFailure?.reason == .wifiNameMismatch
        }
        let held = await rig.snapshot()
        XCTAssertEqual(held.autoConnectHolds, [key: .wifiNameMismatch], "前提：它带着原因按着")
        XCTAssertEqual(released(), [])

        // 从蓝牙里听到的那一组连上去：车机在蓝牙里给了热点，手机连上，在网络上认出是它，出画面。
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        let joining = await rig.snapshot()
        XCTAssertEqual(joining.autoConnectHolds, [key: .wifiNameMismatch], "投的是暂定的那一台：它那一项还在")
        try await waitUntil("请手机去连；在等车机的网络") {
            guard phone.joined == Self.fromTheCar.networkName else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }

        let streaming = await rig.snapshot()
        XCTAssertEqual(streaming.session?.peer.identity, "HU-CAR", "前提：在网络上认出是它")
        XCTAssertEqual(streaming.autoConnectHolds, [:], "出了画面：放开")
        XCTAssertEqual(released(), ["picture"])
        await controller.stopCasting()
    }

    /// 等着再要的那一段里：把它的「自动连接」关了，这一轮当场取消、到点不再去要；用户点了停止也一样。
    func testSwitchingOffOrStoppingWhileWaitingToAskAgainCancelsTheRound() async throws {
        for stops in [false, true] {
            let store = InMemoryKeyValueStore()
            let rig = Rig(flow: true, store: store, autoAsks: true, listsCars: true)
            defer { rig.monitor.stop() }
            try await theCarIsHeardAndAskedByItself(rig, in: store)
            let controller = rig.controller
            rig.bluetooth.ends(.fails(.timedOut))
            try await waitUntil("没要到：等着再要") {
                await controller.snapshot.autoRetry?.step == .waiting(secondsLeft: 5)
            }
            if stops {
                await controller.stopCasting()
            } else {
                await controller.setCarAutoConnect(false, for: ReceiverInterfaceSize.key(for: Self.car))
            }
            let after = await rig.snapshot()
            XCTAssertNil(after.autoRetry, "\(stops)")
            XCTAssertEqual(
                rig.retries.last, "state=cancelled why=\(stops ? "stop" : "switched_off") tried=0")
            rig.clock.advance(by: .seconds(5))
            await rig.settle()
            XCTAssertEqual(rig.bluetooth.asks, 1, "到点不再去要（\(stops)）")
        }
    }

    /// 蓝牙里听到它、要到了热点、手机连上了，可在它的网络上没找到车机，这一次没成。车机不在网络上报到——等它
    /// 出现在清单里是等不来的（原先就这样等满 30 秒收场）：到点带着同一组热点再走一遍（连网、找、试连），不
    /// 再经蓝牙要一遍。再走的那一遍找到了，出画面。
    func testACastThatFoundNoCarOnItsNetworkGoesTheSameWayAgainWithoutWaitingForTheList() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(flow: true, store: store, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        try await theCarIsHeardAndAskedByItself(rig, in: store)
        let (controller, made) = (rig.controller, rig.made)
        let key = ReceiverInterfaceSize.key(for: Self.car)
        let before = made.count
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("带着车机给的热点请手机去连") { made.count == before + 1 }
        try await thePhoneJoinsTheCarWiFiAndNoCarIsFound(rig)
        let failed = await rig.snapshot()
        XCTAssertEqual(failed.lastFailure?.reason, .receiverUnreachable)
        XCTAssertEqual(failed.autoRetry?.step, .waiting(secondsLeft: 5))
        XCTAssertTrue(failed.receivers.rows.isEmpty, "前提：它没在网络上报到")

        rig.clock.advance(by: .seconds(5))
        try await waitUntil("到点：带着同一组再去连，不等它出现在清单里") { made.count == before + 2 }
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar)
        XCTAssertEqual(made.last?.source.joinsWiFiFirst, true)
        XCTAssertEqual(rig.bluetooth.asks, 1, "不再经蓝牙要一遍")
        XCTAssertEqual(rig.starts.last, "auto")
        XCTAssertEqual(
            rig.retries,
            [
                "state=scheduled n=1 of=3 afterMs=5000 why=receiverUnreachable",
                "state=started n=1 via=join waitedMs=5000",
            ])
        let again = await rig.snapshot()
        XCTAssertNil(again.autoRetry, "有一次投屏了：那一段收起来")
        XCTAssertEqual(again.cars.map(\.id), [key], "还是它那一行")
        guard case .joiningHotspot(_, _, .fromBluetooth)? = again.cars.first?.activity
        else { return XCTFail("挂在它那一行：\(again.cars.map(\.activity))") }

        // 这一遍车机在网络上露面了。
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.retries.last, "state=succeeded tried=1")
        let casting = await rig.snapshot()
        XCTAssertEqual(casting.session?.peer.identity, "HU-CAR", "这一次投的换成了网络上认出来的那一台")
        await controller.stopCasting()
    }

    /// 每一遍都没在它的网络上找到车机：连同头一遍 4 遍之后这一轮到此为止。车机还在广播——之后十分钟里不因为
    /// 又听到它再去要一遍（原先按着的是蓝牙里暂定的那一台，拦不住真的这一台：每听到一声就又是一圈，叫车机
    /// 重新准备一遍热点、手机重连一次，没有头）。
    func testAHeardCarWhoseCastsAllFoundNoCarIsLeftAloneForTenMinutes() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(flow: true, store: store, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        try await theCarIsHeardAndAskedByItself(rig, in: store)
        let (controller, made) = (rig.controller, rig.made)
        let before = made.count
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("带着车机给的热点请手机去连") { made.count == before + 1 }
        for (index, seconds) in [5, 15, 30].enumerated() {
            try await thePhoneJoinsTheCarWiFiAndNoCarIsFound(rig)
            let failed = await rig.snapshot()
            XCTAssertEqual(failed.autoRetry?.step, .waiting(secondsLeft: seconds))
            // 等着的时候又听到它：不另起一回。
            await controller.bluetoothListening(.heard(Self.heardCar))
            await rig.settle()
            rig.clock.advance(by: .seconds(Int64(seconds)))
            try await waitUntil("到点：再走一遍") { made.count == before + index + 2 }
        }
        try await thePhoneJoinsTheCarWiFiAndNoCarIsFound(rig)
        try await waitUntil("第 4 遍也没找到：这一轮到此为止") {
            rig.retries.last == "state=gave_up why=exhausted tried=3"
        }
        XCTAssertEqual(rig.bluetooth.asks, 1, "这一轮里只经蓝牙要过一回")
        let ended = await rig.snapshot()
        XCTAssertNil(ended.autoRetry)
        XCTAssertEqual(ended.lastEnding?.automaticRetries, 3)

        await controller.bluetoothListening(.heard(Self.heardCar))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 1, "车机还在广播：十分钟里不再因为听到它去要")
        XCTAssertEqual(rig.starts.count, 5, "也没有另起一次投屏")
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("满了十分钟：又去要了") { rig.bluetooth.asks == 2 }
        rig.bluetooth.ends(.callsOff)
    }

    /// 经蓝牙去要、因为「没听到车机」收的场：不按秒再试（再连一遍也是听不到），这一轮到此为止。之后蓝牙里
    /// 头一次听到它，放它过去一回——哪怕它在局域网的清单里、正按着「先不自动连」；只一回，又没成照别的没成办。
    func testACarThatWasNotHeardWhenAskedIsAskedOnceMoreWhenItIsHeard() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(flow: true, store: store, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        store.set(
            try JSONEncoder().encode(
                BluetoothCarMarks(
                    advertisement: Self.heardCar.advertisement, device: Self.heardCar.device)),
            forKey: BluetoothCarConnector.marksKeyPrefix + ReceiverInterfaceSize.key(for: Self.car))
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        let controller = rig.controller
        rig.bluetooth.ends(.fails(.carNotHeard))
        try await waitUntil("那一头没要到：那一段收起来") { await controller.snapshot.autoRetry == nil }
        XCTAssertEqual(rig.retries, ["state=gave_up why=bluetooth_carNotHeard tried=0"], "不按秒再试")
        let held = await rig.snapshot()
        XCTAssertEqual(held.receivers.rows.count, 1, "前提：它还在局域网的清单里")
        rig.clock.advance(by: .seconds(60))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 1, "没有哪只闹钟到点再去要")

        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(Self.heardCar))
        try await waitUntil("听到它了：去要一回") { rig.bluetooth.asks == 2 }
        XCTAssertEqual(rig.autoAsks.last, "state=started why=heard")
        rig.bluetooth.ends(.fails(.carNotHeard))
        try await waitUntil("又说没听到") { rig.autoAsks.last?.hasPrefix("state=ended") == true }
        await controller.bluetoothListening(.heard(Self.heardCar))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 2, "只放过去一回")
        rig.phone.releaseVerdicts()
    }

    /// 自动连上、试投到点换到蓝牙去要的那一轮：蓝牙没要到（整件事到点了）也算这一轮的一次没成——到点再要；
    /// 这当口它从清单里没了也照要，不等它再出现。
    func testARoundThatWentToBluetoothKeepsAskingEvenWhenTheCarLeftTheList() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        let controller = rig.controller
        rig.bluetooth.ends(.fails(.timedOut))
        try await waitUntil("没要到：等着再要") {
            await controller.snapshot.autoRetry?.step == .waiting(secondsLeft: 5)
        }
        let waiting = await rig.snapshot()
        XCTAssertEqual(waiting.lastFailure?.reason, .phoneDidNotConnect, "留着的还是试投没成的那一次")
        rig.sink.disappear(Self.car)
        try await waitUntil("它从清单里没了") { await controller.snapshot.receivers.rows.isEmpty }
        rig.clock.advance(by: .seconds(5))
        try await waitUntil("到点：再要一遍") { rig.bluetooth.asks == 2 }
        XCTAssertEqual(
            rig.retries,
            [
                "state=scheduled n=1 of=3 afterMs=5000 why=bluetooth reason=timedOut",
                "state=started n=1 via=bluetooth waitedMs=5000",
            ])
        XCTAssertEqual(rig.autoAsks.last, "state=started after=2", "记着是接在哪一次没成后面的")
        let asking = await rig.snapshot()
        XCTAssertEqual(asking.lastEnding?.automaticRetries, 1)
        rig.bluetooth.ends(.callsOff)
        rig.phone.releaseVerdicts()
    }

    /// 「添加车机」：这台车机还没用过，用户手填了它热点的名称和密码——带着这一组请手机去连、在那张网上找到
    /// 车机、投上；热点在找到它的那一下记到它名下，出了画面它进「用过的车机」。记成用户点的、带着一份热点去连
    /// 的（不算车机在蓝牙里给的）。名称或密码空着的不办；已经有一次投屏了不接。
    func testAddingACarByItsHotspotJoinsItFindsTheCarCastsAndSavesTheHotspotUnderIt() async throws {
        let rig = Rig(flow: true, listsCars: true)
        defer { rig.monitor.stop() }
        let (controller, made) = (rig.controller, rig.made)
        let key = ReceiverInterfaceSize.key(for: Self.car)
        var joins: [String] {
            rig.notes.notes(about: "cast.join").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        await controller.startDiscovery()

        let unnamed = await controller.castToANewCar(
            named: "新车机", joining: CarWiFiCredentials(networkName: "", password: "car-pass-12"))
        let open = await controller.castToANewCar(
            named: "新车机", joining: CarWiFiCredentials(networkName: "Car-AP", password: ""))
        XCTAssertEqual([unnamed, open], [.notTaken, .notTaken])
        XCTAssertEqual(made.count, 0, "名称或密码空着：不办")

        let answer = await controller.castToANewCar(named: "新车机", joining: Self.fromTheCar)
        XCTAssertEqual(answer, .taken)
        try await waitUntil("带着手填的热点请手机去连") { made.count == 1 }
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar)
        XCTAssertEqual(made.last?.source.joinsWiFiFirst, true)
        XCTAssertEqual(rig.starts, ["user"])
        XCTAssertEqual(
            joins,
            ["state=not_taken reason=no_hotspot", "state=not_taken reason=no_hotspot", "state=new_car"])
        let joining = await rig.snapshot()
        XCTAssertEqual(joining.cars.map(\.name), ["新车机"], "这一次先占着暂定的那一行")
        XCTAssertEqual(joining.cars.first?.remembered, false)
        switch joining.cars.first?.activity {
        case .joiningHotspot(_, _, .saved)?, .session(.savedHotspot)?: break
        default: XCTFail("带着一份热点去连：\(joining.cars.map(\.activity))")
        }

        // 手机连上了那个热点，车机在那张网上露面。
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        let notes = rig.notes
        try await waitUntil("热点记到这台车机名下了") { notes.notes(about: "ble.cast.saved").count == 1 }
        XCTAssertEqual(try rig.vault.credentials(for: key), Self.fromTheCar)
        let casting = await rig.snapshot()
        XCTAssertEqual(casting.cars.map(\.id), [key], "找到之后是它自己那一行")
        XCTAssertEqual(casting.cars.first?.remembered, true, "出了画面：进了用过的车机")
        XCTAssertEqual(casting.cars.first?.activity, .session(.savedHotspot))
        XCTAssertEqual(casting.lastReceiver?.identity, "HU-CAR")

        let again = await controller.castToANewCar(named: "新车机", joining: Self.fromTheCar)
        XCTAssertEqual(again, .alreadyCasting)
        XCTAssertEqual(made.count, 1)
        await controller.stopCasting()
    }

    /// 试连到的那一台在握手里报了自己的身份（实车上车机的宣告 5 回里 2 回到不了，靠试连找到）：它就是那台真车，
    /// 照有身份的那一台记——车机刚在蓝牙里给的热点记到它名下、蓝牙那一头照它对记号、出了画面记成上次用的；
    /// 清单里它一行，不另有一行「车机（地址）」。
    func testACarFoundByProbingThatSaysWhoItIsAtTheHandshakeIsTreatedAsThatCar() async throws {
        let rig = Rig(scans: true, listsCars: true)
        defer { rig.monitor.stop() }
        rig.sink.reachableByProbingOnly(Self.carByProbing)
        rig.sink.reportsAtHandshake(identity: "HU-CAR", hasMicrophone: false)
        try await lookingForTheCar(rig)
        let controller = rig.controller
        rig.clock.advance(by: CastController.bluetoothProbeAfter)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        await rig.settle()

        let key = ReceiverInterfaceSize.key(for: Self.car)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.id, Self.car.id, "地址还是试连到的那个")
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        XCTAssertEqual(snapshot.session?.peer.origin, .announced, "从此照有身份的那一台算")
        XCTAssertEqual(snapshot.lastReceiver?.identity, "HU-CAR", "出了画面：记成上次用的")
        let saved = rig.notes.notes(about: "ble.cast.saved").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(saved, ["ok=1"], "车机在蓝牙里给的热点记到它名下")
        XCTAssertEqual(rig.vault.summaries().keys.sorted(), [key])
        XCTAssertEqual(rig.located.all, ["\(key) located"], "蓝牙那一头照这台车对记号")
        // 它有没有麦克风是按接收端记的：先认成那台车机、再记，才记得到它名下（没有身份的那一台不记）。
        let microphone = rig.notes.notes(about: "cast.receiver.microphone").map { note in
            note.fields.filter { $0.name == "has" }.map(\.value).joined()
        }
        XCTAssertEqual(microphone, ["0"], "「没有麦克风」记到了这台车机名下")
        XCTAssertEqual(snapshot.cars.map(\.id), [key], "清单里一行，不另有一行地址")
        XCTAssertEqual(snapshot.cars.first?.remembered, true)
        XCTAssertEqual(snapshot.cars.first?.found, .network)
        XCTAssertEqual(snapshot.cars.first?.activity, .session(.hotspotFromBluetooth))
        await controller.stopCasting()
    }

    /// 头一遍落空不等于车机不在：手机刚连上网、车机那个口刚起来的头几秒正是一下连不上的时候。一个都没连上就每
    /// 隔 4 秒再试一遍——第 3 秒、第 7 秒都落空，车机的口第 9 秒才连得上，第 11 秒那一遍找到它，接着投。只试一遍
    /// 的话这一趟要干等到 20 秒说连不上。口子开了不等于找到：要等到下一遍。
    func testAProbeThatFindsNothingIsTriedAgainEveryFourSecondsUntilTheCarAnswers() async throws {
        XCTAssertEqual(CastController.bluetoothProbeEvery, .seconds(4))
        let rig = Rig(scans: true)
        defer { rig.monitor.stop() }
        try await lookingForTheCar(rig)
        let controller = rig.controller

        var mark = rig.clock.scheduledCount
        rig.clock.advance(by: CastController.bluetoothProbeAfter)
        try await waitUntil("头一遍一个都没连上") {
            rig.stages.last == "probe_finished tried=1 found=0 afterMs=3000 round=1"
        }
        var armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothProbeEvery)
        XCTAssertTrue(armed, "下一遍的闹钟挂上了")
        rig.clock.advance(by: .milliseconds(3_999))
        await rig.settle()
        XCTAssertEqual(rig.sink.scans, [.likely], "差 1 毫秒满 7 秒：第二遍不起")
        mark = rig.clock.scheduledCount
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("第二遍也一个都没连上") {
            rig.stages.last == "probe_finished tried=1 found=0 afterMs=7000 round=2"
        }
        armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothProbeEvery)
        XCTAssertTrue(armed, "再下一遍的闹钟挂上了")

        rig.clock.advance(by: .seconds(2))
        rig.sink.reachableByProbingOnly(Self.carByProbing)
        await rig.settle()
        XCTAssertEqual(rig.sink.scans, [.likely, .likely], "第 9 秒口子连得上了：不到下一遍不试")
        let waiting = await rig.snapshot()
        XCTAssertNotNil(waiting.session, "还在找")
        rig.clock.advance(by: .seconds(2))
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }

        XCTAssertEqual(rig.sink.scans, [.likely, .likely, .likely])
        XCTAssertEqual(
            rig.stages.filter { !$0.hasPrefix("probe_finished") }.suffix(2),
            ["probe_started afterMs=11000 round=3", "car_located afterMs=11000 by=probe"])
        XCTAssertEqual(rig.sink.connects, [Self.car.id])
        rig.clock.advance(by: CastController.bluetoothLocateLimit)
        await rig.settle()
        XCTAssertEqual(rig.sink.scans.count, 3, "找到了：之后不再试")
        await controller.stopCasting()
    }

    /// 试了一遍没连上，等下一遍的工夫里服务浏览报出来了：照浏览报的那一台投，下一遍不起。
    func testOnceBrowsingReportsTheCarNoFurtherProbeIsStarted() async throws {
        let rig = Rig(scans: true)
        defer { rig.monitor.stop() }
        try await lookingForTheCar(rig)
        let controller = rig.controller

        let mark = rig.clock.scheduledCount
        rig.clock.advance(by: CastController.bluetoothProbeAfter)
        try await waitUntil("头一遍一个都没连上") {
            rig.stages.last == "probe_finished tried=1 found=0 afterMs=3000 round=1"
        }
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothProbeEvery)
        XCTAssertTrue(armed, "下一遍的闹钟挂上了")
        rig.clock.advance(by: .seconds(2))
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.stages.last, "car_located afterMs=5000 by=browse")
        rig.clock.advance(by: CastController.bluetoothLocateLimit)
        await rig.settle()
        XCTAssertEqual(rig.sink.scans, [.likely], "浏览报出来了：下一遍不起")
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        await controller.stopCasting()
    }

    /// 正常那条路一字不变：服务浏览 3 秒之内报出来的，一条试连都不起——之后时钟走过 3 秒也不起。
    func testWhenBrowsingAnswersInTimeNothingIsProbed() async throws {
        let rig = Rig(scans: true)
        defer { rig.monitor.stop() }
        rig.sink.reachableByProbingOnly(Self.carByProbing)
        try await lookingForTheCar(rig)
        let controller = rig.controller

        rig.clock.advance(by: .milliseconds(400))
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.stages.last, "car_located afterMs=400 by=browse")
        rig.clock.advance(by: CastController.bluetoothProbeAfter)
        await rig.settle()
        XCTAssertEqual(rig.sink.scans, [], "浏览按时报了：不试连")
        XCTAssertFalse(rig.stages.contains { $0.hasPrefix("probe") })
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        await controller.stopCasting()
    }

    /// 两头都没有（浏览不报、多半在的那几个地址也一直连不上）：连上网之后第 3、7、11、15、19 秒各试一遍，一共
    /// 5 遍，每遍还是那几个地址，不接着扫别的；和原来一样等满 20 秒，以「连不上车机」收场，之后不再试。
    func testWhenNothingFindsTheCarItIsProbedFiveTimesAndEndsAtTheLimitAsBefore() async throws {
        let rig = Rig(scans: true)
        defer { rig.monitor.stop() }
        try await lookingForTheCar(rig)
        let notes = rig.notes

        for (round, at) in [(1, 3_000), (2, 7_000), (3, 11_000), (4, 15_000), (5, 19_000)] {
            let mark = rig.clock.scheduledCount
            let wait = round == 1 ? CastController.bluetoothProbeAfter : CastController.bluetoothProbeEvery
            rig.clock.advance(by: wait)
            try await waitUntil("第 \(round) 遍试完，一个都没连上") {
                rig.stages.last == "probe_finished tried=1 found=0 afterMs=\(at) round=\(round)"
            }
            // 下一遍的闹钟挂上了再拨钟（先记那一笔、再回控制器挂）。
            let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothProbeEvery)
            XCTAssertTrue(armed, "第 \(round) 遍之后")
        }
        rig.clock.advance(by: .milliseconds(999))
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertNotNil(snapshot.session, "差 1 毫秒满 20 秒：还在找")
        XCTAssertEqual(rig.sink.scans, Array(repeating: .likely, count: 5))
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("这一次投屏结束了") { notes.notes(about: "cast.end").count == 1 }
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable)
        XCTAssertEqual(rig.stages.last, "fallback reason=car_not_found afterMs=20000 asked=1")
        XCTAssertEqual(rig.sink.connects, [])
        rig.clock.advance(by: CastController.bluetoothProbeEvery)
        await rig.settle()
        XCTAssertEqual(rig.sink.scans.count, 5, "到点了：第 23 秒那一遍不起")
        XCTAssertEqual(rig.stages.last, "fallback reason=car_not_found afterMs=20000 asked=1")
    }

    /// 试连着的时候用户点了停止：试连跟着收掉，之后不再起下一遍，那一台再连得上也不投。
    func testStoppingWhileProbingCallsTheProbeOff() async throws {
        let rig = Rig(scans: true)
        defer { rig.monitor.stop() }
        rig.sink.probesHang()
        try await lookingForTheCar(rig)
        let (controller, sink) = (rig.controller, rig.sink)

        rig.clock.advance(by: CastController.bluetoothProbeAfter)
        try await waitUntil("试连起了") { sink.scans == [.likely] }
        XCTAssertEqual(rig.stages.last, "probe_started afterMs=3000 round=1")
        await controller.stopCasting()
        try await waitUntil("试连被收掉了") { sink.cancelledScans == 1 }
        try await waitUntil("收掉的那一遍记了一笔") {
            rig.stages.last == "probe_finished tried=0 found=0 why=cancelled afterMs=3000 round=1"
        }
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
        XCTAssertFalse(rig.stages.contains { $0.hasPrefix("car_located") })
        XCTAssertEqual(rig.sink.connects, [])
        rig.clock.advance(by: CastController.bluetoothLocateLimit)
        await rig.settle()
        XCTAssertEqual(sink.scans, [.likely], "停了：之后不再起下一遍")
        XCTAssertEqual(rig.stages.last, "probe_finished tried=0 found=0 why=cancelled afterMs=3000 round=1")
    }

    /// 两遍之间（上一遍一个都没连上、下一遍的闹钟挂着）用户点了停止：那只闹钟跟着撤，之后不再试。
    func testStoppingBetweenTwoProbesStartsNoFurtherOne() async throws {
        let rig = Rig(scans: true)
        defer { rig.monitor.stop() }
        try await lookingForTheCar(rig)
        let (controller, sink) = (rig.controller, rig.sink)

        let mark = rig.clock.scheduledCount
        rig.clock.advance(by: CastController.bluetoothProbeAfter)
        try await waitUntil("头一遍一个都没连上") {
            rig.stages.last == "probe_finished tried=1 found=0 afterMs=3000 round=1"
        }
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothProbeEvery)
        XCTAssertTrue(armed, "下一遍的闹钟挂上了")
        await controller.stopCasting()
        sink.reachableByProbingOnly(Self.carByProbing)
        rig.clock.advance(by: CastController.bluetoothLocateLimit)
        await rig.settle()
        XCTAssertEqual(sink.scans, [.likely], "停了：下一遍不起")
        XCTAssertEqual(sink.connects, [])
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
    }

    /// 接收端种类那一头没去试（它正忙着、发现没开着……）：记下为什么，照旧等浏览、到下一遍再问——之后浏览报出来的
    /// 照常投。
    /// 这一种接收端不会应要求找、或者运行环境没给本机地址表的：到了 3 秒什么都不起。
    func testWhenTheProbeIsNotCarriedOutBrowsingIsStillAwaited() async throws {
        let rig = Rig(scans: true)
        defer { rig.monitor.stop() }
        rig.sink.probesAnswer(ReceiverScanOutcome(notScanned: .busy))
        try await lookingForTheCar(rig)
        let controller = rig.controller
        let mark = rig.clock.scheduledCount
        rig.clock.advance(by: CastController.bluetoothProbeAfter)
        try await waitUntil("没去试，记了为什么") {
            rig.stages.last == "probe_finished tried=0 found=0 why=busy afterMs=3000 round=1"
        }
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothProbeEvery)
        XCTAssertTrue(armed, "下一遍的闹钟挂上了")
        rig.clock.advance(by: CastController.bluetoothProbeEvery)
        try await waitUntil("下一遍照样去问，还是没去试") {
            rig.stages.last == "probe_finished tried=0 found=0 why=busy afterMs=7000 round=2"
        }
        rig.clock.advance(by: .seconds(2))
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.stages.last, "car_located afterMs=9000 by=browse")
        XCTAssertEqual(rig.sink.scans, [.likely, .likely])
        await controller.stopCasting()

        let plain = Rig()
        defer { plain.monitor.stop() }
        plain.sink.reachableByProbingOnly(Self.carByProbing)
        try await lookingForTheCar(plain)
        plain.clock.advance(by: CastController.bluetoothProbeAfter)
        await plain.settle()
        XCTAssertEqual(plain.sink.scans, [], "没有本机地址表：这一手用不上")
        XCTAssertEqual(plain.stages.last, "wifi_joined afterMs=0")
        await plain.controller.stopCasting()
    }

    /// 正在找车机的时候用户点了停止：干净地停，不留定时器，之后车机出现也不投。
    func testStoppingWhileLookingForTheCarLeavesNothingBehind() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let (controller, phone) = (rig.controller, rig.phone)
        let timersBefore = rig.clock.pendingCount
        await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        try await waitUntil("手机被请去连") { phone.joined == "Car-AP" }
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("在找车机") { rig.stages.count == 2 }

        await controller.stopCasting()
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
        XCTAssertEqual(rig.clock.pendingCount, timersBefore, "找车机的那只定时器撤掉了")
        rig.sink.appear(Self.car)
        await rig.settle()
        XCTAssertEqual(rig.sink.connects, [], "停了之后车机出现也不去连")
        XCTAssertEqual(rig.stages.count, 2, "用户停的：不记「没找到」")
    }

    /// 默认不算数：没打开的时候叫它什么都不发生，只回一句「没接」、记一笔为什么。
    func testItDoesNothingUnlessTurnedOn() async throws {
        let rig = Rig(enabled: false)
        defer { rig.monitor.stop() }
        let taken = await rig.controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .notTaken)
        await rig.settle()
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(rig.made.count, 0)
        XCTAssertEqual(rig.stages, ["not_taken reason=off"])
        XCTAssertTrue(rig.scopes.isEmpty)
    }

    /// 用户此刻选的投屏协议不是蓝牙里那台车机的那一种：不开投，回「没接」——不然点了那一行什么都不发生、
    /// 也没有一句话。
    func testItIsNotTakenWhenTheUserHasPickedAnotherProtocol() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        let taken = await rig.controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: SinkID("some.other.protocol"))
        XCTAssertEqual(taken, .notTaken)
        await rig.settle()
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(rig.made.count, 0)
        XCTAssertEqual(rig.stages, ["not_taken reason=other_protocol"])
    }

    /// 蓝牙那一次开投要先等上一次投屏收干净（用户刚停的那一次还在收尾）；等的工夫用户又点了别的（这里是
    /// 「停止」）：不开投，回「没接」，记 `not_taken reason=superseded`——叫的那一头（`BluetoothCarConnector`）拿这个
    /// 返回值知道不能说「交出去了」。上一次的内容源收尾收得慢（真的车载界面要挂断手机、关几个口），正好有这段工夫。
    func testItIsNotTakenWhenTheUserStopsWhileItWaitsForThePreviousCastToWindDown() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let (controller, phone, made) = (rig.controller, rig.phone, rig.made)
        let first = await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(first, .taken)
        try await waitUntil("头一次：内容源起来了，手机被请去连") { phone.joined == "Car-AP" }

        // 用户停了头一次：它的内容源收尾停在那儿（控制器收尾时停一次，编排器被取消时自己也停一次）。这时快照里
        // 已经没有投屏了。
        phone.holdStops()
        let winding = Task { await controller.stopCasting() }
        try await waitUntil("头一次在收尾，内容源的收尾停在那儿") {
            guard phone.stopsHeld >= 1 else { return false }
            return await controller.snapshot.session == nil
        }
        // 蓝牙那一行又点了一次：它等头一次收干净。排上队的那一台在快照里是「正在连接」，看到它就是排上了。
        // （Mac 上的编译器对「任务里直接写 `Self.fromTheCar`、不写任务的类型」报 `pattern that the region-based
        // isolation checker does not understand`，Linux 上的不报。先取成局部量、把任务的类型写明它就不报；这两样
        // 是哪一样起的作用没有分开试。）
        let wifi = Self.fromTheCar
        let sink = TwoReceiverSink.sinkID
        let second: Task<BluetoothCarCastAnswer, Never> = Task {
            await controller.castToCarHeardOverBluetooth(named: "车机", wifi: wifi, via: sink)
        }
        try await waitUntil("第二次排上了，在等头一次的内容源收尾") {
            await controller.snapshot.session?.phase == .connecting
        }
        // 等的工夫用户点了停止。快照里不再有排着队的那一台，就是「停止」已经算数了——这之后才放内容源收尾。
        let stopping = Task { await controller.stopCasting() }
        try await waitUntil("停止算数了：没有在排队的了") { await controller.snapshot.session == nil }
        phone.releaseStops()
        let taken = await second.value
        await stopping.value
        await winding.value

        XCTAssertEqual(taken, .notTaken, "被后来的那一下点按顶掉了：没开始")
        XCTAssertEqual(
            rig.stages, ["joining_wifi joinLimitMs=30000 locateLimitMs=20000", "not_taken reason=superseded"])
        XCTAssertEqual(made.count, 1, "第二次没有起内容源")
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(rig.ends.map { $0["cause"] }, ["stoppedInApp"])
    }

    /// 已经有一次投屏了就不接。首页那一行是清单空着、没在投的时候才有的；用户点它到拿到热点隔着蓝牙里
    /// 的几秒，这几秒里车机在网络上露了面、照平常那样开投了（上次用的那一台自动连上了，或者用户点了清单里的
    /// 那一行）。蓝牙这一次再接，就是把刚开始的那一次停掉、拿一台暂定的接收端从头再来。
    func testItIsNotTakenWhenACastIsAlreadyOnAndThatCastIsLeftAlone() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("Car-AP")
        rig.addresses.set([Self.carWiFi, Self.hotspot])
        try rig.vault.save(
            networkName: "Car-AP", password: "car-pass-12", for: ReceiverInterfaceSize.key(for: Self.car))
        let (controller, made) = (rig.controller, rig.made)
        rig.sink.appear(Self.car)
        await controller.startDiscovery()
        try await waitUntil("车机在清单里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("照平常那样投上了") { isStreaming(await controller.snapshot) }

        let taken = await controller.castToCarHeardOverBluetooth(
            named: "蓝牙里听到的车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .alreadyCasting)
        await rig.settle()
        let snapshot = await rig.snapshot()
        XCTAssertTrue(isStreaming(snapshot), "在投的那一次不受打扰")
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        XCTAssertEqual(snapshot.session?.peer.origin, .announced)
        XCTAssertEqual(made.count, 1, "没有另起内容源")
        XCTAssertEqual(rig.sink.connects, ["HU-CAR"], "没有再连一次")
        XCTAssertEqual(rig.stages, ["not_taken reason=already_casting"])
        XCTAssertEqual(rig.ends.count, 0, "没有哪一次被停掉")
        XCTAssertFalse(rig.scopes.contains("new"), "判通断的那一头没被改成「只认新连上的网络」")
        await controller.stopCasting()
    }

    /// 正在连、排着队等上一次收尾的那一台也算「已经有一次投屏了」：用户点了清单里的那一行，那一下算数。
    func testItIsNotTakenWhileAnotherCastIsQueuedBehindAWindingDownOne() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("Car-AP")
        rig.addresses.set([Self.carWiFi, Self.hotspot])
        try rig.vault.save(
            networkName: "Car-AP", password: "car-pass-12", for: ReceiverInterfaceSize.key(for: Self.car))
        let (controller, phone, made) = (rig.controller, rig.phone, rig.made)
        rig.sink.appear(Self.car)
        await controller.startDiscovery()
        try await waitUntil("车机在清单里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        await controller.cast(to: row)
        try await waitUntil("头一次投上了") { isStreaming(await controller.snapshot) }

        // 用户停了、紧接着又点了清单里的那一行：头一次的内容源收尾停在那儿，第二次排着队（快照里「正在连接」）。
        phone.holdStops()
        let stopping = Task { await controller.stopCasting() }
        try await waitUntil("头一次在收尾") {
            guard phone.stopsHeld >= 1 else { return false }
            return await controller.snapshot.session == nil
        }
        // （收尾停着的那几处，用例不管怎么收场都放开：下面等不到的时候是一条红，不是一遍卡死。）
        defer { phone.releaseStops() }
        let again = Task { await controller.cast(to: row) }
        try await waitUntil("第二次排上了") { await controller.snapshot.session?.phase == .connecting }

        // 蓝牙那一次当场就有回话，不等头一次收完（它要是接了，会排在后面等，这里就等不到这一笔）。
        let wifi = Self.fromTheCar
        let sink = TwoReceiverSink.sinkID
        let bluetooth: Task<BluetoothCarCastAnswer, Never> = Task {
            await controller.castToCarHeardOverBluetooth(named: "蓝牙里听到的车机", wifi: wifi, via: sink)
        }
        try await waitUntil("蓝牙那一次当场被挡在外面") { rig.stages == ["not_taken reason=already_casting"] }
        let taken = await bluetooth.value
        XCTAssertEqual(taken, .alreadyCasting)
        phone.releaseStops()
        await stopping.value
        await again.value
        try await waitUntil("排着队的那一次照常投上了") { isStreaming(await controller.snapshot) }
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        XCTAssertEqual(made.count, 2, "头一次和排着队的那一次，没有蓝牙的那一次")
        XCTAssertEqual(rig.sink.connects, ["HU-CAR", "HU-CAR"])
        await controller.stopCasting()
    }

    // MARK: 自动连上的那一次局域网这一路没投成：换到蓝牙

    /// 上次用的那一台名下没存着热点；手机在车机的热点上，车机在网络上露面，App 自动开投——不带热点的试投，请
    /// 手机来连的那一句发出去了，3 秒里手机没来连（手机没把这个网络认成车载用的时候就是这样，等多久都不来）。
    /// 到点：这一次收场，控制器**不等人点**，接着经蓝牙向车机要热点。
    private func anAutoConnectedProbeTimesOutAndTheCarIsAsked(_ rig: Rig) async throws {
        try await castToTheCarOnce(rig)
        try rig.vault.clear(for: ReceiverInterfaceSize.key(for: Self.car))
        let (controller, made) = (rig.controller, rig.made)
        rig.sink.disappear(Self.car)
        try await waitUntil("下过车：车机不在清单里了") { await controller.snapshot.receivers.rows.isEmpty }
        // 下一次上车是十分钟之后的事：用户点的停止要满了时限才放开自动连。
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        // 试投的那一遍手机不来连，也不当场见分晓（到点是控制器掐的）。
        rig.phone.holdVerdicts()
        rig.sink.appear(Self.car)
        try await waitUntil("车机露面：自动开投，不带热点的试投") {
            // 内容源造出来了不等于控制器已经订上它报的事：等这一次投屏进了快照（那时已经订上了），下面再让它报。
            guard made.count == 2 else { return false }
            return await controller.snapshot.session != nil
        }
        XCTAssertNil(made.last?.source.wifi)
        XCTAssertEqual(rig.starts, ["user", "auto"])
        made.last?.source.says(SourceActivity(hasAskedPhone: true))
        try await waitUntil("请手机来连的那一句发出去了：开始掐 3 秒") {
            rig.probes == ["state=asked limitMs=3000"]
        }
        rig.clock.advance(by: CastController.probeLimit)
        try await waitUntil("到点：这一次收场，接着经蓝牙向车机要") { rig.bluetooth.asks == 1 }
        XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=ask_car")
        let snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertEqual(snapshot.autoRetry?.step, .askingCarOverBluetooth, "快照里说：正经蓝牙向车机要")
        XCTAssertEqual(snapshot.autoRetry?.peer.identity, "HU-CAR")
        XCTAssertEqual(rig.asks.all, [], "用户点的那个口子没被叫：没有人点过")
    }

    /// 接着上面：车机在蓝牙里给了热点（这一段算它 5 秒），带着它请手机重连一次，在网络上找到车机，出画面。
    private func theCarGivesItsHotspotAndTheCastGetsThere(_ rig: Rig) async throws {
        let (controller, made) = (rig.controller, rig.made)
        rig.clock.advance(by: .seconds(5))
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("带着车机给的热点请手机去连；此刻连着的不算，在等它重连") {
            guard made.count == 3 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar)
        XCTAssertEqual(made.last?.source.joinsWiFiFirst, true)
        let joining = await rig.snapshot()
        XCTAssertNil(joining.autoRetry, "有一次投屏了：那一段收起来，这一次自己在快照里")
        // 手机断开、重连上车机的热点（这一下系统才把它认成车载用的网络），车机在网络上被找到。
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
    }

    /// 车机不是上次用的那一台（之后又在家里的测试台上投过）、它的「自动连接」开着：它露面照样自己连；试投 3 秒
    /// 没等来手机，控制器照样不等人点、经蓝牙向它要——原先这一手只对上次用的那一台。要来的热点和这一次投屏
    /// 算在车机那一行，不落到上次用的测试台那一行。
    func testAnAutoConnectedCarThatIsNotTheLastUsedOneIsAlsoAskedAndTheCastStaysOnItsRow() async throws {
        let rig = Rig(flow: true, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        let before = try await aCarThatIsNotTheLastUsedIsAskedAfterItsProbeTimedOut(rig)
        let (controller, made) = (rig.controller, rig.made)
        let (carKey, benchKey) = (
            ReceiverInterfaceSize.key(for: Self.car), ReceiverInterfaceSize.key(for: TwoReceiverSink.bench)
        )

        rig.clock.advance(by: .seconds(5))
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("带着车机给的热点请手机去连") { made.count == before + 2 }
        XCTAssertEqual(rig.starts.last, "auto")
        let joining = await rig.snapshot()
        let rows = Dictionary(uniqueKeysWithValues: joining.cars.map { ($0.id, $0.activity) })
        XCTAssertEqual(Set(rows.keys), [carKey, benchKey], "清单里还是这两台，不另起一行")
        switch rows[carKey] {
        case .joiningHotspot(_, _, .fromBluetooth)?, .locating(.fromBluetooth)?,
            .session(.hotspotFromBluetooth)?:
            break
        default:
            XCTFail("这一次投屏该在车机那一行：\(rows)")
        }
        if case .session? = rows[benchKey] { XCTFail("不落到上次用的测试台那一行：\(rows)") }
        if case .joiningHotspot? = rows[benchKey] { XCTFail("不落到上次用的测试台那一行：\(rows)") }
        rig.phone.releaseVerdicts()
        await controller.stopCasting()
    }

    /// 带着车机给的热点去连、还没在网络上认出它的那一段，这一次投屏还在暂定的那一台上：这时删它（它不是上次
    /// 用的那一台）不给删——正连着的就是它。
    func testACarBeingJoinedThatIsNotTheLastUsedOneCannotBeDeleted() async throws {
        let rig = Rig(flow: true, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        let before = try await aCarThatIsNotTheLastUsedIsAskedAfterItsProbeTimedOut(rig)
        let (controller, made) = (rig.controller, rig.made)
        let carKey = ReceiverInterfaceSize.key(for: Self.car)
        rig.clock.advance(by: .seconds(5))
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("带着车机给的热点请手机去连") { made.count == before + 2 }
        let joining = await rig.snapshot()
        XCTAssertNotNil(joining.session)
        XCTAssertNil(joining.session?.peer.identity, "前提：这一次还在暂定的那一台上")
        XCTAssertEqual(joining.lastReceiver?.identity, "HU-BENCH", "前提：它不是上次用的那一台")

        let deleted = await controller.deleteCar(receiverKey: carKey)
        XCTAssertFalse(deleted, "正连着它：不给删")
        let after = await rig.snapshot()
        XCTAssertNotNil(after.session, "那一次投屏照旧在")
        XCTAssertTrue(after.cars.contains { $0.id == carKey && $0.remembered }, "它还在用过的车机里")
        rig.phone.releaseVerdicts()
        await controller.stopCasting()
    }

    /// 不是上次用的那一台，它等着再试的那一轮正排着：把它删了，那一轮作废，到点不再替它去要（原先只有删
    /// 上次用的那一台、或者蓝牙那一头正替它要着时才作废）。
    func testDeletingACarThatIsNotTheLastUsedCancelsTheRoundWaitingToRetryIt() async throws {
        let rig = Rig(flow: true, autoAsks: true, listsCars: true)
        defer { rig.monitor.stop() }
        _ = try await aCarThatIsNotTheLastUsedIsAskedAfterItsProbeTimedOut(rig)
        let controller = rig.controller
        // 连接器走到哪一步照真手机上那样报给控制器：没要到之后，「正替它要着」那一格就不在了。
        await controller.bluetoothConnection(.working(.reaching))
        await controller.bluetoothConnection(.failed(.timedOut))
        rig.bluetooth.ends(.fails(.timedOut))
        try await waitUntil("没要到：等着再要") {
            await controller.snapshot.autoRetry?.step == .waiting(secondsLeft: 5)
        }

        let deleted = await controller.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: Self.car))
        XCTAssertTrue(deleted)
        let after = await rig.snapshot()
        XCTAssertNil(after.autoRetry, "等着再试的那一段收起来")
        XCTAssertEqual(rig.retries.last, "state=cancelled why=deleted tried=0")
        rig.clock.advance(by: .seconds(5))
        await rig.settle()
        XCTAssertEqual(rig.bluetooth.asks, 1, "到点不再替删掉的那一台去要")
        rig.phone.releaseVerdicts()
    }

    /// 车机投成过一次，之后回家在测试台上投过（上次用的换成了测试台）；十分钟之后上车，车机名下没存着热点、
    /// 手机连着它的网，它露面：自己开投（不带热点的试投），3 秒没等来手机，控制器不等人点、经蓝牙向它要
    /// （还没答）。返回试投之前造过几个内容源。
    private func aCarThatIsNotTheLastUsedIsAskedAfterItsProbeTimedOut(_ rig: Rig) async throws -> Int {
        try await castToTheCarOnce(rig)
        let (controller, made) = (rig.controller, rig.made)
        let (carKey, benchKey) = (
            ReceiverInterfaceSize.key(for: Self.car), ReceiverInterfaceSize.key(for: TwoReceiverSink.bench)
        )
        // 回了家，在测试台上投了一次：上次用的换成测试台。
        rig.sink.disappear(Self.car)
        rig.phone.join("home")
        rig.addresses.set([LocalAddress(interfaceName: "en0", address: "192.0.2.23", prefixLength: 24)])
        rig.monitor.recheck()
        await controller.refreshLocalAddresses()
        try rig.vault.save(networkName: "home", password: "home-pass-1", for: benchKey)
        rig.sink.appear(TwoReceiverSink.bench)
        try await waitUntil("测试台在清单里") {
            await controller.snapshot.receivers.rows.map(\.peer.identity) == ["HU-BENCH"]
        }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("测试台上投上了") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
        rig.sink.disappear(TwoReceiverSink.bench)
        try await waitUntil("测试台也不在清单里了") { await controller.snapshot.receivers.rows.isEmpty }
        let home = await rig.snapshot()
        XCTAssertEqual(home.lastReceiver?.identity, "HU-BENCH", "前提：车机不是上次用的那一台")

        // 十分钟之后上车：车机名下没存着热点，手机连着它的网，它露面。
        try rig.vault.clear(for: carKey)
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        rig.phone.join("Car-AP")
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        await controller.refreshLocalAddresses()
        rig.phone.holdVerdicts()
        let before = made.count
        rig.sink.appear(Self.car)
        try await waitUntil("车机露面：自己开投，不带热点的试投") {
            guard made.count == before + 1 else { return false }
            return await controller.snapshot.session != nil
        }
        XCTAssertEqual(rig.starts.last, "auto")
        made.last?.source.says(SourceActivity(hasAskedPhone: true))
        try await waitUntil("开始掐 3 秒") { rig.probes.last == "state=asked limitMs=3000" }
        rig.clock.advance(by: CastController.probeLimit)
        try await waitUntil("到点：不等人点，经蓝牙向它要") { rig.bluetooth.asks == 1 }
        XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=ask_car")
        XCTAssertEqual(rig.asks.all, [], "用户点的那个口子没被叫")
        let asking = await rig.snapshot()
        XCTAssertEqual(asking.autoRetry?.peer.identity, "HU-CAR")
        return before
    }

    /// 从头到尾没有人点：自动开投的试投 3 秒没等来手机 → 控制器自己经蓝牙向车机要到热点 → 带着它让手机重连
    /// → 找到车机 → 出画面；热点记到这台车机名下。两次开投都记成自动的。（原来停在试投到点的那一下，等用户
    /// 点了才往下走。）
    func testAnAutoConnectedProbeThatTimesOutGoesOnOverBluetoothWithoutATapToAPicture() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        XCTAssertEqual(rig.autoAsks, ["state=started after=2"])
        try await theCarGivesItsHotspotAndTheCastGetsThere(rig)

        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        XCTAssertEqual(rig.starts, ["user", "auto", "auto"], "试投和蓝牙那一头回来开投的这一次：都没有人点")
        XCTAssertEqual(rig.bluetooth.asks, 1)
        XCTAssertEqual(rig.asks.all, [])
        let (notes, vault) = (rig.notes, rig.vault)
        try await waitUntil("热点记到这台车机名下了") { notes.notes(about: "ble.cast.saved").count == 1 }
        XCTAssertEqual(try vault.credentials(for: ReceiverInterfaceSize.key(for: Self.car)), Self.fromTheCar)
        try await waitUntil("蓝牙那一头答了") { rig.autoAsks.count == 2 }
        XCTAssertEqual(rig.autoAsks.last, "state=ended outcome=handed afterMs=5000")
        rig.phone.releaseVerdicts()
        await rig.controller.stopCasting()
    }

    /// 接着上面那一条：投上之后熄火下车（没点停止，两分钟后这一次自己收场）。**下回上车它照常自动连**——试投
    /// 没成时按住的「这一台不自动连」，在它出了画面的那一下放开了；这回名下存着热点，带着去，不再绕蓝牙。
    func testAfterGettingAPictureThatWayTheCarIsAutoConnectedAgainNextTime() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        try await theCarGivesItsHotspotAndTheCastGetsThere(rig)
        let (controller, notes, made) = (rig.controller, rig.notes, rig.made)
        try await waitUntil("热点记下了") { notes.notes(about: "ble.cast.saved").count == 1 }

        // 熄火下车：手机离开车机的网络（没了满 2.5 秒才算断），车机也从网络上消失。
        rig.phone.join(nil)
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.clock.advance(by: .milliseconds(2_500))
        rig.sink.disappear(Self.car)
        try await waitUntil("在等网络回来，车机也不在清单里了") {
            let snapshot = await controller.snapshot
            guard case .waitingForLink? = snapshot.session?.phase else { return false }
            return snapshot.receivers.rows.isEmpty
        }
        rig.clock.advance(by: .seconds(120))
        try await waitUntil("两分钟：这一次自己收场") { await controller.snapshot.session == nil }
        let ended = await rig.snapshot()
        XCTAssertNil(ended.lastFailure, "不算失败")

        // 下回上车：手机连上车机的热点，车机露面。
        rig.phone.join("Car-AP")
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        rig.sink.appear(Self.car)
        try await waitUntil("照常自动连上、出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.starts, ["user", "auto", "auto", "auto"])
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar, "名下存着了：带着去")
        XCTAssertEqual(made.last?.source.joinsWiFiFirst, false)
        XCTAssertEqual(rig.bluetooth.asks, 1, "不再绕蓝牙")
        rig.phone.releaseVerdicts()
        await controller.stopCasting()
    }

    /// 车机在蓝牙里没给成（没听到车机）：没有新的一次投屏，快照里「正经蓝牙向车机要」那一段收起来，留下的是
    /// 试投没成的那一次；这台照旧按着——它两秒后又在网络上露面，不再自动试投一圈。
    func testWhenTheCarGivesNothingOverBluetoothWhatIsLeftIsTheFailedProbe() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        let controller = rig.controller
        rig.clock.advance(by: .seconds(15))
        rig.bluetooth.ends(.fails(.carNotHeard))
        try await waitUntil("那一头没要到：那一段收起来") { await controller.snapshot.autoRetry == nil }
        XCTAssertEqual(
            rig.autoAsks,
            ["state=started after=2", "state=ended outcome=failed reason=carNotHeard afterMs=15000"])
        var snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertEqual(rig.made.count, 2, "没有新的一次投屏")
        XCTAssertEqual(rig.retries, ["state=gave_up why=bluetooth_carNotHeard tried=0"])
        XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 0)

        rig.sink.disappear(Self.car)
        try await waitUntil("车机从清单里消失") { await controller.snapshot.receivers.rows.isEmpty }
        rig.sink.appear(Self.car)
        try await waitUntil("又露面了") { await controller.snapshot.receivers.rows.count == 1 }
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "照旧按着：不再自动试投一圈")
        XCTAssertEqual(rig.starts, ["user", "auto"])
        XCTAssertEqual(rig.bluetooth.asks, 1)
        rig.phone.releaseVerdicts()
    }

    /// 控制器自己去要着的时候，车机从网络上消失、手机回了家里的网，用户点了上次用的那一台（「先连上车机的热点
    /// 再开投」的那个入口）。两种都算他点的，哪怕控制器起的那一回还没收场：名下没存着热点——走用户的口子去要，
    /// 蓝牙那一头之后回来开投的那一次是用户的；名下这时存上了热点——带着存着的那一组去连的那一次是用户的。
    func testATapOnTheLastUsedCarDuringAnAutomaticAskMakesWhatFollowsTheUsers() async throws {
        // 名下没存着。
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        let controller = rig.controller
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在清单里了") { await controller.snapshot.receivers.rows.isEmpty }
        rig.phone.join("home")
        rig.addresses.set([Self.homeWiFi, Self.hotspot])
        rig.monitor.recheck()
        await controller.refreshLocalAddresses()
        await controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(rig).last, "state=ask_car")
        XCTAssertEqual(rig.asks.all.count, 1, "走的是用户的那个口子")
        let asked = await rig.snapshot()
        XCTAssertNil(asked.autoRetry, "用户自己去要了：不再是控制器自己接着办的那一段")
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("蓝牙那一头回来开投") { rig.starts.count == 3 }
        XCTAssertEqual(rig.starts, ["user", "auto", "user"])
        rig.phone.releaseVerdicts()
        await controller.stopCasting()

        // 名下这时存上了热点（用户刚填的）。
        let saved = Rig(flow: true, autoAsks: true)
        defer { saved.monitor.stop() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(saved)
        saved.sink.disappear(Self.car)
        try await waitUntil("车机不在清单里了") { await saved.controller.snapshot.receivers.rows.isEmpty }
        saved.phone.join("home")
        saved.addresses.set([Self.homeWiFi, Self.hotspot])
        saved.monitor.recheck()
        await saved.controller.refreshLocalAddresses()
        try saved.vault.save(
            networkName: "Car-AP", password: "car-pass-12", for: ReceiverInterfaceSize.key(for: Self.car))
        await saved.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(saved).last, "state=saved")
        XCTAssertEqual(saved.starts, ["user", "auto", "user"], "带着存着的那一组去连的这一次：用户点的")
        saved.phone.releaseVerdicts()
        await saved.controller.stopCasting()
    }

    /// 自动换到蓝牙投的那一次没成（连上了车机的热点，可 20 秒里没在网络上找到车机——热点没来得及记到它名下）：
    /// 隔 5 秒再试。这一轮里不带热点的试投已经到过点了，**再试不再原样试投**（手机没把这个网络认成车载用的时候
    /// 等多久都不来），直接经蓝牙向车机要；这回找到了车机、出画面，这一轮结束。
    func testARetryAfterTheProbeTimedOutGoesStraightToBluetoothInsteadOfProbingAgain() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await theCastOverBluetoothFindsNoCarAndTheRetryAsksTheCarAgain(
            rig, first: .gives(Self.fromTheCar))
        let (controller, made) = (rig.controller, rig.made)

        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("又带着车机给的热点请手机去连") {
            guard made.count == 4 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        try await waitUntil("这回找到了车机：出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.starts, ["user", "auto", "auto", "auto"])
        XCTAssertEqual(rig.retries.last, "state=succeeded tried=1")
        rig.phone.releaseVerdicts()
        await controller.stopCasting()
    }

    /// 一轮里先后经蓝牙要了两回，头一回的回话迟到了（热点早交了、那一次投屏也早没成了，它这才说「交了」）：
    /// 对不上号的回话不算——正办着的第二回不受它影响，这一轮也不因为它收掉。
    func testALateAnswerFromAnEarlierAskDoesNotTouchTheOneGoingOn() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await theCastOverBluetoothFindsNoCarAndTheRetryAsksTheCarAgain(
            rig, first: .givesAndAnswersLater(Self.fromTheCar))
        XCTAssertEqual(rig.autoAsks, ["state=started after=2", "state=started after=3"], "前提：头一回还没回话")

        rig.bluetooth.ends(.answersLate, ask: 1)
        try await waitUntil("头一回的回话到了") { rig.autoAsks.count == 3 }
        XCTAssertEqual(rig.autoAsks.last?.hasPrefix("state=ended outcome=handed"), true)
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry?.step, .askingCarOverBluetooth, "第二回还办着")
        XCTAssertEqual(rig.retries.last, "state=started n=1 via=bluetooth waitedMs=5000", "这一轮没有因此收掉")

        rig.bluetooth.ends(.fails(.carNotHeard))
        let controller = rig.controller
        try await waitUntil("第二回没要到：这一轮到此为止") { await controller.snapshot.autoRetry == nil }
        XCTAssertEqual(rig.retries.last, "state=gave_up why=bluetooth_carNotHeard tried=1")
        rig.phone.releaseVerdicts()
    }

    /// 自动换到蓝牙之后：车机给了热点（`first` 说头一回怎么收的场）、手机重连上了，可车机这一阵不在网络上，
    /// 找了 20 秒没找到，这一次没成；车机回到网络上，隔 5 秒到点——直接经蓝牙向车机要第二回（还没答）。
    private func theCastOverBluetoothFindsNoCarAndTheRetryAsksTheCarAgain(
        _ rig: Rig, first: ScriptedBluetoothAsk.Ending
    ) async throws {
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        let (controller, made, notes) = (rig.controller, rig.made, rig.notes)
        rig.sink.disappear(Self.car)
        try await waitUntil("车机从网络上消失") { await controller.snapshot.receivers.rows.isEmpty }
        rig.bluetooth.ends(first)
        try await waitUntil("带着车机给的热点请手机去连") {
            guard made.count == 3 else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        let mark = rig.clock.scheduledCount
        rig.addresses.set([])
        rig.monitor.recheck()
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothLocateLimit)
        XCTAssertTrue(armed, "手机重连上了：找车机的那只 20 秒闹钟挂上了")
        rig.clock.advance(by: CastController.bluetoothLocateLimit)
        try await waitUntil("没找到车机：这一次没成") { notes.notes(about: "cast.end").count == 3 }
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable)
        XCTAssertEqual(snapshot.autoRetry?.step, .waiting(secondsLeft: 5))
        XCTAssertEqual(snapshot.autoRetry?.retriesDone, 0)
        XCTAssertEqual(snapshot.autoRetry?.peer.identity, "HU-CAR", "再试的是清单里那一台，不是蓝牙里暂定的那一台")

        // 车机回到网络上；到点：不再原样试投，直接经蓝牙向车机要。
        rig.sink.appear(Self.car)
        try await waitUntil("车机又在清单里") { await controller.snapshot.receivers.rows.count == 1 }
        await rig.settle()
        XCTAssertEqual(rig.starts.count, 3, "还没到点：不提前连")
        rig.clock.advance(by: .seconds(5))
        try await waitUntil("到点：直接经蓝牙向车机要") { rig.bluetooth.asks == 2 }
        XCTAssertEqual(made.count, 3, "没有再起一遍不带热点的试投")
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.autoRetry?.step, .askingCarOverBluetooth)
        XCTAssertEqual(snapshot.autoRetry?.retriesDone, 1)
        XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 1)
        XCTAssertEqual(
            rig.retries,
            [
                "state=scheduled n=1 of=3 afterMs=5000 why=receiverUnreachable",
                "state=started n=1 via=bluetooth waitedMs=5000",
            ])
        XCTAssertEqual(rig.autoAsks.last, "state=started after=3", "记着是接在哪一次没成后面的")
    }

    /// 再试的那一遍是不带热点的试投、又没等来手机：能自己经蓝牙去要的（上次用的那一台，口子接着）接着去要；
    /// 走不了蓝牙的（组合根没接那个口子）原样再试一遍没用，这一轮到此为止，不去叫用户点的那个口子。
    func testARetryThatIsAProbeAndTimesOutGoesToBluetoothOrGivesUp() async throws {
        for wired in [true, false] {
            let rig = Rig(flow: true, autoAsks: wired)
            defer { rig.monitor.stop() }
            try await castToTheCarOnce(rig)
            try rig.vault.clear(for: ReceiverInterfaceSize.key(for: Self.car))
            let (controller, made, notes) = (rig.controller, rig.made, rig.notes)
            // 用户点它：不带热点的试投；车机那一头连不上（连的那一下被拒），以「无法访问车机」没成。
            rig.phone.holdVerdicts()
            rig.sink.refuseConnects()
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("这一次没成") { notes.notes(about: "cast.end").count == 2 }
            var snapshot = await rig.snapshot()
            XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable, "\(wired)")
            XCTAssertEqual(snapshot.autoRetry?.step, .waiting(secondsLeft: 5), "\(wired)")

            // 到点再试：还是试投（这一轮里试投没到过点）。这回连得上，可手机 3 秒没来连。
            rig.sink.acceptConnects()
            rig.clock.advance(by: .seconds(5))
            try await waitUntil("再试的那一遍开始了") {
                guard made.count == 3 else { return false }
                return await controller.snapshot.session != nil
            }
            XCTAssertEqual(rig.retries.last, "state=started n=1 via=probe waitedMs=5000", "\(wired)")
            made.last?.source.says(SourceActivity(hasAskedPhone: true))
            try await waitUntil("开始掐 3 秒") { rig.probes.last == "state=asked limitMs=3000" }
            rig.clock.advance(by: CastController.probeLimit)
            try await waitUntil("到点：这一遍收场") { notes.notes(about: "cast.end").count == 3 }
            // 去要的那一下是另起的任务里叫的：等它叫到了再看。
            if wired { try await waitUntil("接着经蓝牙向车机要") { rig.bluetooth.asks == 1 } }
            await rig.settle()
            snapshot = await rig.snapshot()
            XCTAssertEqual(rig.asks.all, [], "\(wired)：用户点的那个口子没被叫")
            if wired {
                XCTAssertEqual(rig.bluetooth.asks, 1, "接着经蓝牙向车机要")
                XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=ask_car")
                XCTAssertEqual(snapshot.autoRetry?.step, .askingCarOverBluetooth)
                XCTAssertEqual(snapshot.autoRetry?.retriesDone, 1)
                XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 1)
            } else {
                XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=none")
                XCTAssertNil(snapshot.autoRetry, "走不了蓝牙：到此为止")
                XCTAssertEqual(rig.retries.last, "state=gave_up why=probe_again tried=1")
                XCTAssertEqual(snapshot.lastEnding?.automaticRetries, 1)
                rig.clock.advance(by: .seconds(120))
                await rig.settle()
                XCTAssertEqual(rig.starts.count, 3, "不再试")
            }
            rig.phone.releaseVerdicts()
            await controller.stopCasting()
        }
    }

    /// 到点再试时不替用户换网、也不越过「要先填热点」那一条：手机这时已经不在车机的网段上、它名下又没存着热点
    /// ——到此为止；组合根说这一台现在点开始也不能直接投（`autoConnectBlocker`）——到此为止。
    func testARetryDoesNotSwitchNetworksOrPassTheAutoConnectGate() async throws {
        // 手机不在它的网段上了。
        let moved = Rig(flow: true)
        defer { moved.monitor.stop() }
        try await castToTheCarOnce(moved)
        try moved.vault.clear(for: ReceiverInterfaceSize.key(for: Self.car))
        moved.phone.holdVerdicts()
        moved.sink.refuseConnects()
        await moved.controller.cast(to: try unwrap(await moved.controller.snapshot.receivers.rows.first))
        let movedNotes = moved.notes
        try await waitUntil("这一次没成") { movedNotes.notes(about: "cast.end").count == 2 }
        moved.addresses.set([Self.homeWiFi, Self.hotspot])
        moved.monitor.recheck()
        await moved.controller.refreshLocalAddresses()
        moved.clock.advance(by: .seconds(5))
        try await waitUntil("到点：到此为止") { await moved.controller.snapshot.autoRetry == nil }
        XCTAssertEqual(moved.retries.last, "state=gave_up why=not_on_network tried=0")
        XCTAssertEqual(moved.starts.count, 2)
        XCTAssertEqual(moved.asks.all, [], "不经蓝牙去要：要到了就是替用户换网")
        moved.phone.releaseVerdicts()

        // 这一台现在不能直接投。
        let gated = Rig(flow: true, blocksAutoConnect: "no_wifi")
        defer { gated.monitor.stop() }
        try await castToTheCarOnce(gated)
        gated.sink.refuseConnects()
        await gated.controller.cast(to: try unwrap(await gated.controller.snapshot.receivers.rows.first))
        let gatedNotes = gated.notes
        try await waitUntil("这一次没成") { gatedNotes.notes(about: "cast.end").count == 2 }
        // 先等控制器把收场那一步做完（排上再试）再拨钟：结束那一笔记下的那一刻，那一步还没走完。
        let waitingToRetry = await gated.snapshot()
        XCTAssertEqual(waitingToRetry.autoRetry?.step, .waiting(secondsLeft: 5))
        gated.clock.advance(by: .seconds(5))
        try await waitUntil("到点：到此为止") { await gated.controller.snapshot.autoRetry == nil }
        XCTAssertEqual(gated.retries.last, "state=gave_up why=blocked_no_wifi tried=0")
        XCTAssertEqual(gated.starts.count, 2)
    }

    // MARK: 「连接车机热点并投屏」（上次用的那一台不在清单里、手机也不在它的网络上）

    private func joins(_ rig: Rig) -> [String] {
        rig.notes.notes(about: "cast.join").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 车机投成过一次（名下存着热点，它是「上次用的」），用户停了。
    private func castToTheCarOnce(_ rig: Rig) async throws {
        rig.phone.join("Car-AP")
        rig.addresses.set([Self.carWiFi])
        try rig.vault.save(
            networkName: "Car-AP", password: "car-pass-12", for: ReceiverInterfaceSize.key(for: Self.car))
        rig.sink.appear(Self.car)
        await rig.controller.startDiscovery()
        try await waitUntil("车机在清单里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        try await waitUntil("投上了") { isStreaming(await rig.controller.snapshot) }
        await rig.controller.stopCasting()
    }

    /// 之后手机回了家里的 Wi‑Fi（还开着个人热点），车机不在清单里了。
    private func usedTheCarOnceThenWentHome(_ rig: Rig) async throws {
        try await castToTheCarOnce(rig)
        rig.sink.disappear(Self.car)
        try await waitUntil("车机不在清单里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.phone.join("home")
        rig.addresses.set([Self.homeWiFi, Self.hotspot])
        rig.monitor.recheck()
        await rig.controller.refreshLocalAddresses()
    }

    /// 它名下存着真的热点名称和密码：带着它请系统去连车机的热点，连上了在那个网络上找车机、出画面——不碰车机的
    /// 蓝牙，也不把这一组再往库里存一遍。正连着的时候又点一下：已经有一次了，不另起。
    func testJoinAndCastWithASavedHotspotAsksThePhoneToJoinItAndThenFindsTheCar() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let (controller, phone, made) = (rig.controller, rig.phone, rig.made)
        let before = await rig.snapshot()
        XCTAssertEqual(before.lastReceiver?.identity, "HU-CAR")
        XCTAssertEqual(before.lastReceiverEndpoint, Self.car.id, "记着它上次出画面时的端点")
        XCTAssertFalse(
            CastController.phoneIsOnNetwork(ofEndpoint: Self.car.id, among: before.localAddresses),
            "前提：手机不在它的网段上")

        await controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("带着存着的热点请手机去连；在等车机的网络") {
            guard phone.joined == "Car-AP" else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(joins(rig), ["state=saved"])
        XCTAssertEqual(rig.stages, ["joining_wifi joinLimitMs=30000 locateLimitMs=20000"])
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.origin, .bluetooth, "和蓝牙拿到热点之后是同一条路：暂定的那一台")
        XCTAssertEqual(snapshot.session?.peer.name, "车机", "名字是上次那一台的")
        XCTAssertEqual(made.count, 2)
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar, "发出去的是存着的真名称和真密码")
        XCTAssertEqual(made.last?.source.joinsWiFiFirst, true)
        XCTAssertEqual(rig.asks.all, [], "存着热点：不碰车机的蓝牙")

        await controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(rig), ["state=saved", "state=not_taken reason=already_casting"])
        XCTAssertEqual(made.count, 2, "没有另起")

        rig.clock.advance(by: .seconds(4))
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("网络来了，在找车机") { rig.stages.last == "wifi_joined afterMs=4000" }
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR")
        await rig.settle()
        XCTAssertEqual(rig.notes.notes(about: "ble.cast.saved").count, 0, "这一组本来就存着：不再存一遍")
        XCTAssertEqual(rig.saved.all, [])
        XCTAssertEqual(rig.located.all, [], "热点不是蓝牙里要来的：没有哪一回蓝牙连接可对")
        await controller.stopCasting()
    }

    /// 首页那张清单里按车机开投（`cast(toCar:)`），那一台没搜到、是用过的：和「连接车机热点并投屏」同一条路，
    /// 带着它名下存着的热点请手机去连；这一次从头到尾挂在清单里它那一项上（连热点 → 在它的网络上找它 → 投着 →
    /// 收场），不另起一行；清单里没有的号不办。
    func testCastingARememberedCarFromTheListJoinsItsSavedHotspotAndHangsOnItsEntry() async throws {
        let rig = Rig(flow: true, listsCars: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let (controller, phone) = (rig.controller, rig.phone)
        let key = ReceiverInterfaceSize.key(for: Self.car)
        let entry: @Sendable () async -> CarEntry? = { await controller.snapshot.cars.first { $0.id == key } }
        var listed = await controller.snapshot.cars
        XCTAssertEqual(listed.map(\.id), [key], "用过的那一台没搜到也列着")
        XCTAssertEqual(listed.first?.found, [])
        XCTAssertEqual(listed.first?.phoneIsOnItsNetwork, false, "手机在家里的网上")

        await controller.cast(toCar: "没有这一台")
        XCTAssertEqual(joins(rig), ["state=not_taken reason=no_car"])
        await controller.cast(toCar: key)
        try await waitUntil("带着存着的热点请手机去连") {
            guard phone.joined == "Car-AP" else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(joins(rig), ["state=not_taken reason=no_car", "state=saved"])
        listed = await controller.snapshot.cars
        XCTAssertEqual(listed.map(\.id), [key], "暂定的那一台不另起一行")
        guard case .joiningHotspot(_, let limit, let hotspot)? = listed.first?.activity else {
            return XCTFail("该是正在连车机热点：\(String(describing: listed.first?.activity))")
        }
        XCTAssertEqual(limit, 30)
        XCTAssertEqual(hotspot, .saved)

        rig.clock.advance(by: .seconds(4))
        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("网络来了，在找车机") { rig.stages.last == "wifi_joined afterMs=4000" }
        let locating = await entry()
        XCTAssertEqual(locating?.activity, .locating(hotspot: .saved))
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        let casting = await entry()
        XCTAssertEqual(casting?.activity, .session(.savedHotspot))
        XCTAssertEqual(casting?.found, .network)
        await controller.stopCasting()
        let stopped = await entry()
        XCTAssertEqual(
            stopped?.activity, .ended(CarEnding(cause: .cast(.stoppedInApp), route: .savedHotspot)))
    }

    /// 名下存着热点，可蓝牙里此刻听得到车机：不直接拿存着的去连，先经蓝牙向车机取一遍——车机那一头的热点可能
    /// 改过，每次都取。取的工夫里还没有投屏。这里存着的那一份已经过时了（车机改过密码，拿它去连是连不上的）：
    /// 带着刚取到的去连，在网络上找到车机时盖掉存着的那一份。照用户点的算。
    func testWithTheCarHeardOverBluetoothTheHotspotIsFetchedAgainAndReplacesTheSavedOne() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let (controller, phone, made) = (rig.controller, rig.phone, rig.made)
        let key = ReceiverInterfaceSize.key(for: Self.car)
        let stale = CarWiFiCredentials(networkName: "Car-AP", password: "old-pass-000")
        try rig.vault.save(networkName: stale.networkName, password: stale.password, for: key)
        XCTAssertEqual(try rig.vault.credentials(for: key), stale, "前提：名下存着的是过时的那一组")
        rig.heard.set(true)

        await controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { rig.bluetooth.asks == 1 }
        XCTAssertEqual(joins(rig), ["state=ask_car then=saved"])
        XCTAssertEqual(rig.asks.all, [], "走的是等它收了场才回来的那个口子")
        let asking = await rig.snapshot()
        XCTAssertNil(asking.session, "取的工夫里还没有投屏")
        XCTAssertEqual(made.count, 1, "没有带着存着的去连")

        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("带着刚取到的热点请手机去连") {
            guard phone.joined == "Car-AP" else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar, "发出去的是车机刚给的，不是存着的")
        XCTAssertEqual(rig.starts.last, "user")
        rig.phoneArrivesOnTheCarWiFi()
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        let notes = rig.notes
        try await waitUntil("存了一遍") { notes.notes(about: "ble.cast.saved").last?["ok"] == "1" }
        XCTAssertEqual(try rig.vault.credentials(for: key), Self.fromTheCar, "存着的那一份换成了刚取到的")
        XCTAssertEqual(joins(rig), ["state=ask_car then=saved"], "取到了：不再拿存着的去连")
        await controller.stopCasting()
    }

    /// 听得到、可没取到（没连上车机的蓝牙、超时……）：退回用存着的那一份去连，照用户点的算；存着的不动。
    func testWhenTheHotspotCannotBeFetchedOverBluetoothTheSavedOneIsUsed() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let (controller, phone, made) = (rig.controller, rig.phone, rig.made)
        rig.heard.set(true)
        await controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { rig.bluetooth.asks == 1 }
        XCTAssertEqual(made.count, 1)

        rig.bluetooth.ends(.fails(.carNotReached))
        try await waitUntil("没取到：带着存着的热点请手机去连") {
            guard phone.joined == "Car-AP" else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(
            joins(rig), ["state=ask_car then=saved", "state=saved after=bluetooth_carNotReached"])
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar)
        XCTAssertEqual(rig.starts.last, "user")
        XCTAssertEqual(rig.bluetooth.asks, 1, "只取这一回，不再问")
        XCTAssertEqual(rig.stages, ["joining_wifi joinLimitMs=30000 locateLimitMs=20000"])
        rig.phoneArrivesOnTheCarWiFi()
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        await rig.settle()
        XCTAssertEqual(rig.notes.notes(about: "ble.cast.saved").count, 0, "这一组本来就存着：不再存一遍")
        await controller.stopCasting()
    }

    /// 取着的时候用户点了「停止」、或者点了清单里刚露面的那一台：那一头随后答「没成」，不再拿存着的去连——
    /// 用户已经另说了要什么。
    func testOnceTheUserActsWhileTheHotspotIsFetchedTheSavedOneIsNotUsedBehindTheirBack() async throws {
        // 点了停止。
        let stopped = Rig(flow: true, autoAsks: true)
        defer { stopped.monitor.stop() }
        try await usedTheCarOnceThenWentHome(stopped)
        stopped.heard.set(true)
        await stopped.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { stopped.bluetooth.asks == 1 }
        await stopped.controller.stopCasting()
        stopped.bluetooth.ends(.fails(.timedOut))
        try await waitUntil("那一头收了场") { stopped.bluetooth.answered == 1 }
        await stopped.settle()
        var snapshot = await stopped.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(joins(stopped), ["state=ask_car then=saved"])
        XCTAssertEqual(stopped.made.count, 1, "点了停止：不拿存着的去连")

        // 取的工夫里手机自己连上了车机的网络、车机露面了，用户点了清单里它那一行。
        let tapped = Rig(flow: true, autoAsks: true)
        defer { tapped.monitor.stop() }
        try await usedTheCarOnceThenWentHome(tapped)
        tapped.heard.set(true)
        await tapped.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { tapped.bluetooth.asks == 1 }
        tapped.phone.join("Car-AP")
        tapped.phoneArrivesOnTheCarWiFi()
        await tapped.controller.refreshLocalAddresses()
        tapped.sink.appear(Self.car)
        let controller = tapped.controller
        try await waitUntil("车机在清单里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("照平常那样投上了") { isStreaming(await controller.snapshot) }
        let casts = tapped.made.count
        tapped.bluetooth.ends(.fails(.timedOut))
        try await waitUntil("那一头收了场") { tapped.bluetooth.answered == 1 }
        await tapped.settle()
        snapshot = await tapped.snapshot()
        XCTAssertEqual(snapshot.session?.peer.identity, "HU-CAR", "投着的还是用户点的那一次")
        XCTAssertEqual(joins(tapped), ["state=ask_car then=saved"])
        XCTAssertEqual(tapped.made.count, casts, "没有另起一次带着存着的去连")
        await controller.stopCasting()

        // 点了停止，那一头答的是「被收了」（真的那一头被叫停时这样答）：一样不拿存着的去连。
        let calledOff = Rig(flow: true, autoAsks: true)
        defer { calledOff.monitor.stop() }
        try await usedTheCarOnceThenWentHome(calledOff)
        calledOff.heard.set(true)
        await calledOff.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { calledOff.bluetooth.asks == 1 }
        await calledOff.controller.stopCasting()
        calledOff.bluetooth.ends(.callsOff)
        try await waitUntil("那一头收了场") { calledOff.bluetooth.answered == 1 }
        await calledOff.settle()
        snapshot = await calledOff.snapshot()
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(joins(calledOff), ["state=ask_car then=saved"])
        XCTAssertEqual(calledOff.made.count, 1)
    }

    /// 听得到也不先问蓝牙的两种：App 在后台（不在后台起蓝牙）、组合根没接「等它收了场才回来」的那个口子——
    /// 照旧当场拿存着的去连。名下没存着的不归这里管：照旧经蓝牙去要（没听到也去找的那个口子）。
    func testInTheBackgroundOrWithoutTheWaitingAskTheSavedHotspotIsUsedAtOnce() async throws {
        let away = Rig(flow: true, autoAsks: true)
        defer { away.monitor.stop() }
        try await usedTheCarOnceThenWentHome(away)
        away.heard.set(true)
        await away.controller.applicationDidEnterBackground()
        await away.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(away), ["state=saved"])
        XCTAssertEqual(away.bluetooth.asks, 0, "在后台：不起蓝牙")
        await away.controller.stopCasting()

        let unwired = Rig(flow: true)
        defer { unwired.monitor.stop() }
        try await usedTheCarOnceThenWentHome(unwired)
        unwired.heard.set(true)
        await unwired.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(unwired), ["state=saved"])
        XCTAssertEqual(unwired.asks.all, [], "用户点的那个口子不拿来顶：它叫完就回来，没取到时没法退回")
        await unwired.controller.stopCasting()

        let fresh = Rig(flow: true, autoAsks: true)
        defer { fresh.monitor.stop() }
        try await usedTheCarOnceThenWentHome(fresh)
        try fresh.vault.clear(for: ReceiverInterfaceSize.key(for: Self.car))
        fresh.heard.set(true)
        await fresh.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(fresh), ["state=ask_car"])
        XCTAssertEqual(fresh.asks.all.count, 1, "没存着：照旧走用户的那个口子")
        XCTAssertEqual(fresh.bluetooth.asks, 0)
    }

    /// 取着的时候那一头被收了、用户什么都没另说（App 退到后台，组合根把蓝牙停了；或者它自己让开了）：算「这
    /// 一次没有蓝牙」，退回用存着的那一份接着连，照用户点的算。记录里说被收的那一刻 App 在不在后台。
    func testWhenTheFetchIsCalledOffWithoutTheUserActingTheSavedHotspotIsUsed() async throws {
        for inBackground in [true, false] {
            let rig = Rig(flow: true, autoAsks: true)
            defer { rig.monitor.stop() }
            try await usedTheCarOnceThenWentHome(rig)
            let (controller, phone, made) = (rig.controller, rig.phone, rig.made)
            rig.heard.set(true)
            await controller.castToLastReceiverJoiningItsHotspot()
            try await waitUntil("先经蓝牙向车机取") { rig.bluetooth.asks == 1 }
            XCTAssertEqual(made.count, 1)
            if inBackground { await controller.applicationDidEnterBackground() }
            rig.bluetooth.ends(.callsOff)
            try await waitUntil("被收了：带着存着的热点请手机去连（在后台=\(inBackground)）") {
                guard phone.joined == "Car-AP" else { return false }
                return await controller.snapshot.session?.phase == .waitingForLink
            }
            XCTAssertEqual(
                joins(rig),
                [
                    "state=ask_car then=saved",
                    "state=saved after=bluetooth_called_off background=\(inBackground ? 1 : 0)",
                ])
            XCTAssertEqual(made.count, 2)
            XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar, "发出去的是存着的那一份")
            XCTAssertEqual(rig.starts.last, "user")
            XCTAssertEqual(rig.bluetooth.asks, 1, "只取这一回，不再问")
            let snapshot = await rig.snapshot()
            XCTAssertNil(snapshot.lastFailure)
            rig.phoneArrivesOnTheCarWiFi()
            rig.sink.appear(Self.car)
            try await waitUntil("出画面了（在后台=\(inBackground)）") { isStreaming(await controller.snapshot) }
            await rig.settle()
            XCTAssertEqual(rig.notes.notes(about: "ble.cast.saved").count, 0, "这一组本来就存着：不再存一遍")
            await controller.stopCasting()
        }
    }

    /// 取着的时候用户又点了一下开始（前一回还没收场）：前一回迟到的「没成」不算在后一回头上——不拿存着的去
    /// 连，等后一回自己收场；后一回取到了，用的是刚取到的。
    func testALateAnswerFromAnEarlierFetchDoesNotEndTheLaterOne() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let key = ReceiverInterfaceSize.key(for: Self.car)
        let stale = CarWiFiCredentials(networkName: "Car-AP", password: "old-pass-000")
        try rig.vault.save(networkName: stale.networkName, password: stale.password, for: key)
        rig.heard.set(true)
        let (controller, made, phone) = (rig.controller, rig.made, rig.phone)
        await controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { rig.bluetooth.asks == 1 }
        await controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("又点了一下：再取一回") { rig.bluetooth.asks == 2 }

        rig.bluetooth.ends(.fails(.timedOut), ask: 1)
        try await waitUntil("前一回收了场") { rig.bluetooth.answered == 1 }
        await rig.settle()
        let waiting = await rig.snapshot()
        XCTAssertNil(waiting.session, "前一回的「没成」不算在后一回头上")
        XCTAssertEqual(made.count, 1, "没有拿存着的去连")
        XCTAssertEqual(joins(rig), ["state=ask_car then=saved", "state=ask_car then=saved"])

        rig.bluetooth.ends(.gives(Self.fromTheCar), ask: 2)
        try await waitUntil("后一回取到了：带着刚取到的请手机去连") {
            guard phone.joined == "Car-AP" else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(made.last?.source.wifi, Self.fromTheCar, "用的是刚取到的，不是存着的那一份")
        XCTAssertEqual(joins(rig), ["state=ask_car then=saved", "state=ask_car then=saved"])
        await controller.stopCasting()
    }

    /// 取着的时候用户在设置里把这台车忘掉了：那一头随后答「没成」，不拿存着的去连——刚说了不要它。
    func testForgettingTheCarWhileItsHotspotIsFetchedLeavesTheSavedOneUnused() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        rig.heard.set(true)
        await rig.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { rig.bluetooth.asks == 1 }
        let stops = rig.stops.all.count
        let deleted = await rig.controller.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: Self.car))
        XCTAssertTrue(deleted)
        let forgotten = await rig.snapshot()
        XCTAssertNil(forgotten.lastReceiver)
        XCTAssertEqual(rig.stops.all.count, stops + 1, "要着的那一头也叫停")
        rig.bluetooth.ends(.fails(.timedOut))
        try await waitUntil("那一头收了场") { rig.bluetooth.answered == 1 }
        await rig.settle()
        let after = await rig.snapshot()
        XCTAssertEqual(rig.made.count, 1, "忘掉了：不拿存着的去连")
        XCTAssertNil(after.session)
        XCTAssertEqual(joins(rig), ["state=ask_car then=saved"])
    }

    /// 取着的时候手机自己连上了车机的网络、上次用的那一台露面、自动连上了（没有人点；离上一回点停止已经满了
    /// 十分钟）：那一头随后答「没成」，不再拿存着的另起一次。
    func testTheCarAutoConnectingWhileItsHotspotIsFetchedIsNotFollowedByAnotherCast() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        rig.clock.advance(by: CastController.idleLongEnoughToRearm)
        rig.heard.set(true)
        let controller = rig.controller
        await controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { rig.bluetooth.asks == 1 }
        rig.phone.join("Car-AP")
        rig.phoneArrivesOnTheCarWiFi()
        await controller.refreshLocalAddresses()
        rig.sink.appear(Self.car)
        try await waitUntil("没有人点：自动连上、出画面了") { isStreaming(await controller.snapshot) }
        let (casts, starts) = (rig.made.count, rig.starts)
        XCTAssertEqual(starts.last, "auto", "前提：这一次是自动连的")
        rig.bluetooth.ends(.fails(.timedOut))
        try await waitUntil("那一头收了场") { rig.bluetooth.answered == 1 }
        await rig.settle()
        let after = await rig.snapshot()
        XCTAssertEqual(rig.made.count, casts, "没有另起一次带着存着的去连")
        XCTAssertEqual(after.session?.peer.identity, "HU-CAR", "投着的还是自动连上的那一次")
        XCTAssertEqual(rig.starts, starts)
        XCTAssertEqual(joins(rig), ["state=ask_car then=saved"])
        await controller.stopCasting()
    }

    /// 蓝牙里听不到的时候，「等它收了场才回来」的那个口子接着也不先问：当场拿存着的去连。
    func testWithNoCarHeardTheSavedHotspotIsUsedAtOnceEvenWhenTheWaitingAskIsWired() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        await rig.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(rig), ["state=saved"])
        XCTAssertEqual(rig.bluetooth.asks, 0, "听不到：不先问蓝牙")
        XCTAssertEqual(rig.made.count, 2)
        await rig.controller.stopCasting()
    }

    /// 取到的那一组没有密码（车机这一回没把密码给出来），名下存着带密码的：这一次去连用存着的那一份——拿空
    /// 密码去连，系统当场不认；库里那一份也不被空的盖掉。
    func testAHotspotFetchedWithoutAPasswordIsNotUsedInPlaceOfASavedOneThatHasOne() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let key = ReceiverInterfaceSize.key(for: Self.car)
        let savedBefore = try rig.vault.credentials(for: key)
        XCTAssertEqual(savedBefore, Self.fromTheCar, "前提：名下存着带密码的")
        rig.heard.set(true)
        let (controller, made, phone) = (rig.controller, rig.made, rig.phone)
        await controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { rig.bluetooth.asks == 1 }
        rig.bluetooth.ends(.gives(CarWiFiCredentials(networkName: "Car-AP", password: "")))
        try await waitUntil("请手机去连") {
            guard phone.joined == "Car-AP" else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(made.count, 2)
        XCTAssertEqual(made.last?.source.wifi, savedBefore, "发给手机的是存着的那一份（带密码）")
        XCTAssertEqual(joins(rig), ["state=ask_car then=saved", "state=saved after=bluetooth_no_password"])
        XCTAssertEqual(rig.starts.last, "user")
        rig.phoneArrivesOnTheCarWiFi()
        rig.sink.appear(Self.car)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        await rig.settle()
        XCTAssertEqual(rig.notes.notes(about: "ble.cast.saved").count, 0, "用的是存着的：不再存一遍")
        XCTAssertEqual(try rig.vault.credentials(for: key), savedBefore, "存着的那一份没变")
        await controller.stopCasting()
    }

    /// 自动连上的试投到点、换到蓝牙的那一下：订着的人收到的每一份快照里都说得出此刻在办什么——投屏不在了之后
    /// 的每一份都带着「App 正自己接着办」，界面不会在中间闪一下「没成、等你点重试」。
    func testEverySnapshotAcrossTheProbeTimeoutSaysWhatIsGoingOn() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        let recorded = Recorded(rig.controller.snapshots)
        defer { recorded.cancel() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        try await waitUntil("带着「正经蓝牙向车机要」的那一份到了") {
            recorded.snapshots.last?.autoRetry?.step == .askingCarOverBluetooth
        }
        let all = recorded.snapshots
        // 从自动开投的那一次不在快照里了起算。订着的人手里只留最新的一份，中间的会漏：只说看到的每一份都对。
        let last = try XCTUnwrap(all.lastIndex { $0.session != nil }, "自动开投的那一次进过快照")
        let after = Array(all[(last + 1)...])
        XCTAssertFalse(after.isEmpty)
        XCTAssertTrue(after.allSatisfy { $0.autoRetry != nil }, "投屏不在了之后的每一份里都带着那一段")
        rig.phone.releaseVerdicts()
    }

    /// 这一轮里再试的那一遍正经蓝牙向车机要的时候点停止：那一段当场收起来、那一轮作废；蓝牙那一头之后说
    /// 没要到，钟再走两分钟也不再试。
    func testStoppingWhileTheRetryAsksTheCarOverBluetoothCallsTheRoundOff() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await theCastOverBluetoothFindsNoCarAndTheRetryAsksTheCarAgain(
            rig, first: .gives(Self.fromTheCar))
        let controller = rig.controller
        let before = rig.starts.count
        await controller.stopCasting()
        let stopped = await rig.snapshot()
        XCTAssertNil(stopped.autoRetry)
        XCTAssertNil(stopped.session)
        XCTAssertEqual(rig.retries.last, "state=cancelled why=stop tried=1")
        rig.bluetooth.ends(.fails(.interrupted))
        try await waitUntil("蓝牙那一头收了场") { rig.autoAsks.last?.hasPrefix("state=ended") == true }
        for _ in 0..<120 {
            rig.clock.advance(by: .seconds(1))
            await rig.settle()
        }
        let later = await rig.snapshot()
        XCTAssertEqual(rig.starts.count, before, "停了之后不再自己起")
        XCTAssertNil(later.autoRetry)
        rig.phone.releaseVerdicts()
    }

    /// 自动连上的试投到点、控制器自己正经蓝牙向车机要热点的时候，把这一台的「自动连接」关了：那一段当场收
    /// 起来、蓝牙那一头叫停；那一头之后说没要到，钟再走两分钟也什么都不发生。
    func testSwitchingAutoConnectOffWhileTheCarIsAskedAutomaticallyCallsItOff() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        let (stops, starts) = (rig.stops.all.count, rig.starts.count)
        await rig.controller.setCarAutoConnect(false, for: ReceiverInterfaceSize.key(for: Self.car))
        let off = await rig.snapshot()
        XCTAssertNil(off.autoRetry, "那一段当场收起来")
        XCTAssertEqual(rig.stops.all.count, stops + 1, "要着的那一头也叫停")
        XCTAssertEqual(rig.retries.last, "state=cancelled why=switched_off tried=0")
        rig.bluetooth.ends(.fails(.interrupted))
        try await waitUntil("蓝牙那一头收了场") { rig.autoAsks.last?.hasPrefix("state=ended") == true }
        for _ in 0..<120 {
            rig.clock.advance(by: .seconds(1))
            await rig.settle()
        }
        let later = await rig.snapshot()
        XCTAssertEqual(rig.starts.count, starts, "开关关了：不再自己起")
        XCTAssertNil(later.autoRetry)
        XCTAssertNil(later.session)
        rig.phone.releaseVerdicts()
    }

    /// 同上，可蓝牙那一头这当口正把热点交给投屏、叫停收不回来：带着热点回来开投的那一下不接——开关关了，不
    /// 照样自己投起来，也就没有随后「把它停掉」、记成一次人工断开的那一下。之后用户自己从蓝牙那一组连，照常接。
    func testAHotspotHandedOverAfterAutoConnectWasSwitchedOffIsNotTaken() async throws {
        let rig = Rig(flow: true, autoAsks: true)
        defer { rig.monitor.stop() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        let starts = rig.starts.count
        await rig.controller.setCarAutoConnect(false, for: ReceiverInterfaceSize.key(for: Self.car))
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("蓝牙那一头收了场") { rig.autoAsks.last?.hasPrefix("state=ended") == true }
        await rig.settle()
        let after = await rig.snapshot()
        XCTAssertNil(after.session, "没有起一次投屏")
        XCTAssertEqual(rig.starts.count, starts)
        XCTAssertEqual(rig.stages.last, "not_taken reason=called_off")

        let taken = await rig.controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken, "用户自己从蓝牙那一组连：照常接")
        rig.phone.releaseVerdicts()
        await rig.controller.stopCasting()
    }

    /// 控制器自己正经蓝牙向车机要热点的时候，用户在设置里换了投屏协议：蓝牙那一头叫停（那一回是替原来那一种
    /// 协议要的）；它要是照样给了热点，也不回来开投。
    func testSwitchingTheProtocolWhileTheCarIsAskedCallsTheAskOff() async throws {
        let rig = Rig(flow: true, autoAsks: true, secondProtocol: true)
        defer { rig.monitor.stop() }
        try await anAutoConnectedProbeTimesOutAndTheCarIsAsked(rig)
        let stops = rig.stops.all.count
        await rig.controller.selectReceiverProtocol(IdleSink.sinkID)
        let changed = await rig.snapshot()
        XCTAssertEqual(changed.selectedReceiverProtocol, IdleSink.sinkID, "前提：换成了")
        XCTAssertNil(changed.autoRetry)
        XCTAssertEqual(rig.stops.all.count, stops + 1, "要着的那一头叫停")
        rig.bluetooth.ends(.gives(Self.fromTheCar))
        try await waitUntil("蓝牙那一头收了场") { rig.autoAsks.last?.hasPrefix("state=ended") == true }
        let after = await rig.snapshot()
        XCTAssertNil(after.session, "要到了也不回来开投：选的已经不是这一种协议")
        rig.phone.releaseVerdicts()
    }

    // MARK: 「要到了热点、连上了网、找不到车机」和「这一次投屏收场了」那一声

    /// 带着**存着的**热点去连、连上了却在网络上找不到车机：那一笔记 `asked=0`，收场里也不说「车机刚在蓝牙里答过」
    /// ——车机的投屏应用可能根本没开，界面照旧叫人「打开」。蓝牙里刚要到的那一种（`asked=1`）在上面两条里看着。
    func testNotFindingTheCarAfterJoiningWithASavedHotspotIsNotSaidToFollowABluetoothAnswer() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let mark = rig.clock.scheduledCount
        await rig.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("带着存着的热点请手机去连") { rig.phone.joined == Self.fromTheCar.networkName }
        rig.phoneArrivesOnTheCarWiFi()
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothLocateLimit)
        XCTAssertTrue(armed, "找车机的那只 20 秒闹钟挂上了")
        rig.clock.advance(by: CastController.bluetoothLocateLimit)
        let notes = rig.notes
        try await waitUntil("找满了：这一次投屏结束了") { notes.notes(about: "cast.end").count == 2 }
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable)
        XCTAssertEqual(snapshot.lastEnding?.hotspotCameOverBluetooth, false)
        XCTAssertEqual(rig.stages.last, "fallback reason=car_not_found afterMs=20000 asked=0")
        // 手机连上了它的热点、就在它的网段上：车机在跟前，只是没找到它的投屏应用——不说「没找到车机」。
        let end = try XCTUnwrap(rig.ends.last)
        XCTAssertEqual([end["reason"], end["lan"], end["ble"]], ["receiverUnreachable", "1", "0"])
    }

    /// 一次投屏真的收场时说一声（`CastEnvironment.castEnded`），和「开投了」成对、各一次：用户点了停止的、没成的
    /// 都说；还没开投的时候不说。蓝牙那一头拿这一声决定留着的那条连接放不放。
    func testEveryCastThatBeginsIsSaidToHaveEndedExactlyOnce() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        rig.phone.join("home")
        let controller = rig.controller
        XCTAssertEqual(rig.hooks.all, [])

        // 用户点了停止的那一种。
        _ = await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        try await waitUntil("开投了") { await controller.snapshot.session != nil }
        XCTAssertEqual(rig.hooks.all, ["cast began"])
        await controller.stopCasting()
        XCTAssertEqual(rig.hooks.all, ["cast began", "cast ended"])
        let stopped = await rig.snapshot()
        XCTAssertEqual(
            stopped.lastEnding?.hotspotCameOverBluetooth, true, "用户停掉的那一次也带着：热点是蓝牙里车机刚给的")

        // 没成的那一种（手机到点没连上车机热点）。
        let mark = rig.clock.scheduledCount
        _ = await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothJoinLimit)
        XCTAssertTrue(armed, "等网络的时限挂上了")
        rig.clock.advance(by: CastController.bluetoothJoinLimit)
        let notes = rig.notes
        try await waitUntil("到点收场") { notes.notes(about: "cast.end").count == 2 }
        XCTAssertEqual(rig.hooks.all, ["cast began", "cast ended", "cast began", "cast ended"])
        let snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastEnding?.hotspotCameOverBluetooth, true, "这一次的热点是蓝牙里车机刚给的")
    }

    /// 等手机连上车机热点的那一段，App 退到后台：每秒报数的那只闹钟撤掉，快照不再每秒推一份（界面不画，推了也是
    /// 白做比对）；回到前台那个数当场补到现在，接着每秒报。
    func testTheSecondsAreNotCountedWhileTheAppIsInTheBackground() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let controller = rig.controller
        try await joiningTheCarsHotspot(rig)
        rig.clock.advance(by: .seconds(1))
        try await waitUntil("第 1 秒报了") { await controller.snapshot.session?.joinWait?.elapsedSeconds == 1 }
        let ticking = rig.clock.pendingCount

        await controller.applicationDidEnterBackground()
        XCTAssertEqual(rig.clock.pendingCount, ticking - 1, "每秒报数的那只闹钟撤了")
        rig.clock.suspendAndWake(for: .seconds(5))
        await rig.settle()
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.joinWait?.elapsedSeconds, 1, "后台里不报：那个数停在退后台的那一刻")
        XCTAssertEqual(rig.clock.pendingCount, ticking - 1, "也没有再挂")

        await controller.applicationWillEnterForeground()
        snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.joinWait?.elapsedSeconds, 6, "回到前台：当场补到现在")
        rig.clock.advance(by: .seconds(1))
        try await waitUntil("接着每秒报") { await controller.snapshot.session?.joinWait?.elapsedSeconds == 7 }
        await controller.stopCasting()
    }

    /// 等手机连上车机的热点、等网络的时限也挂上了：之后拨钟，那只时限才是从这一次开始的那一刻算起的。
    private func joiningTheCarsHotspot(_ rig: Rig) async throws {
        let mark = rig.clock.scheduledCount
        await rig.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("在等车机的网络") { await rig.controller.snapshot.session?.phase == .waitingForLink }
        let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothJoinLimit)
        XCTAssertTrue(armed, "等网络的时限挂上了")
    }

    /// 等手机连上车机热点的那一段，快照里每秒说一次「已经等了几秒 / 最多等几秒」（界面照它写「正在连接车机热点
    /// （12 / 30 秒）」）：这一段是系统在连，数不动的话像卡住了。手机连上了那个数当场拿掉；这一次收场时不留闹钟。
    func testWhileThePhoneJoinsTheCarsHotspotTheSnapshotCountsTheSeconds() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let controller = rig.controller
        let idle = rig.clock.pendingCount

        try await joiningTheCarsHotspot(rig)
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.session?.joinWait, JoinWait(elapsedSeconds: 0, limitSeconds: 30))
        for second in [1, 2, 3] {
            rig.clock.advance(by: .seconds(1))
            try await waitUntil("第 \(second) 秒报了") {
                await controller.snapshot.session?.joinWait?.elapsedSeconds == second
            }
        }
        // 一下过了 9 秒（进程被冻住、再醒来；一秒一秒拨的话每一只闹钟读到的是它自己到期的时刻，分不出来）。
        rig.clock.suspendAndWake(for: .seconds(9))
        try await waitUntil("一下过了 9 秒：照钟上的数报，不是一下一下数的") {
            await controller.snapshot.session?.joinWait == JoinWait(elapsedSeconds: 12, limitSeconds: 30)
        }

        rig.phoneArrivesOnTheCarWiFi()
        try await waitUntil("手机连上了：那个数当场拿掉") {
            let now = await controller.snapshot
            return now.session != nil && now.session?.joinWait == nil
        }
        rig.clock.advance(by: .seconds(5))
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session?.joinWait, "之后不再报")

        await controller.stopCasting()
        try await waitUntil("收场了，时钟上不留这一次的闹钟") { rig.clock.pendingCount <= idle }

        // 不是这一种投屏的没有这个数。
        rig.sink.appear(Self.car)
        try await waitUntil("车机在清单里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("投上了") { isStreaming(await controller.snapshot) }
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session?.joinWait)
        await controller.stopCasting()
    }

    /// 等的那一段用户点了「停止」，系统随后还是把车机热点连上了、车机也露面了：不自己投——首页那一行是它，
    /// 等用户点「开始投屏」。等着的时候到点没连上照旧以「手机没有可用的网络」收场。
    func testAfterTheJoinIsStoppedTheCarShowingUpIsNotCastToByItself() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let controller = rig.controller
        let idle = rig.clock.pendingCount

        try await joiningTheCarsHotspot(rig)
        rig.clock.suspendAndWake(for: .seconds(9))
        try await waitUntil("数到 9 了") { await controller.snapshot.session?.joinWait?.elapsedSeconds == 9 }
        await controller.stopCasting()
        var snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session)
        try await waitUntil("等着的时候停的：每秒报数的那只闹钟跟着撤了") { rig.clock.pendingCount <= idle }
        let made = rig.made.count

        rig.clock.advance(by: .seconds(8))
        rig.phoneArrivesOnTheCarWiFi()
        rig.sink.appear(Self.car)
        try await waitUntil("车机在清单里") { await controller.snapshot.receivers.rows.count == 1 }
        rig.clock.advance(by: .seconds(40))
        await rig.settle()
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.session, "用户停过：车机露面了也不自己投")
        XCTAssertEqual(rig.made.count, made, "没有另起内容源")
        XCTAssertEqual(snapshot.receivers.rows.first?.peer.identity, "HU-CAR")

        // 对照：一直等到点（30 秒）没连上。车机这一回哪里都没露面（网络上没找到、蓝牙里没听到）：收场说的是
        // 「没找到车机」，不是热点、网络有问题；原来的原因留在记录里；不排自动再试。
        let late = Rig(flow: true)
        defer { late.monitor.stop() }
        try await usedTheCarOnceThenWentHome(late)
        try await joiningTheCarsHotspot(late)
        late.clock.suspendAndWake(for: .seconds(29))
        try await waitUntil("快到点了") {
            await late.controller.snapshot.session?.joinWait == JoinWait(elapsedSeconds: 29, limitSeconds: 30)
        }
        late.clock.advance(by: .seconds(1))
        try await waitUntil("到点收场") { await late.controller.snapshot.session == nil }
        let ended = await late.snapshot()
        XCTAssertEqual(ended.lastFailure?.reason, .carNotFound)
        XCTAssertNil(ended.autoRetry)
        let end = try XCTUnwrap(late.ends.last)
        XCTAssertEqual(
            [end["reason"], end["was"], end["lan"], end["ble"]],
            ["carNotFound", "phoneHasNoLocalNetwork", "0", "0"])
        XCTAssertNotEqual(end["detail"], "phoneHasNoLocalNetwork", "`detail` 照原样，不拿来放原来的原因")
        XCTAssertEqual(late.retries.last, "state=not_tried why=reason reason=carNotFound")

        // 同样等到点没连上，可点的那一下蓝牙里听得到车机（它就在跟前）：先向它取热点、没取到，退回用存着的
        // 去连。投着的时候蓝牙那一头不听了，收场时再问是问不到的——认的是起这一次时听到过。原因照旧，不说
        // 没找到车机。
        let near = Rig(flow: true, autoAsks: true)
        defer { near.monitor.stop() }
        try await usedTheCarOnceThenWentHome(near)
        near.heard.set(true)
        await near.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("先经蓝牙向车机取") { near.bluetooth.asks == 1 }
        let mark = near.clock.scheduledCount
        near.bluetooth.ends(.fails(.timedOut))
        try await waitUntil("没取到：带着存着的热点请手机去连") {
            guard near.phone.joined == "Car-AP" else { return false }
            return await near.controller.snapshot.session?.phase == .waitingForLink
        }
        // 等网络的那只 30 秒闹钟挂上了再拨钟：拨早了它从拨完之后才起算，到点那一下就等不来。
        let armed = await near.clock.newTimer(since: mark, lasting: CastController.bluetoothJoinLimit)
        XCTAssertTrue(armed, "等网络的时限挂上了")
        // 开投了：蓝牙那一头不再听（真的连接器在「开投了」那一声里就把「听得到」清了）。
        near.heard.set(false)
        near.clock.suspendAndWake(for: .seconds(29))
        try await waitUntil("快到点了") {
            await near.controller.snapshot.session?.joinWait == JoinWait(elapsedSeconds: 29, limitSeconds: 30)
        }
        near.clock.advance(by: .seconds(1))
        try await waitUntil("到点收场") { await near.controller.snapshot.session == nil }
        let heard = await near.snapshot()
        XCTAssertEqual(heard.lastFailure?.reason, .phoneHasNoLocalNetwork)
        let nearEnd = try XCTUnwrap(near.ends.last)
        XCTAssertEqual(
            [nearEnd["reason"], nearEnd["lan"], nearEnd["ble"]], ["phoneHasNoLocalNetwork", "0", "1"])

        // 听得到、可没接「等它收了场才回来」的那个口子（不先问，当场用存着的）：听到过照样算数。
        let unasked = Rig(flow: true)
        defer { unasked.monitor.stop() }
        try await usedTheCarOnceThenWentHome(unasked)
        unasked.heard.set(true)
        try await joiningTheCarsHotspot(unasked)
        unasked.heard.set(false)
        unasked.clock.suspendAndWake(for: .seconds(29))
        try await waitUntil("快到点了") {
            await unasked.controller.snapshot.session?.joinWait
                == JoinWait(elapsedSeconds: 29, limitSeconds: 30)
        }
        unasked.clock.advance(by: .seconds(1))
        try await waitUntil("到点收场") { await unasked.controller.snapshot.session == nil }
        let unaskedEnd = try XCTUnwrap(unasked.ends.last)
        XCTAssertEqual([unaskedEnd["reason"], unaskedEnd["ble"]], ["phoneHasNoLocalNetwork", "1"])
    }

    /// 带着存着的热点去连、在网络上认出了车机，之后手机又掉下了那个网络才没成：车机这一回露过面，不说
    /// 「没找到车机」——收场那一刻手机不在它的网段上、蓝牙里也没听到过，认的是这一次里在网络上见过它。
    func testACarLocatedDuringTheCastIsNotSaidToBeMissingEvenIfThePhoneLeftItsNetworkAfterwards() async throws
    {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        // 存着的密码过时了：手机这一回连不上，可要等一阵才见分晓。
        try rig.vault.save(
            networkName: "Car-AP", password: "old-pass-000", for: ReceiverInterfaceSize.key(for: Self.car))
        rig.phone.holdVerdicts()
        let controller = rig.controller
        await controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("在等车机的网络") { await controller.snapshot.session?.phase == .waitingForLink }
        rig.phoneArrivesOnTheCarWiFi()
        rig.sink.appear(Self.car)
        try await waitUntil("在网络上认出了车机") { rig.stages.contains { $0.hasPrefix("car_located") } }
        // 手机又掉下了车机的网络，回到家里的 Wi‑Fi。
        rig.addresses.set([Self.homeWiFi, Self.hotspot])
        rig.monitor.recheck()
        await controller.refreshLocalAddresses()
        rig.phone.releaseVerdicts()
        try await waitUntil("这一次没成") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && rig.ends.count == 2
        }
        let ended = await rig.snapshot()
        XCTAssertEqual(
            ended.lastFailure?.reason, .wifiCredentialsFailed,
            "这一次在网络上见过它：原因照旧（它属于车机不在时会换成「没找到车机」的那一类）")
        let end = try XCTUnwrap(rig.ends.last)
        XCTAssertEqual([end["lan"], end["ble"]], ["1", "0"])
        XCTAssertNil(end["was"])
        XCTAssertFalse(
            CastController.phoneIsOnNetwork(ofEndpoint: Self.car.id, among: ended.localAddresses),
            "前提：收场时手机已经不在它的网段上")
        await controller.stopCasting()
    }

    /// 带着存着的热点去连、等满 30 秒，车机哪里都没露面：收场说没找到车机。这一段后面几条共用。
    private func tappedAtHomeAndTheCarWasNotFound(_ rig: Rig) async throws {
        try await usedTheCarOnceThenWentHome(rig)
        try await joiningTheCarsHotspot(rig)
        rig.clock.suspendAndWake(for: .seconds(29))
        try await waitUntil("快到点了") {
            await rig.controller.snapshot.session?.joinWait == JoinWait(elapsedSeconds: 29, limitSeconds: 30)
        }
        rig.clock.advance(by: .seconds(1))
        try await waitUntil("到点收场") { await rig.controller.snapshot.session == nil }
        let ended = await rig.snapshot()
        XCTAssertEqual(ended.lastFailure?.reason, .carNotFound, "前提：没找到车机")
    }

    /// 用户点了开始、因为没找到车机没成：他要投的就是这一台。之后车机出现了（人走到车上、手机连上了它的热点）：
    /// 不用再点，照自动连的规矩连上，「未找到车机」那一句翻篇。
    func testAfterTheCarWasNotFoundItIsCastToByItselfOnceItShowsUp() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await tappedAtHomeAndTheCarWasNotFound(rig)
        XCTAssertEqual(
            rig.notes.notes(about: "cast.auto.rearmed").last.map { [$0["why"], $0["afterMs"]] },
            ["car_not_found", "0"])
        let starts = rig.starts.count
        rig.phone.join("Car-AP")
        rig.phoneArrivesOnTheCarWiFi()
        await rig.controller.refreshLocalAddresses()
        rig.sink.appear(Self.car)
        let controller = rig.controller
        try await waitUntil("车机出现了：没有人点，自己连上、出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.starts.count, starts + 1)
        XCTAssertEqual(rig.starts.last, "auto")
        let casting = await rig.snapshot()
        XCTAssertNil(casting.lastFailure, "那一句翻篇了")
        XCTAssertEqual(casting.session?.peer.identity, "HU-CAR")
        await controller.stopCasting()
    }

    /// 同上，可没找到车机之后用户点了「停止」：停止算数，车机出现了也不自己连。
    func testAStopAfterTheCarWasNotFoundStillCounts() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await tappedAtHomeAndTheCarWasNotFound(rig)
        await rig.controller.stopCasting()
        let starts = rig.starts.count
        rig.phone.join("Car-AP")
        rig.phoneArrivesOnTheCarWiFi()
        await rig.controller.refreshLocalAddresses()
        rig.sink.appear(Self.car)
        try await waitUntil("车机在清单里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        await rig.settle()
        let idle = await rig.snapshot()
        XCTAssertNil(idle.session, "点过停止：它出现了也不自己投")
        XCTAssertEqual(rig.starts.count, starts)
        XCTAssertEqual(rig.notes.notes(about: "cast.auto.skipped").last?["why"], "stopped")
    }

    /// 点的那一下蓝牙里听得到车机、先向它取热点，那一回各种收场（车机给了没密码的一组、那一头被收了）之后用
    /// 存着的去连、等满 30 秒没连上：向它要过热点，车机在跟前——不说没找到车机，`ble=1`。
    func testHavingAskedTheCarForItsHotspotCountsAsTheCarBeingAroundHoweverThatAskEnded() async throws {
        let ways: [(String, ScriptedBluetoothAsk.Ending)] = [
            ("车机给了没密码的一组", .gives(CarWiFiCredentials(networkName: "Car-AP", password: ""))),
            ("那一头被收了", .callsOff),
        ]
        for (what, way) in ways {
            let rig = Rig(flow: true, autoAsks: true)
            defer { rig.monitor.stop() }
            try await usedTheCarOnceThenWentHome(rig)
            let (controller, phone) = (rig.controller, rig.phone)
            rig.heard.set(true)
            await controller.castToLastReceiverJoiningItsHotspot()
            try await waitUntil("先经蓝牙向车机取（\(what)）") { rig.bluetooth.asks == 1 }
            let mark = rig.clock.scheduledCount
            rig.bluetooth.ends(way)
            try await waitUntil("用存着的请手机去连（\(what)）") {
                guard phone.joined == "Car-AP" else { return false }
                return await controller.snapshot.session?.phase == .waitingForLink
            }
            let armed = await rig.clock.newTimer(since: mark, lasting: CastController.bluetoothJoinLimit)
            XCTAssertTrue(armed, "等网络的时限挂上了（\(what)）")
            rig.heard.set(false)
            rig.clock.suspendAndWake(for: .seconds(29))
            try await waitUntil("快到点了（\(what)）") {
                await controller.snapshot.session?.joinWait == JoinWait(elapsedSeconds: 29, limitSeconds: 30)
            }
            rig.clock.advance(by: .seconds(1))
            try await waitUntil("到点收场（\(what)）") { await controller.snapshot.session == nil }
            let ended = await rig.snapshot()
            XCTAssertEqual(ended.lastFailure?.reason, .phoneHasNoLocalNetwork, what)
            let end = try XCTUnwrap(rig.ends.last)
            XCTAssertEqual([end["lan"], end["ble"]], ["0", "1"], what)
            // 不是「没找到车机」的没成，自动连接不因此重新算数（那一条只管车机不在的）。
            XCTAssertEqual(
                rig.notes.notes(about: "cast.auto.rearmed").filter { $0["why"] == "car_not_found" }.count, 0,
                what)
        }
    }

    /// 界面上那个数往下取整，不超过上限（等网络的时限比这一次投屏开始晚挂一点、进程被冻住再醒来，读数都可能
    /// 过了上限而这一次还没收场）。
    func testTheSecondsWaitedAreRoundedDownAndNeverPassTheLimit() {
        let limit = Int(CastController.bluetoothJoinLimit.nanos / 1_000_000_000)
        XCTAssertEqual(limit, 30)
        for (waited, seconds) in [(0, 0), (999, 0), (1_000, 1), (12_999, 12), (29_999, 29), (30_000, 30)] {
            XCTAssertEqual(
                CastController.joinWait(waited: .milliseconds(Int64(waited))),
                JoinWait(elapsedSeconds: seconds, limitSeconds: limit), "\(waited) 毫秒")
        }
        XCTAssertEqual(
            CastController.joinWait(waited: .milliseconds(31_500)),
            JoinWait(elapsedSeconds: limit, limitSeconds: limit), "过了上限：停在上限")
        XCTAssertEqual(
            CastController.joinWait(waited: .seconds(-1)), JoinWait(elapsedSeconds: 0, limitSeconds: limit))
    }

    /// 名下没存着热点、手机不在它的网段上，用户点「连接车机热点并投屏」：经蓝牙向车机要（用户点的那个口子）。
    private func theUserAsksTheCarWithNothingSaved(_ rig: Rig) async throws {
        try await usedTheCarOnceThenWentHome(rig)
        try rig.vault.clear(for: ReceiverInterfaceSize.key(for: Self.car))
        await rig.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(rig.asks.all.count, 1)
        XCTAssertEqual(joins(rig), ["state=ask_car"])
    }

    /// 取热点取到一半 App 退到了后台，蓝牙那一头当场收了（名下没存着热点，没有可退的那一份）：回到前台接着
    /// 要，不用再点一次（原先回来要再点）。「退到后台」和连接器「不办了」这两声到控制器的先后不一定，哪一种
    /// 先后都接。
    func testAnAskCalledOffByTheBackgroundIsTakenUpAgainInFront() async throws {
        for backgroundFirst in [true, false] {
            let rig = Rig(flow: true)
            defer { rig.monitor.stop() }
            try await theUserAsksTheCarWithNothingSaved(rig)
            let controller = rig.controller
            await controller.bluetoothConnection(.working(.reaching))
            if backgroundFirst {
                await controller.applicationDidEnterBackground()
                await controller.bluetoothConnection(.heard(name: "车机"))
            } else {
                await controller.bluetoothConnection(.heard(name: "车机"))
                rig.clock.advance(by: .milliseconds(300))
                await controller.applicationDidEnterBackground()
            }
            XCTAssertEqual(rig.asks.all.count, 1, "在后台不去要（\(backgroundFirst)）")
            rig.clock.advance(by: .seconds(40))
            await controller.applicationWillEnterForeground()
            XCTAssertEqual(rig.asks.all.count, 2, "回到前台接着要（\(backgroundFirst)）")
            XCTAssertEqual(
                joins(rig), ["state=ask_car", "state=ask_car after=background"], "\(backgroundFirst)")
            // 接着要之前先对蓝牙那一头说一声「App 在前台了」：它自己听系统的那一声可能晚一步到，晚到的话这一回
            // 它当自己还在后台、不起。
            XCTAssertEqual(
                rig.said.all, ["car asked", "app in front", "car asked"], "\(backgroundFirst)")
            // 接着要的那一回照常办下去；再回一次前台不多要。
            await controller.bluetoothConnection(.working(.reaching))
            await controller.applicationWillEnterForeground()
            XCTAssertEqual(rig.asks.all.count, 2, "\(backgroundFirst)")
        }
    }

    /// 头一趟（这台车机还没用过）：蓝牙里要到热点、带着去连，没在网络上找到车机，这一次没成；清单里那一次算在
    /// 暂定的那一行名下（没记过）。点它的「重试」——按车机开投的入口，带的是暂定那一行的标识：不知道是哪一台，
    /// 再经蓝牙向车机要一遍（用户点的那个口子，不点名；蓝牙里此刻没听到它也去，通道自己先听一段）。原先这
    /// 一下什么都不办（`no_car`），屏上那一行只能灰着。「添加车机」留下的那一行不走这里（它再来一遍从表单进）。
    func testRetryingTheLeftoverOfAFirstBluetoothCastAsksTheCarAgain() async throws {
        let rig = Rig(flow: true, listsCars: true)
        defer { rig.monitor.stop() }
        let controller = rig.controller
        await controller.startDiscovery()
        let taken = await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.fromTheCar, via: TwoReceiverSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await thePhoneJoinsTheCarWiFiAndNoCarIsFound(rig)
        // 没成之后控制器可能自己接着再试：点停止，停在「没成」上。
        if await controller.snapshot.autoRetry != nil { await controller.stopCasting() }
        let failed = await rig.snapshot()
        XCTAssertNil(failed.session)
        let leftover = try unwrap(failed.cars.first { $0.id.hasPrefix(CarEntry.bluetoothIDPrefix) })
        XCTAssertFalse(leftover.remembered, "前提：没记过的那一项")
        guard case .ended(let ending) = leftover.activity, ending.route == .hotspotFromBluetooth else {
            return XCTFail("前提：那一行说的是经蓝牙去连、没成的那一次：\(leftover.activity)")
        }

        rig.heard.set(false)
        await controller.cast(toCar: leftover.id)
        XCTAssertEqual(rig.asks.all.count, 1, "再经蓝牙向车机要一遍")
        XCTAssertEqual(joins(rig).last, "state=ask_car")
        XCTAssertEqual(rig.aims.all.last, "only anyone", "不知道是哪一台：不点名")
    }

    /// 头一趟（还没有用过的车机）：蓝牙里听到一台，用户点了那一组——连接器是界面去叫的，叫之前先告诉控制器
    /// 这一声（`theUserAsksTheCarHeardOverBluetooth`）。取热点取到一半 App 退到后台、那一回被收掉：回到前台
    /// 控制器接着要，不用再点一次。没告诉控制器的（原先就是这样）回来不接。
    func testAnAskBegunFromTheHeardGroupIsTakenUpAgainInFrontToo() async throws {
        for told in [true, false] {
            let rig = Rig(flow: true)
            defer { rig.monitor.stop() }
            let controller = rig.controller
            if told { await controller.theUserAsksTheCarHeardOverBluetooth() }
            XCTAssertEqual(rig.asks.all.count, 0, "这一声只是记下：连接器由界面去叫")
            await controller.bluetoothConnection(.working(.reaching))
            await controller.applicationDidEnterBackground()
            await controller.bluetoothConnection(.heard(name: "车机"))
            rig.clock.advance(by: .seconds(10))
            await controller.applicationWillEnterForeground()
            XCTAssertEqual(rig.asks.all.count, told ? 1 : 0, "回到前台接着要（\(told)）")
            XCTAssertEqual(joins(rig), told ? ["state=ask_car after=background"] : [], "\(told)")
            XCTAssertEqual(rig.aims.all.last, told ? "only anyone" : nil, "不点名：不知道是哪一台")
        }
    }

    /// 同上，可那一回办着的时候用户点了停止：回到前台不接着要。
    func testAnAskBegunFromTheHeardGroupAndStoppedIsNotTakenUpAgain() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        let controller = rig.controller
        await controller.theUserAsksTheCarHeardOverBluetooth()
        await controller.bluetoothConnection(.working(.reaching))
        await controller.stopCasting()
        await controller.bluetoothConnection(.heard(name: "车机"))
        await controller.applicationDidEnterBackground()
        await controller.applicationWillEnterForeground()
        XCTAssertEqual(rig.asks.all.count, 0)
    }

    /// 不接着要的几种：那一回是没要到的（不是被收掉的，屏上有「重试」）；退到后台之前用户点了停止；连接器
    /// 早就不办了、过了好一阵 App 才退到后台；连接器走到哪一步没人报（分不出被收掉还是没要到）。
    func testAnAskThatFailedOrWasStoppedIsNotTakenUpAgainInFront() async throws {
        for how in ["failed", "stopped", "stoppedLongBefore", "noReports"] {
            let rig = Rig(flow: true)
            defer { rig.monitor.stop() }
            try await theUserAsksTheCarWithNothingSaved(rig)
            let controller = rig.controller
            switch how {
            case "failed":
                await controller.bluetoothConnection(.working(.reaching))
                await controller.bluetoothConnection(.failed(.carNotReached))
            case "stopped":
                await controller.bluetoothConnection(.working(.reaching))
                await controller.stopCasting()
                await controller.bluetoothConnection(.heard(name: "车机"))
            case "stoppedLongBefore":
                await controller.bluetoothConnection(.working(.reaching))
                await controller.bluetoothConnection(.heard(name: "车机"))
                rig.clock.advance(by: .seconds(3))
            default:
                break
            }
            await controller.applicationDidEnterBackground()
            rig.clock.advance(by: .seconds(40))
            await controller.applicationWillEnterForeground()
            XCTAssertEqual(rig.asks.all.count, 1, how)
            XCTAssertEqual(joins(rig), ["state=ask_car"], how)
        }
    }

    /// 没存着、密码空着存的（等同没存）：不拿去请系统连，经蓝牙向车机要。
    func testJoinAndCastWithNothingSavedAsksTheCarOverBluetooth() async throws {
        for (what, password) in [("没存着", nil as String?), ("密码空着存的", "")] {
            let rig = Rig(flow: true)
            defer { rig.monitor.stop() }
            try await usedTheCarOnceThenWentHome(rig)
            let key = ReceiverInterfaceSize.key(for: Self.car)
            try rig.vault.clear(for: key)
            if let password { try rig.vault.save(networkName: "Car-AP", password: password, for: key) }

            await rig.controller.castToLastReceiverJoiningItsHotspot()
            XCTAssertEqual(rig.asks.all.count, 1, what)
            XCTAssertEqual(joins(rig), ["state=ask_car"], what)
            await rig.settle()
            let snapshot = await rig.snapshot()
            XCTAssertNil(snapshot.session, "\(what)：这里不开投，要到了热点那一头自己开")
            XCTAssertEqual(rig.made.count, 1, what)
            XCTAssertEqual(rig.stages, [], what)
        }

        // App 已经退到后台了的不找蓝牙（那一头「退后台就收」的那一下已经过去了）：记一笔为什么，什么都不发生。
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        try rig.vault.clear(for: ReceiverInterfaceSize.key(for: Self.car))
        await rig.controller.applicationDidEnterBackground()
        await rig.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(rig), ["state=not_taken reason=background"])
        XCTAssertEqual(rig.asks.all, [])

        // 用户点的，和点清单里那一行同一套：原来正等着某一台重新出现的（存好 Wi‑Fi 接着重试的那一种）不等了。
        await rig.controller.applicationWillEnterForeground()
        await rig.controller.castWhenListed(Self.car)
        let waiting = await rig.snapshot()
        XCTAssertEqual(waiting.awaitedReceiver?.state, .waiting, "前提：正等着它重新出现")
        await rig.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(rig.asks.all.count, 1)
        XCTAssertEqual(joins(rig).last, "state=ask_car")
        let asked = await rig.snapshot()
        XCTAssertNil(asked.awaitedReceiver, "不再等着：不然车机一出现，等着的那一头和蓝牙这一头会撞上")
        XCTAssertEqual(
            rig.notes.notes(about: "cast.await").map { $0["status"] }, ["waiting", "cancelled"])
    }

    /// 车机其实在清单里（界面慢了一拍）：照点它那一行办，不绕去连热点。
    func testJoinAndCastDoesTheUsualWhenTheCarIsListedAfterAll() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await castToTheCarOnce(rig)
        // 点清单里它那一行：清单说了算，哪怕手机的地址看着不在它的网段上，也是直接投，不经这条路。
        rig.addresses.set([Self.homeWiFi])
        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        try await waitUntil("点那一行：照平常那样投上了") { isStreaming(await rig.controller.snapshot) }
        XCTAssertEqual(joins(rig), [])
        await rig.controller.stopCasting()

        await rig.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("照平常那样投上了") { isStreaming(await rig.controller.snapshot) }
        XCTAssertEqual(joins(rig), ["state=listed"])
        XCTAssertEqual(rig.stages, [], "没有走先连热点的那条路")
        XCTAssertEqual(rig.asks.all, [])
        XCTAssertEqual(rig.sink.connects, ["HU-CAR", "HU-CAR", "HU-CAR"])
        await rig.controller.stopCasting()
    }

    /// 车机露面、投它的那一次刚起来，界面还没换过来手指就落在了这个按钮上：已经有一次投屏了，不接——不把刚开始
    /// 的那一次停掉重来（车机一秒里收两次邀请）。
    func testJoinAndCastLeavesACastThatHasJustBegunToTheListedCarAlone() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await castToTheCarOnce(rig)
        let (starts, ends) = ("cast.start", "cast.end")
        XCTAssertEqual(rig.notes.notes(about: starts).count, 1)
        XCTAssertEqual(rig.notes.notes(about: ends).count, 1)

        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        let begun = await rig.snapshot()
        XCTAssertNotNil(begun.session, "前提：这一次已经起来了")
        await rig.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(rig), ["state=not_taken reason=already_casting"])

        try await waitUntil("刚起来的那一次照常投上了") { isStreaming(await rig.controller.snapshot) }
        await rig.settle()
        XCTAssertEqual(rig.notes.notes(about: starts).count, 2, "没有另起一次")
        XCTAssertEqual(rig.notes.notes(about: ends).count, 1, "刚起来的那一次没有被停掉")
        XCTAssertEqual(rig.sink.connects, ["HU-CAR", "HU-CAR"], "车机只多收了这一次邀请")
        XCTAssertEqual(rig.made.count, 2)
        XCTAssertEqual(rig.asks.all, [])
        await rig.controller.stopCasting()
    }

    /// 办不了的几种各记一笔为什么，什么都不发生：组合根没打开、没有上次用的、上次用的不是此刻选的那一种协议、
    /// 没存着又没接蓝牙。
    func testJoinAndCastNotesWhyWhenItCannotDoAnything() async throws {
        let remembered = InMemoryKeyValueStore()
        ReceiverMemory(store: remembered).remember(Self.car)
        ReceiverMemory(store: remembered).rememberAddress(of: Self.car)
        let off = Rig(enabled: false, flow: true, store: remembered)
        defer { off.monitor.stop() }
        await off.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(off), ["state=not_taken reason=off"])

        let fresh = Rig(flow: true)
        defer { fresh.monitor.stop() }
        await fresh.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(fresh), ["state=not_taken reason=no_car"])

        let store = InMemoryKeyValueStore()
        let other = DiscoveredPeer(
            id: "192.168.43.1:9000", name: "别的协议的", sinkID: SinkID("some.other.protocol"), identity: "OTHER")
        ReceiverMemory(store: store).remember(other)
        let elsewhere = Rig(flow: true, store: store)
        defer { elsewhere.monitor.stop() }
        await elsewhere.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(elsewhere), ["state=not_taken reason=other_protocol"])

        let unwired = Rig()
        defer { unwired.monitor.stop() }
        try await usedTheCarOnceThenWentHome(unwired)
        await unwired.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(joins(unwired), ["state=not_taken reason=no_way"])

        for rig in [off, fresh, elsewhere, unwired] {
            await rig.settle()
            let snapshot = await rig.snapshot()
            XCTAssertNil(snapshot.session)
            XCTAssertEqual(rig.asks.all, [])
            XCTAssertEqual(rig.stages, [])
        }
        XCTAssertEqual(off.made.count + fresh.made.count + elsewhere.made.count, 0)
        XCTAssertEqual(unwired.made.count, 1, "只有头一次那一个内容源")

        // 没打开、没接新流程的组合根：拿上次那一台现造的一行来投，照旧照它的端点直接连，不绕到这条路上。
        try off.vault.save(
            networkName: "Car-AP", password: "car-pass-12", for: ReceiverInterfaceSize.key(for: Self.car))
        let row = ReceiverRow(peer: Self.car, isLastUsed: true)
        for (what, rig, before) in [("没打开", off, 0), ("没接新流程", unwired, 1)] {
            let noted = joins(rig)
            await rig.controller.cast(to: row)
            XCTAssertEqual(rig.notes.notes(about: "cast.start").count, before + 1, "\(what)：照平常开始了一次")
            XCTAssertEqual(joins(rig), noted, what)
            await rig.controller.stopCasting()
        }
    }

    /// 界面拿「上次用的那一台」现造的一行来投（蓝牙没要到热点、用户填了存好接着投的那一下）：它不在清单里、
    /// 手机也不在它的网段上——照它的端点直接连是连不到的，走「连接车机热点并投屏」。手机在它的网段上的照旧
    /// 直接连它。
    func testCastingTheRememberedCarWhileAwayFromItGoesByItsHotspot() async throws {
        let rig = Rig(flow: true)
        defer { rig.monitor.stop() }
        try await usedTheCarOnceThenWentHome(rig)
        let (controller, phone) = (rig.controller, rig.phone)
        let row = ReceiverRow(peer: Self.car, isLastUsed: true)
        let starts = { rig.notes.notes(about: "cast.start").count }

        await controller.cast(to: row)
        try await waitUntil("带着存着的热点请手机去连") {
            guard phone.joined == "Car-AP" else { return false }
            return await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertEqual(joins(rig), ["state=saved"])
        XCTAssertEqual(starts(), 2)
        await controller.stopCasting()

        // 不在清单里的别的接收端（不是上次用的那一台；名下存着它自己的热点）：照旧照它的端点直接连。
        try rig.vault.save(
            networkName: "home", password: "home-pass-1",
            for: ReceiverInterfaceSize.key(for: TwoReceiverSink.bench))
        await controller.cast(to: ReceiverRow(peer: TwoReceiverSink.bench, isLastUsed: false))
        XCTAssertEqual(starts(), 3, "照平常那样开始了一次")
        XCTAssertEqual(joins(rig), ["state=saved"])
        await controller.stopCasting()

        // 手机在它的网段上（车机上的投屏应用没开）：照它的端点直接连，不走这条路。
        rig.addresses.set([Self.carWiFi])
        rig.monitor.recheck()
        await controller.cast(to: row)
        XCTAssertEqual(starts(), 4, "照平常那样开始了一次")
        XCTAssertEqual(joins(rig), ["state=saved"], "没有再走一遍先连热点的路")
        XCTAssertEqual(rig.stages.count, 1)
        await controller.stopCasting()
    }

    /// 启动时就拿得到上次那一台的端点（这一种协议最近出过画面的那个）；忘掉它，端点跟着没了。
    func testTheLastReceiversEndpointIsKnownFromLaunchAndForgottenWithIt() async throws {
        let store = InMemoryKeyValueStore()
        let memory = ReceiverMemory(store: store)
        memory.remember(Self.car)
        memory.rememberAddress(of: Self.car)
        let rig = Rig(flow: true, store: store)
        defer { rig.monitor.stop() }
        var snapshot = await rig.snapshot()
        XCTAssertEqual(snapshot.lastReceiver?.identity, "HU-CAR")
        XCTAssertEqual(snapshot.lastReceiverEndpoint, Self.car.id)

        let deleted = await rig.controller.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: Self.car))
        XCTAssertTrue(deleted)
        snapshot = await rig.snapshot()
        XCTAssertNil(snapshot.lastReceiver)
        XCTAssertNil(snapshot.lastReceiverEndpoint)

        let nothing = Rig(flow: true)
        defer { nothing.monitor.stop() }
        let empty = await nothing.snapshot()
        XCTAssertNil(empty.lastReceiverEndpoint)
    }

    // MARK: 断的那一刻个人热点开没开

    /// 投着时连着的那条会话没了：记一笔当时手机的个人热点开没开、Wi‑Fi 还在不在
    /// （车机记着手机的热点时会转去连它，把正投着的拆掉）。
    func testADropNotesWhetherThePersonalHotspotWasOnAndTheWiFiGone() async throws {
        for (what, left, expected) in [
            ("车机转去连手机的热点：Wi‑Fi 掉了，热点开着", [Self.hotspot], "n=1 hotspot=1 wifi=0"),
            ("没开热点，Wi‑Fi 掉了", [LocalAddress](), "n=1 hotspot=0 wifi=0"),
            (
                "Wi‑Fi 掉了，剩下的那块网卡不是个人热点的",
                [LocalAddress(interfaceName: "en2", address: "10.9.8.7", prefixLength: 24)],
                "n=1 hotspot=0 wifi=0"
            ),
        ] {
            let rig = Rig(flow: true)
            defer { rig.monitor.stop() }
            rig.phone.join("Car-AP")
            rig.addresses.set([Self.carWiFi, Self.hotspot])
            try rig.vault.save(
                networkName: "Car-AP", password: "car-pass-12", for: ReceiverInterfaceSize.key(for: Self.car))
            rig.sink.appear(Self.car)
            await rig.controller.startDiscovery()
            try await waitUntil("车机在清单里") { await rig.controller.snapshot.receivers.rows.count == 1 }
            await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
            try await waitUntil("投上了") { isStreaming(await rig.controller.snapshot) }
            XCTAssertEqual(rig.notes.notes(about: "cast.drop").count, 0, what)

            rig.addresses.set(left)
            rig.monitor.recheck()
            // 判通断的那一头：那块网卡没了要持续 2.5 秒才报断（`LocalLinkMonitor.Policy.downAfter`）。
            rig.clock.advance(by: .milliseconds(2_500))
            let notes = rig.notes
            try await waitUntil("\(what)：断了，记了一笔") { notes.notes(about: "cast.drop").count == 1 }
            let drop = try XCTUnwrap(notes.notes(about: "cast.drop").first)
            let said = drop.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            XCTAssertEqual(said, expected, what)
            let snapshot = await rig.snapshot()
            XCTAssertEqual(snapshot.localAddresses, left, "\(what)：地址当场重读过")
            await rig.controller.stopCasting()
        }
    }
}

/// 本机地址的替身：下一次被读的时候当场跑一件用例给的事（只跑一次）。地址本身一直是空的。
private final class AddressesThatRunAHook: LocalAddressProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var hook: (@Sendable () -> Void)?

    func onNextRead(_ work: @escaping @Sendable () -> Void) { lock.withLock { hook = work } }

    func currentAddresses() -> [LocalAddress] {
        let work = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { hook = nil }
            return hook
        }
        work?()
        return []
    }
}

private final class Raised: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() { lock.withLock { raised = true } }
    var isRaised: Bool { lock.withLock { raised } }
}

/// 「忘掉这一台」可以停住的热点库：删车机等在这一步的工夫里，用例摆别的事。
private actor CarWiFiStoreThatParksClears: CarWiFiStore {
    private var stored: [String: CarWiFiCredentials] = [:]
    private var parks = false
    private(set) var parked = false

    func parkClears() { parks = true }
    func release() { parks = false }

    func summaries() -> [String: CarWiFiSummary] { stored.mapValues(\.summary) }
    func credentials(for receiver: String) throws -> CarWiFiCredentials? { stored[receiver] }
    func save(networkName: String, password: String?, for receiver: String) throws {
        stored[receiver] = CarWiFiCredentials(networkName: networkName, password: password ?? "")
    }
    func clear(for receiver: String) async throws {
        if parks {
            parked = true
            for _ in 0..<2500 where parks && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        stored[receiver] = nil
    }
}

final class DeleteCarWhileAnotherCarCastsScenarioTests: XCTestCase {
    /// 测试台是上次用的。删它，删到热点库那一步停住；这当口点车机，车机出了画面、成了上次用的。放开热点库，
    /// 删除收尾：快照里「上次用的」还是车机、清单里标着上次用的那一行还是车机——删掉的是测试台，不是它。
    /// 原先照删除开头那一眼（那时上次用的还是测试台）把「上次用的」清空：快照里没有上次用的，存储里记着车机，
    /// 到下一次出画面或者重开 App 才对上。
    func testDeletingTheLastUsedCarWhileAnotherOneGetsItsPictureKeepsTheNewLastUsed() async throws {
        let notes = RecordingNotes()
        let phone = Phone()
        let sink = TwoReceiverSink()
        let store = InMemoryKeyValueStore()
        let vault = CarWiFiVault(storage: Keychain().storage, notes: notes)
        let parking = CarWiFiStoreThatParksClears()
        let (bench, car) = (TwoReceiverSink.bench, TwoReceiverSink.car)
        let benchKey = ReceiverInterfaceSize.key(for: bench)
        let carKey = ReceiverInterfaceSize.key(for: car)
        try vault.save(networkName: "Car-AP", password: "car-pass-12", for: carKey)
        try await parking.save(networkName: "home", password: "home-pass-1", for: benchKey)
        ReceiverMemory(store: store).remember(bench)
        // 两台都不自动连：这一条里的投屏只有用例点的那一次。写在造控制器之前——造好之后再写，清单一报上来
        // 上次用的那一台就自己连了。
        CarAutoConnectStore(store: store).set(false, for: benchKey)
        CarAutoConnectStore(store: store).set(false, for: carKey)
        phone.join("Car-AP")
        let option = SourceOption(
            id: ScriptedCarInterface.sourceID,
            makeFor: { request in
                let wifi = CarWiFiForCast.credentials(for: request.receiverKey, in: vault, notes: notes)
                return ScriptedCarInterface(wifi: wifi, phone: phone)
            })
        let clock = VirtualClock()
        var environment = CastEnvironment(
            runtime: RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                connectivity: VirtualConnectivityMonitor(initial: .up), notes: notes),
            sinks: [sink], sources: [option], store: store)
        environment.carWiFi = parking
        let controller = CastController(environment)
        await controller.startDiscovery()
        sink.appear(bench)
        sink.appear(car)
        try await waitUntil("两台都在清单里") { await controller.snapshot.receivers.rows.count == 2 }
        let lastAtFirst = await controller.snapshot.lastReceiver?.identity
        XCTAssertEqual(lastAtFirst, bench.identity, "起先上次用的是测试台")

        await parking.parkClears()
        let deleting = Task { await controller.deleteCar(receiverKey: benchKey) }
        try await waitUntil("删除停在热点库那一步") { await parking.parked }

        let rows = await controller.snapshot.receivers.rows
        let row = try XCTUnwrap(rows.first { $0.peer.identity == car.identity })
        await controller.cast(to: row)
        try await waitUntil("车机出了画面、成了上次用的") {
            await controller.snapshot.lastReceiver?.identity == car.identity
        }

        await parking.release()
        let deleted = await deleting.value
        XCTAssertTrue(deleted, "测试台删成了")
        let after = await controller.snapshot
        XCTAssertEqual(ReceiverMemory(store: store).lastUsed()?.identity, car.identity, "存储里上次用的是车机")
        XCTAssertEqual(after.lastReceiver?.identity, car.identity, "快照里上次用的还是车机")
        XCTAssertNotNil(after.lastReceiverEndpoint, "它的地址也还记着")
        XCTAssertEqual(
            after.receivers.rows.filter(\.isLastUsed).map(\.peer.identity), [car.identity],
            "清单里标着上次用的那一行是车机")
        XCTAssertEqual(after.session?.peer.identity, car.identity, "正投着车机的那一次还在")
        let benchSlots = await CarDataRegistry(store: store, carWiFi: parking).storedSlots(for: benchKey)
        XCTAssertEqual(benchSlots, [], "测试台名下什么都没留")
        await controller.stopCasting()
    }

    /// 平常那一种没变：删的就是上次用的那一台、这当口没有别的事，删完快照里没有上次用的。
    func testDeletingTheLastUsedCarStillClearsItFromTheSnapshot() async throws {
        let notes = RecordingNotes()
        let sink = TwoReceiverSink()
        let store = InMemoryKeyValueStore()
        let parking = CarWiFiStoreThatParksClears()
        let bench = TwoReceiverSink.bench
        let benchKey = ReceiverInterfaceSize.key(for: bench)
        try await parking.save(networkName: "home", password: "home-pass-1", for: benchKey)
        ReceiverMemory(store: store).remember(bench)
        CarAutoConnectStore(store: store).set(false, for: benchKey)
        let clock = VirtualClock()
        var environment = CastEnvironment(
            runtime: RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                connectivity: VirtualConnectivityMonitor(initial: .up), notes: notes),
            sinks: [sink], sources: [], store: store)
        environment.carWiFi = parking
        let controller = CastController(environment)
        await controller.startDiscovery()
        sink.appear(bench)
        try await waitUntil("测试台在清单里") { await controller.snapshot.receivers.rows.count == 1 }

        await parking.parkClears()
        let deleting = Task { await controller.deleteCar(receiverKey: benchKey) }
        try await waitUntil("删除停在热点库那一步") { await parking.parked }
        await parking.release()
        let deleted = await deleting.value
        XCTAssertTrue(deleted)

        let after = await controller.snapshot
        XCTAssertNil(after.lastReceiver)
        XCTAssertNil(after.lastReceiverEndpoint)
        XCTAssertEqual(after.receivers.rows.filter(\.isLastUsed).count, 0)
        await controller.stopDiscovery()
    }
}
