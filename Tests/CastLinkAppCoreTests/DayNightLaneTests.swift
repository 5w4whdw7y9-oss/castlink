import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 把收到的昼夜按先后记下来的内容源。可以让每一次回注都停着、到放行为止；同一时刻有几次回注在里面也记着。
private final class DayNightSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("daynight")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    private let lock = NSLock()
    private var nights: [Bool] = []
    private var others = 0
    private var inside = 0
    private var mostInside = 0
    private var gates: [AsyncStream<Never>.Continuation] = []
    private let holds: Bool

    init(holds: Bool = false) { self.holds = holds }

    var received: [Bool] { lock.withLock { nights } }
    /// 收到的别的回注（不是昼夜的）有几条。
    var otherEvents: Int { lock.withLock { others } }
    /// 此刻停在里面的回注有几次。
    var waiting: Int { lock.withLock { gates.count } }
    /// 同一时刻在里面的回注最多有过几次。
    var mostAtOnce: Int { lock.withLock { mostInside } }

    /// 放行停得最久的那一次。
    func release() { lock.withLock { gates.isEmpty ? nil : gates.removeFirst() }?.finish() }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { _ in }
    }

    func inject(_ event: InputEvent) async {
        guard case .nightMode(let night) = event else {
            lock.withLock { others += 1 }
            return
        }
        lock.withLock {
            inside += 1
            mostInside = max(mostInside, inside)
        }
        if holds {
            let (gate, open) = AsyncStream<Never>.makeStream()
            lock.withLock { gates.append(open) }
            for await _ in gate {}
        }
        lock.withLock {
            nights.append(night)
            inside -= 1
        }
    }

    func stop() async {}
}

/// 车载界面的昼夜听谁的、按什么先后送进内容源（`DayNightLane`）。
final class DayNightLaneTests: XCTestCase {
    private func lane(
        _ source: DayNightSource, receiverSaid: Bool? = nil, phoneSaid: Bool? = nil,
        notes: RecordingNotes? = nil
    ) -> DayNightLane {
        DayNightLane(into: source, number: 7, notes: notes, receiverSaid: receiverSaid, phoneSaid: phoneSaid)
    }

    /// 内容源起来之前什么都不送（车载界面的源那时收不了，送了就丢了）；起来之后送的是最新的那一个，
    /// 不是把攒下的挨个送一遍。
    func testNothingIsSentBeforeTheSourceHasStartedThenOnlyTheLatest() async throws {
        let source = DayNightSource()
        let lane = lane(source, phoneSaid: true)
        lane.phoneSays(dark: false)
        lane.phoneSays(dark: true)
        lane.phoneSays(dark: false)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(source.received, [], "内容源还没起来")

        lane.sourceStarted()
        try await waitUntil("起来之后送了最新的") { !source.received.isEmpty }
        // 接收端的报告是等送到了才返回的：拿它当「前面的都办完了」的记号。
        await lane.receiverSays(night: true)
        XCTAssertEqual(source.received, [false, true], "攒下的只送了最新的那一个")
    }

    /// 谁都没报过：内容源起来了也什么都不送，和没有这条队时一样。
    func testNothingIsSentWhenNobodyHasReported() async throws {
        let source = DayNightSource()
        let notes = RecordingNotes()
        let lane = lane(source, notes: notes)
        lane.sourceStarted()
        await lane.receiverSays(night: false)
        XCTAssertEqual(source.received, [false], "在接收端的这一条之前没有送过别的")
        XCTAssertEqual(
            notes.notes(about: "cast.daynight").map { [$0["n"], $0["from"], $0["night"]] },
            [["7", "receiver", "0"]])
    }

    /// 接收端的报告：调用返回时内容源已经收到了（它前后的回注是一个任务按序送的，不能让它落到后头去）。
    func testAReportFromTheReceiverHasReachedTheSourceWhenTheCallReturns() async {
        let source = DayNightSource()
        let lane = lane(source)
        lane.sourceStarted()
        await lane.receiverSays(night: true)
        XCTAssertEqual(source.received, [true])
        await lane.receiverSays(night: true)
        XCTAssertEqual(source.received, [true, true], "接收端的每一条都送，值没变也送")
    }

    /// 手机的值没变不重发（界面出现、回到前台时都会再报一遍）；变了才发。
    func testThePhoneRepeatingItselfIsNotSentAgain() async throws {
        let source = DayNightSource()
        let notes = RecordingNotes()
        let lane = lane(source, phoneSaid: true, notes: notes)
        lane.sourceStarted()
        lane.phoneSays(dark: true)
        lane.phoneSays(dark: true)
        lane.phoneSays(dark: false)
        lane.phoneSays(dark: false)
        try await waitUntil("手机换成浅色的那一条到了") { source.received.count == 2 }
        await lane.receiverSays(night: true)
        XCTAssertEqual(source.received, [true, false, true])
        XCTAssertEqual(
            notes.notes(about: "cast.daynight").map { [$0["from"], $0["night"]] },
            [["phone", "1"], ["phone", "0"], ["receiver", "1"]])
    }

