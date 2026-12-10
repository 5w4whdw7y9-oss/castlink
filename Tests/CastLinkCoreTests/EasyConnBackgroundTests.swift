import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 司机在车机上切到别的界面（收音机、原厂导航、设置）再切回来。
///
/// 真接收端实测：车机的投屏应用退到后台时先关视频口、再关控制口，业务口两条
/// 留着（心跳和声音照常），约半秒后才在业务口上报「已到后台」；回到前台先报「回到前台」，随后自己把
/// 控制口、视频口连回来，视频配置重走一遍。以前手机把关口当成掉线：拆会话、重发邀请——而邀请会把
/// 车机的投屏应用拉回前台，司机 1.7 秒后被踢回投屏页面；坚持切走 9 次，重连额度用完，投屏直接失败。
///
/// 这里直接对会话（不经编排器）。虚拟车机按实测的次序关口、发通知、连回来；手机这头发来邀请的话，
/// 车机应用被拉回前台，记在 `mirror.foregroundHijacks`。时间走虚拟时钟，车机每 3 秒一个心跳。
final class EasyConnBackgroundTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        let notes = RecordingNotes()
        // 再次邀请前的冷却不是这里要看的：关掉。判活照产品的默认值（6 秒）开着。
        let sink: EasyConnReverseSink
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        /// 手机在业务口第二条上发不发心跳（发的话从握完手、也就是第 0 秒起每 2 秒一个）。
        let phoneBeats: Bool
        /// 连上之后的那条会话：`pass` 要看它的视频口此刻轮到谁动。
        private let live = Live()

        private final class Live: @unchecked Sendable {
            private let lock = NSLock()
            private var session: EasyConnReverseSession?
            func set(_ session: EasyConnReverseSession) { lock.withLock { self.session = session } }
            var isWaitingForTheCarsPull: Bool { lock.withLock { session }?.isWaitingForTheCarsPull ?? false }
        }

        /// - Parameters:
        ///   - heartbeats: 车机发不发 C2P 心跳、手机发不发 P2C 心跳（车机会答它）。都关掉之后，
        ///     车机在后台期间就一点动静都没有。
        ///   - pullCount: 车机一共取几帧画面，取够了就不再拉帧（之后视频口上也没有动静）。
        ///   - emptyFrames: 车机在等帧而手机没帧可发时，手机回不回保活的空帧（压 80 毫秒真实时间才回，
        ///     车机收到就再拉一次）。关掉之后车机拉了几次帧就只取决于给了它几帧，和真实时间无关；手机也
        ///     不提前发帧（平时它可以领先车机一帧，不等拉帧请求到）：车机每拿到一帧，手机一定已经处理了
        ///     它要这一帧的那次请求。所以车机取够了帧之后，路上不会还有一个手机没处理的拉帧请求——它要是
        ///     在用例拨钟之后才被处理，判活看到的「最后一个包」就晚了几秒。
        init(heartbeats: Bool = true, pullCount: Int = 1_000_000, emptyFrames: Bool = true) {
            phoneBeats = heartbeats
            sink = EasyConnReverseSink(
                prefetch: emptyFrames ? EasyConnReverseSink.defaultPrefetch : 0,
                pullHoldNanos: emptyFrames ? 80_000_000 : 0,
                // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
                audioCushion: nil,
                liveness: EasyConnLiveness(p2cHeartbeatInterval: heartbeats ? .seconds(2) : nil),
                inviteCooldown: nil)
            // 车机照真车的规矩：会话还连着时邀请只应答不执行；任何一条连接被手机关了，100 毫秒后拆整条会话。
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: pullCount, enforceFirstFrameCheck: true,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                heartbeatInterval: heartbeats ? VirtualEasyConnCar.measuredHeartbeatInterval : nil)
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            // 车机从它自己的地址连过来：手机这头看得到来源地址。
            car.start(
                env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric.host("car")))
        }

        func connect() async throws -> any SinkSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            let session = try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            live.set(try XCTUnwrap(session as? EasyConnReverseSession))
            return session
        }

        /// 过这么多秒：一步一步地拨钟，每拨一下等到点的心跳都落定了再拨下一下——车机的心跳被手机应答了，
        /// 手机的心跳车机答了、那个应答手机也处理了。手机判活取的是它处理到包的那一刻：拨一下钟只要
        /// 几微秒，包还在路上（处理它的线程被系统换下去几毫秒）而钟已经拨过去十几秒，手机看到的就是
        /// 「十几秒没动静」。
        ///
        /// 视频口也要落定：手机答了一帧（没帧时压够 80 毫秒真实时间回的空帧也算）之后，车机的下一次拉帧
        /// 请求到了、手机处理了，才拨下一下。这中间真实时间只有几十微秒，可不等的话几步（几秒）就拨过去了，
        /// 视频口在虚拟时钟上显得三秒多没动静，被判「视频口卡住」。车机取够了帧不再拉的不等。
        ///
        /// 手机的心跳按「第 0 秒握完手、每 2 秒一个」来数，所以别的地方拨钟一步不要跨过两个偶数秒。
        func pass(seconds: Int) async throws {
            let (car, live) = (self.car, self.live)
            var left = seconds
            while left > 0 {
                // 一步 1 秒。画面在显示时视频口也在被判活，而车机的拉帧是按真实时间来的（手机没帧时压
                // 80 毫秒才回空帧）：一步拨得太大、步间真实时间又只有零点几毫秒的话，视频口在虚拟时钟上
                // 会显得「好几秒没动静」。
                let step = min(left, 1)
                clock.advance(by: .seconds(Int64(step)))
                left -= step
                let phoneBeatsDue = phoneBeats ? Int(clock.now().nanos / 2_000_000_000) : 0
                do {
                    try await waitUntil("到点的心跳都被应答了", timeoutSeconds: 10) {
                        let (answered, settled, carIsDone) = await (
                            car.mirror.heartbeatsAnswered, car.mirror.p2cHeartbeatsSettled,
                            car.mirror.repliesSent
                        )
                        return answered >= car.heartbeatsDue && settled >= phoneBeatsDue
                            && (carIsDone || !live.isWaitingForTheCarsPull)
                    }
                } catch {
                    // 等不到多半是会话已经没了（心跳的计时都撤了）：把谁没答、判活记了什么、最后几笔打出来。
                    let (answered, settled) = await (
                        car.mirror.heartbeatsAnswered, car.mirror.p2cHeartbeatsSettled
                    )
                    let verdicts = notes.notes(about: "easyconn.liveness").map {
                        "\($0["rule"] ?? "?") \($0["channel"] ?? "-") \($0["action"] ?? "-")"
                    }
                    XCTFail(
                        "到点的心跳没都被应答：车机的 \(answered) / \(car.heartbeatsDue)，手机的 \(settled) / "
                            + "\(phoneBeatsDue)；视频口轮到车机拉 \(live.isWaitingForTheCarsPull)；"
                            + "判活记过 \(verdicts)；最后几笔 \(notes.topics.suffix(8))")
                    throw error
                }
                if phoneBeats { await car.syncP2C() }
            }
        }

        /// 车机切到别的界面，并等它的「已到后台」通知送到（通知比关口晚 500 毫秒）。
        func carLeaves(_ presence: PresenceLog) async throws {
            // 数「在别的界面」报过几次，不数一共报过几次：记录的那个任务可能还没收到开头的那一次
            // 「在投屏页面」。
            let before = presence.seen.filter { $0 == .away }.count
            try await carClosesTheMirror(announceAfter: VirtualEasyConnCar.measuredBackgroundAnnounceDelay)
            clock.advance(by: VirtualEasyConnCar.measuredBackgroundAnnounceDelay)
            try await waitUntil("手机知道车机到后台了", timeoutSeconds: 10) {
                presence.seen.filter { $0 == .away }.count == before + 1 && presence.seen.last == .away
            }
        }

        /// 车机关掉画面那两条口，并等手机发现、开始等车机的说法（那一刻它记一笔，时限已经在走）。
        /// 之后再拨钟，量的才是「从手机发现起」的时间。
        ///
        /// 两条口的断开手机都处理完了才返回。手机那头两条各读各的：只等到第一条的话，车机紧接着连回来时
        /// 另一条的断开可能还没读到——那是另一种先后（新的控制口先和还没断的旧视频口凑成一对，画面接上
        /// 多算一次，`EasyConnMirrorRebuildTests`「车机自己换连接」那一组专门摆它）。这里的用例要的是
        /// 平常的先后。每读到头一条，手机记一笔：第一条是 `easyconn.mirror.closed`，已经在等（或者车机
        /// 先说了在后台）之后的是 `easyconn.mirror.closed.later`；车机关了几条由它自己报。
        func carClosesTheMirror(announceAfter delay: TimeSpan?) async throws {
            let (notes, before) = (self.notes, self.notes.easyConnMirrorEndsNoted)
            let closed = await car.goToBackground(announceAfter: delay)
            try await waitUntil("手机开始等车机的说法（两条口的断开都处理完了）", timeoutSeconds: 10) {
                notes.easyConnMirrorEndsNoted >= before + closed
            }
        }

        /// 等画面这一路接上的那几步都走完：向源要了新的关键帧、上一个关键帧补发了、「画面接上了」那一笔
        /// 记了（它在最后）。之后源再出的关键帧一定排在补发的那个后面，「先旧后新」才数得准。
        ///
        /// 只等「向源要了关键帧」不够：那一声在补发之前就发出去了（早要早到）。源的新关键帧要是赶在补发
        /// 之前到，补发按规矩跳过——车机少收一个关键帧、画面照常，可数条数的断言就等不到了。
        ///
        /// - Parameter reopenings: 到此刻为止，车机没说在后台就把画面接上，一共该有几次。
        func mirrorIsBack(_ requests: KeyframeRequests, reopenings: Int = 1) async throws {
            let notes = self.notes
            try await waitUntil("画面接上了（向源要过关键帧、补过上一个、记了那一笔）", timeoutSeconds: 10) {
                requests.value >= reopenings
                    && notes.notes(about: "easyconn.mirror.reopened").count >= reopenings
            }
        }

        /// 等车机的视频时间线走到这么多条，返回当时的全部。等不到时把已有的打出来。
        func timeline(_ count: Int, _ what: String) async throws -> [String] {
            let car = self.car
            do {
                try await waitUntil(what, timeoutSeconds: 10) {
                    await car.mirror.videoTimeline.count >= count
                }
            } catch {
                let seen = await car.mirror.videoTimeline
                XCTFail("\(what)：等 \(count) 条，车机的视频时间线停在 \(seen)")
                throw error
            }
            return await car.mirror.videoTimeline
        }
    }

    /// 把会话报出来的「在不在投屏页面」依次记下来。
    private final class PresenceLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [SinkPresence] = []

        init(_ session: any SinkSession) {
            let changes = session.presenceChanges
            Task {
                for await value in changes { self.lock.withLock { self.values.append(value) } }
            }
        }

        var seen: [SinkPresence] { lock.withLock { values } }

        /// 上层到现在只被告知过开头的那一次「在投屏页面」，别的什么都没有。
        ///
        /// 记录的任务可能连开头那一次都还没记下（它和用例抢同样几个核），所以不当场比：等到记下的正好是
        /// 那一次。多报过别的话永远等不到，到时限记失败。
        func onlyPresenting(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            do {
                try await waitUntil(what, timeoutSeconds: 10, file: file, line: line) {
                    self.seen == [.presenting]
                }
            } catch {
                XCTFail("\(what)：上层被告知过 \(seen)", file: file, line: line)
                throw error
            }
        }
    }

    /// 会话有没有判失败。
    private final class Failure: @unchecked Sendable {
        private let lock = NSLock()
        private var failed = false

        init(_ session: any SinkSession) {
            Task {
                await session.closed()
                self.lock.withLock { self.failed = true }
            }
        }

        var happened: Bool { lock.withLock { failed } }
    }

    /// 会话回传上来的输入：触控、按键、昼夜切换各来了几次。
    private final class InputLog: @unchecked Sendable {
        private let lock = NSLock()
        private var counts = (touches: 0, keys: 0, nightModes: 0)

        init(_ session: any SinkSession) {
            let events = session.inputEvents
            Task {
                for await event in events {
                    self.lock.withLock {
                        switch event {
                        case .touch: self.counts.touches += 1
                        case .key: self.counts.keys += 1
                        case .nightMode: self.counts.nightModes += 1
                        default: break
                        }
                    }
                }
            }
        }

        var touches: Int { lock.withLock { counts.touches } }
        var keys: Int { lock.withLock { counts.keys } }
        var nightModes: Int { lock.withLock { counts.nightModes } }
    }

    /// 向源要关键帧的次数。
    private final class KeyframeRequests: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        init(_ session: any SinkSession) {
            let events = session.inputEvents
            Task {
                for await event in events where event == .keyframeRequest {
                    self.lock.withLock { self.count += 1 }
                }
            }
        }

        var value: Int { lock.withLock { count } }
    }

    private func keyframe(_ width: Int, _ height: Int) -> MediaFrame {
        .video(
            VideoFrame(
                codec: .h264, annexB: SyntheticH264.keyframe(displayWidth: width, displayHeight: height),
                ptsNanos: 0, keyframe: true))
    }

    private func delta() -> MediaFrame {
        .video(
            VideoFrame(
                codec: .h264, annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x01]), ptsNanos: 0, keyframe: false))
    }

    private func sound(_ index: UInt8) -> MediaFrame {
        .audio(
            AudioFrame(
                encoding: .pcm, payload: Data([index, 0, 0, 0]), ptsNanos: 0, sampleRate: 48000, channels: 2))
    }

    // MARK: - 切走、停在别的界面、切回来

    /// 车机切到别的界面 30 秒、3 分钟、10 分钟：会话一直活着，不发邀请（车机应用没有被拉回前台），
    /// 声音照常送到；这期间来的画面不发也不攒。切回来：车机自己把两条口连回来，手机向源要一个关键帧，
    /// 车机收到的第一帧新画面就是关键帧，首帧校验一帧不拒。
    func testTheCarSittingOnAnotherScreenIsNotADisconnect() async throws {
        for seconds in [30, 180, 600] {
            let rig = Rig()
            let session = try await rig.connect()
            let (presence, failure, requests) = (
                PresenceLog(session), Failure(session), KeyframeRequests(session)
            )
            try await session.send(keyframe(1904, 672))
            try await session.send(sound(0))
            _ = try await rig.timeline(2, "切走之前的关键帧到了车机")

            try await rig.carLeaves(presence)
            // 切走期间：画面照来（不该发、不该攒），声音照来（该送到）。
            try await session.send(delta())
            try await session.send(keyframe(1904, 672))
            try await rig.pass(seconds: seconds / 2)
            try await session.send(sound(1))
            try await rig.pass(seconds: seconds - seconds / 2)
            try await session.send(sound(2))
            let car = rig.car
            try await waitUntil("\(seconds) 秒：切走期间的声音送到了车机", timeoutSeconds: 10) {
                await car.recorder.audioCount() == 3
            }
            XCTAssertFalse(failure.happened, "\(seconds) 秒：会话没有判失败")
            XCTAssertEqual(presence.seen, [.presenting, .away])
            let before = await rig.car.mirror.videoTimeline
            XCTAssertEqual(before, ["应答 1904×672", "关键帧 1904×672"], "\(seconds) 秒：切走期间没有画面发给车机")

            await rig.car.returnToForeground()
            try await waitUntil("\(seconds) 秒：手机知道车机回来了", timeoutSeconds: 10) {
                presence.seen == [.presenting, .away, .presenting]
            }
            try await waitUntil("\(seconds) 秒：向源要了关键帧", timeoutSeconds: 10) { requests.value >= 1 }
            try await session.send(delta())
            try await session.send(keyframe(1904, 672))
            try await session.send(delta())
            // 回来之后车机先收到手机补发的上一个关键帧（和重连时一样，免得黑着等），再是新的关键帧和它后面的帧。
            let after = try await rig.timeline(6, "\(seconds) 秒：回来之后的画面到了车机")
            XCTAssertEqual(
                Array(after.dropFirst(2)), ["应答 1904×672", "关键帧 1904×672", "关键帧 1904×672", "帧"],
                "\(seconds) 秒：回来之后车机收到的从关键帧起，关键帧之前的那个增量帧没有发")
            let (rejected, invites, hijacks, unsolicited) = await (
                car.mirror.rejectedFrames, car.mirror.invitesAnswered, car.mirror.foregroundHijacks,
                car.mirror.unsolicitedC2P
            )
            XCTAssertEqual(rejected, 0, "\(seconds) 秒：首帧校验一帧不拒")
            XCTAssertEqual(invites, 1, "\(seconds) 秒：没有再发邀请")
            XCTAssertEqual(hijacks, 0, "\(seconds) 秒：车机应用没有被拉回前台")
            XCTAssertEqual(unsolicited, [])
            XCTAssertFalse(failure.happened)
            XCTAssertEqual(rig.notes.notes(about: "easyconn.background").count, 1)
            XCTAssertEqual(
                rig.notes.notes(about: "easyconn.foreground").first?["awayMillis"], "\(seconds * 1000)")
            await session.teardown()
        }
    }

    /// 来回切得很快（切走、通知当场就发、马上切回来），连着五次：每次画面都接得上，会话始终是同一条。
    ///
    /// 这里通知、关口、回来的通知挤在一起，手机这头处理它们的先后说不准（旧连接的收尾可能排在
    /// 「回到前台」之后才轮到）。不管哪种先后，结果都得一样：车机把口连回来之后宿向源要关键帧，
    /// 源照办（这里由一个任务替源应答：每被要一次就出一个关键帧和一个增量帧），新的关键帧和它后面的
    /// 增量帧到车机，首帧校验一帧不拒。
    func testQuickBackAndForthKeepsTheSameSession() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure) = (PresenceLog(session), Failure(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        let (fresh, next) = (keyframe(1904, 672), delta())
        let events = session.inputEvents
        let answering = Task {
            for await event in events where event == .keyframeRequest {
                try? await session.send(fresh)
                try? await session.send(next)
            }
        }
        defer { answering.cancel() }

        let car = rig.car
        for round in 1...5 {
            await car.goToBackground(announceAfter: TimeSpan(nanos: 0))
            try await waitUntil("第 \(round) 次：手机知道车机到后台了", timeoutSeconds: 10) {
                presence.seen.filter { $0 == .away }.count == round
            }
            await car.returnToForeground()
            // 这一次连回来之后（时间线上第 round + 1 个「应答」后面）到了增量帧：新的关键帧先过去了。
            do {
                try await waitUntil("第 \(round) 次：新画面到了车机", timeoutSeconds: 10) {
                    let timeline = await car.mirror.videoTimeline
                    guard timeline.filter({ $0.hasPrefix("应答") }).count == round + 1,
                        let reply = timeline.lastIndex(where: { $0.hasPrefix("应答") })
                    else { return false }
                    return timeline[reply...].contains("帧")
                }
            } catch {
                let timeline = await car.mirror.videoTimeline
                XCTFail("第 \(round) 次：车机的视频时间线停在 \(timeline)；手机报过的状态 \(presence.seen)")
                throw error
            }
            try await waitUntil("第 \(round) 次：上层最后看到的是「在投屏页面」", timeoutSeconds: 10) {
                presence.seen.last == .presenting
            }
        }
        let (rejected, invites, hijacks, timeline) = await (
            car.mirror.rejectedFrames, car.mirror.invitesAnswered, car.mirror.foregroundHijacks,
            car.mirror.videoTimeline
        )
        XCTAssertEqual(rejected, 0)
        XCTAssertEqual(invites, 1)
        XCTAssertEqual(hijacks, 0)
        XCTAssertFalse(failure.happened)
        XCTAssertEqual(Set(timeline), ["应答 1904×672", "关键帧 1904×672", "帧"])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.lost").count, 0)
        await session.teardown()
    }

    /// 回来时车机要的尺寸变了（司机顺手换了一档布局）：走的是「会话中途改格式」那条路——
    /// 应答新尺寸、新格式报给上层、旧尺寸的画面不发，新尺寸的关键帧过得了车机重新做的首帧校验。
    func testComingBackAtAnotherSizeIsAnOrdinaryFormatChange() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let presence = PresenceLog(session)
        let formats = session.formatChanges
        let seen = Sizes()
        Task {
            for await format in formats { seen.add("\(format.width)×\(format.height)") }
        }
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        try await rig.carLeaves(presence)
        rig.car.setRequestedSize(width: 1280, height: 720)
        await rig.car.returnToForeground()
        try await waitUntil("手机知道车机回来了", timeoutSeconds: 10) { presence.seen.last == .presenting }
        try await waitUntil("新格式报了出来", timeoutSeconds: 10) { seen.values == ["1904×672", "1280×720"] }
        XCTAssertEqual(session.negotiated.width, 1280)

        try await session.send(keyframe(1904, 672))
        try await session.send(delta())
        try await session.send(keyframe(1280, 720))
        try await session.send(delta())
        let timeline = try await rig.timeline(5, "新尺寸的画面到了车机")
        XCTAssertEqual(
            timeline, ["应答 1904×672", "关键帧 1904×672", "应答 1280×720", "关键帧 1280×720", "帧"],
            "旧尺寸的没有发（缓存的上一个关键帧尺寸对不上，也不补）")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        await session.teardown()
    }

    private final class Sizes: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ value: String) { lock.withLock { list.append(value) } }
        var values: [String] { lock.withLock { list } }
    }

    /// 车机切走的那一刻还按着的手指：控制口没了，车机再也发不来「抬起」，手机这头替它放开。
    func testFingersHeldWhenTheCarLeavesAreReleased() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let presence = PresenceLog(session)
        let touches = Phases()
        let events = session.inputEvents
        Task {
            for await event in events {
                if case .touch(let touch) = event { touches.add("\(touch.phase)#\(touch.pointerID)") }
            }
        }
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        await rig.car.touch(.down, viewX: 952, viewY: 336)
        try await waitUntil("按下到了", timeoutSeconds: 10) { touches.values == ["began#0"] }

        try await rig.carLeaves(presence)
        try await waitUntil("手指被放开", timeoutSeconds: 10) { touches.values == ["began#0", "cancelled#0"] }
        await rig.car.returnToForeground()
        try await waitUntil("手机知道车机回来了", timeoutSeconds: 10) { presence.seen.last == .presenting }
        // 回来之后那根手指迟到的「抬起」（没有先按下）不往上送——它在手机那头已经放开了；
        // 同一个槽位重新按下才是新的一次，照送。
        await rig.car.touch(.up, viewX: 952, viewY: 336)
        await rig.car.touch(.down, viewX: 476, viewY: 168)
        try await waitUntil("新的按下到了", timeoutSeconds: 10) {
            touches.values == ["began#0", "cancelled#0", "began#0"]
        }
        await session.teardown()
    }

    private final class Phases: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ value: String) { lock.withLock { list.append(value) } }
        var values: [String] { lock.withLock { list } }
    }

    /// 车机先说「已到后台」、口后关（和实测的次序相反）：一样进「不在投屏页面」，口关的时候不再另等
    /// 说法、不判掉线；说了两遍也只往上报一次。
    func testTheCarAnnouncingFirstAndClosingItsPortsAfterwardsIsTheSameThing() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure) = (PresenceLog(session), Failure(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        let away = EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.background)
        await rig.car.sendCarStatus(away)
        await rig.car.sendCarStatus(away)
        try await waitUntil("手机知道车机到后台了", timeoutSeconds: 10) { presence.seen == [.presenting, .away] }
        // 口还连着，但车机说了它不在投屏页面：画面不发。（手机是处理完才应答的，这时状态已经生效。）
        try await session.send(keyframe(1904, 672))
        try await session.send(delta())
        try await rig.carClosesTheMirror(announceAfter: nil)
        try await rig.pass(seconds: 30)
        XCTAssertFalse(failure.happened, "口是在「已到后台」之后关的：不等说法，不判掉线")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.closed").count, 0)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.background").count, 1)
        let before = await rig.car.mirror.videoTimeline
        XCTAssertEqual(before, ["应答 1904×672", "关键帧 1904×672"], "说了在后台之后的画面没有发")

        await rig.car.returnToForeground()
        // 说了两遍「已到后台」，上层只被告知一次。
        try await waitUntil("手机知道车机回来了", timeoutSeconds: 10) {
            presence.seen == [.presenting, .away, .presenting]
        }
        try await session.send(keyframe(1904, 672))
        let timeline = try await rig.timeline(5, "回来之后的画面到了车机")
        XCTAssertEqual(Array(timeline.suffix(3)), ["应答 1904×672", "关键帧 1904×672", "关键帧 1904×672"])
        await session.teardown()
    }

    /// 只报前后台、两条口一直不关的车机（这版车机不这样，别的版本说不准）：说在后台期间画面不发，
    /// 说回来了就在原来的连接上接着发——从关键帧开始，先向源要一个。
    func testACarThatOnlyAnnouncesAndKeepsItsPortsResumesOnTheSameConnections() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure, requests) = (
            PresenceLog(session), Failure(session), KeyframeRequests(session)
        )
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        await rig.car.sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.background))
        try await waitUntil("手机知道车机到后台了", timeoutSeconds: 10) { presence.seen == [.presenting, .away] }
        try await session.send(delta())
        try await session.send(keyframe(1904, 672))
        try await rig.pass(seconds: 12)
        XCTAssertFalse(failure.happened)

        // 手机是处理完才应答的：车机这头一返回，画面就已经可以接着发了，不用等任何连接。
        await rig.car.sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.foreground))
        try await waitUntil("手机知道车机回来了，并向源要了一个关键帧", timeoutSeconds: 10) {
            presence.seen == [.presenting, .away, .presenting] && requests.value == 1
        }
        // 关键帧之前的增量帧不发；关键帧和它后面的照发。视频配置没有重走，时间线上没有新的「应答」。
        try await session.send(delta())
        try await session.send(keyframe(1904, 672))
        try await session.send(delta())
        let timeline = try await rig.timeline(4, "接着发的画面到了车机")
        XCTAssertEqual(timeline, ["应答 1904×672", "关键帧 1904×672", "关键帧 1904×672", "帧"])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.foreground").first?["awayMillis"], "12000")
        // 说自己在前台的车机再说一遍：什么都不变（再发一帧、等它到了车机，那时前面的事都已落定）。
        await rig.car.sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.foreground))
        try await session.send(delta())
        _ = try await rig.timeline(5, "再发的一帧到了车机")
        // 上层被告知过什么，由另一个任务记下来，比事情本身晚一步：等它记到，不当场看。
        try await waitUntil("上层被告知车机回来了", timeoutSeconds: 10) {
            presence.seen == [.presenting, .away, .presenting]
        }
        XCTAssertEqual(requests.value, 1)
        await session.teardown()
    }

    /// 「又可以发画面了」和「从关键帧开始」是同一步：两条口一直不关的车机说它回来了，从那一刻起到的
    /// 增量帧一帧都不发，直到关键帧。
    ///
    /// 摆法：手机处理「回到前台」，在锁里把状态改成「车机在取画面」，出了锁停住；这时源来了一帧增量帧。
    ///
    /// 改之前：「增量帧等关键帧」是出了锁之后才设的，这一会儿里到的增量帧看到的是「可以发了、也不用等
    /// 关键帧」，就发出去了——车机在后台期间的画面一帧没收，这一帧它解出来是花的，直到关键帧到。
    func testADeltaArrivingAsTheCarComesBackWaitsForTheKeyframe() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, requests) = (PresenceLog(session), KeyframeRequests(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        await rig.car.sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.background))
        try await waitUntil("手机知道车机到后台了", timeoutSeconds: 10) { presence.seen == [.presenting, .away] }
        try await session.send(delta())

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.foregroundJudged)
        let car = rig.car
        // 手机是处理完才应答的：停着的时候车机这一声回不来，所以另起一个任务去说。
        let saying = Task {
            await car.sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.foreground))
        }
        try await waitUntil("手机定了「车机回来了」，还没去办", timeoutSeconds: 10) {
            order.visits(.foregroundJudged) == 1
        }
        try await session.send(delta())
        order.letGo(.foregroundJudged)
        await saying.value
        try await waitUntil("向源要了一个关键帧", timeoutSeconds: 10) { requests.value == 1 }

        try await session.send(keyframe(1904, 672))
        try await session.send(delta())
        let timeline = try await rig.timeline(4, "接着发的画面到了车机")
        XCTAssertEqual(
            timeline, ["应答 1904×672", "关键帧 1904×672", "关键帧 1904×672", "帧"], "关键帧之前的那一帧增量帧没有发")
        await session.teardown()
    }

    /// 画面正发着的时候，车机往视频口上连了一条新的（旧的它没有先关，或者关了而手机还没处理到——
    /// 车机切走又马上切回来时就会这样）：换上新的这条，那头的解码器是新建的，所以先补发上一个关键帧、
    /// 向源再要一个，在新的关键帧之前不发增量帧。
    func testANewVideoConnectionWhileShowingStartsOverFromAKeyframe() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 1908, height: 672))
        final class Car: @unchecked Sendable {
            let lock = NSLock()
            var media: (any Transport)?
        }
        let car = Car()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                car.lock.withLock { car.media = ch.media }
            }
        }
        let sink = EasyConnReverseSink(prefetch: 0, pullHoldNanos: 0)
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
        let session = try await withTimeout("连上手写车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        let requests = KeyframeRequests(session)
        try await waitUntil("车机的视频口连上了", timeoutSeconds: 10) { car.lock.withLock { car.media != nil } }
        let first = try XCTUnwrap(car.lock.withLock { car.media })
        let firstReader = ChannelReader(first)
        let picture = SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672)
        try await session.send(keyframe(1904, 672))
        try await first.send(EasyConnFraming.control(0x72))
        let shown = try await withTimeout("第一条视频口上拉到关键帧", seconds: 10) {
            await firstReader.readPulledFrame()
        }
        XCTAssertEqual(shown, EasyConnMirrorVideo.wireFrame(annexB: picture))
        XCTAssertEqual(requests.value, 0)

        // 车机又连了一条视频口上来，旧的那条它没关。
        let second = try await fabric.connect(to: TransportEndpoint("phone:10710"))
        let secondReader = ChannelReader(second)
        try await waitUntil("换上新的一条之后向源要了关键帧", timeoutSeconds: 10) { requests.value == 1 }
        // 新的这条上先拉到的是补发的上一个关键帧；随后的增量帧不发，新的关键帧才发。
        try await second.send(EasyConnFraming.control(0x72))
        let primed = try await withTimeout("新的视频口上拉到补发的关键帧", seconds: 10) {
            await secondReader.readPulledFrame()
        }
        XCTAssertEqual(primed, EasyConnMirrorVideo.wireFrame(annexB: picture))
        try await session.send(delta())
        try await session.send(keyframe(1904, 672))
        try await second.send(EasyConnFraming.control(0x72))
        let next = try await withTimeout("新的视频口上拉到新的关键帧", seconds: 10) {
            await secondReader.readPulledFrame()
        }
        XCTAssertEqual(next, EasyConnMirrorVideo.wireFrame(annexB: picture), "增量帧没有抢在关键帧前面")
        // 旧的那条被手机关掉了。
        try await withTimeout("旧的视频口被手机关掉", seconds: 10) { await firstReader.drainUntilClosed() }

        // 画面已经在新的这条视频连接上重来过一遍了。车机随后把控制口也换一条（切走又马上切回来时两条口
        // 是一先一后换的）：手机这头又问一遍「两条口都连着了吗」——都连着、画面在显示，而且就是在现在
        // 这条视频连接上开始的，所以什么都不再办：不再向源要关键帧，增量帧照发。
        let asks = GapOrder()
        defer { asks.remove() }
        let control = try await fabric.connect(to: TransportEndpoint("phone:10711"))
        let controlReader = ChannelReader(control)
        try await control.send(EasyConnFraming.control(0x10, config))
        let answer = try await withTimeout("新的控制口上视频配置被应答", seconds: 10) {
            try await controlReader.nextControl()
        }
        XCTAssertEqual(answer?.command, 0x11)
        try await waitUntil("换了控制口之后手机问过一遍了", timeoutSeconds: 10) { asks.visits(.returnJudged) >= 1 }
        try await session.send(delta())
        try await second.send(EasyConnFraming.control(0x72))
        let flowing = try await withTimeout("换了控制口之后增量帧照发", seconds: 10) {
            await secondReader.readPulledFrame()
        }
        XCTAssertEqual(flowing, EasyConnMirrorVideo.wireFrame(annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x01])))
        XCTAssertEqual(requests.value, 1, "没有再向源要关键帧")
        await session.teardown()
    }

    // MARK: - 撑开空当

    /// 上面几条场景，在固定的几个种子下把会话里的空当随机撑开（`Interleaving`）再各跑一遍：先后被撑开了，
    /// 该成立的照样成立。此处为默认套件内的少量固定种子回归；多轮长连跑由 `Tools/ci/stretch-gaps.sh` 执行。
    func testComingAndGoingHoldsWithTheGapsStretched() async {
        let visited = await runUnderSeededGaps([
            ("切走又马上切回来", testQuickBackAndForthKeepsTheSameSession),
            ("回来时换了尺寸", testComingBackAtAnotherSizeIsAnOrdinaryFormatChange),
            ("只报前后台、两条口不关", testACarThatOnlyAnnouncesAndKeepsItsPortsResumesOnTheSameConnections),
            ("一声不吭把画面重建两次", testTheCarRebuildingItsMirrorTwiceWithoutAWordIsNotADrop),
        ])
        XCTAssertEqual(
            SeededGapRuns.comingAndGoing.subtracting(visited), [], "这几条场景该走到的空当，有没走到的")
    }

    // MARK: - 不是切到别的界面，是真断了

    /// 两条口关了，车机什么都不说、也不连回来：不马上判——它可能只是在重建画面（来电时把投屏挪到
    /// 另一块屏）。过 1.5 秒上层被告知「正在恢复画面」（差 1 毫秒不告知）；满 10 秒才按掉线处理
    /// （差 1 毫秒不判）。这期间业务口上的心跳照常，所以不是判活在起作用。
    func testPortsClosingWithoutAWordIsADropOnlyAfterTenSeconds() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure) = (PresenceLog(session), Failure(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        try await rig.carClosesTheMirror(announceAfter: nil)
        let clock = rig.clock
        clock.advance(by: .milliseconds(1499))
        try await Task.sleep(nanoseconds: 50_000_000)
        try await presence.onlyPresenting("差 1 毫秒：上层还没被告知")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.waiting").count, 0)
        clock.advance(by: .milliseconds(1))
        try await waitUntil("等了 1.5 秒：上层被告知正在恢复画面", timeoutSeconds: 10) {
            presence.seen == [.presenting, .recovering]
        }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.waiting").count, 1)

        try await rig.pass(seconds: 8)
        clock.advance(by: .milliseconds(499))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(failure.happened, "差 1 毫秒到 10 秒：不判")
        clock.advance(by: .milliseconds(1))
        try await waitUntil("满 10 秒没连回来，按掉线处理", timeoutSeconds: 10) { failure.happened }
        try await waitUntil("上层只被告知过「正在恢复画面」，没有报过「在别的界面」", timeoutSeconds: 10) {
            presence.seen == [.presenting, .recovering]
        }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.lost").count, 1)
        let invites = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "这 10 秒里没有发过邀请")
        // 这条会话不会再接车机连回来的口：两个监听口已经放掉，重连马上能在上面再听。
        await session.teardown()
        for port in [10711, 10710] {
            let listener = try rig.fabric.listen(on: TransportEndpoint("phone:\(port)"))
            await listener.close()
        }
    }

    /// 「已到后台」来得晚（过了 1.5 秒、上层已经被告知正在恢复画面之后才到）：照样进「在别的界面」，
    /// 之后没有时限。
    func testALateBackgroundNoticeStillMeansTheCarIsOnAnotherScreen() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure) = (PresenceLog(session), Failure(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        try await rig.carClosesTheMirror(announceAfter: .seconds(4))
        try await rig.pass(seconds: 3)
        try await waitUntil("上层被告知正在恢复画面", timeoutSeconds: 10) {
            presence.seen == [.presenting, .recovering]
        }
        rig.clock.advance(by: .seconds(1))
        try await waitUntil("通知到了：车机在别的界面", timeoutSeconds: 10) {
            presence.seen == [.presenting, .recovering, .away]
        }
        // 过了原来那 10 秒也不判：在别的界面没有时限。
        try await rig.pass(seconds: 30)
        XCTAssertFalse(failure.happened)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.lost").count, 0)
        await rig.car.returnToForeground()
        try await waitUntil("回来了", timeoutSeconds: 10) {
            presence.seen == [.presenting, .recovering, .away, .presenting]
        }
        await session.teardown()
    }

    /// 口关了、「已到后台」没等到，车机却先说它在前台（司机切走又马上切回来）：和从后台回来一样，
    /// 等它把两条口连回来，时限从它说话那一刻重新算。上层全程没被告知「车机在别的界面」；等得久了
    /// （过 1.5 秒）被告知的是「正在恢复画面」。
    func testTheCarSayingItIsInFrontWhileWeWaitForItIsAReturn() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure, requests) = (
            PresenceLog(session), Failure(session), KeyframeRequests(session)
        )
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        try await rig.carClosesTheMirror(announceAfter: nil)
        // 关口之后 6 秒它才说「回到前台」、还不连口：等它连回来的 10 秒从这一刻重新算，
        // 所以离关口 6 + 9 = 15 秒时还不判。
        try await rig.pass(seconds: 6)
        await rig.car.returnToForeground(reconnecting: false)
        try await rig.pass(seconds: 9)
        XCTAssertFalse(failure.happened, "车机说它在前台之后，等它连回来的时限重新算")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.lost").count, 0)

        // 它把两条口连回来：画面接上。
        await rig.car.returnToForeground()
        try await rig.mirrorIsBack(requests)
        try await session.send(keyframe(1904, 672))
        let timeline = try await rig.timeline(5, "回来之后的画面到了车机")
        XCTAssertEqual(Array(timeline.suffix(3)), ["应答 1904×672", "关键帧 1904×672", "关键帧 1904×672"])
        // 往上报「在投屏页面」是画面接上的最后一步，记它的那个任务还要再晚一步才记下：等它到，不当场看。
        try await waitUntil("车机没说过在后台：上层只被告知过「正在恢复」，然后回到「在投屏页面」", timeoutSeconds: 10) {
            presence.seen == [.presenting, .recovering, .presenting]
        }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.reopened").count, 1)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.foreground").count, 0)
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }

    /// 车机什么都没说，关了两条口又马上连回来：接住，画面从关键帧接着发，会话不断；连回来得够快
    /// （这里 0.66 秒，实测值），上层什么都没被告知。
    /// 「只重建画面、不断声音」那条路（车机认 `mirrorRequestReconnect` 时）走的也是这里。
    func testTheMirrorReopeningQuicklyWithoutAWordIsAccepted() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure, requests) = (
            PresenceLog(session), Failure(session), KeyframeRequests(session)
        )
        try await session.send(keyframe(1904, 672))
        try await session.send(sound(0))
        _ = try await rig.timeline(2, "关键帧到了车机")

        try await rig.carClosesTheMirror(announceAfter: nil)
        rig.clock.advance(by: .milliseconds(660))
        // 车机自己重新连两条口、重发视频配置；不报前后台。
        await rig.car.reopenMirror()
        try await rig.mirrorIsBack(requests)
        try await session.send(delta())
        try await session.send(keyframe(1904, 672))
        try await session.send(sound(1))
        let timeline = try await rig.timeline(5, "重新连上之后的画面到了车机")
        XCTAssertEqual(Array(timeline.suffix(3)), ["应答 1904×672", "关键帧 1904×672", "关键帧 1904×672"])
        let car = rig.car
        try await waitUntil("声音一直在送", timeoutSeconds: 10) { await car.recorder.audioCount() == 2 }
        // 时限早过了也不判：已经接上了。
        try await rig.pass(seconds: 12)
        XCTAssertFalse(failure.happened)
        try await presence.onlyPresenting("全程接着投：上层什么都没被告知")
        let (rejected, invites) = await (car.mirror.rejectedFrames, car.mirror.invitesAnswered)
        XCTAssertEqual(rejected, 0)
        XCTAssertEqual(invites, 1)
        await session.teardown()
    }

    /// 来电时车机把投屏应用挪到另一块屏、挂断后挪回来：连着两次「停画面、重新起画面」，不报前后台。
    /// 第一次隔 0.3 秒连回来，第二次隔 2 秒。两次都接住：不判掉线、
    /// 不发邀请，声音从头到尾一包不少；隔得久的那一次上层被告知过「正在恢复画面」，连上就恢复。
    func testTheCarRebuildingItsMirrorTwiceWithoutAWordIsNotADrop() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure) = (PresenceLog(session), Failure(session))
        let (fresh, next) = (keyframe(1904, 672), delta())
        let events = session.inputEvents
        // 替源应答：每被要一次关键帧，就出一个关键帧和一个增量帧。
        let answering = Task {
            for await event in events where event == .keyframeRequest {
                try? await session.send(fresh)
                try? await session.send(next)
            }
        }
        defer { answering.cancel() }
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        let car = rig.car
        var sounds: UInt8 = 0
        func soundArrives(_ when: String) async throws {
            sounds += 1
            let expected = Int(sounds)
            try await session.send(sound(sounds))
            try await waitUntil("\(when)的声音送到了车机", timeoutSeconds: 10) {
                await car.recorder.audioCount() == expected
            }
        }
        /// 车机重新连上之后（时间线上第 `replies` 个「应答」后面）到了增量帧：新的关键帧先过去了。
        func pictureIsBack(replies: Int) async throws {
            try await waitUntil("第 \(replies - 1) 次重建之后新画面到了车机", timeoutSeconds: 10) {
                let timeline = await car.mirror.videoTimeline
                guard timeline.filter({ $0.hasPrefix("应答") }).count == replies,
                    let reply = timeline.lastIndex(where: { $0.hasPrefix("应答") })
                else { return false }
                return timeline[reply...].contains("帧")
            }
        }

        try await soundArrives("来电之前")
        // 来电：停画面，0.3 秒后重新起。
        try await rig.carClosesTheMirror(announceAfter: nil)
        try await soundArrives("第一次重建期间")
        rig.clock.advance(by: .milliseconds(300))
        await car.reopenMirror()
        try await pictureIsBack(replies: 2)
        try await soundArrives("第一次重建之后")
        try await presence.onlyPresenting("0.3 秒就连回来了：上层什么都没被告知")

        // 挂断：再停一次，这次 2 秒后才重新起。
        try await rig.carClosesTheMirror(announceAfter: nil)
        rig.clock.advance(by: .seconds(2))
        try await waitUntil("等了 1.5 秒：上层被告知正在恢复画面", timeoutSeconds: 10) {
            presence.seen == [.presenting, .recovering]
        }
        try await soundArrives("第二次重建期间")
        await car.reopenMirror()
        try await pictureIsBack(replies: 3)
        try await waitUntil("连上了：回到「在投屏页面」", timeoutSeconds: 10) {
            presence.seen == [.presenting, .recovering, .presenting]
        }
        try await soundArrives("第二次重建之后")

        // 过了时限也不判：两次都接上了。
        try await rig.pass(seconds: 12)
        XCTAssertFalse(failure.happened)
        let (rejected, invites, hijacks, starts, timeline) = await (
            car.mirror.rejectedFrames, car.mirror.invitesAnswered, car.mirror.foregroundHijacks,
            car.mirror.audioStarts, car.mirror.videoTimeline
        )
        XCTAssertEqual(rejected, 0, "首帧校验一帧不拒")
        XCTAssertEqual(invites, 1, "全程只有开头那一次邀请")
        XCTAssertEqual(hijacks, 0)
        XCTAssertEqual(starts, 1, "声音只声明过一次：全程没有断过")
        XCTAssertEqual(Set(timeline), ["应答 1904×672", "关键帧 1904×672", "帧"])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.reopened").count, 2)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.lost").count, 0)
        await session.teardown()
    }

    /// 车机说回到前台了，却一直不把两条口连回来：等满 10 秒按掉线处理。
    func testTheCarSayingItIsBackButNeverReconnectingIsADropAfterTenSeconds() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure) = (PresenceLog(session), Failure(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        try await rig.carLeaves(presence)

        await rig.car.returnToForeground(reconnecting: false)
        try await rig.pass(seconds: 9)
        XCTAssertFalse(failure.happened, "还没等满，不判")
        // 「正在恢复画面」是拨钟时当场报出去的，记它的那个任务晚一步才记下：等它记到，不当场看。
        try await waitUntil("等了 1.5 秒还没连回来：上层被告知正在恢复画面", timeoutSeconds: 10) {
            presence.seen == [.presenting, .away, .recovering]
        }
        rig.clock.advance(by: .seconds(1))
        try await waitUntil("等满了，按掉线处理", timeoutSeconds: 10) { failure.happened }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.foreground.timeout").count, 1)
        await session.teardown()
    }

    /// 车机在别的界面期间业务口断了（车机断电、应用被杀）：这才是真掉线，会话判失败，上层去重连。
    func testTheBusinessChannelDroppingWhileAwayFailsTheSession() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure) = (PresenceLog(session), Failure(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        try await rig.carLeaves(presence)
        try await rig.pass(seconds: 20)
        XCTAssertFalse(failure.happened)

        await rig.car.dropSession()
        try await waitUntil("会话判失败", timeoutSeconds: 10) { failure.happened }
        await session.teardown()
    }

    /// 车机在别的界面期间整个没了动静（这台车机不发心跳，手机也不发它会应答的那种心跳，「已到后台」是
    /// 它发来的最后一个包）：
    /// 判活照常起作用，只是放宽了（那时没有画面可耽误，误判却会让重连的邀请把车机的投屏应用拉回前台），
    /// 而且准点——那个包之后满 12 秒判，差 1 毫秒不判。
    func testSilenceWhileAwayIsStillNoticed() async throws {
        let rig = Rig(heartbeats: false)
        let session = try await rig.connect()
        let (presence, failure) = (PresenceLog(session), Failure(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        try await rig.carLeaves(presence)

        rig.clock.advance(by: .milliseconds(11_999))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(failure.happened, "差 1 毫秒到 12 秒：不判")
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("满 12 秒没动静，判失败", timeoutSeconds: 10) { failure.happened }
        XCTAssertEqual(presence.seen, [.presenting, .away])
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "silent")
        XCTAssertEqual(verdict["silentMillis"], "12000")
        await session.teardown()
    }

    /// 两条口关了、在等车机自己连回来的那 10 秒里，判活同样是放宽的。这台车机什么心跳都不发，关口之后
    /// 一点动静都没有：第 6 秒不由判活抢先判掉，等满 10 秒按「画面没连回来」处理（差 1 毫秒不判）。
    func testWhileWaitingForTheMirrorToComeBackSixSecondsOfSilenceIsNotADrop() async throws {
        let rig = Rig(heartbeats: false)
        let session = try await rig.connect()
        let failure = Failure(session)
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        try await rig.carClosesTheMirror(announceAfter: nil)
        let notes = rig.notes
        rig.clock.advance(by: .milliseconds(1500))
        try await waitUntil("等了 1.5 秒：记了一笔正在等", timeoutSeconds: 10) {
            notes.notes(about: "easyconn.mirror.waiting").count == 1
        }
        rig.clock.advance(by: .milliseconds(8499))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(failure.happened, "关口后 9.999 秒：没有判（第 6 秒那一刻判活按宽限评过）")
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("满 10 秒没连回来，按掉线处理", timeoutSeconds: 10) { failure.happened }
        XCTAssertEqual(notes.notes(about: "easyconn.mirror.lost").count, 1)
        XCTAssertEqual(notes.notes(about: "easyconn.liveness").count, 0, "不是判活判的")
        await session.teardown()
    }

    /// 给拨钟的用例看的那个读数（`isWaitingForTheCarsPull`）：车机取够了帧不再来拉，它一直是「轮到车机拉」；
    /// 会话收尾了、或者车机把会话整个断了，它就不再是——那条会话上不会再有拉帧请求来。用例手里记着的
    /// 常常是最近连出来的那一条，重连的当口还是失败的那一条；它要是一直说在等，拨钟的那一步就干等到超时。
    func testADeadSessionIsNotWaitingForTheCarsPull() async throws {
        for ending in ["收尾", "车机断了会话"] {
            let rig = Rig(heartbeats: false, pullCount: 1, emptyFrames: false)
            let connected = try await rig.connect()
            let session = try XCTUnwrap(connected as? EasyConnReverseSession)
            try await session.send(keyframe(1904, 672))
            _ = try await rig.timeline(2, "关键帧到了车机")
            // 车机只取这一帧：手机答完之后一直轮到车机拉。
            XCTAssertTrue(session.isWaitingForTheCarsPull, "\(ending)：前提——活着的时候是在等车机来拉")
            if ending == "收尾" {
                await session.teardown()
            } else {
                await rig.car.dropSession()
                try await withTimeout("手机发现会话断了", seconds: 10) { await session.closed() }
            }
            XCTAssertFalse(session.isWaitingForTheCarsPull, "\(ending)：这条会话上不会再有拉帧请求来")
            await session.teardown()
        }
    }

    /// 回到投屏页面的那一刻起判活又是 6 秒，从那一刻算、准点。车机在别的界面待了 7 秒（这期间按 12 秒的
    /// 宽限评过），回来取了一帧之后整个没了动静（这台车机不发心跳，取够两帧也不再拉帧）：回来之后满
    /// 6 秒判，差 1 毫秒不判——既不沿用宽限里排的那次检查，也不把在别的界面那几秒算进去。
    func testAfterTheCarComesBackSilenceIsJudgedBySixSecondsFromThatMoment() async throws {
        let rig = Rig(heartbeats: false, pullCount: 2, emptyFrames: false)
        let session = try await rig.connect()
        let (presence, failure, inputs) = (PresenceLog(session), Failure(session), InputLog(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        try await rig.carLeaves(presence)
        rig.clock.advance(by: .seconds(7))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(failure.happened, "在别的界面 7 秒没动静：不判")

        await rig.car.returnToForeground()
        try await waitUntil("手机知道车机回来了", timeoutSeconds: 10) {
            presence.seen == [.presenting, .away, .presenting]
        }
        try await session.send(keyframe(1904, 672))
        try await waitUntilTheCarsRepliesAreHandled(rig, inputs)
        try await assertJudgedSilentAfterExactlySixSeconds(rig, failure)
        await session.teardown()
    }

    /// 只报前后台、两条口一直不关的车机也一样：它说回来了的那一刻起又是 6 秒。
    func testAfterACarThatKeepsItsPortsSaysItIsBackSilenceIsJudgedBySixSecondsFromThatMoment() async throws {
        let rig = Rig(heartbeats: false, pullCount: 2, emptyFrames: false)
        let session = try await rig.connect()
        let (presence, failure, inputs) = (PresenceLog(session), Failure(session), InputLog(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        await rig.car.sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.background))
        try await waitUntil("手机知道车机到后台了", timeoutSeconds: 10) { presence.seen == [.presenting, .away] }
        try await rig.pass(seconds: 7)
        XCTAssertFalse(failure.happened)

        await rig.car.sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.foreground))
        try await waitUntil("手机知道车机回来了", timeoutSeconds: 10) {
            presence.seen == [.presenting, .away, .presenting]
        }
        try await session.send(keyframe(1904, 672))
        try await waitUntilTheCarsRepliesAreHandled(rig, inputs)
        try await assertJudgedSilentAfterExactlySixSeconds(rig, failure)
        await session.teardown()
    }

    /// 车机取够了帧之后回传一次触控、一次返回键（控制口上），一次实体键、一次昼夜切换（业务口第一条上），
    /// 此后再没有任何动静。等手机把这四样都处理了再往下走：判活取的是手机处理到包的那一刻，
    /// 它们要是在拨钟之后才被处理，「最后一个包」的时刻就不是这里了。
    private func waitUntilTheCarsRepliesAreHandled(_ rig: Rig, _ inputs: InputLog) async throws {
        let car = rig.car
        try await waitUntil("车机取够了两帧，发完了回传", timeoutSeconds: 10) { await car.mirror.repliesSent }
        try await waitUntil("手机把车机的回传都处理了", timeoutSeconds: 10) {
            let unanswered = await car.unansweredC2P()
            return unanswered.isEmpty && inputs.touches >= 1 && inputs.keys >= 2 && inputs.nightModes >= 1
        }
    }

    /// 从此刻起车机一点动静都没有：差 1 毫秒到 6 秒不判，满 6 秒判，记的是「四条加起来 6 秒没动静」。
    private func assertJudgedSilentAfterExactlySixSeconds(
        _ rig: Rig, _ failure: Failure, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        rig.clock.advance(by: .milliseconds(5999))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(failure.happened, "回来之后差 1 毫秒到 6 秒：不判", file: file, line: line)
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("回来之后满 6 秒没动静：判", timeoutSeconds: 10, file: file, line: line) {
            failure.happened
        }
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first, file: file, line: line)
        XCTAssertEqual(verdict["rule"], "silent", file: file, line: line)
        XCTAssertEqual(verdict["silentMillis"], "6000", file: file, line: line)
    }

    // MARK: - 用户在车机切走期间停止投屏

    /// 车机在别的界面时用户点了停止：会话照常收尾，车机那头看到连接被关；端口都放掉，马上能再投。
    func testStoppingWhileTheCarIsOnAnotherScreen() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let presence = PresenceLog(session)
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        try await rig.carLeaves(presence)

        // 下面等的是「收尾之后车机新挂上的」那只钟（它自己的，走不计数的那一种）：收尾之前它的钟上没有这个时长的。
        let (clock, settle) = (rig.clock, VirtualEasyConnCar.measuredDisconnectSettleTime)
        XCTAssertFalse(clock.fixturePendingDelays.contains(settle), "前提——收尾之前车机没有在数那 100 毫秒")
        await session.teardown()
        let car = rig.car
        try await waitUntil("车机看到业务口被关了", timeoutSeconds: 10) { await car.mirror.c2pEnded }
        for port in [10922, 10711, 10710] {
            let listener = try rig.fabric.listen(on: TransportEndpoint("phone:\(port)"))
            await listener.close()
        }
        // 车机收尾要 100 毫秒；之后再投一次连得上（这一次的邀请把车机应用拉回前台，是用户自己要的）。
        try await waitUntil("车机开始收尾的计时", timeoutSeconds: 10) {
            clock.fixturePendingDelays.contains(settle)
        }
        clock.advance(by: settle)
        let again = try await rig.connect()
        try await again.send(keyframe(1904, 672))
        // 再投的这一条：应答、手机补发的上一个关键帧、新的关键帧。
        let timeline = try await rig.timeline(5, "再投的画面到了车机")
        XCTAssertEqual(Array(timeline.suffix(3)), ["应答 1904×672", "关键帧 1904×672", "关键帧 1904×672"])
        let hijacks = await rig.car.mirror.foregroundHijacks
        XCTAssertEqual(hijacks, 1, "只有用户自己再投的这一次邀请把车机应用拉回了前台")
        await again.teardown()
    }

    // MARK: - 只认这条会话的那台车机

    /// 车机在别的界面期间，别的地址往留着的两个口上连：当场关掉、记一笔，会话不受影响；
    /// 之后车机自己回来照常接上。
    func testConnectionsFromAnotherAddressAreRefused() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let (presence, failure) = (PresenceLog(session), Failure(session))
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")
        try await rig.carLeaves(presence)

        let stranger = rig.fabric.host("stranger")
        for port in [10711, 10710] {
            let connection = try await stranger.connect(to: TransportEndpoint("phone:\(port)"))
            try await withTimeout("\(port)：别的地址连进来的被手机关掉", seconds: 10) {
                for await _ in connection.incoming {}
            }
        }
        XCTAssertEqual(presence.seen, [.presenting, .away], "没有被当成车机回来了")
        XCTAssertFalse(failure.happened)
        let refused = rig.notes.notes(about: "easyconn.connection.refused")
        XCTAssertEqual(refused.map { $0["from"] }, ["<non-lan>", "<non-lan>"], "不是局域网地址的来源不写原文")
        XCTAssertEqual(refused.first?["car"], "<non-lan>", "车机的地址也一样：不是局域网地址就不写原文")

        await rig.car.returnToForeground()
        try await waitUntil("车机自己回来照常接上", timeoutSeconds: 10) { presence.seen.last == .presenting }
        try await session.send(keyframe(1904, 672))
        let timeline = try await rig.timeline(5, "回来之后的画面到了车机")
        XCTAssertEqual(timeline.last, "关键帧 1904×672")
        await session.teardown()
    }

    /// 画面正常显示着的时候，别的地址往留着的口上连：同样当场关掉，正在用的那两条不受影响。
    func testAStrangerCannotReplaceTheLiveChannels() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let failure = Failure(session)
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        let stranger = rig.fabric.host("stranger")
        for port in [10711, 10710] {
            let connection = try await stranger.connect(to: TransportEndpoint("phone:\(port)"))
            try await withTimeout("\(port)：别的地址连进来的被手机关掉", seconds: 10) {
                for await _ in connection.incoming {}
            }
        }
        try await session.send(delta())
        let timeline = try await rig.timeline(3, "画面照常发给车机")
        XCTAssertEqual(timeline, ["应答 1904×672", "关键帧 1904×672", "帧"])
        XCTAssertFalse(failure.happened)
        await session.teardown()
    }
}
