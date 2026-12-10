import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 测试台的接收端要的是 1280×720。配 100 DPI：宽 1280 × 25.4 ÷ 100 = 325.12 → 325 毫米，高 720 × 25.4 ÷ 100
/// = 182.88 → 183 毫米。
private let sparse = InterfaceSizeChoice.dotsPerInch(100)
private let sparseDisplay = SourceDisplay(physicalWidthMM: 325, physicalHeightMM: 183)
/// 「自动」报 160×90 毫米（照 3 倍图折，`InterfaceSizeTests` 里有这一组）。
private let usualWidth = SourceDisplay(physicalWidthMM: 160, physicalHeightMM: 90)

/// 「屏幕 DPI」从界面走到内容源：控制器给每台接收端各存一份，每次内容源启动之前按当时要的像素折成毫米交给它。
final class CastControllerInterfaceSizeTests: XCTestCase {
    private struct Rig: Sendable {
        let world: World
        let sink = HeldSink()
        let controller: CastController

        /// - Parameter store: 控制器的存储（想先摆一份旧存档进去时给）。
        init(store: InMemoryKeyValueStore = InMemoryKeyValueStore()) {
            world = World(store: store, picturesLater: true)
            controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store))
        }

        func row() async throws -> ReceiverRow {
            await controller.startDiscovery()
            let controller = self.controller
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            return try unwrap(await controller.snapshot.receivers.rows.first)
        }

        /// 投一次，等内容源起来；返回那个内容源。
        func castUntilTheSourceIsUp(sources: Int = 1) async throws -> TestScreenSource {
            await controller.cast(to: try await row())
            let world = self.world
            try await waitUntil("第 \(sources) 个内容源起来了") {
                world.captures.count == sources && world.captures.latestSource?.isStarted == true
            }
            return try XCTUnwrap(world.captures.latestSource)
        }
    }

    /// 没选过：报的是「自动」的那一对毫米，而且在内容源启动之前就给了；记一笔。
    func testWithNothingChosenTheSourceGetsTheUsualWidthBeforeItStarts() async throws {
        let rig = Rig()
        let source = try await rig.castUntilTheSourceIsUp()
        XCTAssertEqual(source.displaysBeforeStart, [usualWidth])
        let note = try XCTUnwrap(rig.world.notes.notes(about: "cast.interface.size").first)
        XCTAssertEqual(
            [note["n"], note["pixels"], note["choice"], note["mm"]], ["1", "1280x720", "default", "160"])
        await rig.controller.stopCasting()
    }

    /// 「圆角」开关（`CastSettings.cornerMasks`）从设置走到内容源：投屏开始时是开着的，
    /// 内容源启动之前拿到的显示设定里就带着它，记的那一笔写 `cornerMasks=1`；投着的时候拨开关，这一次不变
    /// （内容源不会再收到一份新的），下一次投屏才按新的来；关着的时候那一笔里没有这一项。
    func testTheCornerMasksSwitchReachesTheSourceBeforeItStartsAndAppliesFromTheNextCast() async throws {
        let rig = Rig()
        var settings = await rig.controller.snapshot.settings
        XCTAssertFalse(settings.cornerMasks, "默认关")
        settings.cornerMasks = true
        await rig.controller.updateSettings(settings)

        let first = try await rig.castUntilTheSourceIsUp()
        XCTAssertEqual(first.displaysBeforeStart.map(\.cornerMasks), [true], "启动之前就给了")
        XCTAssertEqual(first.displaysBeforeStart.map(\.physicalWidthMM), [usualWidth.physicalWidthMM])
        var notes = rig.world.notes.notes(about: "cast.interface.size")
        XCTAssertEqual(notes.map { $0["cornerMasks"] }, ["1"])

        // 投着的时候关掉：这一次不变。
        settings.cornerMasks = false
        await rig.controller.updateSettings(settings)
        try await rig.world.emitFrame(0)
        let controller = rig.controller
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(first.displays.map(\.cornerMasks), [true], "这一次投屏里内容源没有再收到一份")
        XCTAssertEqual(rig.world.captures.count, 1, "没有重新开始")
        await rig.controller.stopCasting()

        // 下一次：关着的。
        let second = try await rig.castUntilTheSourceIsUp(sources: 2)
        XCTAssertEqual(second.displaysBeforeStart.map(\.cornerMasks), [false])
        notes = rig.world.notes.notes(about: "cast.interface.size")
        XCTAssertEqual(notes.map { $0["cornerMasks"] }, ["1", nil], "关着的时候那一笔里没有这一项")
        await rig.controller.stopCasting()
    }

    /// 给这一台配的 DPI：下一次投屏生效（按当时的像素折成毫米），快照里看得到，换一个控制器（重开 App）还在。
    func testADensityForOneReceiverReachesTheSourceAsMillimetersAndIsRemembered() async throws {
        let rig = Rig()
        let row = try await rig.row()
        await rig.controller.setInterfaceSize(sparse, for: row.peer)
        let key = ReceiverInterfaceSize.key(for: row.peer)
        var sizes = await rig.controller.snapshot.interfaceSizes
        XCTAssertEqual(sizes[key], ReceiverInterfaceSize(choice: sparse))

        let source = try await rig.castUntilTheSourceIsUp()
        XCTAssertEqual(source.displaysBeforeStart, [sparseDisplay])
        let note = try XCTUnwrap(rig.world.notes.notes(about: "cast.interface.size").first)
        XCTAssertEqual(
            [note["pixels"], note["choice"], note["dpi"], note["mm"], note["mmHigh"], note["rejectedDpi"]],
            ["1280x720", "dpi", "100", "325", "183", nil])
        await rig.controller.stopCasting()

        let reopened = CastController(
            CastEnvironment(
                runtime: rig.world.runtime, sinks: [rig.sink], sources: rig.world.sources,
                store: rig.world.store))
        sizes = await reopened.snapshot.interfaceSizes
        XCTAssertEqual(sizes[key]?.choice, sparse)
    }

    /// 每台接收端各存各的，设置里没有全局的那一条了：旧存档里留着的全局选择（`interfaceSize`）照样读得过、
    /// 别的设置不丢，那一条不作数——没配过的接收端就是「自动」；这一台配了听它自己的，改回「自动」就又是自动。
    func testOnlyTheReceiversOwnDensityCountsAndAnOldGlobalChoiceInTheArchiveIsIgnored() async throws {
        // 旧版本存下的设置：帧率上限 30，外加一条全局的「界面大小」。
        var archive = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(CastSettings(maxFrameRate: 30)))
                as? [String: Any])
        archive["interfaceSize"] = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(InterfaceSizeChoice.dotsPerInch(120)))
        let store = InMemoryKeyValueStore()
        store.set(try JSONSerialization.data(withJSONObject: archive), forKey: "castlink.settings")
        let rig = Rig(store: store)
        let loaded = await rig.controller.snapshot.settings
        XCTAssertEqual(loaded.maxFrameRate, 30, "带着那一条的旧存档读得过，别的设置还在")

        let row = try await rig.row()
        var source = try await rig.castUntilTheSourceIsUp()
        XCTAssertEqual(source.displaysBeforeStart, [usualWidth], "全局那一条不作数：没配过的就是自动")
        XCTAssertEqual(rig.world.notes.notes(about: "cast.interface.size").last?["choice"], "default")
        await rig.controller.stopCasting()

        await rig.controller.setInterfaceSize(sparse, for: row.peer)
        source = try await rig.castUntilTheSourceIsUp(sources: 2)
        XCTAssertEqual(source.displaysBeforeStart, [sparseDisplay], "这一台配的")
        await rig.controller.stopCasting()

        await rig.controller.setInterfaceSize(nil, for: row.peer)
        source = try await rig.castUntilTheSourceIsUp(sources: 3)
        XCTAssertEqual(source.displaysBeforeStart, [usualWidth], "改回自动")
        await rig.controller.stopCasting()
    }

    /// 存着的 DPI 这块屏用不了（存的时候还不知道像素；这里 5 DPI 折出来是 6502 毫米，手机不认）：这一次照
    /// 「自动」报，记录里写明存的是多少、没用上；存着的那个数不动（界面据此说「这块屏用不了，已按自动」）。
    func testAStoredDensityThisScreenCannotUseIsReportedAsAutomaticAndKept() async throws {
        let rig = Rig()
        let row = try await rig.row()
        await rig.controller.setInterfaceSize(.dotsPerInch(5), for: row.peer)
        let source = try await rig.castUntilTheSourceIsUp()
        XCTAssertEqual(source.displaysBeforeStart, [usualWidth])
        let note = try XCTUnwrap(rig.world.notes.notes(about: "cast.interface.size").first)
        XCTAssertEqual(
            [note["choice"], note["rejectedDpi"], note["dpi"], note["mm"], note["mmHigh"]],
            ["dpi", "5", nil, "160", "90"])
        await rig.controller.stopCasting()
        let sizes = await rig.controller.snapshot.interfaceSizes
        XCTAssertEqual(sizes[ReceiverInterfaceSize.key(for: row.peer)]?.choice, .dotsPerInch(5))
    }

    /// 两台接收端各配各的：给一台配的不落到另一台上。
    func testADensityGivenToOneReceiverDoesNotApplyToAnother() async throws {
        let rig = Rig()
        let other = DiscoveredPeer(
            id: "10.0.0.7:7000", name: "另一台", sinkID: HeldSink.sinkID, identity: "another-car")
        await rig.controller.setInterfaceSize(sparse, for: other)
        let source = try await rig.castUntilTheSourceIsUp()
        XCTAssertEqual(source.displaysBeforeStart, [usualWidth], "投的这一台没配过：自动")
        await rig.controller.stopCasting()
        let sizes = await rig.controller.snapshot.interfaceSizes
        XCTAssertEqual(sizes[ReceiverInterfaceSize.key(for: other)], ReceiverInterfaceSize(choice: sparse))
    }

    /// 出了画面，这一台的像素记进快照：界面拿它去问这块屏「自动」是多少、能填多少。
    func testTheReceiversPixelsAppearInTheSnapshotOnceItShowsPicture() async throws {
        let rig = Rig()
        let row = try await rig.row()
        let key = ReceiverInterfaceSize.key(for: row.peer)
        _ = try await rig.castUntilTheSourceIsUp()
        var sizes = await rig.controller.snapshot.interfaceSizes
        XCTAssertNil(sizes[key], "还没出画面：不记")

        try await rig.world.emitFrame(0)
        try await waitUntil("出画面了，像素记下了") {
            await rig.controller.snapshot.interfaceSizes[key]
                == ReceiverInterfaceSize(pixelWidth: 1280, pixelHeight: 720)
        }
        await rig.controller.setInterfaceSize(sparse, for: row.peer)
        sizes = await rig.controller.snapshot.interfaceSizes
        XCTAssertEqual(sizes[key], ReceiverInterfaceSize(choice: sparse, pixelWidth: 1280, pixelHeight: 720))
        await rig.controller.stopCasting()
    }

    /// 内容源先起的那一种（第二次投同一台）：先起的那一个启动之前同样拿到毫米。
    func testASourceThatStartsEarlyIsToldTheWidthToo() async throws {
        let rig = Rig()
        let row = try await rig.row()
        _ = try await rig.castUntilTheSourceIsUp()
        try await rig.world.emitFrame(0)
        try await waitUntil("第一次：出画面了") { isStreaming(await rig.controller.snapshot) }
        await rig.controller.stopCasting()

        await rig.controller.setInterfaceSize(sparse, for: row.peer)
        rig.sink.holdConnects()
        let early = try await rig.castUntilTheSourceIsUp(sources: 2)
        XCTAssertEqual(rig.sink.connects, 1, "接收端还没连上：这是先起的那一个")
        XCTAssertEqual(early.displaysBeforeStart, [sparseDisplay])
        rig.sink.releaseConnects()
        await rig.controller.stopCasting()
    }

    /// 没有稳定身份的接收端（车机浏览器的接收页那样的）也存得住：按协议记一份。
    func testAReceiverWithoutAStableIdentityIsKeptByProtocol() async throws {
        let rig = Rig()
        let anonymous = DiscoveredPeer(id: "10.0.0.9:8080", name: "没有编号的", sinkID: HeldSink.sinkID)
        await rig.controller.setInterfaceSize(sparse, for: anonymous)
        let sizes = await rig.controller.snapshot.interfaceSizes
        XCTAssertEqual(sizes["held|"], ReceiverInterfaceSize(choice: sparse))
        XCTAssertNil(sizes[ReceiverInterfaceSize.key(for: HeldSink.peer)], "有编号的那一台是另一份")
    }
}
