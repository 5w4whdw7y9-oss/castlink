import CastLinkPorts
import Foundation
import PortContracts
import Simulation
import XCTest

/// `LocalLinkMonitor`：按「本机有没有连着本地网络」判通断，掉线持续一阵才报、回来立刻报。
final class LocalLinkMonitorTests: XCTestCase {
    private static let wifi = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
    private static let hotspot = LocalAddress(
        interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
    private static let cellular = LocalAddress(
        interfaceName: "pdp_ip0", address: "10.44.3.2", prefixLength: 32)
    private static let cable = LocalAddress(interfaceName: "en2", address: "169.254.78.230", prefixLength: 16)
    private static let tunnel = LocalAddress(interfaceName: "utun3", address: "10.8.0.2", prefixLength: 24)

    private struct World {
        let clock = VirtualClock()
        let addresses: VirtualLocalAddresses
        let notes = RecordingNotes()
        let monitor: LocalLinkMonitor

        init(_ initial: [LocalAddress], policy: LocalLinkMonitor.Policy = LocalLinkMonitor.Policy()) {
            addresses = VirtualLocalAddresses(initial)
            monitor = LocalLinkMonitor(addresses: addresses, clock: clock, policy: policy, notes: notes)
        }

        /// `link.local` 那几笔，写成 `state` 加其余各项（`by=` 不写进来：是谁叫去看的，另有用例看 `causes`）。
        var story: [String] {
            notes.notes(about: "link.local").map { note in
                note.fields.filter { $0.name != "by" }
                    .map { $0.name == "state" ? $0.value : "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        /// `link.local` 每一笔是谁叫去看才记下的：`<state>:<by>`，没带 `by=` 的写 `-`。
        var causes: [String] {
            notes.notes(about: "link.local").map { "\($0["state"] ?? "?"):\($0["by"] ?? "-")" }
        }

        /// `link.local` 和 `link.scope`（认定了哪块网卡、放开了）按先后排在一起；后一种写成 `scope=<网卡名|any>`。
        var scopedStory: [String] {
            notes.notes.compactMap { note in
                switch note.topic {
                case "link.scope":
                    return "scope=\(note["via"] ?? "?")"
                case "link.local":
                    return note.fields.filter { $0.name != "by" }
                        .map { $0.name == "state" ? $0.value : "\($0.name)=\($0.value)" }
                        .joined(separator: " ")
                default:
                    return nil
                }
            }
        }
    }

    /// 在后台收一条事件流。
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var states: [LinkConnectivity] = []
        private var ended = false
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<LinkConnectivity>) {
            task = Task { [weak self] in
                for await state in stream { self?.lock.withLock { self?.states.append(state) } }
                self?.lock.withLock { self?.ended = true }
            }
        }

        deinit { task?.cancel() }

        func wait(
            for expected: [LinkConnectivity], ended wantEnded: Bool = false, file: StaticString = #filePath,
            line: UInt = #line
        ) async {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                let (now, over) = lock.withLock { (states, ended) }
                if now == expected, over == wantEnded { return }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            let (now, over) = lock.withLock { (states, ended) }
            XCTFail("等了 5 秒：收到的是 \(now)（流结束了：\(over)），要的是 \(expected)", file: file, line: line)
        }
    }

    // MARK: 判通断

    func testALocalNetworkAtTheStartIsUp() {
        let alias = LocalAddress(interfaceName: "en0", address: "192.168.1.24", prefixLength: 24)
        let world = World([Self.wifi, alias, Self.hotspot, Self.cellular])
        defer { world.monitor.stop() }
        XCTAssertEqual(world.monitor.current(), .up)
        XCTAssertEqual(world.story, ["present via=bridge100,en0"], "一块网卡只列一次")
    }

    /// 真机上自己让 Wi‑Fi 重新关联的那一下（0.5–0.9 秒）和漫游：不到时限就回来的，一个事件都不发。
    /// 掉线、回来的那两笔各带是谁叫去看的：平台说路径变了、每秒自己看的那一次、等着报断的那只闹钟、开投时
    /// 认网卡。实车上要靠这一项答「Wi‑Fi 掉线是系统先通知的，还是每秒一查先看到的」。
    func testGoneAndPresentSayWhoLooked() {
        let world = World([Self.wifi, Self.cellular])
        defer { world.monitor.stop() }

        // 平台叫的。
        world.addresses.set([Self.cellular])
        world.monitor.recheck()
        world.addresses.set([Self.wifi, Self.cellular])
        world.monitor.recheck()
        XCTAssertEqual(world.causes, ["present:-", "gone:path", "present:path"])

        // 没人叫：每秒自己看的那一次看到的。
        world.addresses.set([Self.cellular])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.causes.last, "gone:tick")
        // 报断是闹钟到点报的（那一笔不带）；之后网络回来，没人叫，又是每秒那一次看到的。
        world.clock.advance(by: .milliseconds(2500))
        XCTAssertEqual(world.causes.last, "down:-")
        world.addresses.set([Self.wifi, Self.cellular])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.causes.last, "present:tick")

        // 掉了又回来，没人叫：到每秒那一次之前看不到。
        world.addresses.set([Self.cellular])
        world.monitor.recheck()
        world.addresses.set([Self.wifi, Self.cellular])
        world.clock.advance(by: .milliseconds(400))
        XCTAssertEqual(world.causes.last, "gone:path")
        world.clock.advance(by: .milliseconds(100))
        XCTAssertEqual(world.causes.last, "present:tick")
    }

    /// 不带每秒那一次的时候，掉了之后回来、没人叫：是等着报断的那只闹钟到点时看到的。
    func testAReturnSeenByTheDownTimerSaysSo() {
        let world = World(
            [Self.wifi, Self.cellular],
            policy: LocalLinkMonitor.Policy(downAfter: .milliseconds(2500), recheckEvery: nil))
        defer { world.monitor.stop() }
        world.addresses.set([Self.cellular])
        world.monitor.recheck()
        world.addresses.set([Self.wifi, Self.cellular])
        world.clock.advance(by: .milliseconds(2500))
        XCTAssertEqual(Array(world.causes.suffix(2)), ["gone:path", "present:timer"])
        XCTAssertEqual(world.monitor.current(), .up)
    }

