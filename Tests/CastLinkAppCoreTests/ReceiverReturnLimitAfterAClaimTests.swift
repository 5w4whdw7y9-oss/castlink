import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 等着的那一台出现时正有一次投屏在投：控制器当场占位（`claim`），去投它的那一半另起任务去办。那个任务还没
/// 轮到的那一拍里，正投着的那一次「等车机等满两分钟」到点收场——收场那一步把占位作废，排着队的那一台也要跟着
/// 清掉。原先没清：那个任务醒来看到自己作废就走了，收场时快照照它摆上的那一行「正在连接」没人拿，什么都没在
/// 连，首页却一直写着「正在连接」。
///
/// 摆法：投着 → 车机没了（清单里下线、会话断了、重连连不上）→ 用户点了保存接着重试（等它出现）→ 手机睡了两分
/// 多钟（墙上的钟走了，闹钟没响）→ 它出现了；控制器办「它出现了」这一条的当中读本机地址的那一下，把「回到前台」
/// 排到控制器那儿——排在它随后另起的那个任务前面。回到前台的那一步看到等车机早过了期限，当场收场。
final class ReceiverReturnLimitAfterAClaimTests: XCTestCase {
    /// 本机地址的替身：下一次被读的那一下当场跑一件用例给的事（只管一回）。
    private final class AddressBook: LocalAddressProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var hook: (@Sendable () -> Void)?

        func onNextRead(_ work: @escaping @Sendable () -> Void) { lock.withLock { hook = work } }

        func currentAddresses() -> [LocalAddress] {
            let work = lock.withLock { () -> (@Sendable () -> Void)? in
                defer { hook = nil }
                return hook
            }
            work?()
            return [LocalAddress(interfaceName: "en0", address: "192.168.43.230", prefixLength: 24)]
        }
    }

    private final class WallClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(seconds) }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        func raise() { lock.withLock { raised = true } }
        var isRaised: Bool { lock.withLock { raised } }
    }

    private struct Rig: Sendable {
        let world = World()
        let sink = HeldSink()
        let addresses = AddressBook()
        let wall = WallClock()
        let controller: CastController
        let key = ReceiverInterfaceSize.key(for: HeldSink.peer)

        init() {
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store,
                localAddresses: addresses)
            let wall = self.wall
            environment.wallClock = { wall.now }
            controller = CastController(environment)
        }

        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }
        var ends: [String?] { world.notes.notes(about: "cast.end").map { $0["cause"] } }

        /// 走到「它出现了、占了位，回到前台那一步插在另起的那个任务前面」。返回清单里那一行。
        func theLimitFallsBetweenTheClaimAndItsTask(autoConnects: Bool) async throws -> ReceiverRow {
            let (controller, sink, world) = (self.controller, self.sink, self.world)
            await controller.startDiscovery()
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            let row = try unwrap(await controller.snapshot.receivers.rows.first)
            await controller.cast(to: row)
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
            if !autoConnects { await controller.setCarAutoConnect(false, for: key) }

            // 车机没了：清单里下线、会话断了、再连也连不上。
            sink.failEveryConnect(TransportError.refused)
            sink.goOffline()
            sink.dropSession()
            try await waitUntil("不在出画面了") { !isStreaming(await controller.snapshot) }
            try await waitUntil("清单里没有它了") { await controller.snapshot.receivers.rows.isEmpty }
            // 用户改好热点、点了保存接着重试：等它出现。原来那一次还挂着等车机回来。
            await controller.castWhenListed(HeldSink.peer)
            let waiting = await controller.snapshot.awaitedReceiver?.state
            XCTAssertEqual(waiting, .waiting)
            // 手机睡了两分多钟：墙上的钟走了，程序的钟没走、闹钟没响。
            wall.advance(by: 125)

            // 它出现了。控制器办这一条时读本机地址的那一下：起一个任务去说「回到前台了」，并且就停在这里等它
            // 起来、排到控制器那儿——这样「回到前台」排在控制器随后另起的那个任务（去投等到的那一台）前面，不靠
            // 碰运气。
            let begun = Flag()
            addresses.onNextRead {
                Task {
                    begun.raise()
                    await controller.applicationWillEnterForeground()
                }
                for _ in 0..<20_000 where !begun.isRaised { usleep(100) }
                usleep(3_000)
            }
            sink.failEveryConnect(nil)
            sink.comeOnline()
            try await waitUntil("正投着的那一次收了场") { !world.notes.notes(about: "cast.end").isEmpty }
            XCTAssertEqual(
                ends, ["receiverDidNotReturn"],
                "要摆的是「等车机到点」插在占位和另起的那个任务之间；收成别的就是没摆出来")
            return row
        }
    }

    /// 这台车关了自动连接：收场之后那一行不是「正在连接」，留的是「等车机到点、已自动结束」；等到的那一次不投。
    /// 之后点这一台照常起得来。
    func testTheClaimedCastIsNotLeftOnTheHomeAsConnecting() async throws {
        let rig = Rig()
        let row = try await rig.theLimitFallsBetweenTheClaimAndItsTask(autoConnects: false)
        let (controller, sink) = (rig.controller, rig.sink)

        let ended = await controller.snapshot
        XCTAssertNil(ended.session, "收场之后首页上不该摆着一行「正在连接」")
        try await waitUntil("上一次的收尾做完了") { sink.teardowns == 1 }
        for _ in 0..<20 { _ = await controller.intentsSoFar }
        let settled = await controller.snapshot
        XCTAssertNil(settled.session, "收尾做完之后也没有")
        XCTAssertEqual(settled.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertNil(settled.awaitedReceiver)
        XCTAssertEqual(rig.starts, ["user"], "等到的那一次没投，也没有自己连（这台车关了自动连接）")

        await controller.cast(to: row)
        try await waitUntil("再点这一台，起得来") { rig.starts == ["user", "user"] }
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 这台车开着自动连接：收场之后紧跟着自己连上（下车再上车那条主路照旧）。
    func testWithAutoConnectOnTheCarIsConnectedRightAfterTheCastEnds() async throws {
        let rig = Rig()
        _ = try await rig.theLimitFallsBetweenTheClaimAndItsTask(autoConnects: true)
        let controller = rig.controller

        try await waitUntil("收场之后自己连上了") { rig.starts == ["user", "auto"] }
        try await waitUntil("连上的就是这一台") {
            await controller.snapshot.session?.peer.identity == HeldSink.peer.identity
        }
        let session = await controller.snapshot.session
        XCTAssertNotEqual(session?.phase, nil)
        XCTAssertEqual(rig.ends, ["receiverDidNotReturn"])
        await controller.stopCasting()
        await controller.stopDiscovery()
    }
}
