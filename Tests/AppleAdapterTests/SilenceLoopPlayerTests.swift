#if canImport(AVFoundation)
import AVFoundation
import CastLinkPorts
import XCTest

@testable import AppleMedia

/// 保活用的静音循环播放（`SilenceLoopPlayer`）和它听的三种系统通知（`SilenceDisturbanceWatcher`）。
///
/// 声音会话只有手机上有，这里验不到；验的是：那段静音系统认不认、会话该怎么动和该不该让着的判断、播放器
/// 什么时候建什么时候丢、哪一种通知报成哪一种事。播放器和通知都用假的，不让测试机真的出声。
final class SilenceLoopPlayerTests: XCTestCase {
    // MARK: 那段静音

    func testTheSilenceIsAOneSecondMonoWAVOfZeros() {
        let data = SilenceWAV.data()
        XCTAssertEqual(data.count, 44 + 16000)
        let header: [UInt8] = [
            0x52, 0x49, 0x46, 0x46, 0xA4, 0x3E, 0x00, 0x00,  // "RIFF"，后面还有 36 + 16000 字节
            0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20,  // "WAVE" "fmt "
            0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,  // 格式块 16 字节；不压缩；单声道
            0x40, 0x1F, 0x00, 0x00, 0x80, 0x3E, 0x00, 0x00,  // 每秒 8000 个采样；每秒 16000 字节
            0x02, 0x00, 0x10, 0x00, 0x64, 0x61, 0x74, 0x61,  // 每个采样 2 字节、16 位；"data"
            0x80, 0x3E, 0x00, 0x00,  // 数据 16000 字节
        ]
        XCTAssertEqual([UInt8](data.prefix(44)), header)
        XCTAssertTrue(data.dropFirst(44).allSatisfy { $0 == 0 })
    }

    func testTheLengthFollowsSecondsAndSampleRate() {
        XCTAssertEqual(SilenceWAV.data(seconds: 2, sampleRate: 16000).count, 44 + 64000)
    }

    /// 系统的播放器收不收这段数据、读出来是不是 1 秒 8 kHz 单声道；建出来的是不是无限循环、音量 0。只建不播。
    func testTheSystemPlayerAcceptsTheSilenceAndLoopsItMuted() throws {
        let player = try XCTUnwrap(SilenceLoopPlayer.makeSystemLoop())
        XCTAssertEqual(player.duration, 1, accuracy: 0.001)
        XCTAssertEqual(player.format.sampleRate, 8000)
        XCTAssertEqual(player.format.channelCount, 1)
        XCTAssertEqual(player.numberOfLoops, -1)
        XCTAssertEqual(player.volume, 0)
        XCTAssertFalse(player.isPlaying)
    }

    /// 真播一次（音量 0，听不见）：那段静音只有 1 秒，过了 1 秒还在播才说明循环接上了。接不上的话到了手机上
    /// 就是「播 1 秒、等兜底那一眼 2 秒后再播起来」，中间没有声音在放，系统照样会把 App 挂起。
    ///
    /// 平时不跑：要测试机上有能出声的设备，没有的话播不起来，和代码对不对无关。要跑就带上环境变量
    /// `CASTLINK_PLAY_SILENCE=1`（在 Mac 上：`CASTLINK_PLAY_SILENCE=1 swift test --filter SilenceLoopPlayerTests`）。
    func testTheRealPlayerKeepsPlayingPastTheEndOfTheClip() throws {
        guard ProcessInfo.processInfo.environment["CASTLINK_PLAY_SILENCE"] == "1" else {
            throw XCTSkip("真去播的那一条，带 CASTLINK_PLAY_SILENCE=1 才跑")
        }
        let notes = NoteLog()
        let player = SilenceLoopPlayer(notes: notes)
        defer { player.stop() }
        XCTAssertTrue(player.play(rebuild: false), "\(notes.all)")
        // 每 0.2 秒看一眼，看到 2.6 秒：跨过那段静音的结尾两次。
        for step in 1...13 {
            Thread.sleep(forTimeInterval: 0.2)
            XCTAssertTrue(player.isPlaying(), "第 \(step) 眼（约 \(step * 200) 毫秒）已经不在播了")
        }
        XCTAssertTrue(player.play(rebuild: true), "换一个新的播放器照样播得起来")
        XCTAssertTrue(player.isPlaying())
        player.stop()
        XCTAssertFalse(player.isPlaying())
        XCTAssertTrue(notes.all.isEmpty, "\(notes.all)")
    }

