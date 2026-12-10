import BinaryPlist
import CarPlayCrypto
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlayLoopback
@testable import CarPlaySameDevice
@testable import Simulation

/// 「画面起来了、手机一路声音都没开」这一句（`SourceActivity.phoneWithholdsAudio`）怎么判：
/// 那只表自己的规矩，和它在内容源里从什么时候开始听。
final class AudioOfferWatchTests: XCTestCase {
    private typealias Watch = CarPlaySameDeviceSource.AudioOfferWatch

    // MARK: 表自己

    /// 一通里：画面起来时一路声音都没要过 → 没交；先要了声音再起画面 → 交了；画面起来之后才要 → 当场收回。
    /// 换一通重算。
    func testWithinOneCallItFollowsWhetherAnAudioStreamWasAskedFor() {
        let watch = Watch()
        XCTAssertEqual(watch.withholdsAudio(after: .callStarted(call: 1)), false)
        XCTAssertEqual(watch.withholdsAudio(after: .videoStarted(call: 1)), true, "画面起来了，声音一路都没要")
        XCTAssertEqual(watch.withholdsAudio(after: .audioSetUp(call: 1, streamType: 102)), false, "后来要了：收回")
        XCTAssertNil(watch.withholdsAudio(after: .videoStopped(call: 1)), "锁屏停了画面：和这件事无关")
        XCTAssertEqual(watch.withholdsAudio(after: .videoStarted(call: 1)), false, "同一通里要过一次就算数")
        XCTAssertEqual(watch.withholdsAudio(after: .callEnded(call: 1)), false)

        XCTAssertEqual(watch.withholdsAudio(after: .callStarted(call: 2)), false)
        XCTAssertEqual(watch.withholdsAudio(after: .videoStarted(call: 2)), true, "换一通重算：上一通要过的不算")
    }

    /// 上一通还在的时候被新的一通顶掉（不另报结束）：上一通要过的声音流也不带到新的一通里。
    func testACallThatReplacesTheOneBeforeStartsOver() {
        let watch = Watch()
        _ = watch.withholdsAudio(after: .callStarted(call: 1))
        XCTAssertEqual(watch.withholdsAudio(after: .audioSetUp(call: 1, streamType: 102)), false)
        XCTAssertEqual(watch.withholdsAudio(after: .callStarted(call: 2)), false)
        XCTAssertEqual(watch.withholdsAudio(after: .videoStarted(call: 2)), true, "新的一通自己没要过声音")

        // 「开始」没听到、直接来了新一通的事：同样从头算。
        XCTAssertEqual(watch.withholdsAudio(after: .audioSetUp(call: 2, streamType: 102)), false)
        XCTAssertEqual(watch.withholdsAudio(after: .videoStarted(call: 3)), true)
    }

    /// 上一通晚到的事不算到新的一通名下：上一通要过的声音流排到了新一通的「开始」后面才报出来，新的一通
    /// 自己一路没要、画面起来了——照样是「没交」。上一通晚到的画面、结束也不动新的一通。
    func testLateEventsOfAnEarlierCallDoNotCountForTheCurrentOne() {
        let watch = Watch()
        _ = watch.withholdsAudio(after: .callStarted(call: 1))
        _ = watch.withholdsAudio(after: .callStarted(call: 2))
        XCTAssertNil(watch.withholdsAudio(after: .audioSetUp(call: 1, streamType: 102)), "上一通的：不算")
        XCTAssertEqual(watch.withholdsAudio(after: .videoStarted(call: 2)), true, "新的一通自己没要过声音")
        XCTAssertNil(watch.withholdsAudio(after: .videoStarted(call: 1)))
        XCTAssertNil(watch.withholdsAudio(after: .callEnded(call: 1)), "上一通的结束不收回新一通的那一句")
        XCTAssertNil(watch.withholdsAudio(after: .callStarted(call: 1)), "代次只增不减：旧的「开始」不重来")
        XCTAssertEqual(watch.withholdsAudio(after: .audioSetUp(call: 2, streamType: 102)), false)
    }

