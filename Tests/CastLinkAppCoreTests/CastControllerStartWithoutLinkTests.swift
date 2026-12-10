import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

private let small = HeldSink.standard
/// `HeldSink` 的能力和测试内容源的能力取交集：没连上它之前估出来的就是这个。
private let likely = NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)

private func streamingFormat(_ snapshot: CastSnapshot) -> NegotiatedFormat? {
    guard case .streaming(let format)? = snapshot.session?.phase else { return nil }
    return format
}

/// 一套仿真世界，带着拨得动的连通性监听；接收端是连接卡得住的那一种。
private struct Rig: Sendable {
    let link: VirtualConnectivityMonitor
    let world: World
    let sink = HeldSink()
    let controller: CastController

    init(link initial: LinkConnectivity, picturesLater: Bool = true) {
        link = VirtualConnectivityMonitor(initial: initial)
        world = World(picturesLater: picturesLater, connectivity: link)
        controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
        )
    }

    func row() async throws -> ReceiverRow {
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        return try unwrap(await controller.snapshot.receivers.rows.first)
    }

    /// 点开始；返回时编排器已经在等网络了，「在等」那一笔（`link.waiting`）也记下了。编排器是先报状态、后记这
    /// 一笔的：只等到状态就去数这一笔，挤着跑的时候会数到 0（控制器整包快等 160 遍红过 1 遍）。
    func castAndWaitForTheLink() async throws {
        await controller.cast(to: try await row())
        try await waitUntil("在等网络") {
            guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
            return !notes("link.waiting").isEmpty
        }
    }

    func notes(_ topic: String) -> [DiagnosticNote] { world.notes.notes(about: topic) }
}

/// 点开始的那一刻手机没有网络。车载界面的内容源正是靠起来之后让手机自己去连 Wi‑Fi、把网络带起来的，所以
/// 等网络只挡「连接收端」，不挡它：没有记着的格式也按估的格式先起来；网络一直不来，到时限以「手机没有可用
/// 的网络」结束。
final class CastControllerStartWithoutLinkTests: XCTestCase {
    /// 没有网络、也没有记着这台接收端的格式：内容源照样先起来（按估的格式），接收端不去连。网络来了，
    /// 接收端连上、要的正是估的那个：接上，不再起。
    func testWithoutALinkTheSourceStartsOnALikelyFormatAndJoinsOnceTheLinkIsUp() async throws {
        let rig = Rig(link: .down)
        rig.sink.setFormat(likely)
        try await rig.castAndWaitForTheLink()

        let world = rig.world
        try await waitUntil("内容源先起来了") { world.captures.latestSource?.isStarted == true }
        let early = try XCTUnwrap(rig.notes("cast.source.early").first)
        XCTAssertEqual(
            [early["n"], early["width"], early["height"], early["fps"], early["codec"], early["basis"]],
            ["1", "1920", "1080", "30", "h264", "guess"])
        XCTAssertEqual(world.captures.latestSource?.startedFormat, likely)
        XCTAssertEqual(rig.sink.connectsBegun, 0, "没有网络，不去连接收端")
        XCTAssertEqual(rig.notes("link.waiting").count, 1)

        rig.link.set(.up)
        let sink = rig.sink
        try await waitUntil("网络来了，接收端连上、接上了") { rig.notes("cast.source.attach").count == 1 }
        XCTAssertEqual(rig.notes("cast.source.attach").first?["outcome"], "joined")
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { streamingFormat(await rig.controller.snapshot) == likely }
        XCTAssertEqual(world.captures.count, 1, "接上的就是先起的那一个")
        XCTAssertEqual(sink.connects, 1)
        XCTAssertEqual(rig.notes("link.restored").count, 1)
        await rig.controller.stopCasting()
    }

    /// 估的格式和接收端实际要的不一样（尺寸由对端定的那一种）：先起的那一个停掉，按实际要的新起一个，
    /// 这一次投屏照常出画面。
    func testALikelyFormatThatTurnsOutWrongCostsOneRestartOfTheSource() async throws {
        let rig = Rig(link: .down)
        try await rig.castAndWaitForTheLink()
        let world = rig.world
        try await waitUntil("内容源先起来了") { world.captures.latestSource?.isStarted == true }

        rig.link.set(.up)
        try await waitUntil("新起了第二个内容源") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(world.captures.source(1)?.isStopped, true, "先起的那一个停了")
        XCTAssertEqual(world.captures.source(2)?.startedFormat, small)
        let attach = try XCTUnwrap(rig.notes("cast.source.attach").first)
        XCTAssertEqual(
            [attach["outcome"], attach["reason"], attach["from"], attach["to"]],
            ["restarted", "format", "1920x1080@30 h264", "1280x720@30 h264"])
        try await world.emitFrame(0)
        try await waitUntil("按接收端要的出画面了") { streamingFormat(await rig.controller.snapshot) == small }
        await rig.controller.stopCasting()
    }

