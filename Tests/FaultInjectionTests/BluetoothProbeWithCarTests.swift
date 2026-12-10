import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 一条接在假车机上的蓝牙通道：写来的块交给车机，车机推回来的块报给拿着通道的那一方。先应「写完了」，
/// 再把车机的回答送到——真的蓝牙上也是这个先后。
private final class CarLink: BluetoothCarLink, @unchecked Sendable {
    private let car: VirtualEasyConnBluetoothCar
    private let lock = NSLock()
    private var receiver: (@Sendable (Data) -> Void)?
    private var chunks: [Data] = []
    private var closed = 0

    init(_ car: VirtualEasyConnBluetoothCar) {
        self.car = car
    }

    var written: [Data] { lock.withLock { chunks } }
    var closes: Int { lock.withLock { closed } }

    func deliver(to receiver: @escaping @Sendable (Data) -> Void) {
        lock.withLock { self.receiver = receiver }
    }

    func write(_ chunk: Data, done: @escaping @Sendable (Bool) -> Void) {
        let receiver = lock.withLock {
            chunks.append(chunk)
            return self.receiver
        }
        let pushed = car.written(chunk)
        done(true)
        pushed.forEach { receiver?($0) }
    }

    func close() {
        lock.withLock { closed += 1 }
    }
}

/// 夹在手机和假车机中间的一层：把「只有 `b364` 一条特征」的车机扮出来。手机写来的块拼成帧、内容变回明文，
/// 再照明文的帧交给假车机；假车机推回来的明文帧，内容变换之后再切块给手机。变不回来的帧丢掉（车机不理）。
private final class TransformingLink: BluetoothCarLink, @unchecked Sendable {
    private let inner: CarLink
    private let lock = NSLock()
    private var fromPhone = EasyConnBluetooth.Reassembler()
    private var fromCar = EasyConnBluetooth.Reassembler()
    private var receiver: (@Sendable (Data) -> Void)?
    private var chunks: [Data] = []

    init(_ inner: CarLink) {
        self.inner = inner
        inner.deliver { [weak self] in self?.pushed($0) }
    }

    var writtenByThePhone: [Data] { lock.withLock { chunks } }

    func deliver(to receiver: @escaping @Sendable (Data) -> Void) {
        lock.withLock { self.receiver = receiver }
    }

    func write(_ chunk: Data, done: @escaping @Sendable (Bool) -> Void) {
        let frames: [EasyConnBluetooth.Frame] = lock.withLock {
            chunks.append(chunk)
            return fromPhone.receive(chunk).compactMap { event in
                guard case .frame(let wire) = event else { return nil }
                return EasyConnBluetooth.decoded(wire, coding: .transformed)
            }
        }
        done(true)
        for frame in frames {
            guard let plain = EasyConnBluetooth.encode(frame) else { continue }
            for piece in EasyConnBluetooth.chunks(of: plain, maximumChunk: 20) { inner.write(piece) { _ in } }
        }
    }

    private func pushed(_ chunk: Data) {
        let (receiver, frames): ((@Sendable (Data) -> Void)?, [EasyConnBluetooth.Frame]) = lock.withLock {
            let frames = fromCar.receive(chunk).compactMap { event -> EasyConnBluetooth.Frame? in
                guard case .frame(let frame) = event else { return nil }
                return frame
            }
            return (self.receiver, frames)
        }
        for frame in frames {
            guard let wire = EasyConnBluetooth.encode(frame, coding: .transformed) else { continue }
            for piece in EasyConnBluetooth.chunks(of: wire, maximumChunk: 20) { receiver?(piece) }
        }
    }

    func close() { inner.close() }
}

/// 整条走一遍：亿连的蓝牙建网内核接成的脚本（`EasyConnBluetoothProbeScript`）→ 探测的跑法（`BluetoothProbeRun`）
/// → 假车机（`VirtualEasyConnBluetoothCar`，按我们实现的蓝牙建网协议应答）。只有字节，没有蓝牙。
final class BluetoothProbeWithCarTests: XCTestCase {
    private let notes = RecordingNotes()
    private let clock = VirtualClock()
    private let outcomes = Outcomes()