    /// 一通结束之后它名下晚到的事不算；「开始」没听到的新一通，照它的头一件事算作新的一通。
    func testEventsAfterTheCallEndedAreIgnoredAndAnUnannouncedNewerCallIsAdopted() {
        let watch = Watch()
        XCTAssertNil(watch.withholdsAudio(after: .videoStarted(call: 0)), "一通都还没有")
        _ = watch.withholdsAudio(after: .callStarted(call: 1))
        _ = watch.withholdsAudio(after: .callEnded(call: 1))
        XCTAssertNil(watch.withholdsAudio(after: .audioSetUp(call: 1, streamType: 102)), "已经结束的那一通")
        XCTAssertNil(watch.withholdsAudio(after: .videoStarted(call: 1)))
        XCTAssertNil(watch.withholdsAudio(after: .callEnded(call: 1)), "结束只算一次")

        XCTAssertEqual(watch.withholdsAudio(after: .audioSetUp(call: 3, streamType: 102)), false, "没听到开始的新一通")
        XCTAssertEqual(watch.withholdsAudio(after: .videoStarted(call: 3)), false)
    }

    // MARK: 内容源从开监听起就听

    /// 认得这台配件的手机不等请就自己连进来：内容源还在等「激活」返回，手机已经把声音流（音乐那一路）要完了；
    /// 激活返回之后画面那一路才起来。那一声「要了声音」不许漏——漏了画面一起来就成了「手机没交声音」，整场
    /// 投屏只要音乐一暂停，界面就说「未传输（手机未向投屏提供声音）」。
    func testAnAudioStreamAskedForBeforeActivationReturnsIsNotMissed() async throws {
        let withheld = try await castWithAPhoneThatConnectsBeforeActivationReturns(
            wantsAudio: true, pictureBeforeActivationReturns: false)
        XCTAssertEqual(withheld, false, "手机在激活返回之前就要了声音流：画面起来时不是「没交声音」")
    }

    /// 对照：同样抢在前头连进来、可一路声音都没要的手机，画面起来时照实说「没交声音」——画面在激活返回之后
    /// 起来的说，在激活返回之前就起来的也说（那一声「画面起来了」同样不许漏）。
    func testAPhoneThatConnectsEarlyAndAsksForNoAudioIsStillReported() async throws {
        let later = try await castWithAPhoneThatConnectsBeforeActivationReturns(
            wantsAudio: false, pictureBeforeActivationReturns: false)
        XCTAssertEqual(later, true)
        let earlier = try await castWithAPhoneThatConnectsBeforeActivationReturns(
            wantsAudio: false, pictureBeforeActivationReturns: true)
        XCTAssertEqual(earlier, true, "画面在激活返回之前就起来了：也照实说")
    }

