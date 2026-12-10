import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 宿把关键帧整理成车机肯当「第一帧」的样子再发（`EasyConnMirrorVideo.prepare`），端到端。
///
/// 车机每次重建解码器（切到别的界面再回来、会话断了重连），都把之后收到的第一帧当「第一帧」校验：
/// 必须是序列参数集打头。有的源只在开头单独交一次参数集，之后的关键帧不带——真接收端实测，那样的
/// 关键帧在重建之后一帧都不认，一直黑屏。虚拟车机照真车开着首帧校验。
final class EasyConnKeyframeCompletionTests: XCTestCase {
    private static let sps = SyntheticH264.sps(displayWidth: 1904, displayHeight: 672)
    private static let pps = SyntheticH264.pps
    private static let idr = Data([0x65, 0x88, 0x84, 0x21])
    private static let slice = Data([0x41, 0x9A, 0x01])

    private static func unit(_ units: [Data]) -> Data {
        units.reduce(into: Data()) { $0 += Data([0, 0, 0, 1]) + $1 }
    }

    /// 源在开头单独交的那一帧：只有参数集。
    private static let parameterSetsAlone = unit([sps, pps])
    private static let bareKeyframe = unit([idr])
    private static let fullKeyframe = unit([sps, pps, idr])
    private static let delta = unit([slice])

    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let car = VirtualEasyConnCar(
            width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
            disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime)
        // 不留再次邀请前的冷却（这里的重连是用例自己掐着点做的）；不回保活的空帧。
        let sink = EasyConnReverseSink(pullHoldNanos: 0, inviteCooldown: nil)
        let env: RuntimeEnv
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric))
        }

        func connect() async throws -> any SinkSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            return try await withTimeout("连上虚拟车机", seconds: 10) { try await sink.connect(to: peer, env: env) }
        }

        /// 车机到现在为止显示过的每一帧的字节。
        func shown() async -> [Data] {
            await car.recorder.frames.compactMap {
                if case .video(let frame) = $0 { return frame.annexB }
                return nil
            }
        }

        func waitForShown(_ count: Int, _ what: String) async throws {
            let car = self.car
            try await waitUntil(what, timeoutSeconds: 10) { await car.recorder.videoCount() == count }
        }

        func unusable() -> [String] {
            notes.notes(about: "easyconn.video.keyframe.unusable").map {
                $0.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
    }

    private func video(_ annexB: Data, keyframe: Bool) -> MediaFrame {
        .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: keyframe))
    }

    // MARK: - 关键帧自己不带参数集的源

    /// 源开头单独交一次参数集，之后的关键帧不带：宿把记下的参数集补在每个关键帧前面，车机收到的
    /// 关键帧都是参数集打头的。那一帧单独的参数集记下就够了，本身不发（它不是能起解的一帧，见下面
    /// 「单独来的参数集不是关键帧」那几条）。
    func testKeyframesWithoutParameterSetsGoOutWithTheOnesSeenEarlier() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        try await session.send(video(Self.parameterSetsAlone, keyframe: true))
        try await session.send(video(Self.bareKeyframe, keyframe: true))
        try await session.send(video(Self.delta, keyframe: false))
        try await session.send(video(Self.bareKeyframe, keyframe: true))

        try await rig.waitForShown(3, "车机显示出三帧")
        let shown = await rig.shown()
        XCTAssertEqual(shown, [Self.fullKeyframe, Self.delta, Self.fullKeyframe])
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        XCTAssertEqual(rig.unusable(), [])
        await session.teardown()
    }

    /// 会话断了重连，车机的解码器是新的：宿先补发的上一个关键帧、之后源交来的不带参数集的关键帧，
    /// 车机都认——参数集是跨会话记着的，源不会因为重连再交一次。
    /// 不补的话（真接收端实测）：重连之后每一帧都被首帧校验拒掉，一直黑屏。
    func testAfterAReconnectTheCarsNewDecoderGetsKeyframesItAccepts() async throws {
        let rig = Rig()
        let first = try await rig.connect()
        try await first.send(video(Self.parameterSetsAlone, keyframe: true))
        try await first.send(video(Self.bareKeyframe, keyframe: true))
        try await rig.waitForShown(1, "第一条会话：车机显示出关键帧")
        await first.teardown()
        let car = rig.car
        try await waitUntil("车机认定上一次会话结束了", timeoutSeconds: 10) { await car.mirror.c2pEnded }
        rig.clock.advance(by: VirtualEasyConnCar.measuredDisconnectSettleTime)

        let second = try await rig.connect()
        // 重连后宿补发上一个关键帧：它是补过参数集的那一个。
        try await rig.waitForShown(2, "第二条会话：补发的关键帧上屏")
        try await second.send(video(Self.bareKeyframe, keyframe: true))
        try await second.send(video(Self.delta, keyframe: false))
        try await rig.waitForShown(4, "第二条会话：新的关键帧和增量帧上屏")

        let shown = await rig.shown()
        XCTAssertEqual(
            Array(shown.suffix(3)), [Self.fullKeyframe, Self.fullKeyframe, Self.delta],
            "补发的、新来的关键帧都带着参数集")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "新的解码器没有拒掉任何一帧")
        await second.teardown()
    }

    /// 车机在别的界面的时候源交来参数集（画面这时不发）：照样记下，车机回来之后的关键帧用得上。
    func testParameterSetsThatArriveWhileTheCarIsOnAnotherScreenAreRemembered() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (car, notes) = (rig.car, rig.notes)
        // 两条旧口的断开手机都处理完了才往下（`RecordingNotes.easyConnMirrorEndsNoted`；同一件事的说明见
        // `EasyConnBackgroundTests` 的 `carClosesTheMirror`）。手机那头两条各读各的：旧视频口的断开还没读到
        // 车机就连回来的话，新的控制口先和那条还没断的旧视频口凑成一对，画面当场算回来了
        // （`easyconn.foreground` 就在那一刻记）；下面那个关键帧于是发进了旧视频口，跟着它一起没了。宿随后
        // 会向源再要一个——真的源会给，这里只发这一个，车机就一帧都等不到（整包挤着跑 160 遍撞到 1 遍；
        // 记下的先后是「…foreground > mirror.closed > mirror.reopened」）。
        let endsBefore = notes.easyConnMirrorEndsNoted
        let closed = await car.goToBackground(announceAfter: TimeSpan(nanos: 0))
        try await waitUntil("手机知道车机到别的界面去了，两条口的断开也都处理完了", timeoutSeconds: 10) {
            notes.notes(about: "easyconn.background").count == 1
                && notes.easyConnMirrorEndsNoted >= endsBefore + closed
        }
        try await session.send(video(Self.parameterSetsAlone, keyframe: true))
        let whileAway = await car.recorder.videoCount()
        XCTAssertEqual(whileAway, 0, "车机不在投屏页面：画面不发")

        await car.returnToForeground()
        try await waitUntil("车机回来，画面的口接上了", timeoutSeconds: 10) {
            notes.notes(about: "easyconn.foreground").count == 1
        }
        try await session.send(video(Self.bareKeyframe, keyframe: true))
        try await rig.waitForShown(1, "回来之后的关键帧上屏")
        let shown = await rig.shown()
        XCTAssertEqual(shown, [Self.fullKeyframe])
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        await session.teardown()
    }

    // MARK: - 单独来的参数集不是关键帧

    /// 能分辨先后的增量帧。
    private static func delta(_ mark: UInt8) -> Data { unit([Data([0x41, 0x9A, mark])]) }

    /// 只有参数集、没有画面的单元不止开头有，流中途也来（个数是记录里读到的：74 条流里 72 条为
    /// `2 × 关键帧数 − 1`，开流一份、之后每多一个关键帧多两份；先后怎么排没有记录能证），源都标成了关键帧。
    /// 下面构造一段中途夹着单独参数集的码流：车机收到的只有画面——每个关键帧前面带着参数集，
    /// 增量帧一帧不少、先后不乱；单独的参数集一个都不发。
    func testAStreamLikeTheRealPhonesWithParameterSetsAloneMidStreamReachesTheCarAsPicturesOnly() async throws
    {
        let rig = Rig()
        let session = try await rig.connect()
        let stream: [(Data, Bool)] = [
            (Self.parameterSetsAlone, true), (Self.bareKeyframe, true), (Self.delta(1), false),
            (Self.delta(2), false), (Self.parameterSetsAlone, true), (Self.delta(3), false),
            (Self.delta(4), false), (Self.parameterSetsAlone, true), (Self.bareKeyframe, true),
            (Self.delta(5), false), (Self.parameterSetsAlone, true), (Self.delta(6), false),
        ]
        for (unit, key) in stream { try await session.send(video(unit, keyframe: key)) }

        try await rig.waitForShown(8, "车机显示出八帧画面")
        let shown = await rig.shown()
        XCTAssertEqual(
            shown,
            [
                Self.fullKeyframe, Self.delta(1), Self.delta(2), Self.delta(3), Self.delta(4),
                Self.fullKeyframe,
                Self.delta(5), Self.delta(6),
            ])
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        await session.teardown()
    }

    /// 最后一个关键帧之后又单独来过参数集，然后会话断了重连：补发给车机新解码器的第一帧必须是那个真的
    /// 关键帧。把单独的参数集当关键帧记下的话，补发的就是三十几个字节的参数集——首帧尺寸虽能对上，
    /// 可是里面没有画面，屏上什么都没有，接着来的增量帧也解不了。
    func testParameterSetsAloneAfterTheLastKeyframeDoNotReplaceItAsTheFrameResentOnReconnect() async throws {
        let rig = Rig()
        let first = try await rig.connect()
        try await first.send(video(Self.parameterSetsAlone, keyframe: true))
        try await first.send(video(Self.bareKeyframe, keyframe: true))
        try await first.send(video(Self.delta(1), keyframe: false))
        try await first.send(video(Self.parameterSetsAlone, keyframe: true))
        try await first.send(video(Self.delta(2), keyframe: false))
        try await rig.waitForShown(3, "第一条会话：车机显示出三帧画面")
        await first.teardown()
        let car = rig.car
        try await waitUntil("车机认定上一次会话结束了", timeoutSeconds: 10) { await car.mirror.c2pEnded }
        rig.clock.advance(by: VirtualEasyConnCar.measuredDisconnectSettleTime)

        let second = try await rig.connect()
        try await rig.waitForShown(4, "第二条会话：补发的那一帧上屏")
        let shown = await rig.shown()
        XCTAssertEqual(shown.last, Self.fullKeyframe, "补发的是带画面的关键帧")
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        await second.teardown()
    }

    /// 重连之后在等新的关键帧（补发的那一帧后面，引用着旧画面的增量帧都不发）：这时单独来的参数集——哪怕
    /// 标着关键帧——不算等到了。它后面的增量帧照样不发，直到真的关键帧来。
    func testWhileWaitingForAKeyframeParameterSetsAloneDoNotLetTheDeltasBehindThemThrough() async throws {
        let rig = Rig()
        let first = try await rig.connect()
        try await first.send(video(Self.parameterSetsAlone, keyframe: true))
        try await first.send(video(Self.bareKeyframe, keyframe: true))
        try await rig.waitForShown(1, "第一条会话：车机显示出关键帧")
        await first.teardown()
        let car = rig.car
        try await waitUntil("车机认定上一次会话结束了", timeoutSeconds: 10) { await car.mirror.c2pEnded }
        rig.clock.advance(by: VirtualEasyConnCar.measuredDisconnectSettleTime)

        let second = try await rig.connect()
        try await rig.waitForShown(2, "第二条会话：补发的关键帧上屏")
        // 新关键帧来之前：增量帧、单独的参数集、又是增量帧。
        try await second.send(video(Self.delta(7), keyframe: false))
        try await second.send(video(Self.parameterSetsAlone, keyframe: true))
        try await second.send(video(Self.delta(8), keyframe: false))
        try await second.send(video(Self.delta(9), keyframe: false))
        // 真的关键帧，和它后面的增量帧。
        try await second.send(video(Self.bareKeyframe, keyframe: true))
        try await second.send(video(Self.delta(10), keyframe: false))
        try await rig.waitForShown(4, "第二条会话：新的关键帧和它后面的增量帧上屏")
        try await Task.sleep(nanoseconds: 20_000_000)

        let shown = await rig.shown()
        XCTAssertEqual(
            Array(shown.dropFirst()), [Self.fullKeyframe, Self.fullKeyframe, Self.delta(10)],
            "关键帧之前的三帧增量、单独的参数集都没有到车机")
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        await second.teardown()
    }

    // MARK: - 参数集不在最前面

    /// 关键帧里参数集排在画面后面：挪到最前面再发，车机认。
    func testParameterSetsBehindThePictureAreMovedToTheFront() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        try await session.send(video(Self.unit([Self.idr, Self.sps, Self.pps]), keyframe: true))
        try await rig.waitForShown(1, "车机显示出这一帧")
        let shown = await rig.shown()
        XCTAssertEqual(shown, [Self.fullKeyframe])
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        await session.teardown()
    }

    // MARK: - 整理不成的

    /// 源从头到尾没交过参数集：关键帧补不了，照原样发（和以前一样，车机不认），记一笔——同一种原因
    /// 只记一次。之后来了带参数集的关键帧，画面就有了；再来不带的，宿补得上，不再记。
    func testAKeyframeThatCannotBeCompletedGoesOutAsBeforeAndIsNotedOnce() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let car = rig.car
        try await session.send(video(Self.bareKeyframe, keyframe: true))
        try await session.send(video(Self.bareKeyframe, keyframe: true))
        try await waitUntil("车机把这两帧都拒了", timeoutSeconds: 10) { await car.mirror.rejectedFrames == 2 }
        XCTAssertEqual(rig.unusable(), ["reason=noParameterSets"], "同一种原因只记一次")

        try await session.send(video(Self.fullKeyframe, keyframe: true))
        try await session.send(video(Self.bareKeyframe, keyframe: true))
        try await rig.waitForShown(2, "带参数集的关键帧和它之后的关键帧上屏")
        let shown = await rig.shown()
        XCTAssertEqual(shown, [Self.fullKeyframe, Self.fullKeyframe])
        XCTAssertEqual(rig.unusable(), ["reason=noParameterSets"], "补得上了，不再记")
        await session.teardown()
    }

    /// 档次车机不认（它只认 66 / 77 / 100 / 110 / 122 / 144）：照发，记一笔是哪个档次，只记一次；
    /// 换成认得的档次之后再出现同样的问题，重新记。
    func testAProfileTheCarCannotReadIsNotedOnce() async throws {
        var extended = Self.sps
        extended[extended.startIndex + 1] = 88
        let odd = Self.unit([extended, Self.pps, Self.idr])
        let rig = Rig()
        let session = try await rig.connect()
        try await session.send(video(odd, keyframe: true))
        try await session.send(video(odd, keyframe: true))
        try await session.send(video(Self.fullKeyframe, keyframe: true))
        try await session.send(video(odd, keyframe: true))
        let car = rig.car
        try await waitUntil("四帧车机都收到了", timeoutSeconds: 10) {
            let (shown, rejected) = await (car.recorder.videoCount(), car.mirror.rejectedFrames)
            return shown + rejected == 4
        }
        XCTAssertEqual(rig.unusable(), ["reason=profile profile=88", "reason=profile profile=88"])
        await session.teardown()
    }
}