    /// 接收端报过之后听接收端的：手机再怎么变都不送；接收端自己的照送。
    func testOnceTheReceiverHasReportedThePhoneIsNoLongerForwarded() async {
        let source = DayNightSource()
        let lane = lane(source, phoneSaid: false)
        lane.sourceStarted()
        await lane.receiverSays(night: true)
        lane.phoneSays(dark: true)
        lane.phoneSays(dark: false)
        await lane.receiverSays(night: true)
        XCTAssertEqual(source.received, [false, true, true], "中间没有手机的那个「浅色」")
        XCTAssertEqual(lane.receiverSaid, true)
    }

    /// 换布局重来的那一次带着接收端报过的值：新的内容源一起来就拿到它，手机的值不算数。
    func testAValueTheReceiverReportedEarlierInTheSameCastIsWhatANewSourceStartsWith() async {
        let source = DayNightSource()
        let lane = lane(source, receiverSaid: true, phoneSaid: false)
        lane.sourceStarted()
        lane.phoneSays(dark: false)
        await lane.receiverSays(night: false)
        XCTAssertEqual(source.received, [true, false], "先是带过来的夜间，再是接收端新报的白天")
    }

    /// 两头几乎同时报：一次只有一条在内容源里，先后就是报的先后——手机的那一条卡在内容源里的时候，
    /// 接收端的排在它后面，最后落定的是接收端的。
    func testReportsReachTheSourceOneAtATimeInTheOrderTheyWereMade() async throws {
        let source = DayNightSource(holds: true)
        let lane = lane(source)
        lane.sourceStarted()
        lane.phoneSays(dark: true)
        try await waitUntil("手机的那一条进了内容源，停在里面") { source.waiting == 1 }
        let receiver = Task { await lane.receiverSays(night: false) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(source.waiting, 1, "接收端的那一条还排着，没有跟着挤进去")
        XCTAssertEqual(source.received, [])

        source.release()
        try await waitUntil("接收端的那一条进了内容源") { source.received == [true] && source.waiting == 1 }
        source.release()
        await receiver.value
        XCTAssertEqual(source.received, [true, false])
        XCTAssertEqual(source.mostAtOnce, 1)
    }

    /// 装在内容源外面的那一层（`MeteredSource`）：接收端回注的昼夜走这条队，别的回注照旧直接给内容源
    /// （不等源起来）；源起来时告诉这条队；源停了之后昼夜不再送。
    func testTheSourceWrapperSendsDayNightThroughTheLaneAndEverythingElseStraightThrough() async throws {
        let source = DayNightSource()
        let lane = lane(source, phoneSaid: true)
        let wrapped = MeteredSource(source, probe: ThroughputProbe(clock: VirtualClock()), dayNight: lane)
        await wrapped.inject(.keyframeRequest)
        XCTAssertEqual(source.otherEvents, 1, "别的回注不等源起来")
        await wrapped.inject(.nightMode(false))
        XCTAssertEqual(source.received, [], "昼夜等源起来")
        XCTAssertEqual(wrapped.receiverDayNight, false)

        let format = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        _ = try await wrapped.start(prefer: format, env: env)
        try await waitUntil("源起来之后送了接收端报的白天") { source.received == [false] }
        wrapped.phoneAppearanceChanged(isDark: true)
        await wrapped.inject(.nightMode(true))
        XCTAssertEqual(source.received, [false, true], "接收端报过了：手机的深色没有送")

        await wrapped.stop()
        await wrapped.inject(.nightMode(false))
        await wrapped.inject(.keyframeRequest)
        XCTAssertEqual(source.received, [false, true], "源停了之后昼夜不再送")
        XCTAssertEqual(source.otherEvents, 2)
    }

    /// 没给这条队的那一层和以前一样：接收端回注的昼夜原样给内容源。
    func testASourceWrapperWithoutTheLanePassesDayNightStraightThrough() async {
        let source = DayNightSource()
        let wrapped = MeteredSource(source, probe: ThroughputProbe(clock: VirtualClock()))
        await wrapped.inject(.nightMode(true))
        XCTAssertEqual(source.received, [true])
        XCTAssertNil(wrapped.receiverDayNight)
    }

    /// 内容源停了之后报来的不送；接收端的那种调用照样马上返回，不会被晾着。
    func testAfterTheSourceHasStoppedNothingMoreIsSent() async {
        let source = DayNightSource()
        let lane = lane(source, phoneSaid: true)
        lane.sourceStarted()
        await lane.receiverSays(night: false)
        lane.close()
        lane.phoneSays(dark: false)
        await lane.receiverSays(night: true)
        XCTAssertEqual(source.received, [true, false])
        XCTAssertEqual(lane.receiverSaid, true, "接收端报过什么照样记着")
    }
}