    // MARK: 会话该怎么动

    func testTheSessionBecomesPlaybackMixingWithOthersUnlessSomeoneAlreadyChose() {
        typealias Rule = SilenceSessionRule
        XCTAssertEqual(Rule.change(category: .other, mixesWithOthers: false), .usePlaybackMixingWithOthers)
        // 别的类别就算带着「混着放」，锁屏之后也不能接着放：照样换成「播放」。
        XCTAssertEqual(Rule.change(category: .other, mixesWithOthers: true), .usePlaybackMixingWithOthers)
        XCTAssertEqual(Rule.change(category: .playback, mixesWithOthers: false), .addMixingWithOthers)
        XCTAssertEqual(Rule.change(category: .playback, mixesWithOthers: true), .leave)
    }

    /// 只播不录：别人选了「边播边录」或「录音」时一点不动，带没带「混着放」都一样。
    func testASessionSomeoneSetToRecordIsLeftAlone() {
        for category in [SilenceSessionRule.Category.playAndRecord, .record] {
            XCTAssertEqual(SilenceSessionRule.change(category: category, mixesWithOthers: false), .leave)
            XCTAssertEqual(SilenceSessionRule.change(category: category, mixesWithOthers: true), .leave)
        }
    }

    // MARK: 该不该让着

    private func yields(
        _ category: SilenceSessionRule.Category, defaultMode: Bool = true,
        outputs: [SilencePortKind] = [.other]
    ) -> Bool {
        SilenceYieldRule.shouldYield(category: category, modeIsDefault: defaultMode, outputs: outputs)
    }

    func testRecordingSessionsAreYieldedTo() {
        XCTAssertTrue(yields(.record))
        XCTAssertTrue(yields(.record, defaultMode: false))
        XCTAssertTrue(yields(.playAndRecord, defaultMode: false), "「边播边录」而模式不是默认的：通话或语音聊天")
        XCTAssertFalse(yields(.playAndRecord), "「边播边录」、默认模式：不算")
    }

    func testSoundGoingOutThroughHandsFreeOrTheReceiverIsYieldedTo() {
        for category in [SilenceSessionRule.Category.playback, .other, .playAndRecord] {
            XCTAssertTrue(yields(category, outputs: [.handsFreeBluetooth]))
            XCTAssertTrue(yields(category, outputs: [.receiver]))
            XCTAssertTrue(yields(category, outputs: [.other, .receiver]))
        }
    }

    func testOrdinaryOutputsAreNotYieldedTo() {
        for category in [SilenceSessionRule.Category.playback, .other] {
            XCTAssertFalse(yields(category, outputs: []))
            XCTAssertFalse(yields(category, outputs: [.other]))
            XCTAssertFalse(yields(category, outputs: [.mediaBluetooth]))
            XCTAssertFalse(yields(category, defaultMode: false, outputs: [.other]), "模式只在「边播边录」时看")
        }
    }

    /// 系统说有通话正在进行：会话和声音去向看着再平常（免提通话就是这样，声音从扬声器出）也让着。
    func testACallInProgressIsYieldedToWhateverTheSessionLooksLike() {
        for category in [SilenceSessionRule.Category.playback, .other, .playAndRecord, .record] {
            for outputs in [[SilencePortKind.other], [.mediaBluetooth], []] {
                XCTAssertTrue(
                    SilenceYieldRule.shouldYield(
                        category: category, modeIsDefault: true, outputs: outputs, callInProgress: true))
            }
        }
        XCTAssertFalse(
            SilenceYieldRule.shouldYield(
                category: .playback, modeIsDefault: true, outputs: [.other], callInProgress: false),
            "没有通话、会话也平常：不让")
    }

    func testShouldYieldAnswersWhatTheSessionSays() {
        let rig = Rig()
        XCTAssertFalse(rig.player.shouldYield())
        rig.yields = true
        XCTAssertTrue(rig.player.shouldYield())
        XCTAssertTrue(rig.events.isEmpty, "问一句该不该让，不动会话、不建播放器")
    }