    /// 网络一直不来：等满时限，这一次投屏以「手机没有可用的网络」结束（阶段是「建立网络连接」），先起的
    /// 内容源停掉，接收端一次都没去连。
    func testANetworkThatNeverComesEndsTheCastSayingThePhoneHasNoNetwork() async throws {
        let rig = Rig(link: .down)
        try await rig.castAndWaitForTheLink()
        let world = rig.world
        try await waitUntil("内容源先起来了、时限挂上了") {
            world.captures.latestSource?.isStarted == true && world.clock.pendingCount >= 1
        }

        world.clock.advance(by: SessionCoordinator.startLinkLimit)
        try await waitUntil("这一次投屏结束了") {
            let snapshot = await rig.controller.snapshot
            return snapshot.session == nil && snapshot.lastFailure != nil
        }
        let failure = try unwrap(await rig.controller.snapshot.lastFailure)
        XCTAssertEqual([failure.stage], [.link])
        XCTAssertEqual(failure.reason, .phoneHasNoLocalNetwork)
        XCTAssertTrue(failure.reason.meansCastNeverStarted)
        XCTAssertEqual(world.captures.latestSource?.isStopped, true, "先起的内容源停了")
        XCTAssertEqual(world.captures.count, 1)
        XCTAssertEqual(rig.sink.connectsBegun, 0)
        XCTAssertEqual(rig.notes("link.wait.timeout").first?["afterMs"], "30000")
        XCTAssertEqual(rig.notes("cast.source.attach").count, 0)
    }

    /// 有网络时和原来一样：没有记着的格式就不先起，照平常的次序（接收端连上之后内容源才起）。
    func testWithALinkAndNothingRememberedTheUsualOrderIsKept() async throws {
        let rig = Rig(link: .up)
        rig.sink.holdConnects()
        await rig.controller.cast(to: try await rig.row())
        let sink = rig.sink
        try await waitUntil("接收端那一头卡着") { sink.connectsBegun == 1 }
        XCTAssertEqual(rig.world.captures.latestSource?.isStarted, false, "接收端没连上，内容源不起")
        XCTAssertEqual(rig.notes("cast.source.early").count, 0)
        rig.sink.releaseConnects()
        await rig.controller.stopCasting()
    }

    /// 画面一启动就有的内容源（不是车载界面那一类）带不来网络：没有网络时也不先起，等；到时限同样结束。
    func testASourceThatCannotBringTheNetworkUpIsNotStartedEarly() async throws {
        let rig = Rig(link: .down, picturesLater: false)
        try await rig.castAndWaitForTheLink()
        let world = rig.world
        try await waitUntil("时限挂上了") { world.clock.pendingCount >= 1 }
        XCTAssertEqual(world.captures.latestSource?.isStarted, false)
        XCTAssertEqual(rig.notes("cast.source.early").count, 0)

        world.clock.advance(by: SessionCoordinator.startLinkLimit)
        try await waitUntil("这一次投屏结束了") { await rig.controller.snapshot.lastFailure != nil }
        let reason = await rig.controller.snapshot.lastFailure?.reason
        XCTAssertEqual(reason, .phoneHasNoLocalNetwork)
        XCTAssertEqual(world.captures.latestSource?.isStarted, false, "始终没起")
    }

    /// 记着这台接收端的格式时，没有网络也是按记着的先起（本来就这样）；记录里写明是记着的。
    func testWithARememberedFormatTheEarlyStartSaysItIsRemembered() async throws {
        let rig = Rig(link: .up)
        await rig.controller.cast(to: try await rig.row())
        let world = rig.world
        try await waitUntil("第一次：内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("第一次：出画面了") { isStreaming(await rig.controller.snapshot) }
        await rig.controller.stopCasting()

        rig.link.set(.down)
        try await rig.castAndWaitForTheLink()
        try await waitUntil("第二次：内容源按记着的先起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        let early = try XCTUnwrap(rig.notes("cast.source.early").first)
        XCTAssertEqual(
            [early["n"], early["width"], early["height"], early["basis"]], ["2", "1280", "720", "remembered"])
        XCTAssertEqual(rig.sink.connects, 1, "第二次还没去连")
        await rig.controller.stopCasting()
    }

    /// 等网络的时候用户点了停止：先起的内容源停掉，不算失败。
    func testStoppingWhileWaitingForTheLinkStopsTheEarlySourceWithoutAFailure() async throws {
        let rig = Rig(link: .down)
        try await rig.castAndWaitForTheLink()
        let world = rig.world
        try await waitUntil("内容源先起来了") { world.captures.latestSource?.isStarted == true }

        await rig.controller.stopCasting()

        XCTAssertEqual(world.captures.latestSource?.isStopped, true)
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertNil(snapshot.lastFailure, "用户自己停的，不是失败")
        XCTAssertEqual(rig.notes("link.wait.timeout").count, 0)
    }
}
