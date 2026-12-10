import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 实验性调试开关 `ignoresActivation`：没有授权文件的车机发的那句校验
/// （`0x103B0`），关着照旧回「不支持」、车机拆会话（和以前一字不差）；开着回一句空的「收到」（`0x103B1`），
/// 车机不拆、投屏照常走。真亿连宿对没有激活的虚拟车机，走虚拟时钟。
///
/// 真车上没验过——这里只在测试台（假车机）
/// 上核「关着 = 以前」「开着 = 回空、车机不拆」。
final class EasyConnActivationSwitchTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let sink: EasyConnReverseSink
        let peer = DiscoveredPeer(id: "car:10930", name: "没有激活的亿连车机", sinkID: SinkID("easyconn.reverse"))

        /// - Parameters:
        ///   - ignoresActivation、quietAfterSilence: 原样交给宿——是表达式，不是值：宿留到每次开投才算
        ///     （`EasyConnReverseSink.init` 的说明）。
        init(
            ignoresActivation: @autoclosure @escaping @Sendable () -> Bool,
            quietAfterSilence: @autoclosure @escaping @Sendable () -> TimeSpan? = nil,
            license: VirtualEasyConnCar.License = .notActivated
        ) {
            sink = EasyConnReverseSink(
                handshakeTimeoutNanos: 12_000_000_000,
                // 起播前垫的那段静音关掉；业务口第二条不发心跳：这里只看授权那一句。
                audioCushion: nil, quietAfterSilence: quietAfterSilence(),
                liveness: EasyConnLiveness(p2cHeartbeatInterval: nil),
                inviteCooldown: nil, ignoresActivation: ignoresActivation())
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                license: license)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric.host("car"))
            car.start(env: env)
        }

        var phoneEnv: RuntimeEnv {
            RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        }

        func fields(_ topic: String) -> [String] {
            notes.notes(about: topic).map {
                $0.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
    }

    /// App 里拨的那个开关：读得到当前的值，记着被读了几次。
    private final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        private var readCount = 0

        func turnOn() { lock.withLock { on = true } }
        var reads: Int { lock.withLock { readCount } }
        /// 读一次当前的值。
        var isOn: Bool {
            lock.withLock {
                readCount += 1
                return on
            }
        }
        /// 读一次，按当前的值给出「连着多久全是零就不发」。
        var quietAfter: TimeSpan? { isOn ? .seconds(2) : nil }
    }

    /// 关着（默认）：车机那句 `0x103B0` 照旧回「不支持」，车机 100 毫秒后把业务口两条关掉、不来连画面的口，
    /// 连接报失败——和以前一字不差。记了那一笔校验、随后归因 `easyconn.car.notActivated`；没有「回了空」那一笔。
    func testOffTheCarIsRefusedAndTearsDownJustLikeBefore() async throws {
        let rig = Rig(ignoresActivation: false)
        let (sink, peer, env, car, clock) = (rig.sink, rig.peer, rig.phoneEnv, rig.car, rig.clock)
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        // 车机发来校验、手机回了「不支持」、车机排上了拆会话的定时器。
        try await waitUntil("车机决定拆会话", timeoutSeconds: 10) {
            await car.mirror.notActivatedTeardowns == 1
        }
        XCTAssertEqual(rig.fields("easyconn.license.check"), ["command=0x103b0 kind=carUuid"])
        XCTAssertEqual(rig.fields("easyconn.license.ignored"), [], "关着不回空")
        clock.advance(by: VirtualEasyConnCar.measuredNotActivatedTeardown)
        do {
            _ = try await withTimeout("连接因车机未激活而失败", seconds: 10) { try await connecting.value }
            XCTFail("关着：没有激活的车机拆了会话，连接应当失败")
        } catch {}
        try await waitUntil("归因为未激活", timeoutSeconds: 10) {
            rig.notes.notes(about: "easyconn.car.notActivated").count == 1
        }
        let shown = await car.recorder.videoCount()
        XCTAssertEqual(shown, 0, "画面一帧都没出")
    }

    /// 开着：车机那句 `0x103B0` 回一句空的「收到」（`0x103B1`），车机不拆、接着连画面的口、照常投屏。记了那一笔
    /// 校验、也记了「回了空（第 1 次）」；没有 `easyconn.car.notActivated`。
    func testOnTheCarIsAnsweredEmptyAndCarriesOnCasting() async throws {
        let rig = Rig(ignoresActivation: true)
        let (sink, peer, env, car) = (rig.sink, rig.peer, rig.phoneEnv, rig.car)
        let session = try await withTimeout("连上没有激活的车机（回空之后照常）", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        let keyframe = VideoFrame(
            codec: .h264, annexB: SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672),
            ptsNanos: 0, keyframe: true)
        try await session.send(.video(keyframe))
        try await waitUntil("车机收到了画面", timeoutSeconds: 10) { await car.recorder.videoCount() >= 1 }

        XCTAssertEqual(rig.fields("easyconn.license.check"), ["command=0x103b0 kind=carUuid"])
        XCTAssertEqual(
            rig.fields("easyconn.license.ignored"), ["command=0x103b0 answer=empty nth=1"],
            "对那一句回了空的「收到」，这条会话第 1 次")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.car.notActivated").count, 0, "车机没拆：不是未激活收场")
        let teardowns = await car.mirror.notActivatedTeardowns
        XCTAssertEqual(teardowns, 0)
        await session.teardown()
    }

    /// 开着也只动 `0x103B0`：已激活的车机发的是 `0x103E0`（查序列号），照旧回「不支持」、车机静默跳过照常投屏。
    /// 不回空、不记 `easyconn.license.ignored`——这个开关只对没有授权文件的车那一句。
    func testOnStillAnswersAnActivatedCarsSerialCheckAsUnsupported() async throws {
        let rig = Rig(ignoresActivation: true, license: .activated)
        let (sink, peer, env, car) = (rig.sink, rig.peer, rig.phoneEnv, rig.car)
        let session = try await withTimeout("连上已激活的车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        let keyframe = VideoFrame(
            codec: .h264, annexB: SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672),
            ptsNanos: 0, keyframe: true)
        try await session.send(.video(keyframe))
        try await waitUntil("车机收到了画面", timeoutSeconds: 10) { await car.recorder.videoCount() >= 1 }
        // 已激活的车机那句 `0x103E0` 是另起一个任务在业务口上发的，车机开画面不等它的结局——出画面不代表
        // 它已经到、我们已经记下。等那一笔记下再核（手机晚收到业务口上的东西时，当场读会读空）。
        try await waitUntil("查序列号那一笔记下了", timeoutSeconds: 10) {
            !rig.notes.notes(about: "easyconn.license.check").isEmpty
        }

        XCTAssertEqual(rig.fields("easyconn.license.check"), ["command=0x103e0 kind=serial"])
        XCTAssertEqual(rig.fields("easyconn.license.ignored"), [], "开关只对 0x103B0，不动 0x103E0")
        await session.teardown()
    }

    // MARK: - 开关拨了之后什么时候生效

    /// 这个宿是常驻的：App 一启动就造好，一直用到退出。开关的值是每次开投现读的——拨了之后，同一个宿的
    /// 下一次投屏就照新的值来，不用重新造宿，也就是不用重开 App。先关着投一遍（车机拆会话，和以前一样），
    /// 拨开，再投一遍（回空、照常投屏）。
    func testFlippingTheSwitchTakesEffectOnTheNextCastOfTheSameSink() async throws {
        let toggle = Switch()
        let rig = Rig(ignoresActivation: toggle.isOn)
        let (sink, peer, env, car, clock) = (rig.sink, rig.peer, rig.phoneEnv, rig.car, rig.clock)

        let refused = Task { try await sink.connect(to: peer, env: env) }
        try await waitUntil("关着：车机决定拆会话", timeoutSeconds: 10) {
            await car.mirror.notActivatedTeardowns == 1
        }
        clock.advance(by: VirtualEasyConnCar.measuredNotActivatedTeardown)
        do {
            _ = try await withTimeout("关着：连接因车机未激活而失败", seconds: 10) { try await refused.value }
            XCTFail("关着：没有激活的车机拆了会话，连接应当失败")
        } catch {}
        XCTAssertEqual(rig.fields("easyconn.license.ignored"), [], "关着不回空")
        try await waitUntil("车机认定上一次会话结束了", timeoutSeconds: 10) { await car.mirror.c2pEnded }
        clock.advance(by: VirtualEasyConnCar.measuredDisconnectSettleTime)

        toggle.turnOn()
        let session = try await withTimeout("拨开之后，同一个宿再投：照常连上", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        let keyframe = VideoFrame(
            codec: .h264, annexB: SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672),
            ptsNanos: 0, keyframe: true)
        try await session.send(.video(keyframe))
        try await waitUntil("车机收到了画面", timeoutSeconds: 10) { await car.recorder.videoCount() >= 1 }
        XCTAssertEqual(rig.fields("easyconn.license.ignored"), ["command=0x103b0 answer=empty nth=1"])
        let teardowns = await car.mirror.notActivatedTeardowns
        XCTAssertEqual(teardowns, 1, "第二遍车机没有再拆")
        await session.teardown()
    }

    /// 两个开关都是「造宿的时候不读、每开投一次各读一次」：造好之后一次没读过；连一遍各读一次；再连一遍
    /// 又各读一次。（造的时候就读掉的话，App 里拨了开关要重开 App 才生效。）
    func testBothSwitchesAreReadOncePerCastAndNotWhenTheSinkIsBuilt() async throws {
        let (activation, quiet) = (Switch(), Switch())
        let rig = Rig(
            ignoresActivation: activation.isOn, quietAfterSilence: quiet.quietAfter, license: .activated)
        XCTAssertEqual([activation.reads, quiet.reads], [0, 0], "造宿的时候不读")
        let (sink, peer, env, car, clock) = (rig.sink, rig.peer, rig.phoneEnv, rig.car, rig.clock)

        let first = try await withTimeout("连第一遍", seconds: 10) { try await sink.connect(to: peer, env: env) }
        XCTAssertEqual([activation.reads, quiet.reads], [1, 1], "开投一次，各读一次")
        await first.teardown()
        try await waitUntil("车机认定上一次会话结束了", timeoutSeconds: 10) { await car.mirror.c2pEnded }
        clock.advance(by: VirtualEasyConnCar.measuredDisconnectSettleTime)

        let second = try await withTimeout("连第二遍", seconds: 10) { try await sink.connect(to: peer, env: env) }
        XCTAssertEqual([activation.reads, quiet.reads], [2, 2], "再开投一次，又各读一次")
        await second.teardown()
    }
}