    // MARK: 去向怎么变的

    func testARouteChangeIsSortedIntoThreeKinds() {
        func sorted(_ previous: [SilencePortKind], _ current: [SilencePortKind]) -> SilenceRouteChange {
            SilenceRouteChange.classify(previous: previous, current: current)
        }
        XCTAssertEqual(sorted([.handsFreeBluetooth], [.mediaBluetooth]), .backToMediaBluetooth)
        XCTAssertEqual(sorted([.other], [.mediaBluetooth]), .backToMediaBluetooth)
        XCTAssertEqual(sorted([.other], [.handsFreeBluetooth]), .involvesHandsFree)
        XCTAssertEqual(sorted([.handsFreeBluetooth], [.other]), .involvesHandsFree)
        XCTAssertEqual(sorted([.handsFreeBluetooth], [.receiver]), .involvesHandsFree)
        XCTAssertEqual(sorted([.other], [.receiver]), .other)
        XCTAssertEqual(sorted([.mediaBluetooth], [.other]), .other)
        XCTAssertEqual(sorted([], []), .other)
    }

    // MARK: 播放器什么时候建、什么时候丢

    func testPlayPreparesTheSessionThenStartsANewLoop() throws {
        let rig = Rig()
        XCTAssertFalse(rig.player.isPlaying())
        XCTAssertTrue(rig.player.play(rebuild: false))
        XCTAssertTrue(rig.player.isPlaying())
        XCTAssertEqual(rig.sessionPreparations, 1)
        XCTAssertEqual(rig.loops.count, 1)
        XCTAssertEqual(try rig.loop(0).plays, 1)
        XCTAssertEqual(rig.events, ["session", "make", "play#0"])
        XCTAssertTrue(rig.notes.all.isEmpty)
    }

    func testPlayWhileAlreadyPlayingTouchesNothing() throws {
        let rig = Rig()
        XCTAssertTrue(rig.player.play(rebuild: false))
        XCTAssertTrue(rig.player.play(rebuild: false))
        XCTAssertEqual(rig.sessionPreparations, 1)
        XCTAssertEqual(rig.loops.count, 1)
        XCTAssertEqual(try rig.loop(0).plays, 1)
    }

    /// 被系统停了（来电之类）：会话重新配一遍，还用原来那个播放器接着播。
    func testALoopTheSystemPausedIsResumed() throws {
        let rig = Rig()
        XCTAssertTrue(rig.player.play(rebuild: false))
        try rig.loop(0).isPlaying = false
        XCTAssertFalse(rig.player.isPlaying())

        XCTAssertTrue(rig.player.play(rebuild: false))
        XCTAssertTrue(rig.player.isPlaying())
        XCTAssertEqual(rig.sessionPreparations, 2)
        XCTAssertEqual(rig.loops.count, 1)
        XCTAssertEqual(try rig.loop(0).plays, 2)
    }

    func testALoopThatWillNotResumeIsReplaced() throws {
        let rig = Rig()
        XCTAssertTrue(rig.player.play(rebuild: false))
        try rig.loop(0).isPlaying = false
        try rig.loop(0).playSucceeds = false

        XCTAssertTrue(rig.player.play(rebuild: false))
        XCTAssertEqual(rig.loops.count, 2)
        XCTAssertTrue(try rig.loop(1).isPlaying)
        XCTAssertTrue(rig.player.isPlaying())
    }

    /// 媒体服务重置之后旧播放器作废：就算它还说自己在播，也丢掉新建。
    func testRebuildDropsTheOldLoopEvenIfItClaimsToBePlaying() throws {
        let rig = Rig()
        XCTAssertTrue(rig.player.play(rebuild: false))
        XCTAssertTrue(rig.player.play(rebuild: true))
        XCTAssertEqual(rig.loops.count, 2)
        XCTAssertEqual(try rig.loop(0).stops, 1)
        XCTAssertFalse(try rig.loop(0).isPlaying)
        XCTAssertTrue(try rig.loop(1).isPlaying)
        XCTAssertEqual(rig.sessionPreparations, 2)
    }