    private final class Outcomes: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [BluetoothProbeRun.Outcome] = []
        var list: [BluetoothProbeRun.Outcome] { lock.withLock { all } }
        func add(_ outcome: BluetoothProbeRun.Outcome) { lock.withLock { all.append(outcome) } }
    }

    private var story: [String] {
        notes.notes(about: BluetoothProbeRun.topic).map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 连上、开了通道、等过脚本要等的那一秒。
    private func probe(
        _ car: VirtualEasyConnBluetoothCar, requestsBuildNet: Bool, phoneType: Int = 1
    ) throws -> CarLink {
        let script = try XCTUnwrap(
            EasyConnBluetoothProbeScript.make(
                phoneType: phoneType, phoneID: "install-0001", requestsBuildNet: requestsBuildNet))
        let link = CarLink(car)
        let run = BluetoothProbeRun(script: script, notes: notes, clock: clock) { [outcomes] in
            outcomes.add($0)
        }
        run.attach(link)
        link.deliver { [run] in run.handle(.received($0)) }
        run.handle(.connecting)
        run.handle(.opened(maximumChunk: 20))
        XCTAssertTrue(link.written.isEmpty, "订上通知之后先等一秒，这一秒里什么都不写")
        clock.advance(by: .seconds(1))
        return link
    }

    func testByDefaultItOnlyAsksWhatTheCarCanDo() throws {
        let car = VirtualEasyConnBluetoothCar()
        let link = try probe(car, requestsBuildNet: false)
        XCTAssertEqual(car.received.map(\.command), [0x30], "只问能力；「请车机建网」没发")
        XCTAssertTrue(link.written.allSatisfy { $0.count <= 20 })
        XCTAssertEqual(
            outcomes.list, [.init(ending: .done, attempted: true, wrote: true, steps: 1, replies: 1)])
        XCTAssertEqual(link.closes, 1)
        let reply = try XCTUnwrap(story.first { $0.contains("state=reply") })
        XCTAssertTrue(
            reply.hasPrefix("step=0x30 state=reply command=0x30 status=supportFunction=3 fields="), reply)
        for name in ["pwd(", "uuid(", "supportFunction(", "blesdk("] {
            XCTAssertTrue(reply.contains(name), "\(name) 没记：\(reply)")
        }
        // 假车机在这一条里答的值（设备编号、口令）一个都不进记录。
        for line in story {
            XCTAssertFalse(line.contains("HU-0001-TEST"), line)
            XCTAssertFalse(line.contains("1234"), line)
            XCTAssertFalse(line.contains("install-0001"), line)
        }
        XCTAssertEqual(clock.pendingCount, 0)
    }

    func testAskedByNameItAlsoRequestsTheNetworkAndNotesTheNameButNotThePassword() throws {
        let car = VirtualEasyConnBluetoothCar()
        let link = try probe(car, requestsBuildNet: true)
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50])
        XCTAssertEqual(
            outcomes.list, [.init(ending: .done, attempted: true, wrote: true, steps: 2, replies: 2)],
            "建网的回答叫了停，但它答的正是最后一步：问完了")
        XCTAssertEqual(link.closes, 1)
        let reply = try XCTUnwrap(story.first { $0.contains("command=0x50") })
        XCTAssertTrue(reply.contains("ssid=CarAP-1234"), reply)
        XCTAssertTrue(reply.contains("carNetDeviceInfo.pwd(12)"), "密码只有长度：\(reply)")
        for line in story {
            XCTAssertFalse(line.contains("car-secret-1"), line)
            XCTAssertFalse(line.contains("02:00:00:00:12:34"), line)
        }
    }

    func testACarThatDoesNotSayItCanBuildANetworkIsNotAskedTo() throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.supportFunction = 1
        let car = VirtualEasyConnBluetoothCar(behavior)
        let link = try probe(car, requestsBuildNet: true)
        XCTAssertEqual(car.received.map(\.command), [0x30], "车机没说它支持建网：建网请求不发")
        XCTAssertEqual(
            outcomes.list, [.init(ending: .declined, attempted: true, wrote: true, steps: 0, replies: 1)])
        XCTAssertEqual(link.closes, 1)
    }

    func testAnAnswerThatDoesNotCheckOutEndsItWithoutAskingMore() throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.corruptsChecksum = true
        let car = VirtualEasyConnBluetoothCar(behavior)
        _ = try probe(car, requestsBuildNet: true)
        XCTAssertEqual(car.received.map(\.command), [0x30])
        XCTAssertTrue(outcomes.list.isEmpty, "读不懂的不当场收场：等满这一步的时限")
        clock.advance(by: .milliseconds(5_999))
        XCTAssertTrue(outcomes.list.isEmpty, "问能力等回答是 6 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(car.received.map(\.command), [0x30], "建网请求没发")
        XCTAssertEqual(outcomes.list.map(\.ending), [.unreadable])
        XCTAssertTrue(story.contains { $0.contains("malformed=1") }, story.joined(separator: "\n"))
    }

    /// 「请建网」没有单独的时限：车机一声不吭的，等到组网阶段的 30 秒到头（通道开了 1 秒之后才发的第一句，
    /// 这里的假通道不报「连上了」，从开了算）。
    func testACarThatNeverAnswersTheRequestIsLeftWhenTheWholeTimeIsUp() throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = []
        let car = VirtualEasyConnBluetoothCar(behavior)
        let link = try probe(car, requestsBuildNet: true)
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50])
        clock.advance(by: .milliseconds(28_999))
        XCTAssertTrue(outcomes.list.isEmpty)
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(
            outcomes.list, [.init(ending: .timedOut, attempted: true, wrote: true, steps: 1, replies: 1)])
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50], "到点只断开，不另发什么")
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 有的车机是这样：第一个「请建网」必先答「在办」（`status=-1`），同时去开热点；再问才给
    /// 名称密码。答「在办」当场再问，拿到结果收场。
    func testACarThatFirstSaysItIsWorkingOnItIsAskedAgainAndThenGivesTheNetwork() throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [-1, 1]
        let car = VirtualEasyConnBluetoothCar(behavior)
        let link = try probe(car, requestsBuildNet: true)
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50], "车机答了「在办」：不当场再问")
        XCTAssertTrue(outcomes.list.isEmpty)
        clock.advance(by: EasyConnBluetooth.buildNetAsksAgainAfter)
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50, 0x50], "隔 1 秒再问一遍")
        XCTAssertEqual(
            outcomes.list, [.init(ending: .done, attempted: true, wrote: true, steps: 2, replies: 3)])
        XCTAssertEqual(link.closes, 1)
        let replies = story.filter { $0.contains("command=0x50") }
        // 条数不对就到此为止：接着拿下标去取会让整个测试进程崩掉，这个包后面的用例一条都跑不了
        // （做改坏检查时就这样带没了一整个包）。
        guard replies.count == 2 else { return XCTFail("「请建网」的回答该记 2 笔：\(story)") }
        XCTAssertTrue(
            replies[0].contains("status=authPending") && replies[0].hasSuffix("again=1"), replies[0])
        XCTAssertTrue(replies[1].contains("status=needsPhoneToJoin"), replies[1])
        XCTAssertTrue(replies[1].contains("ssid=CarAP-1234"), replies[1])
        XCTAssertTrue(
            story.contains("step=0x50 state=asked times=2 pending=1"), story.joined(separator: "\n"))
        XCTAssertEqual(story.filter { $0.contains("state=sent") }.count, 2, "再问的那一遍不另记一笔「发了」")
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 对车机要轻：车机对「请建网」一直答「在办」——隔 1 秒问一遍，
    /// 等多久照车机那一头的时限：问到整件事 30 秒的时限为止，按「到点了」收场。写死的顶是 30 遍。
    func testACarThatKeepsSayingItIsWorkingOnItIsAskedOncePerSecondUntilTheThirtySecondsAreUp() throws {
        XCTAssertEqual(EasyConnBluetooth.buildNetAsksAgainAfter, .seconds(1))
        XCTAssertEqual(EasyConnBluetooth.buildNetAsksAtMost, 30)
        XCTAssertEqual(EasyConnBluetooth.groupingWithin, .seconds(30))
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [-1]
        let car = VirtualEasyConnBluetoothCar(behavior)
        let link = try probe(car, requestsBuildNet: true)
        let asked = { car.received.filter { $0.command == 0x50 }.count }
        XCTAssertEqual(asked(), 1)
        for expected in 2...8 {
            clock.advance(by: .milliseconds(999))
            XCTAssertEqual(asked(), expected - 1, "不到 1 秒：不问")
            clock.advance(by: .milliseconds(1))
            XCTAssertEqual(asked(), expected, "满 1 秒：第 \(expected) 遍")
        }
        XCTAssertTrue(outcomes.list.isEmpty, "问了 8 遍还在办：接着问，不收场")
        // 一直问到整件事的时限：按「到点了」收场，之后一遍都不再问。问的遍数不超过那个顶。
        clock.advance(by: .seconds(30))
        XCTAssertEqual(outcomes.list.map(\.ending), [.timedOut])
        XCTAssertEqual(link.closes, 1)
        let total = asked()
        XCTAssertGreaterThan(total, 20, "一秒一遍问了二十多秒")
        XCTAssertLessThanOrEqual(total, EasyConnBluetooth.buildNetAsksAtMost)
        clock.advance(by: .seconds(30))
        XCTAssertEqual(asked(), total, "收场之后一遍都不再问")
        // 界面上等车机的那一句里写的秒数就是这个时限。
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let copy = try String(
            contentsOf: repository.appendingPathComponent("Sources/Presentation/CastCopy.swift"),
            encoding: .utf8)
        let seconds = EasyConnBluetooth.groupingWithin.nanos / 1_000_000_000
        XCTAssertTrue(
            copy.contains(
                "pick(\"车机正在准备热点，最多等 \(seconds) 秒\", "
                    + "\"The car is preparing its hotspot (up to \(seconds) seconds)\")"))
    }

    /// 车机说认证没过（`status=-2`）：是结果，不再问，收场。（没激活的车机是这一种；我们不做激活，只记下来。）
    func testACarThatSaysTheAuthorisationFailedIsNotAskedAgain() throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [-2, 1]
        let car = VirtualEasyConnBluetoothCar(behavior)
        _ = try probe(car, requestsBuildNet: true)
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50])
        XCTAssertEqual(outcomes.list.map(\.ending), [.done])
        XCTAssertTrue(story.contains { $0.contains("status=authFailed") }, story.joined(separator: "\n"))
    }

    /// 三种摆法：一条特征又写又通知（明文）；一条写、一条通知（明文）；只有另一条特征、又写又通知（内容另经
    /// 一层变换，写和通知都在它上面）。特征不全的不做。几种都凑得成时的次序：先 `b364`。
    func testWhichCharacteristicsAreUsed() {
        let b362 = EasyConnBluetooth.characteristicB362
        let b363 = EasyConnBluetooth.characteristicB363
        let b364 = EasyConnBluetooth.characteristicB364
        let choose = EasyConnBluetoothProbeScript.channels
        XCTAssertEqual(
            choose([.init(id: b362.lowercased(), writable: true, notifies: true)]),
            BluetoothLinkChannels(writes: b362, notifies: b362))
        XCTAssertEqual(
            choose([.init(id: b363, writable: true), .init(id: b364, notifies: true)]),
            BluetoothLinkChannels(writes: b363, notifies: b364))
        XCTAssertEqual(
            choose([.init(id: b364.lowercased(), writable: true, notifies: true)]),
            BluetoothLinkChannels(writes: b364, notifies: b364), "只有 b364 的那一种：写和通知都在它上面")
        XCTAssertEqual(
            choose([
                .init(id: b362, writable: true, notifies: true), .init(id: b363, writable: true),
                .init(id: b364, writable: true, notifies: true),
            ]), BluetoothLinkChannels(writes: b364, notifies: b364), "三条都在：优先挑 b364")
        XCTAssertNil(choose([.init(id: b363, writable: true)]), "没有能订通知的")
        XCTAssertNil(
            choose([.init(id: "0000FFF1-0000-1000-8000-00805F9B34FB", writable: true, notifies: true)]))
        XCTAssertNil(choose([]))
    }

    /// 只有 `b364` 一条特征的车机（有的车机应用是这样）：连上、看到这种摆法之后，问的那一句和读回答都过
    /// 那一层变换。假车机还是那一台（它只认明文），中间夹一层把两个方向各变一次——所以这一条看的是「脚本定下
    /// 摆法之后，写出去的是变换过的、读回来的变得回来」；变换本身对不对由 `EasyConnBluetoothLinkTests` 的样例钉着。
    func testACarWithOnlyTheOneCharacteristicIsAskedThroughTheTransform() throws {
        let script = try XCTUnwrap(
            EasyConnBluetoothProbeScript.make(phoneType: 1, phoneID: "install-0001", requestsBuildNet: true))
        let b364 = EasyConnBluetooth.characteristicB364
        // 平台那一层连上之后先问脚本用哪两条特征：这一下定了摆法。
        XCTAssertEqual(
            script.channels?([.init(id: b364, readable: true, writable: true, notifies: true)]),
            BluetoothLinkChannels(writes: b364, notifies: b364))
        let car = VirtualEasyConnBluetoothCar()
        let link = TransformingLink(CarLink(car))
        let run = BluetoothProbeRun(script: script, notes: notes, clock: clock) { [outcomes] in
            outcomes.add($0)
        }
        run.attach(link)
        link.deliver { [run] in run.handle(.received($0)) }
        run.handle(.connecting)
        run.handle(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(1))

        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50], "假车机读到的是变回来之后的两句")
        XCTAssertEqual(
            outcomes.list, [.init(ending: .done, attempted: true, wrote: true, steps: 2, replies: 2)])
        // 手机写出去的头一帧不是明文：内容里找不到 phoneID，变回来才有。
        let written = link.writtenByThePhone.reduce(Data(), +)
        XCTAssertNil(written.range(of: Data("install-0001".utf8)), "上线的内容应该是变换过的")
        var reassembler = EasyConnBluetooth.Reassembler()
        guard case .frame(let first)? = reassembler.receive(written).first else { return XCTFail("没成帧") }
        let asked = try XCTUnwrap(EasyConnBluetooth.decoded(first, coding: .transformed))
        XCTAssertNotNil(asked.payload.range(of: Data("install-0001".utf8)))
        XCTAssertTrue(link.writtenByThePhone.allSatisfy { $0.count <= 20 })
        // 回答读得懂：能力位、热点名称都在；密码只有长度。
        XCTAssertTrue(
            story.contains { $0.hasPrefix("step=0x30 state=reply command=0x30 status=supportFunction=3") },
            "\(story)")
        let built = try XCTUnwrap(story.first { $0.hasPrefix("step=0x50 state=reply") })
        XCTAssertTrue(built.contains("ssid=CarAP-1234"), built)
        for line in story { XCTAssertFalse(line.contains("car-secret-1"), line) }
    }

    /// 同一台车机，脚本没被告知是这种摆法（照明文写）：车机那头读不成，等不到回答。——所以摆法一定要在连上
    /// 之后由 `channels` 定下来，不能省。
    func testWithoutSettlingTheLayoutThePlainQuestionIsNotUnderstoodThroughTheTransform() throws {
        let script = try XCTUnwrap(EasyConnBluetoothProbeScript.make(phoneType: 1, phoneID: "install-0001"))
        let car = VirtualEasyConnBluetoothCar()
        let link = TransformingLink(CarLink(car))
        let run = BluetoothProbeRun(script: script, notes: notes, clock: clock) { [outcomes] in
            outcomes.add($0)
        }
        run.attach(link)
        link.deliver { [run] in run.handle(.received($0)) }
        run.handle(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(1))
        XCTAssertTrue(car.received.isEmpty, "明文的那一帧过不了变换那一层")
        clock.advance(by: .seconds(6))
        XCTAssertEqual(outcomes.list.map(\.ending), [.noReply])
    }

    /// 哪一条回答算答了哪一步：命令号和问的那一句一样的才算。车机自己推来的别的（比如它的地址 `0x53`）不算，
    /// 不然等着能力的那一步会被它顶过去，紧跟着就把下一句发了。
    func testOnlyTheAnswerToTheQuestionAskedMovesItOn() throws {
        let script = try XCTUnwrap(
            EasyConnBluetoothProbeScript.make(phoneType: 1, phoneID: "install-0001", requestsBuildNet: true))
        XCTAssertEqual(script.steps.map(\.name), ["0x30", "0x50"])
        XCTAssertEqual(script.steps.map(\.waitsBefore), [.seconds(1), .milliseconds(0)])
        XCTAssertEqual(script.steps.map(\.repliesWithin), [.seconds(6), .seconds(30)])
        XCTAssertEqual(
            script.steps.map(\.asksAgainAfter), [.milliseconds(0), .seconds(1)], "「请建网」隔 1 秒再问")
        XCTAssertEqual(script.steps.map(\.asksAtMost), [nil, 30], "「请建网」连头一遍最多问 30 遍")
        XCTAssertEqual(script.wholeWithin, .seconds(30), "整件事 30 秒，从蓝牙连上算")
        let first = try XCTUnwrap(script.steps[0].answeredBy)
        XCTAssertTrue(first(BluetoothProbeReply(command: "0x30")))
        XCTAssertFalse(first(BluetoothProbeReply(command: "0x53")))
        XCTAssertFalse(first(BluetoothProbeReply(command: "0x50")))
        let second = try XCTUnwrap(script.steps[1].answeredBy)
        XCTAssertTrue(second(BluetoothProbeReply(command: "0x50")))
        XCTAssertFalse(second(BluetoothProbeReply(command: "0x30")))
    }

    func testAPhoneIdentifierTooLongToFitMeansNoScript() {
        XCTAssertNil(
            EasyConnBluetoothProbeScript.make(phoneType: 1, phoneID: String(repeating: "x", count: 300)))
    }
}