    /// 起一个内容源，让「激活」那一步停着；这当中假手机连进来、走完 `SETUP`（要不要音乐那一路照参数），
    /// 画面那一路在放行激活之前或者之后连上。回的是画面起来之后内容源说的 `phoneWithholdsAudio`。
    private func castWithAPhoneThatConnectsBeforeActivationReturns(
        wantsAudio: Bool, pictureBeforeActivationReturns: Bool
    ) async throws -> Bool {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let datagrams = InMemoryDatagramNetwork()
        let notes = WatchNotes()
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-early".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-Early",
            advertisesAirPlayService: false,
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let gate = ActivationGate()
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedIdentity(), activator: HeldActivator(gate: gate), config: config,
            localIPv4Fallback: "192.168.43.1")
        let activity = LatestActivity()
        source.observeActivity { activity.set($0) }
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            datagrams: datagrams.host("192.168.43.2"), notes: notes)

        let starting = Task { try await source.start(prefer: .hd1080p30, env: env) }
        let reachedActivation = await waitUntil { await gate.isWaiting }
        XCTAssertTrue(reachedActivation, "监听开了、正等着激活返回")

        let phoneEnv = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric.host("192.168.43.1"),
            datagrams: datagrams.host("192.168.43.1"))
        let opened = try await VirtualCarPlayPhone.open(
            env: phoneEnv, controlEndpoint: config.controlEndpoint, host: "carplay-receiver",
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1, wantsAudio: wantsAudio,
            audioStreamType: 102, answersCommands: true, onCommand: { _ in })
        if wantsAudio {
            let asked = await waitUntil { notes.has(event: "audioSetUp") }
            XCTAssertTrue(asked, "手机要了音乐那一路")
        }

        func connectPicture() async throws -> any Transport {
            let media = try await phoneEnv.fabric.connect(
                to: TransportEndpoint("carplay-receiver:\(opened.dataPort)"))
            try await media.send(
                VirtualCarPlayPhone.configRecord(
                    sps: Data([0x67, 0x42, 0x00, 0x1F, 0xAB]), pps: Data([0x68, 0xCE, 0x3C, 0x80])))
            let shown = await waitUntil { notes.has(event: "videoStarted") }
            XCTAssertTrue(shown, "画面那一路连上了")
            return media
        }

        var media: (any Transport)?
        if pictureBeforeActivationReturns { media = try await connectPicture() }
        await gate.release()
        _ = try await starting.value
        if !pictureBeforeActivationReturns { media = try await connectPicture() }

        // 该说「没交」的等它说出来；不该说的，画面起来那一声记下之后再让一让——内容源要改口的话就在记那一声的
        // 同一个调用里，这一会儿足够它传到听的人。
        if wantsAudio {
            try? await Task.sleep(nanoseconds: 50_000_000)
        } else {
            _ = await waitUntil { activity.latest?.phoneWithholdsAudio == true }
        }
        let withheld = activity.latest?.phoneWithholdsAudio ?? false

        await media?.close()
        opened.eventTask?.cancel()
        await opened.event?.close()
        await opened.control.close()
        await source.stop()
        return withheld
    }

    private func waitUntil(
        timeout: TimeInterval = 5, _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return await condition()
    }
}

/// 「激活」停在这里，等用例放行。隔一小会儿看一眼有没有放行，到时限也没人放行就自己走——用例卡不死在这里。
private actor ActivationGate {
    private(set) var isWaiting = false
    private var released = false

    func wait() async {
        isWaiting = true
        let deadline = Date().addingTimeInterval(20)
        while !released, Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func release() {
        released = true
    }
}

private struct HeldActivator: SameDeviceActivator {
    let gate: ActivationGate
    var isAvailable: Bool { true }

    func activate(request: SameDeviceActivationRequest) async throws -> any SameDeviceActivationHandle {
        await gate.wait()
        return Handle()
    }

    private struct Handle: SameDeviceActivationHandle {
        var events: AsyncStream<SameDeviceActivatorEvent> { AsyncStream { _ in } }
        func deactivate() async {}
    }
}

private struct ImportedIdentity: CarPlayIdentityStore {
    var status: CarPlayIdentityStatus { .imported(Date(timeIntervalSince1970: 0)) }
    var mountConfig: CarPlayIdentityMountConfig { CarPlayIdentityMountConfig() }
}

private final class LatestActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var value: SourceActivity?

    var latest: SourceActivity? { lock.withLock { value } }
    func set(_ activity: SourceActivity) { lock.withLock { value = activity } }
}

private final class WatchNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DiagnosticNote] = []

    func record(_ note: DiagnosticNote) { lock.withLock { entries.append(note) } }

    /// 接收端报过这件事没有（主题 `carplay.receiver`）。
    func has(event: String) -> Bool {
        lock.withLock { entries.contains { $0.topic == "carplay.receiver" && $0["event"] == event } }
    }
}