    func testStopStopsAndDropsTheLoop() throws {
        let rig = Rig()
        XCTAssertTrue(rig.player.play(rebuild: false))
        rig.player.stop()
        XCTAssertFalse(rig.player.isPlaying())
        XCTAssertEqual(try rig.loop(0).stops, 1)
        rig.player.stop()
        XCTAssertEqual(try rig.loop(0).stops, 1, "已经丢掉的不再去停")

        XCTAssertTrue(rig.player.play(rebuild: false))
        XCTAssertEqual(rig.loops.count, 2)
    }

    func testStopBeforeAnyPlayDoesNothing() {
        let rig = Rig()
        rig.player.stop()
        XCTAssertFalse(rig.player.isPlaying())
        XCTAssertTrue(rig.events.isEmpty)
    }

    // MARK: 没播起来

    /// 会话没配成就不播：类别没设成的话没有「混着放」，硬播会打断手机上正在放的音乐。
    func testNothingIsPlayedWhenTheSessionCouldNotBePrepared() {
        let rig = Rig()
        rig.sessionFailure = .init(step: .category, code: -50)
        XCTAssertFalse(rig.player.play(rebuild: false))
        XCTAssertFalse(rig.player.isPlaying())
        XCTAssertTrue(rig.loops.isEmpty)
        XCTAssertEqual(
            rig.notes.all, [DiagnosticNote("app.keepalive.audio", ["step": "category", "code": "-50"])])
    }

    func testAPlayerThatCannotBeMadeOrStartedIsReportedWithoutACode() {
        let rig = Rig()
        rig.makesLoops = false
        XCTAssertFalse(rig.player.play(rebuild: false))
        XCTAssertEqual(rig.notes.all, [DiagnosticNote("app.keepalive.audio", ["step": "player"])])

        rig.makesLoops = true
        rig.newLoopsPlay = false
        XCTAssertFalse(rig.player.play(rebuild: false))
        XCTAssertFalse(rig.player.isPlaying())
        XCTAssertEqual(rig.notes.all.last, DiagnosticNote("app.keepalive.audio", ["step": "play"]))

        // 没播起来的那个不留着：下一次从新建开始。
        rig.newLoopsPlay = true
        XCTAssertTrue(rig.player.play(rebuild: false))
        XCTAssertEqual(rig.loops.count, 2)
        XCTAssertTrue(rig.player.isPlaying())
    }

    /// 兜底每 2 秒来试一次：同一步同一个编号连着没成只记头一次；换了样、或者中间成过一次，再记。
    func testARepeatedFailureIsNotedOnceUntilItChangesOrClears() throws {
        let rig = Rig()
        rig.sessionFailure = .init(step: .activate, code: 560_557_684)
        for _ in 0..<5 { XCTAssertFalse(rig.player.play(rebuild: false)) }
        XCTAssertEqual(rig.notes.all.count, 1)
        XCTAssertEqual(rig.notes.all.first?["step"], "activate")
        XCTAssertEqual(rig.notes.all.first?["code"], "560557684")

        rig.sessionFailure = .init(step: .activate, code: 561_015_905)
        XCTAssertFalse(rig.player.play(rebuild: false))
        XCTAssertFalse(rig.player.play(rebuild: false))
        XCTAssertEqual(rig.notes.all.count, 2)

        rig.sessionFailure = nil
        XCTAssertTrue(rig.player.play(rebuild: false))
        try rig.loop(0).isPlaying = false
        rig.sessionFailure = .init(step: .activate, code: 561_015_905)
        XCTAssertFalse(rig.player.play(rebuild: false))
        XCTAssertEqual(rig.notes.all.count, 3)
    }

    /// 没成的记录里只有「哪一步」和编号两项：没有系统的错误文字，没有设备的名字。
    func testFailureNotesCarryOnlyTheStepAndTheCode() {
        let rig = Rig()
        rig.sessionFailure = .init(step: .category, code: 1)
        _ = rig.player.play(rebuild: false)
        rig.sessionFailure = nil
        rig.makesLoops = false
        _ = rig.player.play(rebuild: false)
        XCTAssertEqual(rig.notes.all.count, 2)
        for note in rig.notes.all {
            XCTAssertEqual(note.topic, SilenceLoopPlayer.topic)
            XCTAssertTrue(Set(note.fields.map(\.name)).isSubset(of: ["step", "code"]), "\(note)")
        }
    }