    /// 投着时只看 Wi‑Fi 那块网卡，它掉了；投完放开、网桥还带着地址——这一笔「回来了」是放开网卡时看到的。
    func testAReturnSeenWhenTheCastLetsGoOfItsInterfaceSaysSo() {
        let world = World([Self.wifi, Self.hotspot, Self.cellular])
        defer { world.monitor.stop() }
        world.monitor.castUses(TransportEndpoint("192.168.1.30:10922"))
        world.addresses.set([Self.hotspot, Self.cellular])
        world.monitor.recheck()
        world.monitor.castUses(nil)
        XCTAssertEqual(Array(world.causes.suffix(2)), ["gone:path", "present:scope"])
    }

    /// 「此刻在不在」当场读网卡：网刚掉、还没报断的那 2.5 秒里它说不在，而稳过的读数还是通。只读——
    /// 问多少次都不记、不改读数、不让「没了多久」提前起算。
    func testPresentNowSeesALossBeforeItIsReported() {
        let world = World([Self.wifi, Self.cellular])
        defer { world.monitor.stop() }
        XCTAssertEqual(world.monitor.isPresentNow(), true)

        world.addresses.set([Self.cellular])
        XCTAssertEqual(world.monitor.isPresentNow(), false)
        XCTAssertEqual(world.monitor.isPresentNow(), false)
        XCTAssertEqual(world.monitor.current(), .up, "稳过的读数还没变")
        XCTAssertEqual(world.story, ["present via=en0"], "只读：一笔都不记")

        // 没被它提前起算：从真正看到「没了」的那一下（每秒那一次）起算 2.5 秒。
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.story.last, "gone")
        world.clock.advance(by: .milliseconds(2499))
        XCTAssertEqual(world.monitor.current(), .up)
        world.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(world.monitor.current(), .down)
        XCTAssertEqual(world.monitor.isPresentNow(), false)

