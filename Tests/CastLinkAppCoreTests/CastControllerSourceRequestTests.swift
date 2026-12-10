import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 记下每次造内容源时控制器说的是投给谁。
private final class Requests: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [SourceRequest] = []

    func add(_ request: SourceRequest) { lock.withLock { seen.append(request) } }
    var all: [SourceRequest] { lock.withLock { seen } }
}

/// 造内容源的那一刻控制器告诉它这一次是投给谁的（`SourceRequest.receiverKey`）：按接收端分开记的东西照它查
/// ——车载界面请手机来连时带的 Wi‑Fi 是每台各记各的，这一台没记过就不带。
final class CastControllerSourceRequestTests: XCTestCase {
    func testEachSourceIsMadeForTheReceiverBeingCastTo() async throws {
        let world = World()
        let sink = HeldSink()
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))

        // 发现到的、有稳定身份的接收端：键是协议加身份，和画面尺寸、帧率那两样同一个。
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { captures.latestSource?.isStarted == true }
        XCTAssertEqual(
            requests.all, [SourceRequest(receiverKey: "held|HELD-0001", receiverEndpoint: "held-1")])
        XCTAssertEqual(requests.all.first?.receiverKey, ReceiverInterfaceSize.key(for: HeldSink.peer))
        await controller.stopCasting()

        // 手填的地址没有稳定身份：同一种协议共用一个键，同时带着网络端点给路由探针用。
        try await controller.cast(toHost: "10.0.0.9", port: 7000, via: sink.id)
        try await waitUntil("第二个内容源起来了") { captures.count == 2 && captures.latestSource?.isStarted == true }
        XCTAssertEqual(requests.all.map(\.receiverKey), ["held|HELD-0001", "held|"])
        XCTAssertEqual(requests.all.map(\.receiverEndpoint), ["held-1", "10.0.0.9:7000"])
        await controller.stopCasting()
    }

    /// 接收端有没有麦克风要连上了才知道（亿连车机握手时报）：这一次连上时按接收端记下，**下一次**给这一台
    /// 造内容源时带上（没有麦克风的车机上语音助手要换一条路）。它没说的那一次不动
    /// 已经记着的；记着的和别的接收端各管各的。
    func testWhatTheReceiverSaidAboutItsMicrophoneIsCarriedIntoTheNextSource() async throws {
        let world = World()
        let sink = HeldSink()
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let notes = world.notes
        let said = { notes.notes(about: "cast.receiver.microphone").map { [$0["n"], $0["has"]] } }

        /// 投一次、等连上、停掉；返回这一次造内容源时带的是什么。
        func castOnce(_ count: Int) async throws -> Bool? {
            await controller.cast(to: row)
            try await waitUntil("第 \(count) 次连上了，内容源起来了") {
                sink.connects == count && captures.count == count && captures.latestSource?.isStarted == true
            }
            try await world.emitFrame(0)
            try await waitUntil("第 \(count) 次出画面了") { isStreaming(await controller.snapshot) }
            await controller.stopCasting()
            return requests.all.last?.receiverHasMicrophone
        }

        // 头一次：还不知道。连上之后车机说没有麦克风。
        sink.sayMicrophone(false)
        let first = try await castOnce(1)
        XCTAssertNil(first, "还没连上过：不知道")
        XCTAssertEqual(said(), [["1", "0"]])

        // 第二次：造内容源时就带着「没有」。这一次车机没说（握手里没带那一项）：记着的不动、不重记。
        sink.sayMicrophone(nil)
        let second = try await castOnce(2)
        XCTAssertEqual(second, false)
        XCTAssertEqual(said(), [["1", "0"]])

        // 第三次：还是「没有」。这一次车机改口说有（换了车机软件）：记下，再下一次才用得上。
        sink.sayMicrophone(true)
        let third = try await castOnce(3)
        XCTAssertEqual(third, false, "这一次连上才知道的，这一次用不上")
        XCTAssertEqual(said(), [["1", "0"], ["3", "1"]])
        let fourth = try await castOnce(4)
        XCTAssertEqual(fourth, true)
        XCTAssertEqual(said(), [["1", "0"], ["3", "1"]], "和记着的一样：不重记")
        XCTAssertEqual(requests.all.map(\.receiverKey), Array(repeating: "held|HELD-0001", count: 4))

        // 别的接收端（手填的地址，没有稳定身份）是另一份：还不知道。（这一台连上时不说，名下什么都不记。）
        sink.sayMicrophone(nil)
        try await controller.cast(toHost: "10.0.0.9", port: 7000, via: sink.id)
        try await waitUntil("第五个内容源起来了") { captures.count == 5 && captures.latestSource?.isStarted == true }
        XCTAssertEqual(
            requests.all.last,
            SourceRequest(
                receiverKey: "held|", receiverHasMicrophone: nil, receiverEndpoint: "10.0.0.9:7000"))
        await controller.stopCasting()

        // 存下来的只有键和一个真假（键的先后编码器不保证，拆开了比）。
        let stored = try XCTUnwrap(world.store.data(forKey: "castlink.receiverMicrophones"))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        XCTAssertEqual(rows.map { $0.keys.sorted() }, [["hasMicrophone", "receiver"]])
        XCTAssertEqual(rows.first?["receiver"] as? String, "held|HELD-0001")
        XCTAssertEqual(rows.first?["hasMicrophone"] as? Bool, true)
    }

    /// 不带参数的造法照旧能用（不关心投给谁的内容源）。
    func testASourceOptionThatDoesNotCareWhoItIsForStillWorks() {
        let option = SourceOption(id: SourceID("plain")) { RecordingSource(frameCount: 1, keepOpen: true) }
        XCTAssertEqual(option.make(for: HeldSink.peer).id, SourceID("recording"))
    }

    /// 蓝牙暂定接收端还没有网络端点：`SourceRequest.receiverEndpoint` 应为 nil。
    func testBluetoothPeerCarriesNilReceiverEndpoint() {
        let requests = Requests()
        let option = SourceOption(id: SourceID("spy")) { request in
            requests.add(request)
            return RecordingSource(frameCount: 1, keepOpen: true)
        }
        let bluetooth = DiscoveredPeer(
            id: "bluetooth", name: "我的车", sinkID: HeldSink.sinkID, origin: .bluetooth)
        _ = option.make(for: bluetooth)
        XCTAssertNil(requests.all.first?.receiverEndpoint)
    }

    /// 浏览器模式用户手动开投时 `allowsWiFiSwitch == true`（且绝不走车机蓝牙 `hotspotFlow`），
    /// 换格式重来透传 `true`；车机模式与自动连接保持 `allowsWiFiSwitch == false`；组合根接线由源码锚点守着。
    func testBrowserManualCastAllowsWiFiSwitchWithoutTriggeringCarHotspotFlowWhileAutoAndCarDoNot()
        async throws
    {
        final class BrowserPeerSink: ProjectionSink, @unchecked Sendable {
            let id = SinkID("browser.receiver")
            let peer: DiscoveredPeer
            let inner: HeldSink

            init(peer: DiscoveredPeer, inner: HeldSink) {
                self.peer = peer
                self.inner = inner
            }

            var capabilities: SinkCapabilities { inner.capabilities }
            var wantsGoodbyeBeforeLinkLoss: Bool { false }
            func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
                AsyncStream { continuation in
                    continuation.yield(peer)
                    continuation.finish()
                }
            }
            func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
                AsyncThrowingStream { continuation in
                    continuation.yield(.appeared(peer))
                }
            }
            func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
                try await inner.connect(to: peer, env: env)
            }
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func inc() { lock.withLock { n += 1 } }
            var value: Int { lock.withLock { n } }
        }

        let world = World(reformats: false)
        let browserPeer = DiscoveredPeer(
            id: "browser-receiver", name: "浏览器车机", sinkID: SinkID("browser.receiver"))
        let heldBrowser = HeldSink()
        let browserSink = BrowserPeerSink(peer: browserPeer, inner: heldBrowser)
        let carSink = HeldSink()
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let askCarCalls = Counter()
        var env = CastEnvironment(
            runtime: world.runtime, sinks: [browserSink, carSink], sources: [option], store: world.store)
        env.hotspotFlow = HotspotFlow(
            applies: { _ in true },
            hasSavedHotspot: { _ in false },
            askCar: { askCarCalls.inc() })
        let controller = CastController(env)

        // 1. 浏览器模式手动开投：不走蓝牙 hotspotFlow（askCar=0, probes=false），allowsWiFiSwitch=true。
        await controller.selectReceiverProtocol(browserSink.id)
        await controller.startDiscovery()
        try await waitUntil("浏览器接收端出现") { await controller.snapshot.receivers.rows.count == 1 }
        let browserRow = try unwrap(await controller.snapshot.receivers.rows.first)
        await controller.cast(to: browserRow)
        try await waitUntil("浏览器首次连上且内容源起来") {
            heldBrowser.connects == 1 && captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(askCarCalls.value, 0, "浏览器模式绝不走车机蓝牙 askCar")
        XCTAssertEqual(requests.all.last?.probesWithoutCredentials, false)
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, true, "浏览器手动开投须允许换网")

        // 2. 换格式重来透传 allowsWiFiSwitch == true。
        try await world.emitFrame(0)
        try await waitUntil("浏览器出画面") { isStreaming(await controller.snapshot) }
        heldBrowser.setFormat(
            NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false))
        let dropped = world.clock.scheduledCount
        heldBrowser.dropSession()
        await world.clock.pass(ReconnectPolicy().backoff, armedSince: dropped, "换格式重来前退避")
        try await waitUntil("换格式重来起第二遍") {
            world.notes.notes(about: "cast.start").map { $0["by"] } == ["user", "format"]
                && requests.all.count == 2
        }
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, true, "换格式重来应保留 allowsWiFiSwitch")
        await controller.stopCasting()

        // 3. 车机模式手动开投（即使已存热点走 .asUsual）：allowsWiFiSwitch == false。
        var carEnv = CastEnvironment(
            runtime: world.runtime, sinks: [carSink], sources: [option], store: world.store)
        carEnv.hotspotFlow = HotspotFlow(applies: { _ in true }, hasSavedHotspot: { _ in true })
        let carController = CastController(carEnv)
        await carController.startDiscovery()
        try await waitUntil("车机出现") { await carController.snapshot.receivers.rows.count == 1 }
        await carController.cast(to: try unwrap(await carController.snapshot.receivers.rows.first))
        try await waitUntil("车机连上") { carSink.connects == 1 }
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, false, "车机模式行为不得改变")
        await carController.stopCasting()

        // 4. 组合根接线锚点。
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let regSource = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/ExperimentalCarPlayRegistration.swift"),
            encoding: .utf8)
        XCTAssertTrue(
            regSource.contains("allowsWiFiSwitch: request.allowsWiFiSwitch && !probing"),
            "ExperimentalCarPlayRegistration 须透传 allowsWiFiSwitch")
    }

    /// 浏览器模式自动连接（by=auto）不得替用户换网：SourceRequest.allowsWiFiSwitch 须保持 false。
    func testBrowserAutoConnectDoesNotAllowWiFiSwitch() async throws {
        final class ToggleableBrowserSink: ProjectionSink, @unchecked Sendable {
            let id = SinkID("browser.receiver")
            let peer: DiscoveredPeer
            let inner: HeldSink
            private let lock = NSLock()
            private var listeners: [AsyncThrowingStream<PeerEvent, any Error>.Continuation] = []

            init(peer: DiscoveredPeer, inner: HeldSink) {
                self.peer = peer
                self.inner = inner
            }

            var capabilities: SinkCapabilities { inner.capabilities }
            var wantsGoodbyeBeforeLinkLoss: Bool { false }
            func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }
            func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
                AsyncThrowingStream { continuation in
                    lock.withLock { listeners.append(continuation) }
                    continuation.yield(.appeared(peer))
                }
            }
            func goOffline() {
                for listener in lock.withLock({ listeners }) { listener.yield(.disappeared(id: peer.id)) }
            }
            func comeOnline() {
                for listener in lock.withLock({ listeners }) { listener.yield(.appeared(peer)) }
            }
            func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
                try await inner.connect(to: peer, env: env)
            }
        }

        let world = World()
        let peer = DiscoveredPeer(
            id: "browser-receiver", name: "浏览器车机", sinkID: SinkID("browser.receiver"),
            identity: "BROWSER-AUTO-1")
        let held = HeldSink()
        let sink = ToggleableBrowserSink(peer: peer, inner: held)
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        await controller.selectReceiverProtocol(sink.id)
        await controller.startDiscovery()
        try await waitUntil("浏览器接收端出现") { await controller.snapshot.receivers.rows.count == 1 }

        // 先手动投出画面记住为上次使用的接收端，再停止。
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("首次连接且内容源启动") {
            held.connects == 1 && captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        try await waitUntil("出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, true)
        await controller.stopCasting()

        // 下一次上车（点过停止，满了十分钟它再出现）触发自动连接（by=auto）：不得允许换网。
        sink.goOffline()
        try await waitUntil("下线") { await controller.snapshot.receivers.rows.isEmpty }
        world.clock.advance(by: CastController.idleLongEnoughToRearm)
        sink.comeOnline()
        try await waitUntil("自动连接起第二遍") {
            held.connects == 2 && world.notes.notes(about: "cast.start").map { $0["by"] } == ["user", "auto"]
        }
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, false, "自动连接不得替用户换网")
        await controller.stopCasting()
    }

    /// 浏览器模式无网手动起投时，控制器等网时限（35 s）长于激活器 30 s 换网超时，
    /// 确保满 30 s 由激活器先以 wifiCredentialsFailed 收场而非提前落成 phoneHasNoLocalNetwork。
    func testBrowserOfflineStartWaitsLongEnoughForActivator30sSwitchTimeout() async throws {
        final class SlowFailingWiFiSource: ProjectionSource, @unchecked Sendable {
            let id = SourceID("test.slow.wifi")
            let capabilities = SourceCapabilities(
                codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, providesAudio: false,
                firstPictureComesLater: true)
            private let clock: any TimeSource
            private let failAfter: TimeSpan
            private let lock = NSLock()
            private var ended = false
            private var stopped = false
            private var continuation: AsyncStream<MediaFrame>.Continuation?
            private var timer: (any CancelToken)?

            init(clock: any TimeSource, failAfter: TimeSpan) {
                self.clock = clock
                self.failAfter = failAfter
            }

            func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
                AsyncStream { cont in
                    let alreadyStopped = lock.withLock { () -> Bool in
                        if stopped { return true }
                        continuation = cont
                        return false
                    }
                    if alreadyStopped {
                        cont.finish()
                        return
                    }
                    let token = clock.schedule(after: failAfter) { [weak self] in
                        guard let self else { return }
                        let c = self.lock.withLock { () -> AsyncStream<MediaFrame>.Continuation? in
                            self.ended = true
                            self.timer = nil
                            let out = self.continuation
                            self.continuation = nil
                            return out
                        }
                        c?.finish()
                    }
                    let cancelNow = lock.withLock { () -> Bool in
                        if stopped || ended { return true }
                        timer = token
                        return false
                    }
                    if cancelNow { token.cancel() }
                }
            }

            func inject(_ event: InputEvent) async {}

            func endingBeforeFirstPicture() async -> ContentSourceEnding? {
                lock.withLock { ended ? .wifiCredentialsFailed : nil }
            }

            func stop() async {
                let (token, cont) = lock.withLock {
                    () -> ((any CancelToken)?, AsyncStream<MediaFrame>.Continuation?) in
                    stopped = true
                    defer {
                        timer = nil
                        continuation = nil
                    }
                    return (timer, continuation)
                }
                token?.cancel()
                cont?.finish()
            }
        }

        final class StaticBrowserSink: ProjectionSink, @unchecked Sendable {
            let id = SinkID("browser.receiver")
            let peer = DiscoveredPeer(
                id: "browser-receiver", name: "浏览器车机", sinkID: SinkID("browser.receiver"))
            let inner = HeldSink()
            var capabilities: SinkCapabilities { inner.capabilities }
            var wantsGoodbyeBeforeLinkLoss: Bool { false }
            func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }
            func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
                AsyncThrowingStream { $0.yield(.appeared(peer)) }
            }
            func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
                try await inner.connect(to: peer, env: env)
            }
        }

        let link = VirtualConnectivityMonitor(initial: .down)
        let world = World(connectivity: link)
        let sink = StaticBrowserSink()
        let clock = world.clock
        let option = SourceOption(id: SourceID("test.slow.wifi")) { _ in
            SlowFailingWiFiSource(clock: clock, failAfter: .milliseconds(30_100))
        }
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        await controller.selectReceiverProtocol(sink.id)
        await controller.startDiscovery()
        try await waitUntil("浏览器接收端出现") { await controller.snapshot.receivers.rows.count == 1 }

        let beforeCast = clock.scheduledCount
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        let sourceTimerArmed = await clock.newTimer(since: beforeCast, lasting: .milliseconds(30_100))
        XCTAssertTrue(sourceTimerArmed, "先起内容源应挂上 30.1 s 换网超时")
        let linkLimitArmed = await clock.newTimer(since: beforeCast, lasting: .seconds(35))
        XCTAssertTrue(linkLimitArmed, "浏览器手动换网时编排器等网时限应为 35 s")

        clock.advance(by: .milliseconds(30_100))
        try await waitUntil("激活器先于等网时限以 wifiCredentialsFailed 收场") {
            await controller.snapshot.lastFailure != nil
        }
        let snap = await controller.snapshot
        XCTAssertEqual(
            snap.lastFailure?.reason, .wifiCredentialsFailed,
            "30.1 s 时应落成 wifiCredentialsFailed 而非提前触发 LinkNeverCameUp")
    }
}