    /// 三个方法从好几条线程上一起调：不崩、不卡，最后停了就是没在播。
    func testTheThreeMethodsCanBeCalledFromManyThreadsAtOnce() {
        let rig = Rig()
        let player = rig.player
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            switch index % 4 {
            case 0: _ = player.play(rebuild: false)
            case 1: _ = player.isPlaying()
            case 2: player.stop()
            default: _ = player.play(rebuild: true)
            }
        }
        player.stop()
        XCTAssertFalse(player.isPlaying())
        XCTAssertTrue(rig.loops.allSatisfy { !$0.isPlaying }, "丢掉的播放器都停了，没有哪一个还在响")
    }
}

/// 三种系统通知各报成哪一种事。通知用私有的通知中心和自己起的名字发，不碰系统的。
///
/// 「不该报的没有报」怎么验：回调排在一条串行队列上、按通知的先后来，所以在后面再发一个会报的垫底，
/// 等到它，看它前头有没有多出来的——不靠「等一会儿没动静」。
final class SilenceDisturbanceWatcherTests: XCTestCase {
    private static let names = SilenceDisturbanceWatcher.Names(
        interruption: Notification.Name("test.interruption"),
        interruptionTypeKey: "test.type",
        interruptionBegan: 1,
        interruptionEnded: 0,
        mediaServicesReset: Notification.Name("test.reset"),
        routeChange: Notification.Name("test.route"))

    /// 假通知里去向的写法：`"before"` / `"now"` 两项，各是逗号分开的 `hfp`、`a2dp`、`receiver` 或别的词。
    private static let routeKinds: SilenceDisturbanceWatcher.RouteKinds = { note in
        func kinds(_ key: String) -> [SilencePortKind] {
            ((note.userInfo?[key] as? String) ?? "").split(separator: ",").map { word in
                switch word {
                case "hfp": return .handsFreeBluetooth
                case "a2dp": return .mediaBluetooth
                case "receiver": return .receiver
                default: return .other
                }
            }
        }
        return (kinds("before"), kinds("now"))
    }

    private let center = NotificationCenter()
    private let heard = Heard()

    private func makeWatcher() -> SilenceDisturbanceWatcher {
        SilenceDisturbanceWatcher(center: center, names: Self.names, routeKinds: Self.routeKinds) { [heard] in
            heard.add($0)
        }
    }

    private func postInterruption(type: UInt?) {
        let info: [AnyHashable: Any]? = type.map { ["test.type": NSNumber(value: $0)] }
        center.post(name: Self.names.interruption, object: nil, userInfo: info)
    }

    private func postReset() { center.post(name: Self.names.mediaServicesReset, object: nil) }
    private func postRouteChange(before: String = "speaker", now: String = "headphones") {
        center.post(name: Self.names.routeChange, object: nil, userInfo: ["before": before, "now": now])
    }

    func testEachNotificationIsReportedAsItsDisturbance() {
        let watcher = makeWatcher()
        watcher.start()
        postInterruption(type: 0)
        postRouteChange()
        postReset()
        XCTAssertEqual(
            heard.upTo(.mediaServicesReset), [.interruptionEnded, .routeChanged(.other), .mediaServicesReset])
    }

    /// 打断开始和结束是两种事，不能混：开始的那一刻去重新播，等于在通话当中抢声音。
    func testAnInterruptionBeginningIsReportedAsItsOwnKind() {
        let watcher = makeWatcher()
        watcher.start()
        postInterruption(type: 1)
        postInterruption(type: 0)
        postReset()
        XCTAssertEqual(
            heard.upTo(.mediaServicesReset), [.interruptionBegan, .interruptionEnded, .mediaServicesReset])
    }

    /// 去向变化按变之前和现在各个口的种类分成三种报上去。
    func testARouteChangeIsReportedWithHowItChanged() {
        let watcher = makeWatcher()
        watcher.start()
        postRouteChange(before: "speaker", now: "hfp")
        postRouteChange(before: "hfp,hfp", now: "a2dp")
        postRouteChange(before: "hfp", now: "receiver")
        postRouteChange(before: "speaker", now: "headphones")
        postReset()
        XCTAssertEqual(
            heard.upTo(.mediaServicesReset),
            [
                .routeChanged(.involvesHandsFree), .routeChanged(.backToMediaBluetooth),
                .routeChanged(.involvesHandsFree), .routeChanged(.other), .mediaServicesReset,
            ])
    }