        world.addresses.set([Self.wifi, Self.cellular])
        XCTAssertEqual(world.monitor.isPresentNow(), true, "回来了当场就说在；读数等重看那一下才变")
        XCTAssertEqual(world.monitor.current(), .down)
    }

    /// 投着时只看这一次投屏走的那块网卡：Wi‑Fi 掉了、热点网桥还带着地址，「此刻在不在」说的是 Wi‑Fi 不在。
    /// 还没认定网卡时问一句不会把网卡认定下来。
    func testPresentNowLooksAtTheInterfaceTheCastUses() {
        let world = World([Self.wifi, Self.hotspot, Self.cellular])
        defer { world.monitor.stop() }
        world.monitor.castUses(TransportEndpoint("192.168.1.30:10922"))
        world.addresses.set([Self.hotspot, Self.cellular])
        XCTAssertEqual(world.monitor.isPresentNow(), false)
        world.monitor.castUses(nil)
        XCTAssertEqual(world.monitor.isPresentNow(), true, "投完放开：哪一块本地网卡都算")

        // 说了接收端的地址、可那个网段的网卡此刻不在：还没认定，照哪一块都算；问一句不认定。
        world.monitor.castUses(TransportEndpoint("192.168.1.30:10922"))
        XCTAssertEqual(world.monitor.isPresentNow(), true)
        XCTAssertFalse(world.scopedStory.suffix(2).contains("scope=bridge100"))
    }

    /// 在等一个新网络的时候：旧的不算，「此刻在不在」说不在；新的来了说在。
    func testPresentNowWhileAwaitingANewNetwork() {
        let world = World([Self.wifi, Self.cellular])
        defer { world.monitor.stop() }
        world.monitor.castAwaitsNewNetwork()
        XCTAssertEqual(world.monitor.isPresentNow(), false)
        world.addresses.set([Self.wifi, Self.hotspot, Self.cellular])
        XCTAssertEqual(world.monitor.isPresentNow(), true)
    }

    /// 「最慢多久报断」说的是真的：网卡在两次自己看之间的哪一刻没了都一样——从没了的那一刻起，到点之前
    /// 一定报了断，而且最慢的那一种（刚看过就没了）正好压着这个数，早一毫秒都还没报。系统不说路径变了
    /// （实车的热点没外网）时就是这条路。
    func testTheSlowestReportOfALossIsWhatTheMonitorSaysItIs() throws {
        let policy = LocalLinkMonitor.Policy(downAfter: .milliseconds(2500), recheckEvery: .seconds(1))
        let limit = try XCTUnwrap(World([Self.wifi], policy: policy).monitor.reportsDownWithin)
        XCTAssertEqual(limit, .milliseconds(3500))
        for sinceLastLook in [Int64(0), 1, 250, 500, 999] {
            let world = World([Self.wifi, Self.cellular], policy: policy)
            defer { world.monitor.stop() }
            world.clock.advance(by: .seconds(2))
            world.clock.advance(by: .milliseconds(sinceLastLook))
            world.addresses.set([Self.cellular])
            XCTAssertEqual(world.monitor.isPresentNow(), false)
            world.clock.advance(by: TimeSpan(nanos: limit.nanos - 1_000_000 * (sinceLastLook + 1)))
            XCTAssertEqual(world.monitor.current(), .up, "离上一次看 \(sinceLastLook) 毫秒时没的：还差 1 毫秒")
            world.clock.advance(by: .milliseconds(1))
            XCTAssertEqual(world.monitor.current(), .down, "离上一次看 \(sinceLastLook) 毫秒时没的")
        }
    }

    /// 这个数跟着监听自己的两个时限走；不自己重看的说不出来。
    func testTheSlowestReportFollowsThePolicyAndIsUnknownWithoutPeriodicLooks() {
        let slow = LocalLinkMonitor.Policy(downAfter: .seconds(4), recheckEvery: .seconds(5))
        XCTAssertEqual(World([Self.wifi], policy: slow).monitor.reportsDownWithin, .seconds(9))
        let onDemand = LocalLinkMonitor.Policy(downAfter: .milliseconds(2500), recheckEvery: nil)
        XCTAssertNil(World([Self.wifi], policy: onDemand).monitor.reportsDownWithin)
    }

    func testAStoppedMonitorAndOnesThatCannotTellSayNothing() {
        let world = World([Self.wifi])
        world.monitor.stop()
        XCTAssertNil(world.monitor.isPresentNow())
        struct Plain: ConnectivityMonitor {
            var events: AsyncStream<LinkConnectivity> { AsyncStream { $0.finish() } }
            func current() -> LinkConnectivity { .up }
        }
        XCTAssertNil(Plain().isPresentNow())
        XCTAssertNil(Plain().reportsDownWithin)
        XCTAssertFalse(Plain().castFoundItsReceiverOnThePresentNetwork(Self.car), "不按网卡判的：不认")
        XCTAssertFalse(world.monitor.castFoundItsReceiverOnThePresentNetwork(Self.car), "停了的：不认")
        XCTAssertFalse(Plain().castNetworkIsInPlace(), "不按网卡判的：不认")
        XCTAssertFalse(world.monitor.castNetworkIsInPlace(), "停了的：不认")
    }

    func testALossShorterThanTheGraceIsNeverReported() async {
        let world = World([Self.wifi, Self.cellular])
        defer { world.monitor.stop() }
        let heard = Heard(world.monitor.events)
        await heard.wait(for: [.up])

        world.addresses.set([Self.cellular])
        world.monitor.recheck()
        world.clock.advance(by: .milliseconds(2499))
        XCTAssertEqual(world.monitor.current(), .up)

        world.addresses.set([Self.wifi, Self.cellular])
        world.monitor.recheck()
        XCTAssertEqual(world.clock.pendingDelays.count, 1, "回来之后只剩每秒看一次的那个定时器")
        world.clock.advance(by: .seconds(10))
        XCTAssertEqual(world.monitor.current(), .up)

        // 紧接着再闪一次：时限从这一次没了的时候重新算，不接着上一次的算。
        world.addresses.set([Self.cellular])
        world.monitor.recheck()
        world.clock.advance(by: .milliseconds(2499))
        XCTAssertEqual(world.monitor.current(), .up)
        world.addresses.set([Self.wifi, Self.cellular])
        world.monitor.recheck()

        await heard.wait(for: [.up])
        XCTAssertEqual(
            world.story,
            [
                "present via=en0", "gone", "present via=en0 afterMs=2499", "gone",
                "present via=en0 afterMs=2499",
            ])
    }

    func testALossIsReportedOnceItHasLastedTheGraceAndTheReturnAtOnce() async {
        let world = World([Self.wifi, Self.cellular])
        defer { world.monitor.stop() }
        let heard = Heard(world.monitor.events)
        await heard.wait(for: [.up])

        world.addresses.set([Self.cellular])
        world.monitor.recheck()
        world.clock.advance(by: .milliseconds(2499))
        XCTAssertEqual(world.monitor.current(), .up, "差 1 毫秒到时限，还不该报")
        world.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(world.monitor.current(), .down)
        await heard.wait(for: [.up, .down])

        world.clock.advance(by: .seconds(30))
        world.addresses.set([Self.hotspot, Self.cellular])
        world.monitor.recheck()
        XCTAssertEqual(world.monitor.current(), .up, "回来不用等")
        await heard.wait(for: [.up, .down, .up])
        XCTAssertEqual(
            world.story,
            ["present via=en0", "gone", "down afterMs=2500", "present via=bridge100 afterMs=32500"])
    }

    // MARK: 正投着的时候只看这一次投屏走的那块网卡

    private static let car = TransportEndpoint(host: "192.168.1.1", port: 10930)

    /// 手机同时开着个人热点并连着车机热点投屏时，若 Wi‑Fi 断开但网桥仍带着地址，
    /// 不按网段过滤会漏报断网。说了接收端在哪个地址之后只看和它同一个网段的那块网卡：Wi‑Fi 掉了照样报断，回来立刻报通。
    func testDuringACastTheHotspotBridgeDoesNotStandInForTheWiFiTheReceiverIsOn() async {
        let world = World([Self.wifi, Self.hotspot, Self.cellular])
        defer { world.monitor.stop() }
        let heard = Heard(world.monitor.events)
        await heard.wait(for: [.up])

        world.monitor.castUses(Self.car)
        world.addresses.set([Self.hotspot, Self.cellular])
        world.monitor.recheck()
        world.clock.advance(by: .milliseconds(2499))
        XCTAssertEqual(world.monitor.current(), .up, "和平常一样：不到时限不报")
        world.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(world.monitor.current(), .down, "网桥还带着地址，可这一次投屏走的不是它")
        await heard.wait(for: [.up, .down])

        world.clock.advance(by: .seconds(44))
        world.addresses.set([Self.wifi, Self.hotspot, Self.cellular])
        world.monitor.recheck()
        XCTAssertEqual(world.monitor.current(), .up)
        await heard.wait(for: [.up, .down, .up])
        XCTAssertEqual(
            world.scopedStory,
            [
                "present via=bridge100,en0", "scope=en0", "gone", "down afterMs=2500",
                "present via=en0 afterMs=46500",
            ])
    }

    /// 车机连在手机热点上的那一种：认定的是网桥。Wi‑Fi 掉不掉与这一次投屏无关，网桥没了才是断。
    func testACarOnThePhonesOwnHotspotIsWatchedOnTheBridge() {
        let world = World([Self.wifi, Self.hotspot, Self.cellular])
        defer { world.monitor.stop() }
        world.monitor.castUses(TransportEndpoint(host: "172.20.10.2", port: 10930))

        world.addresses.set([Self.hotspot, Self.cellular])
        world.clock.advance(by: .seconds(10))
        XCTAssertEqual(world.monitor.current(), .up, "Wi‑Fi 没了：不相干")
        XCTAssertEqual(world.scopedStory, ["present via=bridge100,en0", "scope=bridge100"])

        world.addresses.set([Self.wifi, Self.cellular])
        world.clock.advance(by: .milliseconds(3500))
        XCTAssertEqual(world.monitor.current(), .down, "网桥没了：Wi‑Fi 在也是断")
    }

    /// 投完了放开：又是哪一块本地网卡带着地址都算。Wi‑Fi 还掉着、网桥在，放开的那一下就报通。
    func testAfterTheCastAnyLocalNetworkCountsAgain() {
        let world = World([Self.wifi, Self.hotspot])
        defer { world.monitor.stop() }
        world.monitor.castUses(Self.car)
        world.addresses.set([Self.hotspot])
        world.clock.advance(by: .milliseconds(3500))
        XCTAssertEqual(world.monitor.current(), .down)

        world.monitor.castUses(nil)
        XCTAssertEqual(world.monitor.current(), .up)
        XCTAssertEqual(
            world.scopedStory,
            [
                "present via=bridge100,en0", "scope=en0", "gone", "down afterMs=2500", "scope=any",
                "present via=bridge100 afterMs=2500",
            ])

        // 放开之后和没说过一样：网桥顶着，Wi‑Fi 来去都不报。
        world.addresses.set([Self.wifi, Self.hotspot])
        world.clock.advance(by: .seconds(2))
        world.addresses.set([Self.hotspot])
        world.clock.advance(by: .seconds(10))
        XCTAssertEqual(world.monitor.current(), .up)
    }

    /// 开投的那一刻接收端所在的网络还没连上（车载界面的源要先起来、把手机带上车机的 Wi‑Fi）：先照旧哪一块都算，
    /// 见到和它同一个网段的网卡的那一下认定，之后只看它。
    func testAReceiverWhoseNetworkIsNotThereYetIsScopedOnceItAppears() {
        let world = World([Self.hotspot])
        defer { world.monitor.stop() }
        world.monitor.castUses(Self.car)
        XCTAssertEqual(world.monitor.current(), .up, "还没见到那个网段：照旧，网桥算数")
        XCTAssertEqual(world.scopedStory, ["present via=bridge100"])

        world.addresses.set([Self.wifi, Self.hotspot])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.scopedStory, ["present via=bridge100", "scope=en0"])

        world.addresses.set([Self.hotspot])
        world.clock.advance(by: .milliseconds(3500))
        XCTAssertEqual(world.monitor.current(), .down, "认定之后 Wi‑Fi 掉了就是断")
    }

    /// 同一台再说一遍（同一次投屏里换布局重来、上层多说了一次）：认定的网卡留着——重新找的话，Wi‑Fi 正掉着的
    /// 那一刻会被网桥顶上去，报成通。认定之后车机重启热点换了网段，看的还是那块网卡。
    func testTheInterfaceOnceChosenStaysForTheWholeCast() {
        let world = World([Self.wifi, Self.hotspot])
        defer { world.monitor.stop() }
        world.monitor.castUses(Self.car)
        world.addresses.set([Self.hotspot])
        world.clock.advance(by: .milliseconds(3500))
        XCTAssertEqual(world.monitor.current(), .down)

        world.monitor.castUses(Self.car)
        world.clock.advance(by: .seconds(5))
        XCTAssertEqual(world.monitor.current(), .down, "再说一遍不换网卡")

        let moved = LocalAddress(interfaceName: "en0", address: "192.168.43.230", prefixLength: 24)
        world.addresses.set([moved, Self.hotspot])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.monitor.current(), .up, "还是那块网卡，换了网段也算回来了")
        XCTAssertEqual(world.scopedStory.filter { $0.hasPrefix("scope=") }, ["scope=en0"])
    }

    /// 换了一台接收端（上一次投屏没说投完就开了下一次）：按新的那一台重新认。
    func testAnotherReceiverIsScopedAfresh() {
        let world = World([Self.wifi, Self.hotspot])
        defer { world.monitor.stop() }
        world.monitor.castUses(Self.car)
        world.monitor.castUses(TransportEndpoint(host: "172.20.10.3", port: 10930))
        XCTAssertEqual(
            world.scopedStory, ["present via=bridge100,en0", "scope=en0", "scope=any", "scope=bridge100"])
        world.addresses.set([Self.hotspot])
        world.clock.advance(by: .seconds(10))
        XCTAssertEqual(world.monitor.current(), .up)
    }

    /// 说不出地址的接收端——等别人来连的（车机浏览器）、主机名、IPv6——不认网卡，照旧哪一块都算。
    func testEndpointsThatAreNotAnIPv4AddressLeaveTheRuleAsItWas() {
        for endpoint in [
            TransportEndpoint("browser-receiver"), TransportEndpoint(host: "car.local", port: 10930),
            TransportEndpoint(host: "fe80::1", port: 5000), TransportEndpoint(host: "192.168.1", port: 80),
            TransportEndpoint(host: "192.168.1.256", port: 80),
            TransportEndpoint(host: "192.168.01.1", port: 80),
        ] {
            let world = World([Self.wifi, Self.hotspot])
            defer { world.monitor.stop() }
            world.monitor.castUses(endpoint)
            world.addresses.set([Self.hotspot])
            world.clock.advance(by: .seconds(10))
            XCTAssertEqual(world.monitor.current(), .up, endpoint.id)
            XCTAssertEqual(world.scopedStory, ["present via=bridge100,en0"], endpoint.id)
        }
    }

    // MARK: 先等手机连上一个新的网络

    private static let carWiFi = LocalAddress(
        interfaceName: "en0", address: "192.168.43.230", prefixLength: 24)

    /// 蓝牙拿到车机热点的名称密码、请系统去连的那一种：手机此刻连着家里的 Wi‑Fi、还开着个人热点，
    /// 这些都不算——从说的那一刻起就是断（不过「持续一阵才报」那一道）；Wi‑Fi 换到了车机的网络才是通，
    /// 之后只看那块网卡。
    func testAwaitingANewNetworkIsDownAtOnceAndUpWhenTheWiFiMovesToAnotherNetwork() async {
        let world = World([Self.wifi, Self.hotspot, Self.cellular])
        defer { world.monitor.stop() }
        let heard = Heard(world.monitor.events)
        await heard.wait(for: [.up])

        world.monitor.castAwaitsNewNetwork()
        XCTAssertEqual(world.monitor.current(), .down, "此刻连着的都不算：当场就是断")
        await heard.wait(for: [.up, .down])
        world.clock.advance(by: .seconds(5))
        XCTAssertEqual(world.monitor.current(), .down)

        world.addresses.set([Self.carWiFi, Self.hotspot, Self.cellular])
        world.monitor.recheck()
        XCTAssertEqual(world.monitor.current(), .up)
        await heard.wait(for: [.up, .down, .up])
        XCTAssertEqual(
            world.scopedStory,
            [
                "present via=bridge100,en0", "scope=new", "down afterMs=0", "scope=en0",
                "present via=en0 afterMs=5000",
            ])

        // 认定之后只看这块网卡：它没了就是断（照常要持续 2.5 秒），网桥不顶替。
        world.addresses.set([Self.hotspot, Self.cellular])
        world.monitor.recheck()
        world.clock.advance(by: .milliseconds(2500))
        XCTAssertEqual(world.monitor.current(), .down)
    }

    /// 家里的路由和车机的热点可能是同一个网段、甚至分到同一个地址：不拿「地址不一样」当唯一的判据——那块
    /// 网卡掉过又回来，回来的就是新的。没掉过、地址也没变的，等多久都是断。
    func testANetworkThatDroppedAndCameBackCountsAsNewEvenWithTheSameAddress() {
        let world = World([Self.wifi, Self.hotspot])
        defer { world.monitor.stop() }
        world.monitor.castAwaitsNewNetwork()
        world.clock.advance(by: .seconds(60))
        XCTAssertEqual(world.monitor.current(), .down, "没掉过、地址没变：还是原来那个网络")

        world.addresses.set([Self.hotspot])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.monitor.current(), .down)
        world.addresses.set([Self.wifi, Self.hotspot])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.monitor.current(), .up, "掉过又回来：算新的，地址一样也算")
        XCTAssertEqual(world.scopedStory.filter { $0.hasPrefix("scope=") }, ["scope=new", "scope=en0"])
    }

    /// 只有蜂窝的时候开始等：本来就是断，不重复记；Wi‑Fi 连上就是通。
    func testAwaitingANewNetworkFromNoNetworkAtAll() {
        let world = World([Self.cellular])
        defer { world.monitor.stop() }
        world.monitor.castAwaitsNewNetwork()
        XCTAssertEqual(world.monitor.current(), .down)
        XCTAssertEqual(world.scopedStory, ["none", "scope=new"])

        world.addresses.set([Self.carWiFi, Self.cellular])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.monitor.current(), .up)
    }

    /// 还在等的时候上层说了接收端的地址（旧网络里的）：不认，不然旧网络就被当成了通。等到了新网络之后再说：
    /// 还是那块网卡。投完了放开。
    func testWhileAwaitingANewNetworkAReceiverAddressDoesNotBringTheOldNetworkBack() {
        let world = World([Self.wifi, Self.hotspot])
        defer { world.monitor.stop() }
        world.monitor.castAwaitsNewNetwork()
        world.monitor.castUses(Self.car)
        world.clock.advance(by: .seconds(3))
        XCTAssertEqual(world.monitor.current(), .down, "接收端在旧网络的网段里：不算")

        world.addresses.set([Self.carWiFi, Self.hotspot])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.monitor.current(), .up)
        world.monitor.castUses(TransportEndpoint(host: "192.168.43.1", port: 10930))
        world.addresses.set([Self.hotspot])
        world.clock.advance(by: .milliseconds(3500))
        XCTAssertEqual(world.monitor.current(), .down, "认定的还是等来的那块网卡")

        world.monitor.castUses(nil)
        XCTAssertEqual(world.monitor.current(), .up, "投完了放开：网桥又算数")
        XCTAssertEqual(
            world.scopedStory.filter { $0.hasPrefix("scope=") }, ["scope=new", "scope=en0", "scope=any"])
    }

    /// 没等到就投完了（用户点了停止）：放开，回到哪一块都算。
    func testGivingUpWhileAwaitingANewNetworkGoesBackToAnyNetwork() {
        let world = World([Self.wifi, Self.hotspot])
        defer { world.monitor.stop() }
        world.monitor.castAwaitsNewNetwork()
        XCTAssertEqual(world.monitor.current(), .down)
        world.monitor.castUses(nil)
        XCTAssertEqual(world.monitor.current(), .up)
        XCTAssertEqual(
            world.scopedStory,
            [
                "present via=bridge100,en0", "scope=new", "down afterMs=0", "scope=any",
                "present via=bridge100,en0 afterMs=0",
            ])
    }

    private static let carOnItsWiFi = TransportEndpoint(host: "192.168.43.1", port: 10930)

    /// 等新网络的时候，上层在手机此刻连着的网络上见到了要找的那一台（手机本来就在车机的热点上——系统不会为
    /// 一个已经连着的网络再连一次，「新的」等不来）：不再等，认定和它同网段的那块网卡，当场是通；之后只看
    /// 那一块。
    func testWhileAwaitingANewNetworkAReceiverSeenOnThePresentNetworkEndsTheWait() async {
        let world = World([Self.carWiFi, Self.hotspot, Self.cellular])
        defer { world.monitor.stop() }
        let heard = Heard(world.monitor.events)
        await heard.wait(for: [.up])
        world.monitor.castAwaitsNewNetwork()
        XCTAssertEqual(world.monitor.current(), .down)
        await heard.wait(for: [.up, .down])
        world.clock.advance(by: .seconds(4))
        XCTAssertEqual(world.monitor.current(), .down, "没人说见到了：接着等")

        XCTAssertTrue(world.monitor.castFoundItsReceiverOnThePresentNetwork(Self.carOnItsWiFi))
        XCTAssertEqual(world.monitor.current(), .up, "它就在现在连着的网上：不用等新的")
        await heard.wait(for: [.up, .down, .up])
        XCTAssertEqual(
            world.scopedStory,
            [
                "present via=bridge100,en0", "scope=new", "down afterMs=0", "scope=en0",
                "present via=en0 afterMs=4000",
            ])
        XCTAssertEqual(
            world.notes.notes(about: "link.scope").map { $0["why"] }, [nil, "present"],
            "认定的那一笔写明不是等来的，是本来就连着的")
        XCTAssertFalse(
            world.monitor.castFoundItsReceiverOnThePresentNetwork(Self.carOnItsWiFi), "已经不在等了：再说一遍不算")

        // 认定之后只看这块网卡：它没了就是断（照常要持续 2.5 秒），网桥不顶替。
        world.addresses.set([Self.hotspot, Self.cellular])
        world.monitor.recheck()
        world.clock.advance(by: .milliseconds(2500))
        XCTAssertEqual(world.monitor.current(), .down)
    }

    /// 见到的那一台不在手机此刻任何一块网卡的网段里（别的网络里留下的一条发现）、说不出它的地址：不认，接着
    /// 等。没在等新网络的时候说这一句：什么都不变。
    func testAReceiverThatIsNotOnAnyPresentNetworkDoesNotEndTheWait() {
        let world = World([Self.wifi, Self.hotspot])
        defer { world.monitor.stop() }
        XCTAssertFalse(world.monitor.castFoundItsReceiverOnThePresentNetwork(Self.car), "没在等新网络")
        XCTAssertEqual(world.scopedStory, ["present via=bridge100,en0"])

        world.monitor.castAwaitsNewNetwork()
        XCTAssertFalse(
            world.monitor.castFoundItsReceiverOnThePresentNetwork(Self.carOnItsWiFi), "和哪一块网卡都不同网段")
        let named = TransportEndpoint(host: "car.local", port: 10930)
        XCTAssertFalse(world.monitor.castFoundItsReceiverOnThePresentNetwork(named), "说不出地址")
        world.clock.advance(by: .seconds(3))
        XCTAssertEqual(world.monitor.current(), .down)
        XCTAssertEqual(world.scopedStory.filter { $0.hasPrefix("scope=") }, ["scope=new"])

        // 之后真连上了新的：照常。
        world.addresses.set([Self.carWiFi, Self.hotspot])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.monitor.current(), .up)
        XCTAssertEqual(world.scopedStory.filter { $0.hasPrefix("scope=") }, ["scope=new", "scope=en0"])
    }

    /// 等新网络的时候，上层说手机连进来了（带着那个网络的名称密码请它来连的内容源说的）：新连上的也好、本来
    /// 就在也好，网络到位了，不等了。这时还不知道接收端在哪：哪一块本地网卡带着地址都算通；之后说了接收端的
    /// 地址，认定和它同网段的那一块，只看它。
    func testWhileAwaitingANewNetworkBeingToldThePhoneHasConnectedEndsTheWait() async {
        let world = World([Self.carWiFi, Self.hotspot, Self.cellular])
        defer { world.monitor.stop() }
        let heard = Heard(world.monitor.events)
        await heard.wait(for: [.up])
        world.monitor.castAwaitsNewNetwork()
        await heard.wait(for: [.up, .down])
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.monitor.current(), .down, "没人说：接着等")

        XCTAssertTrue(world.monitor.castNetworkIsInPlace())
        XCTAssertEqual(world.monitor.current(), .up, "手机连进来了：网络到位")
        await heard.wait(for: [.up, .down, .up])
        XCTAssertEqual(
            world.scopedStory,
            [
                "present via=bridge100,en0", "scope=new", "down afterMs=0", "scope=any",
                "present via=bridge100,en0 afterMs=2000",
            ])
        XCTAssertEqual(
            world.notes.notes(about: "link.scope").map { $0["why"] }, [nil, "phone"],
            "这一笔 `via=any` 写明是手机连进来了，不是投屏结束放开的那一种")
        XCTAssertFalse(world.monitor.castNetworkIsInPlace(), "已经不在等了：再说一遍不算")

        // 在网络上找到接收端了：认定和它同网段的那一块，之后只看它——它没了就是断，网桥不顶替。
        world.monitor.castUses(Self.carOnItsWiFi)
        XCTAssertEqual(world.scopedStory.last, "scope=en0")
        world.addresses.set([Self.hotspot, Self.cellular])
        world.monitor.recheck()
        world.clock.advance(by: .milliseconds(2500))
        XCTAssertEqual(world.monitor.current(), .down)
    }

    /// 没在等新网络的时候说「手机连进来了」：不算。在等、可这一刻一块带地址的本地网卡都读不到（只有蜂窝——
    /// 系统刚连上、地址还没下来）：照样不等了，读数还是断，有一块出现就是通；这时还没认定哪一块网卡。
    func testBeingToldThePhoneHasConnectedBeforeAnyLocalNetworkShowsUp() {
        let world = World([Self.cellular])
        defer { world.monitor.stop() }
        XCTAssertFalse(world.monitor.castNetworkIsInPlace(), "没在等新网络")
        XCTAssertEqual(world.scopedStory, ["none"])

        world.monitor.castAwaitsNewNetwork()
        XCTAssertTrue(world.monitor.castNetworkIsInPlace())
        XCTAssertEqual(world.monitor.current(), .down, "此刻没有哪一块本地网卡带着地址：还是断")
        world.addresses.set([Self.carWiFi, Self.hotspot, Self.cellular])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.monitor.current(), .up, "有一块出现了就是通")
        XCTAssertEqual(
            world.scopedStory.filter { $0.hasPrefix("scope=") }, ["scope=new", "scope=any"],
            "还没认定哪一块：等上层说了接收端的地址再认")
    }

    /// 热点网桥起落不动系统的默认路径，平台那层不会来叫 `recheck()`：靠自己每秒看一次也得发现。
    func testChangesAreNoticedWithoutAnyoneAsking() {
        let world = World([Self.hotspot, Self.cellular])
        defer { world.monitor.stop() }

        world.addresses.set([Self.cellular])
        world.clock.advance(by: .milliseconds(3499))
        XCTAssertEqual(world.monitor.current(), .up, "最晚 1 秒发现没了，再过 2.5 秒才报")
        world.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(world.monitor.current(), .down)

        world.addresses.set([Self.hotspot, Self.cellular])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.monitor.current(), .up)
    }

    func testWithoutThePeriodicLookOnlyAnExplicitRecheckNotices() {
        let world = World([Self.wifi], policy: .init(recheckEvery: nil))
        defer { world.monitor.stop() }
        XCTAssertEqual(world.clock.pendingCount, 0)
        world.addresses.set([])
        world.clock.advance(by: .seconds(60))
        XCTAssertEqual(world.monitor.current(), .up, "没人叫它看，它不知道")
        world.monitor.recheck()
        world.clock.advance(by: .milliseconds(2500))
        XCTAssertEqual(world.monitor.current(), .down)
    }

    // MARK: 进程被冻住再醒来（钟照走，过期的闹钟醒来一起到点；`VirtualClock.suspendAndWake`）

    /// 网一直在，进程被冻了一分钟：醒来「每秒看一次」只到点一次（不是补六十次），续挂一只，什么都不记。
    func testAfterAFreezeThePeriodicLookFiresOnceAndRearmsOnce() {
        let world = World([Self.wifi, Self.cellular])
        defer { world.monitor.stop() }
        let armed = world.clock.scheduledCount

        world.clock.suspendAndWake(for: .seconds(60))

        XCTAssertEqual(world.clock.scheduledCount - armed, 1, "到点一次、续挂一只（到点几次就续挂几只）")
        XCTAssertEqual(world.clock.pendingDelays, [.seconds(1)], "下一次从醒来的时刻算起")
        XCTAssertEqual(world.monitor.current(), .up)
        XCTAssertEqual(world.story, ["present via=en0"])
    }

    /// 刚看见网没了（还没到报断的时限）进程就被冻了一分钟，其间网回来了。醒来时「没了」按钟算已经一分钟，
    /// 远过时限——可到点的闹钟不拿这个数判，先重读网卡：在，就是通。一次断都不报。
    func testAFreezeRightAfterALossIsNotReportedWhenTheNetworkIsThereOnWaking() async {
        let world = World([Self.wifi, Self.cellular])
        defer { world.monitor.stop() }
        let heard = Heard(world.monitor.events)
        await heard.wait(for: [.up])

        world.addresses.set([Self.cellular])
        world.clock.advance(by: .seconds(1))
        XCTAssertEqual(world.story, ["present via=en0", "gone"])
        world.addresses.set([Self.wifi, Self.cellular])
        world.clock.suspendAndWake(for: .seconds(60))

        XCTAssertEqual(world.monitor.current(), .up)
        XCTAssertEqual(world.story, ["present via=en0", "gone", "present via=en0 afterMs=60000"])
        XCTAssertEqual(world.clock.pendingDelays, [.seconds(1)], "报断的那只闹钟撤了，只剩每秒看一次的")
        world.clock.advance(by: .seconds(5))
        XCTAssertEqual(world.monitor.current(), .up)
        await heard.wait(for: [.up])
    }

    /// 网是在进程冻着的时候没的：醒来头一次看见，从这时起照常给满时限才报断（不拿冻住的那一段顶时限）。
    func testALossThatHappenedDuringAFreezeGetsTheWholeGraceAfterWaking() {
        let world = World([Self.wifi, Self.cellular])
        defer { world.monitor.stop() }

        world.addresses.set([Self.cellular])
        world.clock.suspendAndWake(for: .seconds(60))
        XCTAssertEqual(world.monitor.current(), .up, "醒来才看见没了，还没到时限")
        XCTAssertEqual(world.story, ["present via=en0", "gone"])
        world.clock.advance(by: .milliseconds(2499))
        XCTAssertEqual(world.monitor.current(), .up)
        world.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(world.monitor.current(), .down)
        XCTAssertEqual(world.story, ["present via=en0", "gone", "down afterMs=2500"])
    }

    /// 到时限的那一下不一定是时限定时器自己看到的（每秒看一次的、系统通知的都可能抢先）：谁报了断，
    /// 时限定时器都撤掉，不留着。
    func testWhoeverReportsTheLossWithdrawsTheGraceTimer() {
        let world = World([Self.wifi], policy: .init(recheckEvery: nil))
        defer { world.monitor.stop() }
        let pendingAfterReport = Counter()
        // 先挂上的先触发：这一个和时限定时器同一刻到期，抢在它前面去看。
        _ = world.clock.schedule(after: .milliseconds(2500)) {
            world.monitor.recheck()
            pendingAfterReport.set(world.clock.pendingCount)
        }
        world.addresses.set([])
        world.monitor.recheck()
        world.clock.advance(by: .milliseconds(2500))
        XCTAssertEqual(world.monitor.current(), .down)
        XCTAssertEqual(pendingAfterReport.value, 0, "报断的那一刻时限定时器已经撤了")
        XCTAssertEqual(world.story, ["present via=en0", "gone", "down afterMs=2500"])
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Int?

        func set(_ next: Int) { lock.withLock { stored = next } }

        var value: Int? { lock.withLock { stored } }
    }

    func testOnlyAddressesTheReceiverCanReachCount() {
        let carrierGrade = LocalAddress(interfaceName: "en0", address: "100.64.7.9", prefixLength: 24)
        XCTAssertEqual(
            LocalLinkMonitor.localNetworks(in: [
                Self.wifi, Self.hotspot, Self.cellular, Self.cable, Self.tunnel,
            ]),
            [Self.wifi, Self.hotspot])
        XCTAssertEqual(
            LocalLinkMonitor.localNetworks(in: [carrierGrade]), [carrierGrade],
            "本地网卡上不在私有段里的地址也算：有的车机热点分的就是这种")

        // 蜂窝、插着电脑的那块网卡、VPN 都在，Wi‑Fi 没了：照样是掉线。
        let world = World([Self.wifi, Self.cellular, Self.cable, Self.tunnel])
        defer { world.monitor.stop() }
        world.addresses.set([Self.cellular, Self.cable, Self.tunnel])
        world.clock.advance(by: .seconds(4))
        XCTAssertEqual(world.monitor.current(), .down)
    }

    // MARK: 一开始就没有本地网络

    /// 控制器在点开始的那一刻读它：一开始就没有本地网络，创建完读到的就是断，订阅者先收到的也是断。
    func testNoLocalNetworkAtTheStartIsDownUntilOneAppears() async {
        let world = World([Self.cellular, Self.cable])
        defer { world.monitor.stop() }
        XCTAssertEqual(world.monitor.current(), .down)
        let heard = Heard(world.monitor.events)
        await heard.wait(for: [.down])
        world.clock.advance(by: .seconds(60))
        XCTAssertEqual(world.monitor.current(), .down)
        XCTAssertEqual(world.story, ["none"])

        world.addresses.set([Self.wifi, Self.cellular, Self.cable])
        world.monitor.recheck()
        XCTAssertEqual(world.monitor.current(), .up)
        await heard.wait(for: [.down, .up])

        world.addresses.set([Self.cellular, Self.cable])
        world.clock.advance(by: .seconds(4))
        XCTAssertEqual(world.monitor.current(), .down)
        await heard.wait(for: [.down, .up, .down])
        XCTAssertEqual(world.story, ["none", "present via=en0", "gone", "down afterMs=2500"])
    }

    // MARK: 收尾

    func testStopEndsEverySubscriptionAndLeavesNoTimerBehind() async {
        let world = World([Self.wifi])
        let heard = Heard(world.monitor.events)
        await heard.wait(for: [.up])
        world.addresses.set([])
        world.monitor.recheck()
        XCTAssertEqual(world.clock.pendingDelays, [.seconds(1), .milliseconds(2500)])

        world.monitor.stop()
        XCTAssertEqual(world.clock.pendingCount, 0)
        await heard.wait(for: [.up], ended: true)
        world.clock.advance(by: .seconds(10))
        world.monitor.recheck()
        XCTAssertEqual(world.monitor.current(), .up, "停了之后不再改状态")
        XCTAssertEqual(world.story, ["present via=en0", "gone"], "停了之后不再记")
        XCTAssertEqual(world.clock.pendingCount, 0, "停了之后不再挂定时器")
    }

    func testAMonitorThatIsLetGoLeavesNoTimerBehind() {
        let clock = VirtualClock()
        var monitor: LocalLinkMonitor? = LocalLinkMonitor(
            addresses: VirtualLocalAddresses([Self.wifi]), clock: clock)
        XCTAssertEqual(clock.pendingCount, 1)
        monitor = nil
        XCTAssertNil(monitor)
        XCTAssertEqual(clock.pendingCount, 0)
    }

    // MARK: 端口契约

    /// 契约里「状态变化按先后送到每个订阅者」那一条照脚本把同一个状态连报两遍、要订阅者也收到两遍；这个监听器
    /// 只在通断变了的时候发事件（系统路径监视器那一个也是），那一条不适用，换成下面按它的规矩写的一条。
    func testMeetsTheClausesOfTheSharedContractThatApply() async {
        let applicable: [(String, @Sendable (ConnectivityMonitorContract.Setup) async throws -> Void)] = [
            ("订阅之后先收到当前状态", ConnectivityMonitorContract.subscriptionStartsWithTheCurrentState),
            ("每读一次 events 是一条独立的订阅", ConnectivityMonitorContract.everySubscriptionGetsItsOwnCopy),
            ("一个订阅者被取消，别的照常", ConnectivityMonitorContract.cancellingOneSubscriberLeavesTheRestWorking),
            ("订阅之前的变化不补发", ConnectivityMonitorContract.earlierChangesAreNotReplayed),
        ]
        XCTAssertEqual(ConnectivityMonitorContract.clauses.count, applicable.count + 1)
        for startsWithNetwork in [true, false] {
            let setup = ConnectivityMonitorContract.Setup(patience: 5) {
                let world = World(startsWithNetwork ? [Self.wifi] : [Self.cellular])
                return ConnectivityMonitorContract.Subject(
                    monitor: world.monitor,
                    set: { next in
                        world.addresses.set(next == .up ? [Self.wifi] : [Self.cellular])
                        world.monitor.recheck()
                        world.clock.advance(by: .milliseconds(2500))
                    },
                    stop: { world.monitor.stop() })
            }
            for (name, clause) in applicable {
                do {
                    try await clause(setup)
                } catch {
                    XCTFail("条款「\(name)」（起始\(startsWithNetwork ? "有" : "没有")本地网络）：\(error)")
                }
            }
        }
    }

    func testEveryChangeReachesEverySubscriberInOrderAndCurrentFollows() async {
        let world = World([Self.wifi])
        defer { world.monitor.stop() }
        let listeners = [Heard(world.monitor.events), Heard(world.monitor.events)]
        for listener in listeners { await listener.wait(for: [.up]) }

        var expected: [LinkConnectivity] = [.up]
        for next in [LinkConnectivity.down, .up, .down, .down, .up] {
            world.addresses.set(next == .up ? [Self.wifi] : [])
            world.monitor.recheck()
            world.clock.advance(by: .milliseconds(2500))
            XCTAssertEqual(world.monitor.current(), next)
            if expected.last != next { expected.append(next) }
        }
        XCTAssertEqual(expected, [.up, .down, .up, .down, .up])
        for listener in listeners { await listener.wait(for: expected) }
    }
}
