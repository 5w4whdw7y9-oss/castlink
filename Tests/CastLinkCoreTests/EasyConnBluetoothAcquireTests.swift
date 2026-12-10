import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 这一遍的声音留给手机自己走时（设置里「投屏时传输声音」关着开的投），亿连宿在
/// 开投连成与整条会话断线重建时发 `0x20210`（`{"sendPlayEvent":false}`）请车机切到蓝牙音频通道；车机回前台与局部
/// 画面重建不发。哪一遍留给手机由 `CastController` 在开投那一刻定：它拿
/// `leavingAudioToThePhone()` 造一份去连（`AudioLeftToPhoneAware`），同一遍里重连几次都一样；控制器那一头的用例在
/// `CastControllerAudioTests`、`AudioCapabilitySwitchesFullChainTests`。
final class EasyConnBluetoothAcquireTests: XCTestCase {
    private final class PresenceRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [SinkPresence] = []
        func record(_ value: SinkPresence) { lock.withLock { items.append(value) } }
        var seen: [SinkPresence] { lock.withLock { items } }
    }

    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        let sink: EasyConnReverseSink
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init(acquiresBluetoothAudio: Bool) {
            sink = EasyConnReverseSink(
                prefetch: 0, pullHoldNanos: 0, audioCushion: nil,
                liveness: EasyConnLiveness(p2cHeartbeatInterval: nil),
                inviteCooldown: nil,
                acquiresBluetoothAudio: acquiresBluetoothAudio)
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: false,
                reconnectable: true, disconnectSettleTime: nil,
                heartbeatInterval: nil)
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            car.start(
                env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric.host("car")))
        }

        /// - Parameter sink: 拿哪一个去连；不给就是这一套里的那一个。
        func connect(_ sink: (any ProjectionSink)? = nil) async throws -> any SinkSession {
            let (sink, peer, env) = (sink ?? self.sink, self.peer, self.env)
            return try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
        }
    }

    func testDefaultDoesNotSendAcquireBluetoothAudio() async throws {
        let rig = Rig(acquiresBluetoothAudio: false)
        let session = try await rig.connect()

        let presence = PresenceRecorder()
        let watch = Task {
            for await state in session.presenceChanges { presence.record(state) }
        }
        defer { watch.cancel() }

        await rig.car.goToBackground(announceAfter: TimeSpan(nanos: 0))
        try await waitUntil("车机到后台", timeoutSeconds: 10) { presence.seen.contains(.away) }
        await rig.car.returnToForeground()
        try await waitUntil("车机回前台", timeoutSeconds: 10) {
            presence.seen.last == .presenting && presence.seen.contains(.away)
        }

        let received = await rig.car.mirror.bluetoothAudioAcquires
        XCTAssertEqual(received, [], "声音经投屏走的那一遍绝不发 0x20210")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.bluetooth.acquire").count, 0)
        await session.teardown()
    }

    func testAcquiresBluetoothAudioOnStartOnlyNotOnForegroundReturn() async throws {
        let rig = Rig(acquiresBluetoothAudio: true)
        let session = try await rig.connect()

        try await waitUntil("开投连成后车机收到 0x20210 并回执", timeoutSeconds: 10) {
            let acquires = await rig.car.mirror.bluetoothAudioAcquires
            let acked = rig.notes.notes(about: "easyconn.bluetooth.acquire").filter { $0["state"] == "acked" }
            return acquires.count == 1 && acked.count == 1
        }
        let afterStart = await rig.car.mirror.bluetoothAudioAcquires
        XCTAssertEqual(afterStart, [false], "载荷须带 sendPlayEvent=false")
        let unsupportedAfterStart = await rig.car.mirror.unsupportedP2C
        XCTAssertEqual(unsupportedAfterStart, [])

        let presence = PresenceRecorder()
        let watch = Task {
            for await state in session.presenceChanges { presence.record(state) }
        }
        defer { watch.cancel() }

        // 1. 车机退到后台再回到前台（经关口重连）：无车机侧触发，不得补发 0x20210。
        await rig.car.goToBackground(announceAfter: TimeSpan(nanos: 0))
        try await waitUntil("车机到后台", timeoutSeconds: 10) { presence.seen.contains(.away) }
        await rig.car.returnToForeground()
        try await waitUntil("记录到车机回前台", timeoutSeconds: 10) {
            !rig.notes.notes(about: "easyconn.foreground").isEmpty
        }
        let afterForeground = await rig.car.mirror.bluetoothAudioAcquires
        XCTAssertEqual(afterForeground, [false], "车机回到前台不得再发 0x20210，避免抢走车机收音机")

        // 2. 车机未退后台、仅重建画面口（reopenMirror）：同样不重复发 0x20210。
        await rig.car.reopenMirror()
        try await waitUntil("记录到画面口重开", timeoutSeconds: 10) {
            !rig.notes.notes(about: "easyconn.mirror.reopened").isEmpty
        }
        let afterReopen = await rig.car.mirror.bluetoothAudioAcquires
        XCTAssertEqual(afterReopen, [false], "未退后台的画面重连不应额外发 0x20210")

        let sentNotes = rig.notes.notes(about: "easyconn.bluetooth.acquire").filter { $0["state"] == "sent" }
        XCTAssertEqual(sentNotes.map { $0["why"] }, ["start"])
        await session.teardown()
    }

    /// 控制器换宿的那一下（`AudioLeftToPhoneAware`）：`leavingAudioToThePhone()` 给的那一份连成之后发 `0x20210`；
    /// 原来的那一个不受影响——之后拿它去连（下一次投屏声音又经投屏走了）照旧不发。两份共用跨会话的状态：换出来的
    /// 那一份的会话收了尾，原来的那一个照常连得上同一台车机。
    func testTheSinkMadeForACastThatLeavesAudioToThePhoneAcquiresAndTheOriginalStillDoesNot() async throws {
        let rig = Rig(acquiresBluetoothAudio: false)
        let aware: any AudioLeftToPhoneAware = rig.sink
        let leaving = aware.leavingAudioToThePhone()
        XCTAssertEqual(leaving.id, rig.sink.id)
        XCTAssertEqual(leaving.capabilities.wantsAudio, rig.sink.capabilities.wantsAudio)

        let first = try await rig.connect(leaving)
        try await waitUntil("换出来的那一份连成之后发 0x20210", timeoutSeconds: 10) {
            let acquires = await rig.car.mirror.bluetoothAudioAcquires
            let acked = rig.notes.notes(about: "easyconn.bluetooth.acquire").filter { $0["state"] == "acked" }
            return acquires == [false] && acked.count == 1
        }
        await first.teardown()
        try await waitUntil("车机认定上一次会话结束了", timeoutSeconds: 10) {
            await rig.car.mirror.c2pEnded
        }

        let second = try await rig.connect()
        // 拿一次「到后台再回前台」当界线：这期间原来的那一个要是会发，早该到了。
        let presence = PresenceRecorder()
        let watch = Task {
            for await state in second.presenceChanges { presence.record(state) }
        }
        defer { watch.cancel() }
        await rig.car.goToBackground(announceAfter: TimeSpan(nanos: 0))
        try await waitUntil("车机到后台", timeoutSeconds: 10) { presence.seen.contains(.away) }
        await rig.car.returnToForeground()
        try await waitUntil("车机回前台", timeoutSeconds: 10) {
            presence.seen.last == .presenting && presence.seen.contains(.away)
        }
        let after = await rig.car.mirror.bluetoothAudioAcquires
        XCTAssertEqual(after, [false], "原来的那一个照旧不发：只有换出来的那一份发过的那 1 次")
        await second.teardown()
    }
}