    /// 通知里没说是开始还是结束的、说的不是数的、是个不认识的数的：都不报。
    func testAnInterruptionThatDoesNotSayWhichIsNotReported() {
        let watcher = makeWatcher()
        watcher.start()
        postInterruption(type: nil)
        center.post(name: Self.names.interruption, object: nil, userInfo: ["test.type": "ended"])
        postInterruption(type: 7)
        postReset()
        XCTAssertEqual(heard.upTo(.mediaServicesReset), [.mediaServicesReset])
    }

    func testNothingIsReportedBeforeStartOrAfterStop() {
        let watcher = makeWatcher()
        postRouteChange()
        watcher.start()
        watcher.stop()
        watcher.stop()
        postRouteChange()
        postInterruption(type: 0)
        watcher.start()
        postReset()
        XCTAssertEqual(heard.upTo(.mediaServicesReset), [.mediaServicesReset])
    }

    func testStartingTwiceDoesNotReportTwice() {
        let watcher = makeWatcher()
        watcher.start()
        watcher.start()
        postRouteChange()
        postReset()
        XCTAssertEqual(heard.upTo(.mediaServicesReset), [.routeChanged(.other), .mediaServicesReset])
    }

    /// 回调不在发通知的线程上：回调里去重新播可能要几十毫秒，而系统有的通知是在主线程上发的。
    /// （测试方法本身跑在主线程上。）
    func testTheCallbackIsNotRunOnTheMainThreadThatPosted() {
        XCTAssertTrue(Thread.isMainThread)
        let onMain = Flag()
        let watcher = SilenceDisturbanceWatcher(
            center: center, names: Self.names, routeKinds: Self.routeKinds
        ) { [heard] disturbance in
            if Thread.isMainThread { onMain.raise() }
            heard.add(disturbance)
        }
        watcher.start()
        postRouteChange()
        postReset()
        XCTAssertEqual(heard.upTo(.mediaServicesReset), [.routeChanged(.other), .mediaServicesReset])
        XCTAssertFalse(onMain.isRaised)
    }

    /// 没人拿着了就不再听。这一条的垫底走的是另一个监听（另一条队列），先后说明不了什么，所以多等一小会儿。
    func testAWatcherThatGoesAwayStopsListening() {
        var watcher: SilenceDisturbanceWatcher? = makeWatcher()
        watcher?.start()
        watcher = nil
        postRouteChange()

        let other = makeWatcher()
        other.start()
        postReset()
        XCTAssertEqual(heard.upTo(.mediaServicesReset), [.mediaServicesReset])
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(heard.all, [.mediaServicesReset])
    }

    // MARK: 打断通知里另带的两样（只为记录）

    /// 和上面那一套名字一样，另外说了「开始」的原因、「结束」的选项各放在哪。
    private static let namesWithDetail: SilenceDisturbanceWatcher.Names = {
        var names = SilenceDisturbanceWatcherTests.names
        names.interruptionReasonKey = "test.reason"
        names.interruptionOptionKey = "test.option"
        names.interruptionShouldResume = 1
        return names
    }()

    private let details = HeardDetails()

    /// 两样一起交出来的那一种构造。回调里先记那两样、再记是哪一种事：等到了某一种事，它的那两样一定已经记上。
    private func makeDetailWatcher(names: SilenceDisturbanceWatcher.Names) -> SilenceDisturbanceWatcher {
        SilenceDisturbanceWatcher(
            center: center, names: names, routeKinds: Self.routeKinds,
            onDisturbanceWithDetail: { [heard, details] disturbance, detail in
                details.add(detail)
                heard.add(disturbance)
            })
    }

    private func postInterruption(type: UInt, extra: [String: Any]) {
        var info: [AnyHashable: Any] = ["test.type": NSNumber(value: type)]
        for (key, value) in extra { info[AnyHashable(key)] = value }
        center.post(name: Self.names.interruption, object: nil, userInfo: info)
    }

    /// 「开始」带着原因的数：翻成词交出来；通知里没带就是 nil。别的几种事两样都是 nil。
    func testABeginningCarriesWhyItBegan() {
        let watcher = makeDetailWatcher(names: Self.namesWithDetail)
        watcher.start()
        postInterruption(type: 1, extra: ["test.reason": NSNumber(value: 4)])
        postInterruption(type: 1, extra: [:])
        postReset()
        XCTAssertEqual(
            heard.upTo(.mediaServicesReset), [.interruptionBegan, .interruptionBegan, .mediaServicesReset])
        XCTAssertEqual(
            details.all,
            [
                SilenceInterruptionDetail(why: "route"), SilenceInterruptionDetail(),
                SilenceInterruptionDetail(),
            ])
    }

    /// 「结束」带着选项：有「可以恢复」那一位是 true，没有那一位是 false，通知里没带选项是 nil。
    func testAnEndingCarriesWhetherTheSystemSaidToResume() {
        let watcher = makeDetailWatcher(names: Self.namesWithDetail)
        watcher.start()
        postInterruption(type: 0, extra: ["test.option": NSNumber(value: 1)])
        postInterruption(type: 0, extra: ["test.option": NSNumber(value: 0)])
        postInterruption(type: 0, extra: [:])
        postReset()
        XCTAssertEqual(
            heard.upTo(.mediaServicesReset),
            [.interruptionEnded, .interruptionEnded, .interruptionEnded, .mediaServicesReset])
        XCTAssertEqual(
            details.all,
            [
                SilenceInterruptionDetail(resume: true), SilenceInterruptionDetail(resume: false),
                SilenceInterruptionDetail(), SilenceInterruptionDetail(),
            ])
    }

    /// 「开始」里不读选项，「结束」里不读原因：各带各的那一样。
    func testEachKindOnlyCarriesItsOwnDetail() {
        let watcher = makeDetailWatcher(names: Self.namesWithDetail)
        watcher.start()
        postInterruption(
            type: 1, extra: ["test.reason": NSNumber(value: 0), "test.option": NSNumber(value: 1)])
        postInterruption(
            type: 0, extra: ["test.reason": NSNumber(value: 4), "test.option": NSNumber(value: 1)])
        postReset()
        XCTAssertEqual(
            heard.upTo(.mediaServicesReset), [.interruptionBegan, .interruptionEnded, .mediaServicesReset])
        XCTAssertEqual(
            details.all,
            [
                SilenceInterruptionDetail(why: "default"), SilenceInterruptionDetail(resume: true),
                SilenceInterruptionDetail(),
            ])
    }

    /// 没说那两样放在哪的（原来那一套名字）什么都不读：两样都是 nil。
    func testWithoutTheKeysNothingIsRead() {
        let watcher = makeDetailWatcher(names: Self.names)
        watcher.start()
        postInterruption(type: 1, extra: ["test.reason": NSNumber(value: 4)])
        postInterruption(type: 0, extra: ["test.option": NSNumber(value: 1)])
        postReset()
        XCTAssertEqual(
            heard.upTo(.mediaServicesReset), [.interruptionBegan, .interruptionEnded, .mediaServicesReset])
        XCTAssertEqual(
            details.all,
            [SilenceInterruptionDetail(), SilenceInterruptionDetail(), SilenceInterruptionDetail()])
    }

    /// 原因的数翻成哪个词；不认识的原样写那个数。
    func testTheReasonNumbersAreTurnedIntoWords() {
        let numbers: [UInt] = [0, 1, 2, 3, 4, 5]
        XCTAssertEqual(
            numbers.map { SilenceInterruptionDetail.word(forReason: $0) },
            ["default", "suspended", "mic", "scene", "route", "5"])
    }
}

/// 假的循环播放器。
private final class FakeLoop: SilenceLoop, @unchecked Sendable {
    private let lock = NSLock()
    private var playing = false
    private var succeeds = true
    private var playCount = 0
    private var stopCount = 0
    private let onPlay: @Sendable () -> Void

    init(playSucceeds: Bool, onPlay: @escaping @Sendable () -> Void) {
        succeeds = playSucceeds
        self.onPlay = onPlay
    }

    var isPlaying: Bool {
        get { lock.withLock { playing } }
        set { lock.withLock { playing = newValue } }
    }
    var playSucceeds: Bool {
        get { lock.withLock { succeeds } }
        set { lock.withLock { succeeds = newValue } }
    }
    var plays: Int { lock.withLock { playCount } }
    var stops: Int { lock.withLock { stopCount } }

    func play() -> Bool {
        onPlay()
        return lock.withLock {
            playCount += 1
            if succeeds { playing = true }
            return succeeds
        }
    }

    func stop() {
        lock.withLock {
            stopCount += 1
            playing = false
        }
    }
}

/// 一个 `SilenceLoopPlayer`，配上假的会话、假的播放器和记录本。
private final class Rig: @unchecked Sendable {
    let notes = NoteLog()
    private let lock = NSLock()
    private var made: [FakeLoop] = []
    private var log: [String] = []
    private var preparations = 0
    private var failure: SilenceLoopPlayer.Failure?
    private var canMake = true
    private var freshPlay = true
    private var yielding = false

    private(set) lazy var player = SilenceLoopPlayer(
        prepareSession: { [unowned self] in self.prepare() },
        makeLoop: { [unowned self] in self.make() },
        shouldYield: { [unowned self] in self.yields },
        notes: notes)

    var loops: [FakeLoop] { lock.withLock { made } }
    /// 第几个建出来的播放器；还没建到那一个就让用例在这一行失败，而不是下标越界把整轮测试带崩。
    func loop(_ index: Int, file: StaticString = #filePath, line: UInt = #line) throws -> FakeLoop {
        let made = loops
        return try XCTUnwrap(made.indices.contains(index) ? made[index] : nil, file: file, line: line)
    }
    var events: [String] { lock.withLock { log } }
    var sessionPreparations: Int { lock.withLock { preparations } }
    var sessionFailure: SilenceLoopPlayer.Failure? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }
    var makesLoops: Bool {
        get { lock.withLock { canMake } }
        set { lock.withLock { canMake = newValue } }
    }
    var newLoopsPlay: Bool {
        get { lock.withLock { freshPlay } }
        set { lock.withLock { freshPlay = newValue } }
    }
    var yields: Bool {
        get { lock.withLock { yielding } }
        set { lock.withLock { yielding = newValue } }
    }

    private func prepare() -> SilenceLoopPlayer.Failure? {
        lock.withLock {
            preparations += 1
            log.append("session")
            return failure
        }
    }

    private func make() -> (any SilenceLoop)? {
        lock.withLock {
            log.append("make")
            guard canMake else { return nil }
            let index = made.count
            let loop = FakeLoop(playSucceeds: freshPlay) { [unowned self] in self.record("play#\(index)") }
            made.append(loop)
            return loop
        }
    }

    private func record(_ event: String) {
        lock.withLock { log.append(event) }
    }
}

private final class NoteLog: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [DiagnosticNote] = []

    func record(_ note: DiagnosticNote) {
        lock.withLock { recorded.append(note) }
    }

    var all: [DiagnosticNote] { lock.withLock { recorded } }
}

/// 回调报上来的事，按先后记下。
private final class Heard: @unchecked Sendable {
    private let condition = NSCondition()
    private var list: [SilenceDisturbance] = []

    func add(_ disturbance: SilenceDisturbance) {
        condition.lock()
        list.append(disturbance)
        condition.broadcast()
        condition.unlock()
    }

    var all: [SilenceDisturbance] {
        condition.lock()
        defer { condition.unlock() }
        return list
    }

    /// 等到报上来 `last`（最多 5 秒），返回到那一刻为止的全部。
    func upTo(_ last: SilenceDisturbance) -> [SilenceDisturbance] {
        let deadline = Date().addingTimeInterval(5)
        condition.lock()
        defer { condition.unlock() }
        while !list.contains(last), condition.wait(until: deadline) {}
        return list
    }
}

/// 回调一起交出来的那两样，按先后记下。
private final class HeardDetails: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [SilenceInterruptionDetail] = []

    func add(_ detail: SilenceInterruptionDetail) { lock.withLock { list.append(detail) } }
    var all: [SilenceInterruptionDetail] { lock.withLock { list } }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    func raise() { lock.withLock { raised = true } }
    var isRaised: Bool { lock.withLock { raised } }
}
#endif
