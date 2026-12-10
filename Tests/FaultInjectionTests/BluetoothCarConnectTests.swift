import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 「蓝牙听到车机 → 用户点一下 → 连上、请车机准备热点 → 拿到名称密码 → 交给投屏」（`BluetoothCarConnector`），
/// 对着亿连的真脚本（`EasyConnBluetoothProbeScript`）和假车机（`VirtualEasyConnBluetoothCar`）整条走。
/// 只有字节，没有蓝牙。
final class BluetoothCarConnectTests: XCTestCase {
    /// 接在假车机上的通道：记下开始没开始、关了几次；写来的块交给车机，车机推回来的块报给拿着它的那一方。
    private final class CarLink: BluetoothCarLink, @unchecked Sendable {
        private let car: VirtualEasyConnBluetoothCar
        private let lock = NSLock()
        private var report: (@Sendable (BluetoothCarLinkEvent) -> Void)?
        private var begun = false
        private var closed = 0
        private var kept = 0

        init(_ car: VirtualEasyConnBluetoothCar) { self.car = car }

        var started: Bool { lock.withLock { begun } }
        var closes: Int { lock.withLock { closed } }
        /// 被告知「这条连接留着」几次（`BluetoothCarLink.keep()`）。
        var keeps: Int { lock.withLock { kept } }

        func reports(to report: @escaping @Sendable (BluetoothCarLinkEvent) -> Void) {
            lock.withLock { self.report = report }
        }
        func start() { lock.withLock { begun = true } }
        func send(_ event: BluetoothCarLinkEvent) { lock.withLock { report }?(event) }

        func write(_ chunk: Data, done: @escaping @Sendable (Bool) -> Void) {
            let pushed = car.written(chunk)
            done(true)
            pushed.forEach { send(.received($0)) }
        }

        func close() { lock.withLock { closed += 1 } }
        func keep() {
            let then = lock.withLock { () -> (@Sendable () -> Void)? in
                kept += 1
                return whenKept
            }
            then?()
        }

        /// 被告知「留着」的那一下顺手做的事：拿它摆「收场的那一下正好别的事先到了」。
        private var whenKept: (@Sendable () -> Void)?
        func onKeep(_ then: @escaping @Sendable () -> Void) { lock.withLock { whenKept = then } }
    }

    /// 投屏那一头的替身：记下交来的车名和热点；可以先按住不返回（看「交给投屏」那一步）。
    private final class Casts: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [(name: String?, network: BluetoothCarNetwork)] = []
        private let (releases, release) = AsyncStream<Void>.makeStream()
        var holds = false
        /// 投屏那一头接不接。
        var takes = true
        /// 不接的时候答的是哪一种：单是没接，还是「已经有一次投屏了」。
        var refusal = BluetoothCarCastAnswer.notTaken

        var all: [(name: String?, network: BluetoothCarNetwork)] { lock.withLock { received } }

        func cast(_ name: String?, _ network: BluetoothCarNetwork) async -> BluetoothCarCastAnswer {
            let holding = lock.withLock { () -> Bool in
                received.append((name, network))
                return holds
            }
            if holding { for await _ in releases { break } }
            return takes ? .taken : refusal
        }

        /// 等到交来过一次。
        /// 等投屏那一头被叫到：等不到就红（不卡死——把连接器改坏了的时候这里该是一条红，不是一遍超时）。
        func waitForOne(file: StaticString = #filePath, line: UInt = #line) async throws {
            try await waitUntil("投屏那一头被叫到", file: file, line: line) { self.all.count >= 1 }
        }
        func letGo() { release.yield() }
    }

    private final class Links: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [CarLink] = []
        var all: [CarLink] { lock.withLock { made } }
        func add(_ link: CarLink) { lock.withLock { made.append(link) } }
        /// 每建一条通道，交来的脚本里点的是哪一台（`BluetoothProbeScript.only`；没点名为 nil）。
        private var named: [BluetoothCarMarks?] = []
        var onlys: [BluetoothCarMarks?] { lock.withLock { named } }
        /// 同一下交来的「这几台不是它」（`BluetoothProbeScript.notThese`）、许不许退（`mayStandIn`）。
        private var excluded: [[BluetoothCarMarks]] = []
        private var standIns: [Bool] = []
        var notThese: [[BluetoothCarMarks]] { lock.withLock { excluded } }
        var mayStandIn: [Bool] { lock.withLock { standIns } }
        func opened(
            only marks: BluetoothCarMarks?, notThese others: [BluetoothCarMarks] = [], mayStandIn: Bool = true
        ) {
            lock.withLock {
                named.append(marks)
                excluded.append(others)
                standIns.append(mayStandIn)
            }
        }
    }

    /// 连接器叫「把刚开始的那一次投屏停掉」叫了几次。
    private final class Stops: @unchecked Sendable {
        private let lock = NSLock()
        private var times = 0
        var count: Int { lock.withLock { times } }
        func add() { lock.withLock { times += 1 } }
    }

    /// 系统给后台时间的替身（`BluetoothCarConnector.BackgroundTime`）：给不给由用例说；要过几次、还回来几次记着；
    /// 「时间快用完了」由用例来叫。
    private final class BackgroundTimes: @unchecked Sendable {
        private let lock = NSLock()
        private var granting = true
        private var asked = 0
        private var askedOffMain = 0
        private var returned = 0
        private var expiring: (@Sendable () -> Void)?

        var requests: Int { lock.withLock { asked } }
        /// 其中几次不是在主线程上来要的。
        var requestsOffTheMainThread: Int { lock.withLock { askedOffMain } }
        var ends: Int { lock.withLock { returned } }
        func refuse() { lock.withLock { granting = false } }

        func request(_ expiring: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
            let onMain = Thread.isMainThread
            let granted = lock.withLock { () -> Bool in
                asked += 1
                if !onMain { askedOffMain += 1 }
                if granting { self.expiring = expiring }
                return granting
            }
            guard granted else { return nil }
            return { [self] in lock.withLock { returned += 1 } }
        }

        func expire() { lock.withLock { expiring }?() }
    }

    private let stops = Stops()
    private let background = BackgroundTimes()
    private let notes = RecordingNotes()
    private let clock = VirtualClock()
    private let casts = Casts()
    private let links = Links()

    private var story: [String] {
        notes.notes(about: BluetoothCarConnector.topic).map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// - Parameter gap: 两回连接之间至少隔多久。平常的用例给 0（它们一没成就接着再点，看的是别的事）；
    ///   隔不隔在 `testASecondAttemptWaitsUntilTheGapHasPassed` 里看。
    private func connector(
        _ car: VirtualEasyConnBluetoothCar, scripts: Bool = true, bluetooth: Bool = true,
        gap: TimeSpan = .milliseconds(0), limits: BluetoothProbeRun.Limits = BluetoothProbeRun.Limits(),
        asShipped: Bool = false, marks: (any KeyValueStore)? = nil
    ) -> BluetoothCarConnector {
        // `asShipped`：时限、间隔都不给，用连接器自己默认的——App 的组合根就是这样建它的。
        if asShipped {
            return BluetoothCarConnector(
                makeScript: { answered in
                    EasyConnBluetoothProbeScript.make(
                        phoneType: 1, phoneID: "install-0001", requestsBuildNet: true, answered: answered)
                },
                openLink: { [links] _, events in
                    let link = CarLink(car)
                    link.reports(to: events)
                    links.add(link)
                    return .init(link: link, start: { link.start() })
                },
                cast: { [casts] name, network in await casts.cast(name, network) },
                stopCast: { [stops] in stops.add() },
                backgroundTime: { [background] expiring in background.request(expiring) }, notes: notes,
                clock: clock)
        }
        return BluetoothCarConnector(
            makeScript: { answered in
                guard scripts else { return nil }
                return EasyConnBluetoothProbeScript.make(
                    phoneType: 1, phoneID: "install-0001", requestsBuildNet: true, answered: answered)
            },
            openLink: { [links] script, events in
                guard bluetooth else { return nil }
                links.opened(only: script.only, notThese: script.notThese, mayStandIn: script.mayStandIn)
                let link = CarLink(car)
                link.reports(to: events)
                links.add(link)
                return .init(link: link, start: { link.start() })
            },
            cast: { [casts] name, network in await casts.cast(name, network) },
            stopCast: { [stops] in stops.add() },
            backgroundTime: { [background] expiring in background.request(expiring) },
            notes: notes, clock: clock, limits: limits, gapBetweenAttempts: gap, marksStore: marks)
    }

    private func now(_ connector: BluetoothCarConnector) async -> BluetoothCarConnection {
        await Self.current(connector)
    }

    private static func current(_ connector: BluetoothCarConnector) async -> BluetoothCarConnection {
        for await state in connector.connections() { return state }
        return .none
    }

    /// 等连接器到某个样子：等不到就红，不卡死。
    private func wait(
        _ connector: BluetoothCarConnector, _ what: String, file: StaticString = #filePath,
        line: UInt = #line,
        until matches: @escaping @Sendable (BluetoothCarConnection) -> Bool
    ) async throws {
        try await waitUntil(what, file: file, line: line) { matches(await Self.current(connector)) }
    }

    /// 听到、点了、连上、开了通道、等过脚本要等的那一秒（这之后车机的回答当场就到）。
    private func askedAfterHearing(_ connector: BluetoothCarConnector) async throws -> CarLink {
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)
        XCTAssertTrue(link.started)
        link.send(.connecting)
        link.send(.connected)
        link.send(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(1))
        return link
    }

    // MARK: 用户点之前

    func testHearingTheCarTouchesNothingUntilTheUserAsks() async {
        let car = VirtualEasyConnBluetoothCar()
        let connector = connector(car)
        let before = await now(connector)
        XCTAssertEqual(before, .none)

        connector.heard(name: "宽屏车机")
        let heard = await now(connector)
        XCTAssertEqual(heard, .heard(name: "宽屏车机"))
        XCTAssertTrue(links.all.isEmpty, "没点之前不建通道、不连车机")
        XCTAssertTrue(car.received.isEmpty)
        XCTAssertTrue(story.isEmpty)

        // 没带名字的那一包不把先前听到的名字冲掉。
        connector.heard(name: nil)
        let still = await now(connector)
        XCTAssertEqual(still, .heard(name: "宽屏车机"))

        // 这一段没再听到：那一行收起来，换成「没听到」；这时候点什么都不做。
        connector.noLongerHeard()
        let gone = await now(connector)
        XCTAssertEqual(gone, .notHeard(stillListening: true))
        await connector.connect()
        XCTAssertTrue(links.all.isEmpty)
        // 车机已经在网络上找到了：什么都不说了；这时候点也什么都不做。
        connector.dismiss()
        let nothing = await now(connector)
        XCTAssertEqual(nothing, BluetoothCarConnection.none)
        await connector.connect()
        XCTAssertTrue(links.all.isEmpty)
    }

    // MARK: 点名连哪一台

    /// 控制器先说了「这一回只连这一台」：交给通道的脚本里带着那一台的记号（通道只认它，旁边另有一台车机在广播
    /// 也不连），记录里多一个 `named=1`。只管紧接着的那一回——下一回不说就不点名；两样记号都空着的不算点名；
    /// 说了、那一回却没起来（正在办）的，那一声也用掉了，不留到再下一回。
    func testAnAskAimedAtOneCarTellsTheLinkWhichAndOnlyForThatAsk() async throws {
        let car = VirtualEasyConnBluetoothCar()
        let connector = connector(car)
        let marks = BluetoothCarMarks(advertisement: "sha256:11223344", device: "sha256:0a1b2c3d")
        let links = links
        func opened(_ count: Int) async throws {
            for _ in 0..<400 where links.onlys.count < count {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(links.onlys.count, count)
        }

        connector.aim(at: marks)
        await connector.connectEvenIfNotHeard()
        try await opened(1)
        XCTAssertEqual(links.onlys, [marks])
        XCTAssertEqual(story.first, "state=started heard=0 named=1")

        // 办着的时候又说了一声、又叫了一回：那一回没起来，那一声用掉了。
        connector.aim(at: marks)
        await connector.connectEvenIfNotHeard()
        await connector.cancel()
        await connector.connectEvenIfNotHeard()
        try await opened(2)
        XCTAssertEqual(links.onlys.last, .some(nil), "没说的那一回不点名")
        XCTAssertEqual(story.filter { $0.hasPrefix("state=started") }.last, "state=started heard=0")
        await connector.cancel()

        connector.aim(at: BluetoothCarMarks())
        await connector.connectEvenIfNotHeard()
        try await opened(3)
        XCTAssertEqual(links.onlys.last, .some(nil), "两样都空着：不算点名")
        await connector.cancel()
    }

    /// 点了名的那一回连同「别的记着的车机的记号」一起交给通道（退路要它）。通道连上的不是记号对得上的那一台——
    /// 它走了退路——记一笔 `state=stood_in`；连上的就是点名的那一台不记，没点名的那一回也不记。
    func testConnectingToACarOtherThanTheOneNamedIsRecordedAsAStandIn() async throws {
        let named = BluetoothCarMarks(advertisement: "sha256:11223344", device: "sha256:0a1b2c3d")
        let another = BluetoothCarMarks(device: "sha256:aaaa0000")
        let changed = BluetoothCarMarks(advertisement: "sha256:eeee0000", device: "sha256:ffff0000")
        var stoodIn: Int { story.filter { $0 == "state=stood_in" }.count }
        func reach(_ marks: BluetoothCarMarks, aimed: Bool) async throws {
            let connector = connector(VirtualEasyConnBluetoothCar())
            let opened = links.all.count
            if aimed { connector.aim(at: named, notThese: [another]) }
            await connector.connectEvenIfNotHeard()
            let links = links
            for _ in 0..<400 where links.all.count == opened {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let link = try XCTUnwrap(links.all.last)
            link.send(.connecting)
            link.send(.identified(marks))
            await connector.cancel()
        }
        try await reach(changed, aimed: true)
        XCTAssertEqual(links.onlys.last, .some(named))
        XCTAssertEqual(links.notThese.last, [another])
        XCTAssertEqual(stoodIn, 1, "点了名、连上的不是它")
        try await reach(BluetoothCarMarks(device: "sha256:0a1b2c3d"), aimed: true)
        XCTAssertEqual(stoodIn, 1, "连上的就是点名的那一台（设备对得上）")
        try await reach(changed, aimed: false)
        XCTAssertEqual(links.notThese.last, [], "没点名：不带「这几台不是它」")
        XCTAssertEqual(stoodIn, 1, "没点名的那一回不记")
        XCTAssertEqual(links.mayStandIn, [true, true, true], "不另说的都许退")

        // 控制器自己去的那一回说了「不许退」：照样点名，交给通道的脚本里带着这一句。
        let strict = connector(VirtualEasyConnBluetoothCar())
        strict.aim(BluetoothCarAim(only: named, notThese: [another], mayStandIn: false))
        await strict.connectEvenIfNotHeard()
        let recorded = links
        for _ in 0..<400 where recorded.mayStandIn.count < 4 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(recorded.onlys.last, .some(named))
        XCTAssertEqual(recorded.mayStandIn.last, false)
        await strict.cancel()
    }

    /// 点了名的那一回，通道听到的每一台怎么算、听的工夫到头退不退（`BluetoothNamedCar`）：点名的那一台没听到、
    /// 像车机的恰好听到一台、它又不是另一台记着的车——才退到它。
    func testANamedAskFallsBackOnlyToTheSingleStrangerHeard() {
        let named = BluetoothCarMarks(advertisement: "sha256:11223344", device: "sha256:0a1b2c3d")
        let another = BluetoothCarMarks(advertisement: "sha256:bbbb0000", device: "sha256:aaaa0000")
        func fresh() -> BluetoothNamedCar { BluetoothNamedCar(only: named, notThese: [another, named]) }

        // 记号变了的那一台：认不出，恰好一台 → 退到它。不像车机的不算一台。
        var car = fresh()
        XCTAssertNil(car.standIn, "什么都没听到")
        XCTAssertEqual(
            car.heard(key: "k1", device: "sha256:ffff0000", advertisement: nil, looksLikeCar: true), .stranger
        )
        XCTAssertEqual(
            car.heard(key: "k9", device: "sha256:99990000", advertisement: nil, looksLikeCar: false),
            .stranger)
        XCTAssertEqual(
            car.heard(key: "k1", device: "sha256:ffff0000", advertisement: nil, looksLikeCar: true), .stranger
        )
        XCTAssertEqual(car.standIn, "k1")
        XCTAssertFalse(car.heardTheOne)

        // 像车机的认不出的不止一台：不退。
        XCTAssertEqual(
            car.heard(key: "k2", device: "sha256:eeee0000", advertisement: nil, looksLikeCar: true), .stranger
        )
        XCTAssertNil(car.standIn)

        // 另一台记着的车在旁边：不连它，也不退。
        car = fresh()
        XCTAssertEqual(
            car.heard(key: "k3", device: "sha256:aaaa0000", advertisement: nil, looksLikeCar: true),
            .anotherCarWeKnow)
        XCTAssertNil(car.standIn)
        _ = car.heard(key: "k1", device: "sha256:ffff0000", advertisement: nil, looksLikeCar: true)
        XCTAssertNil(car.standIn, "另一台记着的车在：恰好一台认不出的也不退")

        // 广播那一串晚到：先当成认不出的，对上另一台记着的车之后改过来。
        car = fresh()
        _ = car.heard(key: "k4", device: "sha256:cccc0000", advertisement: nil, looksLikeCar: true)
        XCTAssertEqual(car.standIn, "k4")
        XCTAssertEqual(
            car.heard(
                key: "k4", device: "sha256:cccc0000", advertisement: "sha256:bbbb0000", looksLikeCar: true),
            .anotherCarWeKnow)
        XCTAssertNil(car.standIn)

        // 不许退的那一回（控制器自己去的）：恰好一台认不出的也不退。
        car = BluetoothNamedCar(only: named, notThese: [another], mayStandIn: false)
        XCTAssertEqual(
            car.heard(key: "k1", device: "sha256:ffff0000", advertisement: nil, looksLikeCar: true), .stranger
        )
        XCTAssertNil(car.standIn)

        // 听到了点名的那一台：不退（它在，该连的是它）。
        car = fresh()
        _ = car.heard(key: "k1", device: "sha256:ffff0000", advertisement: nil, looksLikeCar: true)
        XCTAssertEqual(
            car.heard(
                key: "k5", device: "sha256:dddd0000", advertisement: "sha256:11223344", looksLikeCar: true),
            .theOne)
        XCTAssertTrue(car.heardTheOne)
        XCTAssertNil(car.standIn)
    }

    /// 蓝牙里的这一台是不是记号说的那一台：设备的摘要、广播里那一串的摘要，对上一样就是；哪一样空着的那一样
    /// 不算对上。
    func testMarksMatchByDeviceOrByAdvertisementAndNeverByAnEmptyOne() {
        let marks = BluetoothCarMarks(advertisement: "sha256:11223344", device: "sha256:0a1b2c3d")
        XCTAssertTrue(marks.matches(device: "sha256:0a1b2c3d", advertisement: nil))
        XCTAssertTrue(marks.matches(device: "sha256:ffffffff", advertisement: "sha256:11223344"))
        XCTAssertFalse(marks.matches(device: "sha256:ffffffff", advertisement: "sha256:eeeeeeee"))
        XCTAssertFalse(marks.matches(device: nil, advertisement: nil))
        XCTAssertFalse(BluetoothCarMarks().matches(device: nil, advertisement: nil), "空的对空的不算对上")
        XCTAssertFalse(BluetoothCarMarks().namesACar)
        XCTAssertTrue(BluetoothCarMarks(device: "sha256:0a1b2c3d").namesACar)
        let byDevice = BluetoothCarMarks(device: "sha256:0a1b2c3d")
        XCTAssertFalse(byDevice.matches(device: "sha256:ffffffff", advertisement: nil))
    }

    // MARK: 听了一阵没听到

    private var unheard: [String] {
        notes.notes(about: BluetoothCarConnector.unheardTopic).map { note in
            "\(note["state"] ?? "") parts=\(note["parts"] ?? "") seconds=\(note["seconds"] ?? "")"
        }
    }

    /// 整整听了一段没有像车机的：从「没什么可说」变成「没听到、还在听」，记一笔从哪一段起没听到的；之后每多一段
    /// 不再记。后来听到了：变成「听到了」，记一笔一共等了几段、多少秒。
    func testAWholePartWithoutTheCarSaysNotHeardAndHearingItLaterShowsTheCar() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        let before = await now(connector)
        XCTAssertEqual(before, BluetoothCarConnection.none, "还没听满一段：没什么可说")
        XCTAssertEqual(unheard, [])

        connector.noLongerHeard()
        let first = await now(connector)
        XCTAssertEqual(first, .notHeard(stillListening: true))
        XCTAssertEqual(unheard, ["began parts=1 seconds=15"])
        connector.listening()
        connector.noLongerHeard()
        connector.noLongerHeard(afterListening: 10)
        let third = await now(connector)
        XCTAssertEqual(third, .notHeard(stillListening: true))
        XCTAssertEqual(unheard, ["began parts=1 seconds=15"], "后面几段不再各记一笔")

        connector.heard(name: "宽屏车机")
        let heard = await now(connector)
        XCTAssertEqual(heard, .heard(name: "宽屏车机"))
        XCTAssertEqual(unheard, ["began parts=1 seconds=15", "heard parts=3 seconds=40"])

        // 听到之后又有一段没听到：从头算。
        connector.noLongerHeard()
        let again = await now(connector)
        XCTAssertEqual(again, .notHeard(stillListening: true))
        XCTAssertEqual(unheard.last, "began parts=1 seconds=15")
        XCTAssertEqual(unheard.count, 3)
        XCTAssertTrue(story.isEmpty, "只是听，没有碰车机：`ble.connect` 一笔都没有")
    }

    /// 这一轮听完了还没听到：变成「没听到、不再听了」，记一笔一共听了几段、多少秒。又起听一段：回到「还在听」，
    /// 段数从头算。一轮里听到过、或者一段都没听满的，听完了什么都不变、不记。
    func testWhenTheRoundIsOverItSaysTheAppNoLongerListensUntilItListensAgain() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        connector.stoppedListening()
        let untouched = await now(connector)
        XCTAssertEqual(untouched, BluetoothCarConnection.none, "一段都没听满：没什么可说")
        XCTAssertEqual(unheard, [])

        for _ in 0..<8 { connector.noLongerHeard() }
        connector.stoppedListening()
        let over = await now(connector)
        XCTAssertEqual(over, .notHeard(stillListening: false))
        XCTAssertEqual(unheard, ["began parts=1 seconds=15", "ended parts=8 seconds=120"])
        connector.stoppedListening()
        XCTAssertEqual(unheard.count, 2, "收尾只记一次")
        await connector.connect()
        XCTAssertTrue(links.all.isEmpty, "没听到的时候点什么都不做")

        connector.listening()
        let listening = await now(connector)
        XCTAssertEqual(listening, .notHeard(stillListening: true), "又起听了一段")
        connector.noLongerHeard()
        XCTAssertEqual(unheard.last, "began parts=1 seconds=15", "新的一轮从头算")

        // 这一轮里听到了车机：听完了那一行还在，不变成「没听到」。
        connector.heard(name: "宽屏车机")
        connector.stoppedListening()
        let kept = await now(connector)
        XCTAssertEqual(kept, .heard(name: "宽屏车机"))
        XCTAssertEqual(unheard.last, "heard parts=1 seconds=15")
        connector.listening()
        let same = await now(connector)
        XCTAssertEqual(same, .heard(name: "宽屏车机"), "「又在听了」只动「没听到、不再听了」的那一种")
    }

    /// 用不着蓝牙这条路了（网络上找到车机了、照平常那样开投了、退到后台了）：「没听到」收起来，不另记；
    /// 之后再有一段没听到，从头算。
    func testNotHeardIsClearedWhenBluetoothIsNoLongerNeeded() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        let clears: [(String, (BluetoothCarConnector) -> Void)] = [
            ("网络上找到车机了", { $0.dismiss() }), ("开投了", { $0.castBegan() }),
            ("退到后台了", { $0.leftForeground() }),
        ]
        for (what, clear) in clears {
            connector.noLongerHeard()
            connector.noLongerHeard()
            let shown = await now(connector)
            XCTAssertEqual(shown, .notHeard(stillListening: true), what)
            clear(connector)
            let cleared = await now(connector)
            XCTAssertEqual(cleared, BluetoothCarConnection.none, what)
            connector.stoppedListening()
            let stays = await now(connector)
            XCTAssertEqual(stays, BluetoothCarConnection.none, "\(what)：收起来之后这一轮听完了也不再说")
        }
        XCTAssertEqual(unheard, Array(repeating: "began parts=1 seconds=15", count: 3))
        XCTAssertTrue(story.isEmpty)
    }

    /// 用户点了、正在办的时候一段没听到：不打断；没成的那一句也留着（它比「没听到」要紧——用户刚点过）。
    func testNotHearingDoesNotReplaceWorkOrAFailure() async throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [-2]
        let connector = connector(VirtualEasyConnBluetoothCar(behavior))
        connector.heard(name: "宽屏车机")
        await connector.connect()
        connector.noLongerHeard()
        let working = await now(connector)
        XCTAssertEqual(working, .working(.reaching))
        connector.stoppedListening()
        let stillWorking = await now(connector)
        XCTAssertEqual(stillWorking, .working(.reaching))

        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(1))
        let failed = await now(connector)
        XCTAssertEqual(failed, .failed(.carRefused))
        connector.noLongerHeard()
        connector.stoppedListening()
        connector.listening()
        let kept = await now(connector)
        XCTAssertEqual(kept, .failed(.carRefused))
    }

    // MARK: 整条走通

    /// 有的车机是这样：第一个「请建网」先答「在办」，再问才给名称密码。拿到之后交给投屏，那一行收起来。
    func testTheWholeWayFromHeardToHandedToTheCast() async throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [-1, 1]
        let car = VirtualEasyConnBluetoothCar(behavior)
        let connector = connector(car)
        casts.holds = true

        connector.heard(name: "宽屏车机")
        await connector.connect()
        let reaching = await now(connector)
        XCTAssertEqual(reaching, .working(.reaching))
        let link = try XCTUnwrap(links.all.last)
        XCTAssertTrue(link.started)
        XCTAssertTrue(car.received.isEmpty, "通道还没开，什么都没写")

        link.send(.connecting)
        link.send(.connected)
        let stillReaching = await now(connector)
        XCTAssertEqual(stillReaching, .working(.reaching), "连上了还要找服务、订通知（等配对也在这里）")
        link.send(.opened(maximumChunk: 20))
        let asking = await now(connector)
        XCTAssertEqual(asking, .working(.asking))

        clock.advance(by: .seconds(1))
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50], "车机答了「在办」：不当场再问")
        clock.advance(by: EasyConnBluetooth.buildNetAsksAgainAfter)
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50, 0x50], "隔 1 秒再问一遍")
        try await casts.waitForOne()
        let handing = await now(connector)
        XCTAssertEqual(handing, .working(.handing))
        XCTAssertEqual(casts.all.count, 1)
        XCTAssertEqual(casts.all.first?.name, "宽屏车机")
        XCTAssertEqual(
            casts.all.first?.network, BluetoothCarNetwork(name: "CarAP-1234", password: "car-secret-1"))
        XCTAssertEqual([link.closes, link.keeps], [0, 1], "拿到了：蓝牙连接留着，不断开")

        casts.letGo()
        try await wait(connector, "那一行收起来") { $0 == .none }
        XCTAssertEqual(
            story,
            ["state=started", "state=opened", "state=waiting", "state=granted answer=join", "state=handed"],
            "车机先答了一条「在办」（又问了一遍的那一下记 waiting），再给的热点")
        XCTAssertEqual(clock.pendingCount, 0)

        // 密码哪一笔记录里都没有（哪个主题都算）；打印出来也没有。
        let everything = notes.notes.flatMap { $0.fields.map(\.value) + [$0.topic] }
        XCTAssertFalse(everything.contains { $0.contains("car-secret-1") })
        // 热点的名称也没有：回答要交出去的这条路上，`ble.probe` 不带 `ssid=`（给没给、多长，`fields=` 里看得出）。
        XCTAssertFalse(everything.contains { $0.contains("CarAP-1234") })
        XCTAssertTrue(
            notes.notes(about: "ble.probe").contains {
                ($0["fields"] ?? "").contains("carNetDeviceInfo.ssid(10)")
            },
            "\(notes.notes(about: "ble.probe").compactMap { $0["fields"] })")
        XCTAssertEqual(stops.count, 0, "照常交出去的不叫停")
        XCTAssertFalse("\(casts.all[0].network)".contains("car-secret-1"))
        XCTAssertFalse("\(casts.all[0].network)".contains("CarAP-1234"))
        XCTAssertFalse(String(reflecting: casts.all[0].network).contains("car-secret-1"))
    }

    /// 拿到了热点，投屏那一头却没接（这中间投屏协议被换成了别的一种）：不能当成交出去了，要说没成。
    func testACastThatIsNotTakenIsNotReportedAsHandedOver() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        casts.takes = false
        _ = try await askedAfterHearing(connector)
        try await casts.waitForOne()
        try await wait(connector, "投屏那一头回话了") { $0 != .working(.handing) }
        let state = await now(connector)
        XCTAssertEqual(state, .failed(.interrupted))
        XCTAssertEqual(story.last, "state=failed reason=interrupted ending=castNotTaken")
    }

    /// 正交给投屏的那一下用户点了停止（界面同时去停投屏），投屏那一头因此没接：不算没成，回到「听到了」。
    func testStoppingWhileHandingOverIsNotAFailure() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        casts.holds = true
        casts.takes = false
        _ = try await askedAfterHearing(connector)
        try await casts.waitForOne()
        await connector.cancel()
        let still = await now(connector)
        XCTAssertEqual(still, .working(.handing), "这一下拦不住，等投屏那一头回话")
        casts.letGo()
        try await wait(connector, "投屏那一头回话了") { $0 != .working(.handing) }
        let back = await now(connector)
        XCTAssertEqual(back, .heard(name: "宽屏车机"))
        XCTAssertEqual(story.last, "state=cancelled why=user")
        XCTAssertEqual(stops.count, 0, "那一次投屏没开始，没有要停的")

        // 再点一次、这一次投屏接了：上一次的「不要了」不留到这一次。
        casts.takes = true
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        link.send(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(1))
        casts.letGo()
        try await wait(connector, "那一行收起来") { $0 == .none }
        XCTAssertEqual(story.last, "state=handed")
        XCTAssertEqual(stops.count, 0)
    }

    /// 正交给投屏的那一下用户点了停止，而投屏那一头还是把它开始了（界面那边的「停止」没落在这一次投屏上：
    /// 界面手里的情形比这里慢一步，或者它那一句先到了控制器）：这里自己把那一次投屏停掉，回到「听到了」，
    /// 不说「交出去了」。
    func testACastThatStartedAfterTheUserStoppedIsStoppedHere() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        casts.holds = true
        casts.takes = true
        _ = try await askedAfterHearing(connector)
        try await casts.waitForOne()
        await connector.cancel()
        let still = await now(connector)
        XCTAssertEqual(still, .working(.handing))
        XCTAssertEqual(stops.count, 0, "还没回话：不知道那一次投屏开始没有")
        casts.letGo()
        try await waitUntil("把开始了的那一次投屏停掉") { [stops] in stops.count == 1 }
        let back = await now(connector)
        XCTAssertEqual(back, .heard(name: "宽屏车机"))
        XCTAssertEqual(
            story, ["state=started", "state=opened", "state=granted answer=join", "state=cancelled why=user"])
        XCTAssertFalse(story.contains("state=handed"))
    }

    // MARK: 车机答了，可不是「去连这个热点」

    func testEachAnswerThatIsNotANetworkToJoinEndsInItsOwnReasonAndNothingIsCast() async throws {
        typealias Change = (inout VirtualEasyConnBluetoothCar.Behavior) -> Void
        let cases: [(String, Change, BluetoothCarConnection.Failure, String)] = [
            (
                "车机没说它支持建网", { $0.supportFunction = 1 }, .carDoesNotSupport,
                "state=failed reason=carDoesNotSupport ending=declined"
            ),
            (
                "没放行", { $0.statuses = [-2] }, .carRefused,
                "state=failed reason=carRefused ending=done answer=refused"
            ),
            (
                "要用手机的热点", { $0.statuses = [2] }, .carWantsPhoneHotspot,
                "state=failed reason=carWantsPhoneHotspot ending=done answer=phone_hotspot"
            ),
            (
                "说网已经通了、没给热点", { $0.statuses = [0] }, .noNetworkGiven,
                "state=failed reason=noNetworkGiven ending=done answer=already_up"
            ),
            (
                "说要手机去连、没给名称",
                {
                    $0.statuses = [1]
                    $0.network = nil
                }, .noNetworkGiven, "state=failed reason=noNetworkGiven ending=done answer=incomplete"
            ),
            (
                "给的是无线直连",
                {
                    var direct = VirtualEasyConnBluetoothCar.Network()
                    direct.mode = 8
                    $0.network = direct
                }, .carDoesNotSupport, "state=failed reason=carDoesNotSupport ending=done answer=not_joinable"
            ),
        ]
        for (name, change, failure, line) in cases {
            var behavior = VirtualEasyConnBluetoothCar.Behavior()
            change(&behavior)
            let connector = connector(VirtualEasyConnBluetoothCar(behavior))
            let before = story.count
            let link = try await askedAfterHearing(connector)
            let state = await now(connector)
            XCTAssertEqual(state, .failed(failure), name)
            XCTAssertEqual(story.dropFirst(before).last, line, name)
            XCTAssertEqual(link.closes, 1, name)
        }
        XCTAssertTrue(casts.all.isEmpty)
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 车机压根不答「请建网」：整件事从连上起 30 秒，到点收场，不一直等。（一直答「在办」的那一种也是靠这一个
    /// 时限兜着，再问的节拍在 `BluetoothProbeRunTests` 里钉着。）
    func testACarThatNeverGetsThereIsGivenUpOnWhenTheWholeTimeIsUp() async throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = []
        let connector = connector(VirtualEasyConnBluetoothCar(behavior))
        let link = try await askedAfterHearing(connector)
        clock.advance(by: .milliseconds(28_999))
        let waiting = await now(connector)
        XCTAssertEqual(waiting, .working(.asking))
        clock.advance(by: .milliseconds(1))
        let over = await now(connector)
        XCTAssertEqual(over, .failed(.timedOut))
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(story.last, "state=failed reason=timedOut ending=timedOut")
        XCTAssertTrue(casts.all.isEmpty)
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 车机答「在办」（它在开热点）：隔 1 秒又问一遍的那一下，那一行从「在问」换成「在等车机」——让人看得出是在
    /// 等车机、最多等多久（这一段最长 30 秒，不能一动不动）。只换一次、只记一笔；结果来了
    /// 照常交出去。
    func testOnceTheCarSaysItIsWorkingOnItTheRowSaysItIsWaitingForTheCar() async throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [-1, -1, -1, 1]
        let connector = connector(VirtualEasyConnBluetoothCar(behavior))
        casts.holds = true
        _ = try await askedAfterHearing(connector)
        let asking = await now(connector)
        XCTAssertEqual(asking, .working(.asking), "头一遍刚问、车机答了在办：还没再问")
        clock.advance(by: .milliseconds(999))
        let still = await now(connector)
        XCTAssertEqual(still, .working(.asking))
        clock.advance(by: .milliseconds(1))
        let waiting = await now(connector)
        XCTAssertEqual(waiting, .working(.waiting), "又问了一遍：在等车机")
        clock.advance(by: .seconds(1))
        let stillWaiting = await now(connector)
        XCTAssertEqual(stillWaiting, .working(.waiting))
        XCTAssertEqual(story, ["state=started", "state=opened", "state=waiting"], "只记一笔")
        clock.advance(by: .seconds(1))
        try await casts.waitForOne()
        let handing = await now(connector)
        XCTAssertEqual(handing, .working(.handing))
        XCTAssertEqual(
            story, ["state=started", "state=opened", "state=waiting", "state=granted answer=join"])
        casts.letGo()
        try await wait(connector, "交出去了") { $0 == .none }
    }

    /// 照 App 里那样建的连接器（连上至少保持 2 秒、断开之前静默 0.5 秒、为静默最多多等 2 秒）：用户点停止的那
    /// 一下我们刚写过、车机刚答过——连满 2 秒了也不当场断，离最后一次读写满 0.5 秒才断，避免读写尚未结束时
    /// 立刻断连导致对端异常。
    func testStoppingRightAfterAnExchangeWaitsForHalfASecondOfQuietBeforeDisconnecting() async throws {
        XCTAssertEqual(BluetoothCarConnector.quietBeforeDisconnecting, .milliseconds(500))
        XCTAssertEqual(BluetoothCarConnector.disconnectsWithin, .seconds(2))
        XCTAssertEqual(
            BluetoothCarConnector.limits,
            BluetoothProbeRun.Limits(
                holdsAtLeast: .seconds(2), quietBeforeClosing: .milliseconds(500), closesWithin: .seconds(2)))
        XCTAssertLessThanOrEqual(
            BluetoothCarConnector.disconnectsWithin, BluetoothCarConnector.holdAfterConnecting,
            "为静默多等的上限不比「至少保持」长：等下一条的上限（那一句里的秒数）不因它变")
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [-1]
        let connector = connector(VirtualEasyConnBluetoothCar(behavior), asShipped: true)
        // 连上 1 秒时问、答（在办）；之后每秒再问一遍、车机当场再答。
        let link = try await askedAfterHearing(connector)
        clock.advance(by: .seconds(2))
        clock.advance(by: .milliseconds(200))
        await connector.cancel()
        let stopped = await now(connector)
        XCTAssertEqual(stopped, .heard(name: "宽屏车机"))
        XCTAssertEqual(link.closes, 0, "连上 3.2 秒了，可 0.2 秒之前刚问过、答过：不断")
        clock.advance(by: .milliseconds(299))
        XCTAssertEqual(link.closes, 0, "离那一次问答 0.499 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1, "满 0.5 秒：断")
        let released = notes.notes(about: BluetoothProbeRun.topic).filter { $0["state"] == "released" }
        XCTAssertEqual(
            released.map { "\($0["how"] ?? "") \($0["heldMs"] ?? "") \($0["idleMs"] ?? "")" },
            ["held 3500 500"])
    }

    /// 用户点的是车机自己的那一行（名下没存着热点，要经蓝牙向它要）：蓝牙里还没听到
    /// 它也去连——没听到、上一轮听完了还没听到的时候平常那一下什么都不做，这一下照样起；正在办的时候什么都不做。
    func testTheCarsOwnRowStartsTheBluetoothWayEvenWhenTheCarWasNotHeard() async throws {
        for arrange in [
            { (_: BluetoothCarConnector) in },
            { (connector: BluetoothCarConnector) in connector.noLongerHeard() },
            { (connector: BluetoothCarConnector) in
                connector.noLongerHeard()
                connector.stoppedListening()
            },
        ] {
            let connector = connector(VirtualEasyConnBluetoothCar())
            arrange(connector)
            let before = links.all.count
            await connector.connect()
            XCTAssertEqual(links.all.count, before, "没听到：平常那一下什么都不做")
            await connector.connectEvenIfNotHeard()
            XCTAssertEqual(links.all.count, before + 1, "车机自己那一行点的：没听到也起")
            let searching = await now(connector)
            XCTAssertEqual(searching, .working(.searching), "没听到着：是在找，不是在连")
            XCTAssertTrue(try XCTUnwrap(links.all.last).started)
            await connector.connectEvenIfNotHeard()
            XCTAssertEqual(links.all.count, before + 1, "正在办：什么都不做")
            // 通道听了一段没听到像车机的：以「没连上车机」收场，再点还能起。
            try XCTUnwrap(links.all.last).send(.closed(.noCar))
            let failed = await now(connector)
            XCTAssertEqual(failed, .failed(.carNotHeard))
            await connector.cancel()
        }
    }

    /// 起头的那一下蓝牙里没听到车机（车不在跟前、用户点了自己那台车的那一行，也走到这里）：通道这时只是在听
    /// 广播，一台都还没碰到——那一步是「在找」，不是「在连」。通道报了「听到了、开始连」才换成「在连」；
    /// 听满了也没听到的，从头到尾没说过「在连」。起头时听到着的（从「蓝牙已发现」那一组点的）照旧一起头就是
    /// 「在连」。
    func testWithoutHavingHeardTheCarTheStepIsSearchingUntilTheLinkStartsConnecting() async throws {
        // 没听到着：在找 → 通道听到了、开始连 → 在连 → 通道开了 → 在问。
        let found = connector(VirtualEasyConnBluetoothCar())
        let said = Steps(found)
        await found.connectEvenIfNotHeard()
        let link = try XCTUnwrap(links.all.last)
        let looking = await now(found)
        XCTAssertEqual(looking, .working(.searching))
        XCTAssertEqual(story, ["state=started heard=0"], "记录里看得出起头时没听到着")
        link.send(.connecting)
        try await wait(found, "听到了、开始连：在连") { $0 == .working(.reaching) }
        link.send(.connected)
        link.send(.opened(maximumChunk: 20))
        try await wait(found, "通道开了：在问") { $0 == .working(.asking) }
        await found.cancel()
        try await waitUntil("「在连」排在「在找」后面，只说了一次") {
            said.all.filter { $0 == .searching || $0 == .reaching } == [.searching, .reaching]
        }

        // 车不在跟前：通道听满了没听到。从头到尾没说过「在连」。
        let absent = connector(VirtualEasyConnBluetoothCar())
        let saidAbsent = Steps(absent)
        absent.noLongerHeard()
        await absent.connectEvenIfNotHeard()
        let stillLooking = await now(absent)
        XCTAssertEqual(stillLooking, .working(.searching))
        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        try await wait(absent, "没听到：没连上车机") { $0 == .failed(.carNotHeard) }
        try await waitUntil("收到了收场的那一下") { saidAbsent.ended }
        XCTAssertEqual(saidAbsent.all, [.searching], "没说过「在连」")
        // 没成之后再点（重试），还是没听到着：还是在找。
        await absent.connect()
        let again = await now(absent)
        XCTAssertEqual(again, .working(.searching))
        // 通道没报「开始连」就直接报连上了的（不该有；有也不卡在「在找」）：连上了就是找到了。
        let late = try XCTUnwrap(links.all.last)
        late.send(.connected)
        try await wait(absent, "连上了：在连") { $0 == .working(.reaching) }
        await absent.cancel()
        // 连「连上了」也没报、直接报通道开了的：一样往下走。
        await absent.connectEvenIfNotHeard()
        let onceMore = await now(absent)
        XCTAssertEqual(onceMore, .working(.searching))
        try XCTUnwrap(links.all.last).send(.opened(maximumChunk: 20))
        try await wait(absent, "通道开了：在问") { $0 == .working(.asking) }
        await absent.cancel()

        // 起头时听到着：一起头就是在连，记录里那一笔不带 `heard=0`。
        let heard = connector(VirtualEasyConnBluetoothCar())
        heard.heard(name: "宽屏车机")
        await heard.connect()
        let reaching = await now(heard)
        XCTAssertEqual(reaching, .working(.reaching))
        XCTAssertEqual(story.last, "state=started")
        await heard.cancel()
        // 听到着、点的是车机自己那一行：也一样。
        heard.heard(name: "宽屏车机")
        await heard.connectEvenIfNotHeard()
        let alsoReaching = await now(heard)
        XCTAssertEqual(alsoReaching, .working(.reaching))
        await heard.cancel()
    }

    /// 听到过车机、点了连，通道却听满了一台像车机的都没听到（车机走开了、关了）：收场是「没听到车机」，先前
    /// 「听到着」的那一下跟着作废——紧跟着点「重试」进的是「在找」不是「在连」，点停止也不跳回「听到了」。
    /// 不作废的话，刚说完「未通过蓝牙发现车机」，一点重试又是「正在通过蓝牙连接车机」。
    /// 听到了却没连上、连上的不是车机的那几种不作废：那几种确实听到过。
    func testHearingNoCarAtAllAfterItWasHeardForgetsThatItWasHeard() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let reaching = await now(connector)
        XCTAssertEqual(reaching, .working(.reaching), "前提：听到着，一起头是在连")
        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        let failed = await now(connector)
        XCTAssertEqual(failed, .failed(.carNotHeard))

        await connector.connect()
        let retried = await now(connector)
        XCTAssertEqual(retried, .working(.searching), "重试：是在找")
        XCTAssertEqual(story.last, "state=started heard=0")
        await connector.cancel()
        let stopped = await now(connector)
        XCTAssertEqual(stopped, BluetoothCarConnection.none, "点停止：不跳回「听到了」")

        for ending in [BluetoothCarLinkEnding.connectFailed, .connectTimedOut, .serviceMissing] {
            let other = self.connector(VirtualEasyConnBluetoothCar())
            other.heard(name: "宽屏车机")
            await other.connect()
            let link = try XCTUnwrap(links.all.last)
            link.send(.connecting)
            link.send(.closed(ending))
            let notReached = await now(other)
            XCTAssertEqual(notReached, .failed(.carNotReached), "\(ending)")
            await other.connect()
            let again = await now(other)
            XCTAssertEqual(again, .working(.reaching), "\(ending)：确实听到过，重试还是在连")
            await other.cancel()
            let back = await now(other)
            XCTAssertEqual(back, .heard(name: "宽屏车机"), "\(ending)：点停止回到「听到了」")
        }
    }

    /// 等够间隔之后接着办的那一下也一样：蓝牙里没听到着车机的回到「在找」，不是「在连」。
    func testAfterTheGapAnAttemptWithoutTheCarHeardGoesBackToSearching() async throws {
        let connector = connector(
            VirtualEasyConnBluetoothCar(), gap: BluetoothCarConnector.gapBetweenAttempts)
        await connector.connectEvenIfNotHeard()
        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        let failed = await now(connector)
        XCTAssertEqual(failed, .failed(.carNotHeard))

        let tapped = clock.scheduledCount
        let second = Task { await connector.connect() }
        try await wait(connector, "那一行说还要等") { $0 == .working(.resting) }
        let waiting = await clock.newTimer(since: tapped, lasting: .seconds(5))
        XCTAssertTrue(waiting, "从上一条收场算起的整段间隔")
        clock.advance(by: .seconds(5))
        await second.value
        XCTAssertEqual(links.all.count, 2, "等够了：开了")
        let searching = await now(connector)
        XCTAssertEqual(searching, .working(.searching), "等够了：回到「在找」")
        await connector.cancel()
    }

    /// 那一行一路说过哪几步（按先后，挨着重复的只记一次），收场了没有。
    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [BluetoothCarConnection.Step] = []
        private var over = false
        private var watching: Task<Void, Never>?

        init(_ connector: BluetoothCarConnector) {
            let states = connector.connections()
            watching = Task { [weak self] in
                for await state in states {
                    guard let self else { return }
                    self.lock.withLock {
                        switch state {
                        case .working(let step): if self.steps.last != step { self.steps.append(step) }
                        case .failed: self.over = true
                        case .none, .heard, .notHeard: break
                        }
                    }
                }
            }
        }

        deinit { watching?.cancel() }

        var all: [BluetoothCarConnection.Step] { lock.withLock { steps } }
        var ended: Bool { lock.withLock { over } }
    }

    /// 为清单里那台车机办的那一回（`connectEvenIfNotHeard()`）没成：「车机已经在清单里」那一声不把没成的那一句
    /// 收走（平常那一组没成之后车机在清单里出现了是收的）——用户要看得到为什么没成、接着去填热点。点「重试」
    /// 再没成也一样留着；开投了、退到后台了才收。
    func testAFailureWhileAskingForAListedCarStaysUntilACastBeginsOrTheAppLeaves() async throws {
        // 平常那一组：没成之后车机在清单里出现了，收起来。
        let usual = connector(VirtualEasyConnBluetoothCar())
        usual.heard(name: "宽屏车机")
        await usual.connect()
        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        usual.dismiss()
        let gone = await now(usual)
        XCTAssertEqual(gone, .none)

        for leaves in [
            { (connector: BluetoothCarConnector) in connector.castBegan() },
            { (connector: BluetoothCarConnector) in connector.leftForeground() },
        ] {
            let asked = connector(VirtualEasyConnBluetoothCar())
            await asked.connectEvenIfNotHeard()
            try XCTUnwrap(links.all.last).send(.closed(.noCar))
            asked.dismiss()
            let kept = await now(asked)
            XCTAssertEqual(kept, .failed(.carNotHeard), "车机在清单里是这一回的前提：没成的那一句留着")
            // 点「重试」（平常那一下）：再没成，还是留着。
            await asked.connect()
            try XCTUnwrap(links.all.last).send(.closed(.noCar))
            asked.dismiss()
            let still = await now(asked)
            XCTAssertEqual(still, .failed(.carNotHeard))
            leaves(asked)
            let cleared = await now(asked)
            XCTAssertEqual(cleared, .none, "开投了 / 退到后台了：收起来")
        }
        // 听到了之后平常点的那一回不算「为清单里的车机办的」。
        let heard = connector(VirtualEasyConnBluetoothCar())
        await heard.connectEvenIfNotHeard()
        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        heard.castBegan()
        heard.heard(name: "宽屏车机")
        await heard.connect()
        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        heard.dismiss()
        let usualAgain = await now(heard)
        XCTAssertEqual(usualAgain, .none)
    }

    /// 车机说「网已经通了」、没给热点（状态 0）：接了「在当前网络上开投」那件事的，交给它；
    /// 没接的照旧算没成（车机没给热点）。
    func testACarThatSaysTheNetworkIsAlreadyUpIsHandedToTheCastOnThePresentNetwork() async throws {
        var answering = VirtualEasyConnBluetoothCar.Behavior()
        answering.statuses = [0]
        answering.network = nil
        let behavior = answering
        final class Present: @unchecked Sendable {
            private let lock = NSLock()
            private var times = 0
            var count: Int { lock.withLock { times } }
            func cast() -> BluetoothCarCastAnswer {
                lock.withLock { times += 1 }
                return .taken
            }
        }
        let present = Present()
        let wiredTo = { [links, casts, stops, notes, clock] (car: VirtualEasyConnBluetoothCar.Behavior) in
            BluetoothCarConnector(
                makeScript: { answered in
                    EasyConnBluetoothProbeScript.make(
                        phoneType: 1, phoneID: "install-0001", requestsBuildNet: true, answered: answered)
                },
                openLink: { _, events in
                    let link = CarLink(VirtualEasyConnBluetoothCar(car))
                    link.reports(to: events)
                    links.add(link)
                    return .init(link: link, start: { link.start() })
                },
                cast: { name, network in await casts.cast(name, network) },
                castOnPresentNetwork: { present.cast() },
                stopCast: { stops.add() }, notes: notes, clock: clock,
                limits: BluetoothProbeRun.Limits(), gapBetweenAttempts: .milliseconds(0))
        }
        // 接了这件事、车机答的是别的（没放行）：照它答的说没成，不拿去「在当前网络上开投」。
        var refusing = VirtualEasyConnBluetoothCar.Behavior()
        refusing.statuses = [-2]
        let refused = wiredTo(refusing)
        let refusedLink = try await askedAfterHearing(refused)
        let notTaken = await now(refused)
        XCTAssertEqual(notTaken, .failed(.carRefused))
        XCTAssertEqual(present.count, 0, "只有「网已经通了」那一种才在当前网络上开投")
        XCTAssertEqual(story.last, "state=failed reason=carRefused ending=done answer=refused")
        // 没放行的那一回连接不留：照平常收场的规矩断开（这里的时限没给保持的那两秒，所以是当场），从头到尾没说过
        // 「留着」。
        XCTAssertEqual([refusedLink.closes, refusedLink.keeps], [1, 0])
        XCTAssertFalse(probes.contains { $0.hasPrefix("state=kept") }, "\(probes)")
        XCTAssertTrue(probes.last?.hasPrefix("state=released how=now") == true, "\(probes)")

        let before = story.count
        let wired = wiredTo(behavior)
        let upLink = try await askedAfterHearing(wired)
        try await wait(wired, "交出去了，那一行收起来") { $0 == .none }
        XCTAssertEqual(present.count, 1)
        XCTAssertTrue(casts.all.isEmpty, "没有热点可交：不走带热点的那一头")
        XCTAssertEqual(
            Array(story.dropFirst(before)),
            ["state=started", "state=opened", "state=granted answer=already_up", "state=handed"])
        // 「网已经通了」也是要到了：这条蓝牙连接和给了热点的那一种一样留着——过多久都在，投着的时候退到后台
        // 不放，投屏在后台里收场的那一下才放。
        XCTAssertEqual([upLink.closes, upLink.keeps], [0, 1])
        clock.advance(by: .seconds(60))
        XCTAssertEqual(upLink.closes, 0)
        wired.castBegan()
        wired.leftForeground()
        clock.advance(by: .seconds(60))
        XCTAssertEqual(upLink.closes, 0, "正投着：退到后台不放")
        wired.castEnded()
        XCTAssertEqual(upLink.closes, 1, "在后台里投屏收场了：放（留了两分钟，不用再等）")
        XCTAssertTrue(probes.last?.hasPrefix("state=released how=cast_ended") == true, "\(probes)")
        wired.cameToForeground()

        // 没接这件事的：照旧算没成。
        let plain = connector(VirtualEasyConnBluetoothCar(behavior))
        _ = try await askedAfterHearing(plain)
        let failed = await now(plain)
        XCTAssertEqual(failed, .failed(.noNetworkGiven))
        XCTAssertEqual(story.last, "state=failed reason=noNetworkGiven ending=done answer=already_up")
    }

    // MARK: 通道那一头没成

    func testHowTheLinkEndedDecidesWhatIsSaidAndTheUserCanAskAgain() async throws {
        let endings: [(BluetoothCarLinkEnding, BluetoothCarConnection.Failure)] = [
            (.unavailable, .bluetoothUnavailable), (.noCar, .carNotHeard), (.connectFailed, .carNotReached),
            (.connectTimedOut, .carNotReached), (.serviceMissing, .carNotReached),
            (.pairingRequired, .pairingNotCompleted), (.setupTimedOut, .pairingNotCompleted),
            (.unsupported, .carDoesNotSupport), (.subscribeFailed, .interrupted), (.peerClosed, .interrupted),
        ]
        let car = VirtualEasyConnBluetoothCar()
        let connector = connector(car)
        connector.heard(name: "宽屏车机")
        for (ending, failure) in endings {
            await connector.connect()
            let link = try XCTUnwrap(links.all.last)
            link.send(.connecting)
            link.send(.closed(ending))
            let state = await now(connector)
            XCTAssertEqual(state, .failed(failure), "\(ending)")
            XCTAssertEqual(story.last, "state=failed reason=\(failure.rawValue) ending=\(ending.rawValue)")
        }
        XCTAssertTrue(car.received.isEmpty, "这几种都没走到往车机写的那一步")
        XCTAssertEqual(links.all.count, endings.count, "每点一次只建一条通道，不自己重试")

        // 没成之后再点，照样走得通。
        let link = try await askedAfterHearing(connector)
        try await casts.waitForOne()
        XCTAssertEqual(casts.all.count, 1)
        XCTAssertEqual([link.closes, link.keeps], [0, 1], "要到了：这一条留着")
    }

    // MARK: 等这一回收了场才回来的那个口子

    /// 把「向车机要，等这一回收了场才回来」（`connectEvenIfNotHeardAndWait()`）起在另一个任务上，记下它答了什么。
    private final class WaitingAsk: @unchecked Sendable {
        private let lock = NSLock()
        private var answer: BluetoothCarAskOutcome?
        private var task: Task<Void, Never>?

        var outcome: BluetoothCarAskOutcome? { lock.withLock { answer } }

        init(_ connector: BluetoothCarConnector) {
            task = Task { [self] in
                let outcome = await connector.connectEvenIfNotHeardAndWait()
                lock.withLock { answer = outcome }
            }
        }

        /// 等它答：等不到就红，不卡死。
        func answered(file: StaticString = #filePath, line: UInt = #line) async throws
            -> BluetoothCarAskOutcome
        {
            try await waitUntil("那一回收场了", file: file, line: line) { self.outcome != nil }
            return try XCTUnwrap(outcome, file: file, line: line)
        }
    }

    /// 起了头、通道开始了（这是第 `count` 条通道），连上、开了通道、等过脚本要等的那一秒。
    private func opened(_ count: Int) async throws -> CarLink {
        try await waitUntil("第 \(count) 条通道开始了") { [links] in
            links.all.count == count && links.all.last?.started == true
        }
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        link.send(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(1))
        return link
    }

    /// 控制器自己接着办的那一种（自动连上的那一次局域网那一路没投成，换到蓝牙）叫的是这一个：和「没听到也去连」
    /// 是同一件事，可**这一回收了场才回来**。要到了、投屏那一头接了，答「交出去了」；投屏那一头还没回话的时候
    /// 不回来。
    func testTheWaitingAskComesBackOnlyOnceTheHotspotWasHandedToTheCast() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        casts.holds = true
        let ask = WaitingAsk(connector)
        _ = try await opened(1)
        try await casts.waitForOne()
        let handing = await now(connector)
        XCTAssertEqual(handing, .working(.handing))
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNil(ask.outcome, "正交给投屏、那一头还没回话：这一回还没收场")
        casts.letGo()
        let outcome = try await ask.answered()
        XCTAssertEqual(outcome, .handed)
        XCTAssertEqual(story.last, "state=handed")
    }

    /// 没成的说为什么（和那一行说的是同一个原因）；没起来的、中途被收了的答「被收了」，不算没成。
    func testTheWaitingAskSaysHowItEnded() async throws {
        // 通道听满了一段，没听到像车机的。
        var connector = connector(VirtualEasyConnBluetoothCar())
        var ask = WaitingAsk(connector)
        try await waitUntil("通道开始了") { [links] in links.all.count == 1 && links.all[0].started }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNil(ask.outcome, "还在听：不回来")
        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        var outcome = try await ask.answered()
        XCTAssertEqual(outcome, .failed(.carNotHeard))

        // 这台设备没有蓝牙可用：当场没成。
        connector = self.connector(VirtualEasyConnBluetoothCar(), bluetooth: false)
        outcome = try await WaitingAsk(connector).answered()
        XCTAssertEqual(outcome, .failed(.bluetoothUnavailable))

        // 要到了，投屏那一头没接。
        casts.takes = false
        connector = self.connector(VirtualEasyConnBluetoothCar())
        ask = WaitingAsk(connector)
        _ = try await opened(2)
        outcome = try await ask.answered()
        XCTAssertEqual(outcome, .failed(.interrupted))

        // 没接是因为已经有一次投屏了：用户要的在投着，不算没成。
        casts.refusal = .alreadyCasting
        connector = self.connector(VirtualEasyConnBluetoothCar())
        ask = WaitingAsk(connector)
        _ = try await opened(3)
        outcome = try await ask.answered()
        XCTAssertEqual(outcome, .calledOff)
        casts.takes = true

        // 用户点了停止。
        connector = self.connector(VirtualEasyConnBluetoothCar())
        ask = WaitingAsk(connector)
        try await waitUntil("通道开始了") { [links] in links.all.count == 4 && links.all[3].started }
        await connector.cancel()
        outcome = try await ask.answered()
        XCTAssertEqual(outcome, .calledOff)

        // 另一次投屏开始了，蓝牙让开。
        connector = self.connector(VirtualEasyConnBluetoothCar())
        ask = WaitingAsk(connector)
        try await waitUntil("通道开始了") { [links] in links.all.count == 5 && links.all[4].started }
        connector.castBegan()
        outcome = try await ask.answered()
        XCTAssertEqual(outcome, .calledOff)

        // App 不在前台：没起来，当场答，一条通道都没建。
        connector = self.connector(VirtualEasyConnBluetoothCar())
        connector.leftForeground()
        outcome = try await WaitingAsk(connector).answered()
        XCTAssertEqual(outcome, .calledOff)
        XCTAssertEqual(links.all.count, 5)

        // 正交给投屏的那一下用户点了停止：投屏那一头回了话才算收场，答的是「被收了」，不是「交出去了」。
        casts.holds = true
        connector = self.connector(VirtualEasyConnBluetoothCar())
        ask = WaitingAsk(connector)
        _ = try await opened(6)
        try await waitUntil("投屏那一头被叫到") { [casts] in casts.all.count == 3 }
        await connector.cancel()
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNil(ask.outcome, "投屏那一头还没回话")
        casts.letGo()
        outcome = try await ask.answered()
        XCTAssertEqual(outcome, .calledOff)
    }

    /// 已经有一回在办（用户先点的）：再来叫的这一回没起来，当场答「被收了」；在办的那一回不受它影响，照常走完，
    /// 它自己的那一问到它收场才答。
    func testAWaitingAskWhileOneIsAlreadyUnderWayIsCalledOffAndLeavesItAlone() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        let first = WaitingAsk(connector)
        try await waitUntil("通道开始了") { [links] in links.all.count == 1 && links.all[0].started }
        let second = try await WaitingAsk(connector).answered()
        XCTAssertEqual(second, .calledOff)
        XCTAssertEqual(links.all.count, 1, "没有另建一条通道")
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNil(first.outcome, "在办的那一回还没收场")
        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        let outcome = try await first.answered()
        XCTAssertEqual(outcome, .failed(.carNotHeard))

        // 之后再叫：是新的一回，照它自己的收场答（上一回怎么收的不带到这一回）。
        let again = WaitingAsk(connector)
        try await waitUntil("又一条通道") { [links] in links.all.count == 2 && links.all[1].started }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNil(again.outcome, "新的一回还在办：不拿上一回的收场来答")
        await connector.cancel()
        let ended = try await again.answered()
        XCTAssertEqual(ended, .calledOff)
    }

    /// 经蓝牙要到热点、投屏那一头接了，随后说「在那个网络上找到这台车机了」：这一回连的那一台的两样记号（通道
    /// 报的摘要）和上一次在这台车机名下记的比一比，记一笔 `state=confirmed`，再存到它名下。头一回是 `first`；
    /// 下一回一样的 `same`、变了的 `different`；通道这一回没报的那一样是 `none`，也不盖掉上一次记的。没有
    /// 交出去过的、同一回说第二遍的不记；别的车机名下的各算各的。
    func testTheMarksOfTheCarReachedAreComparedOnceItIsLocatedOnItsNetwork() async throws {
        let store = InMemoryKeyValueStore()
        let receiver = "easyconn.reverse|HU-0001"
        var confirmed: [String] { story.filter { $0.hasPrefix("state=confirmed") } }
        func handOver(_ marks: BluetoothCarMarks?) async throws -> BluetoothCarConnector {
            let connector = connector(VirtualEasyConnBluetoothCar(), marks: store)
            let asked = casts.all.count
            connector.heard(name: "宽屏车机")
            await connector.connect()
            let link = try XCTUnwrap(links.all.last)
            link.send(.connecting)
            if let marks { link.send(.identified(marks)) }
            link.send(.connected)
            link.send(.opened(maximumChunk: 20))
            clock.advance(by: .seconds(1))
            try await waitUntil("投屏那一头被叫到") { [casts] in casts.all.count == asked + 1 }
            try await wait(connector, "交出去了") { $0 == .none }
            return connector
        }
        let never = connector(VirtualEasyConnBluetoothCar(), marks: store)
        never.carLocated(as: receiver)
        XCTAssertEqual(confirmed, [], "没有交出去过：不记")

        let first = try await handOver(
            BluetoothCarMarks(advertisement: "salted:0123abcd", device: "sha256:11112222"))
        XCTAssertEqual(confirmed, [], "投屏还没说找到：不记")
        first.carLocated(as: receiver)
        XCTAssertEqual(confirmed, ["state=confirmed adv=first device=first"])
        first.carLocated(as: receiver)
        XCTAssertEqual(confirmed.count, 1, "同一回说第二遍：不再记")

        let second = try await handOver(
            BluetoothCarMarks(advertisement: "salted:0123abcd", device: "sha256:33334444"))
        second.carLocated(as: receiver)
        XCTAssertEqual(confirmed.last, "state=confirmed adv=same device=different")

        let third = try await handOver(BluetoothCarMarks(advertisement: nil, device: "sha256:33334444"))
        third.carLocated(as: receiver)
        XCTAssertEqual(confirmed.last, "state=confirmed adv=none device=same")

        let fourth = try await handOver(
            BluetoothCarMarks(advertisement: "salted:deadbeef", device: "sha256:33334444"))
        fourth.carLocated(as: receiver)
        XCTAssertEqual(confirmed.last, "state=confirmed adv=different device=same", "没报的那一回没盖掉上一次记的")

        let other = try await handOver(
            BluetoothCarMarks(advertisement: "salted:deadbeef", device: "sha256:33334444"))
        other.carLocated(as: "easyconn.reverse|HU-0002")
        XCTAssertEqual(confirmed.last, "state=confirmed adv=first device=first", "另一台车机名下各算各的")

        let silent = try await handOver(nil)
        silent.carLocated(as: receiver)
        XCTAssertEqual(confirmed.count, 5, "通道什么都没报的那一回：没有可比的，不记")
        let everything = story.joined(separator: " ")
        XCTAssertFalse(everything.contains("0123abcd"), "摘要本身不进这一笔")
        XCTAssertNotNil(store.data(forKey: BluetoothCarConnector.marksKeyPrefix + receiver))
    }

    /// 「手机的蓝牙用不用得了」从听广播的那一头一路接到首页，中间四处都只在苹果平台上编、这里跑不到，照写法钉：
    /// 系统说了状态的那一下扫描器往外说（能用、关着、没允许各说各的）；App 入口交给连接器；视图模型留着最新的；
    /// 首页拿它去拼那几组，并在该给的地方画「前往设置」。连接器和展示层那两段有真跑的用例。
    func testBluetoothAvailabilityIsWiredFromTheScannerToTheHome() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func text(_ file: String) throws -> String {
            try String(contentsOf: repository.appendingPathComponent(file), encoding: .utf8)
        }
        let scanner = try text("Sources/Adapters/SystemRuntime/BluetoothSurveyScanner.swift")
        for wired in [
            "case .poweredOn:\n            availability?(.usable)\n            begin(central)",
            "case .poweredOff:\n            availability?(.off)\n",
            "case .unauthorized:\n            availability?(.notAllowed)\n",
        ] {
            XCTAssertTrue(scanner.contains(wired), "BluetoothSurveyScanner.swift 里没有 \(wired)")
        }
        let app = try text("App/CastLinkApp/CastLinkApp.swift")
        // 蓝牙此刻能不能用：照旧先告诉连接器，同一下也报给控制器（首页那张车机表里「蓝牙那一路」的说法）。
        XCTAssertTrue(app.contains("availability: { now in\n                car?.bluetoothIs(now)\n"))
        let model = try text("Sources/AppUI/CastViewModel.swift")
        for wired in [
            "let availabilities = bluetoothCar.availabilities()",
            // 收到的那一下先照它把车机表的先后更新一遍，再留着。
            "self?.receiveAvailability(availability)",
            "bluetooth: availability)\n        bluetoothAvailability = availability\n",
            // 首页「填写热点名称和密码」看的那一份：照实说名下存没存，不跟着新的连接流程变成 nil。
            "public var hotspotsOnRecord: [String: CarWiFiSummary]? {\n"
                + "        guard carWiFi != nil, carWiFiRead, !hasWiFiOverride else { return nil }\n"
                + "        return carWiFiSummaries\n    }",
        ] {
            XCTAssertTrue(model.contains(wired), "CastViewModel.swift 里没有 \(wired)")
        }
        let home = try text("Sources/AppUI/Views/HomeView.swift")
        for wired in [
            "bluetooth: model.bluetoothAvailability, savedWiFi: model.hotspotsOnRecord,\n"
                + "            addsCars: model.addsCars, order: model.carTableOrder)",
            "BluetoothCarSection(model: model, card: card)",
            "Text(cars.searchingLine ?? copy.cardSearching)",
        ] {
            XCTAssertTrue(home.contains(wired), "HomeView.swift 里没有 \(wired)")
        }
        // 首页不摆「前往设置」（那几句话照说）：整个首页视图里只剩「没有本地网络权限」那一处用得到这个按钮。
        XCTAssertEqual(home.components(separatedBy: "copy.openSettings").count - 1, 1)
        XCTAssertEqual(home.components(separatedBy: "SystemSettings.url").count - 1, 1)
        // 没允许时去系统设置的入口在车机那一页的页顶和「设置」页最上面：同一行、同一个去处。
        let wiring =
            "let bluetooth = model.presentation.bluetoothPermissionRow(\n"
            + "            model.bluetoothAvailability, in: model.snapshot)\n"
        let detail = try text("Sources/AppUI/Views/CastDetailView.swift")
        XCTAssertTrue(detail.contains(wiring))
        XCTAssertTrue(
            detail.contains(
                "        List {\n            if let bluetooth { BluetoothPermissionSection(row: bluetooth) }\n"
            ))
        // 详情里「车载界面」那一组说的是哪一台：没成的是暂定的那一台时是它背后的那一台（那一页要有地方改热点）。
        XCTAssertTrue(
            detail.contains(
                "inCarInterfaceSection(model.presentation.settingsCar(about: receiver, in: model.snapshot))"))
        let settings = try text("Sources/AppUI/Views/SettingsView.swift")
        XCTAssertTrue(settings.contains(wiring))
        XCTAssertTrue(
            settings.contains(
                "        Form {\n            if let bluetooth { BluetoothPermissionSection(row: bluetooth) }\n"
            ))
        let components = try text("Sources/AppUI/Views/Components.swift")
        XCTAssertTrue(
            components.contains(
                "struct BluetoothPermissionSection: View {\n    let row: BluetoothPermissionRow\n"))
        XCTAssertTrue(
            components.contains(
                "        if let url = SystemSettings.url {\n            Section {\n                Button {\n"
                    + "                    openURL(url)\n                } label: {\n"))
        XCTAssertTrue(components.contains("Text(row.value).foregroundStyle(.secondary)"))
        XCTAssertTrue(components.contains("Text(row.title)"))
    }

    /// 听广播的那一头说手机的蓝牙用不用得了（关着、没允许、能用）：变了才记一笔、才告诉界面，每一段开头重复说
    /// 同一样的不算；还没说过之前界面拿到的是「不知道」——没问过蓝牙许可不算「没允许」。
    func testBluetoothAvailabilityIsToldOnceEachTimeItChanges() async throws {
        /// 订着的人最新拿到的那一个（外面那层 nil：还一个都没拿到）。
        final class Latest: @unchecked Sendable {
            private let lock = NSLock()
            private var value: BluetoothAvailability??
            var now: BluetoothAvailability?? { lock.withLock { value } }
            func take(_ new: BluetoothAvailability?) { lock.withLock { value = .some(new) } }
        }
        let connector = connector(VirtualEasyConnBluetoothCar())
        let latest = Latest()
        let listening = Task {
            for await availability in connector.availabilities() { latest.take(availability) }
        }
        defer { listening.cancel() }
        try await waitUntil("订上了：先拿到现在的") { latest.now != nil }
        XCTAssertEqual(latest.now, .some(nil), "还没听过广播：不知道")
        for (says, expected) in [
            (BluetoothAvailability.off, BluetoothAvailability.off), (.off, .off), (.notAllowed, .notAllowed),
            (.usable, .usable), (.usable, .usable), (.off, .off),
        ] {
            connector.bluetoothIs(says)
            try await waitUntil("界面拿到 \(expected)") { latest.now == .some(expected) }
        }
        XCTAssertEqual(
            notes.notes(about: BluetoothCarConnector.topic).filter { $0["state"] == "bluetooth" }.map {
                $0["availability"]
            },
            ["off", "not_allowed", "usable", "off"], "变了才记，同样的不重复")
        // 后订的人先拿到现在的。
        let late = Latest()
        let lateListening = Task {
            for await availability in connector.availabilities() { late.take(availability) }
        }
        defer { lateListening.cancel() }
        try await waitUntil("后订的人拿到现在的") { late.now == .some(.off) }
    }

    /// 蓝牙变成用不了（关着、没允许）的那一下，先前听到的那一台作废：那一行收起来，控制器再问也是「听不到」。
    /// 这之后来说「这一段没听到」的不算——那一段是被蓝牙关掉收掉的，不是听满了没有。蓝牙开回来、又听到了再摆，
    /// 先前的名字不留。
    func testBluetoothBecomingUnusableVoidsTheCarThatWasHeard() async throws {
        // 「能用」不作废什么：头一次知道蓝牙能用时已经听到着的，照旧摆着。
        let untold = connector(VirtualEasyConnBluetoothCar())
        untold.heard(name: "宽屏车机")
        untold.bluetoothIs(.usable)
        let kept = await Self.current(untold)
        XCTAssertEqual(kept, .heard(name: "宽屏车机"))
        XCTAssertTrue(untold.hearsACar)

        for unusable in [BluetoothAvailability.off, .notAllowed] {
            let connector = connector(VirtualEasyConnBluetoothCar())
            connector.bluetoothIs(.usable)
            connector.heard(name: "宽屏车机")
            try await wait(connector, "听到了") { $0 == .heard(name: "宽屏车机") }
            XCTAssertTrue(connector.hearsACar)

            connector.bluetoothIs(unusable)
            try await wait(connector, "那一行收起来（\(unusable)）") { $0 == BluetoothCarConnection.none }
            XCTAssertFalse(connector.hearsACar, "\(unusable)：先前听到的作废")
            connector.noLongerHeard()
            let quiet = await Self.current(connector)
            XCTAssertEqual(quiet, BluetoothCarConnection.none, "\(unusable)：这时不说「没听到」")
            XCTAssertEqual(unheard, [], "也不记成一连没听到")

            connector.bluetoothIs(.usable)
            connector.heard(name: nil)
            try await wait(connector, "又听到了，先前的名字不留") { $0 == .heard(name: nil) }
            XCTAssertTrue(connector.hearsACar)
        }
    }

    /// 一连几段没听到、屏上说着「没听到」的时候蓝牙用不了了：那一句收起来，那几段到此为止（记一笔 `ended`，
    /// 带着一共听了几段、多少秒）；听的那一头随后再说「不再听了」不重复记。
    func testBluetoothBecomingUnusableEndsTheStretchOfNotHearing() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        connector.bluetoothIs(.usable)
        connector.noLongerHeard(afterListening: 15)
        connector.noLongerHeard(afterListening: 15)
        try await wait(connector, "没听到，还在听") { $0 == .notHeard(stillListening: true) }
        XCTAssertEqual(unheard, ["began parts=1 seconds=15"])

        connector.bluetoothIs(.off)
        try await wait(connector, "那一句收起来") { $0 == BluetoothCarConnection.none }
        XCTAssertEqual(unheard, ["began parts=1 seconds=15", "ended parts=2 seconds=30"])
        connector.stoppedListening()
        XCTAssertEqual(unheard.count, 2, "已经到此为止了，不重复记")
        // 换成另一种用不了：没有可作废的了，不再记。
        connector.bluetoothIs(.notAllowed)
        XCTAssertEqual(unheard.count, 2)

        // 蓝牙开回来，听满一段没有：照旧算「没听到」，从头数。听的那一头说过「不再听了」之后的那一句也收。
        connector.bluetoothIs(.usable)
        connector.noLongerHeard(afterListening: 15)
        try await wait(connector, "又没听到") { $0 == .notHeard(stillListening: true) }
        XCTAssertEqual(unheard.last, "began parts=1 seconds=15")
        connector.stoppedListening()
        try await wait(connector, "没听到，不再听了") { $0 == .notHeard(stillListening: false) }
        connector.bluetoothIs(.off)
        try await wait(connector, "那一句收起来") { $0 == BluetoothCarConnection.none }
    }

    /// 正经蓝牙向车机要热点的那一回、和没要到之后的那一句，蓝牙用不了了也不动：办着的那一回自己会走到「没要到」，
    /// 没成的那一句用户刚点过、要看得到。先前听到的照样作废。
    func testBluetoothBecomingUnusableLeavesAnAskAndItsFailureAlone() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        connector.bluetoothIs(.usable)
        connector.heard(name: "宽屏车机")
        let ask = WaitingAsk(connector)
        try await waitUntil("通道开始了") { [links] in links.all.count == 1 && links.all[0].started }
        let working = await Self.current(connector)
        XCTAssertTrue(working.isWorking, "前提：正在办")

        connector.bluetoothIs(.off)
        let still = await Self.current(connector)
        XCTAssertEqual(still, working, "正在办的不动")
        XCTAssertFalse(connector.hearsACar, "先前听到的照样作废")

        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        let outcome = try await ask.answered()
        XCTAssertEqual(outcome, .failed(.carNotHeard))
        try await wait(connector, "没成的那一句") { $0 == .failed(.carNotHeard) }
        connector.bluetoothIs(.notAllowed)
        let failed = await Self.current(connector)
        XCTAssertEqual(failed, .failed(.carNotHeard), "没成的那一句不动")
    }

    /// 「此刻蓝牙里听不听得到车机」（带着存着的热点去连之前控制器问的那一句）：听到了是；听满一段没有之后不是；
    /// 正在办的那一回里照听到着的说；连过去一台都没碰到，先前听到的那一下作废。
    func testWhetherACarIsHeardRightNow() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        XCTAssertFalse(connector.hearsACar, "还没听到过")
        connector.heard(name: "宽屏车机")
        XCTAssertTrue(connector.hearsACar)
        connector.noLongerHeard()
        XCTAssertFalse(connector.hearsACar, "听满一段没有：不在了")
        connector.heard(name: "宽屏车机")
        let ask = WaitingAsk(connector)
        try await waitUntil("通道开始了") { [links] in links.all.count == 1 && links.all[0].started }
        XCTAssertTrue(connector.hearsACar, "正在办的那一回里也照这个说")
        try XCTUnwrap(links.all.last).send(.closed(.noCar))
        let outcome = try await ask.answered()
        XCTAssertEqual(outcome, .failed(.carNotHeard))
        XCTAssertFalse(connector.hearsACar, "连过去一台都没碰到：先前听到的那一下作废")
    }

    // MARK: 要到之后连接留着

    private var probes: [String] {
        notes.notes(about: BluetoothProbeRun.topic).map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 听到、点了、要到了热点、交给了投屏（投屏那一头接了）：那一行收起来。返回那条蓝牙通道。
    private func granted(_ connector: BluetoothCarConnector) async throws -> CarLink {
        let asked = casts.all.count
        let link = try await askedAfterHearing(connector)
        try await waitUntil("投屏那一头被叫到") { [casts] in casts.all.count == asked + 1 }
        if casts.takes { try await wait(connector, "交出去了") { $0 == .none } }
        return link
    }

    /// 车机给了热点之后，和它的蓝牙连接**留着**：不退订、不断开、不再往车机写一个字节，时钟上不挂断它的闹钟，
    /// 过多久都在；记一笔留下了，没有「放了」那一笔。留着的时候车机不广播，「听了一段没听到」不算数（连接在就是
    /// 车机在）。车机在这条连接上再推什么，不读、不记内容。之后用户停投屏（`cancel()`）也不动它。
    func testOnceTheCarGivesItsHotspotTheBluetoothLinkIsKeptAndNothingMoreIsWritten() async throws {
        let car = VirtualEasyConnBluetoothCar()
        let connector = connector(car, asShipped: true)
        let link = try await granted(connector)
        let written = car.received.count
        XCTAssertEqual([link.closes, link.keeps], [0, 1])
        XCTAssertEqual(probes.filter { $0.hasPrefix("state=kept") }.count, 1)
        XCTAssertFalse(probes.contains { $0.hasPrefix("state=released") })

        clock.advance(by: .seconds(300))
        XCTAssertEqual(link.closes, 0, "五分钟之后还留着")
        XCTAssertEqual(clock.pendingCount, 0, "没有到点断它的闹钟")
        XCTAssertEqual(car.received.count, written, "要到之后不再往车机写")

        connector.noLongerHeard()
        let unheard = await now(connector)
        XCTAssertEqual(unheard, .none, "连着的时候车机不广播：听不到不算「没听到」")

        let before = notes.notes.count
        link.send(.received(Data("later-secret-from-the-car".utf8)))
        XCTAssertEqual(notes.notes.count, before, "车机再推来的不读、不记")
        await connector.cancel()
        clock.advance(by: .seconds(10))
        XCTAssertEqual(link.closes, 0, "用户停的是投屏：蓝牙那一条不动")
        XCTAssertFalse(
            notes.notes.flatMap { $0.fields.map(\.value) }.contains { $0.contains("later-secret") })
    }

    /// App 退到后台时留着的那一条放不放，看有没有在投：
    /// - 没在投：放（进程一挂起就管不了它，车机却一直不广播）。
    /// - 正投着：不放；投屏在后台里收场的那一下才放。
    /// - 投屏在前台收场：不放；之后退到后台才放。
    /// - 投着退到后台、又回到前台、再收场：不放。
    func testLeavingTheForegroundLetsTheKeptLinkGoOnlyWhenNoCastIsOn() async throws {
        func released() -> [String] {
            probes.filter { $0.hasPrefix("state=released") }.map { $0.components(separatedBy: " heldMs=")[0] }
        }

        // 没在投。
        var connector = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        var link = try await granted(connector)
        clock.advance(by: .seconds(10))
        connector.leftForeground()
        XCTAssertEqual(link.closes, 1, "没在投：退到后台就放")
        XCTAssertEqual(released(), ["state=released how=background"])
        XCTAssertEqual(background.requests, 0, "留了十秒，早过了保持和静默：当场断，不用要后台时间")

        // 正投着：不放；后台里收场才放。
        connector = self.connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        link = try await granted(connector)
        connector.castBegan()
        clock.advance(by: .seconds(10))
        connector.leftForeground()
        XCTAssertEqual(link.closes, 0, "正投着：留着")
        clock.advance(by: .seconds(60))
        XCTAssertEqual(link.closes, 0)
        connector.castEnded()
        XCTAssertEqual(link.closes, 1, "投屏在后台里收场：放")
        XCTAssertEqual(released().last, "state=released how=cast_ended")

        // 投屏在前台收场：不放；再退到后台才放。
        connector = self.connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        link = try await granted(connector)
        connector.castBegan()
        clock.advance(by: .seconds(10))
        connector.castEnded()
        clock.advance(by: .seconds(60))
        XCTAssertEqual(link.closes, 0, "前台收场：留着")
        connector.leftForeground()
        XCTAssertEqual(link.closes, 1, "之后退到后台：放")
        XCTAssertEqual(released().last, "state=released how=background")

        // 投着退到后台、回到前台、再收场：不放。
        connector = self.connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        link = try await granted(connector)
        connector.castBegan()
        clock.advance(by: .seconds(10))
        connector.leftForeground()
        connector.cameToForeground()
        connector.castEnded()
        clock.advance(by: .seconds(60))
        XCTAssertEqual(link.closes, 0, "收场时在前台：留着")
        XCTAssertEqual(released().count, 3, "前三种各放了一回，这一种没放")
    }

    /// 刚要到（连上才 1 秒）就退到后台、没在投：放，可照旧保满 2 秒才断——向系统要一小段后台时间；要不到当场断。
    func testLettingTheKeptLinkGoRightAfterTheAnswerStillKeepsTheTwoSeconds() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        let link = try await granted(connector)
        connector.leftForeground()
        XCTAssertEqual(link.closes, 0, "连上才 1 秒：先不断")
        XCTAssertEqual(background.requests, 1, "要一小段后台时间把它保满")
        clock.advance(by: .milliseconds(999))
        XCTAssertEqual(link.closes, 0)
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1, "连上满 2 秒：断")
        XCTAssertEqual(background.ends, 1)
        XCTAssertTrue(
            probes.last?.hasPrefix("state=released how=background heldMs=2000") == true, "\(probes)")

        background.refuse()
        let other = self.connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        let second = try await granted(other)
        other.leftForeground()
        XCTAssertEqual(second.closes, 1, "要不到后台时间：当场断")
        XCTAssertTrue(probes.last?.hasPrefix("state=released how=forced") == true, "\(probes)")
    }

    /// 留着一条的时候用户又来要一回（这台名下的热点清掉了、改连另一台）：留着的那一条先放，真的断开之后再等够
    /// 间隔才连下一条——任何时候只有一条蓝牙连接。
    func testAskingAgainWhileALinkIsKeptReleasesItFirstAndThenWaitsTheGap() async throws {
        let car = VirtualEasyConnBluetoothCar()
        let connector = connector(car, gap: .seconds(5))
        let first = try await granted(connector)
        clock.advance(by: .seconds(30))
        XCTAssertEqual(first.closes, 0)

        connector.heard(name: "车机")
        await connector.connect()
        let resting = await now(connector)
        XCTAssertEqual(resting, .working(.resting), "上一条还在：先歇着")
        XCTAssertEqual(first.closes, 1, "留着的那一条先放")
        XCTAssertTrue(probes.contains { $0.hasPrefix("state=released how=replaced") }, "\(probes)")
        XCTAssertEqual(links.all.count, 1, "断开之后还要等够间隔")
        clock.advance(by: .milliseconds(4_999))
        XCTAssertEqual(links.all.count, 1)
        clock.advance(by: .milliseconds(1))
        try await waitUntil("等够了间隔：连下一条") { [links] in links.all.count == 2 }
        XCTAssertEqual(links.all.last?.started, true)
    }

    /// 留着的那条连接是车机那头先断的（或者走远了、蓝牙关了）：记一笔，不重连（只有用户点了才去碰车机）；之后
    /// 「听了一段没听到」照常算数，用户再点照常连。
    func testACarThatDropsTheKeptLinkIsNotedAndNothingReconnects() async throws {
        let car = VirtualEasyConnBluetoothCar()
        let connector = connector(car)
        let link = try await granted(connector)
        clock.advance(by: .seconds(40))
        link.send(.closed(.peerClosed))
        XCTAssertEqual(link.closes, 0, "不是我们断的")
        XCTAssertTrue(probes.last?.hasPrefix("state=released how=peer heldMs=41000") == true, "\(probes)")
        clock.advance(by: .seconds(120))
        XCTAssertEqual(links.all.count, 1, "不自己重连")
        let state = await now(connector)
        XCTAssertEqual(state, .none)

        connector.noLongerHeard()
        let unheard = await now(connector)
        XCTAssertEqual(unheard, .notHeard(stillListening: true), "连接没了：听不到又算数了")
        connector.heard(name: "车机")
        await connector.connect()
        XCTAssertEqual(links.all.count, 2, "用户再点：照常连（上一条已经没了，不用等它）")
    }

    /// 热点要到了却没用上：投屏那一头没接（不是「已经有一次投屏」的那一种）、用户在交接的那一下点了停止——留下的
    /// 那条连接放掉（照平常的保持 / 静默规矩）。已经有一次投屏在投的那一种留着。
    func testAGrantedLinkThatIsNotUsedIsLetGo() async throws {
        casts.takes = false
        var connector = connector(VirtualEasyConnBluetoothCar())
        var link = try await granted(connector)
        try await wait(connector, "没成") { $0 == .failed(.interrupted) }
        XCTAssertEqual(link.closes, 1, "投屏那一头没接：放")
        XCTAssertTrue(probes.last?.hasPrefix("state=released how=not_used") == true, "\(probes)")

        casts.refusal = .alreadyCasting
        connector = self.connector(VirtualEasyConnBluetoothCar())
        link = try await granted(connector)
        try await wait(connector, "那一行收起来") { $0 == .none }
        clock.advance(by: .seconds(30))
        XCTAssertEqual(link.closes, 0, "已经有一次投屏在投：留着")

        casts.takes = true
        casts.holds = true
        connector = self.connector(VirtualEasyConnBluetoothCar())
        let asked = casts.all.count
        link = try await askedAfterHearing(connector)
        try await waitUntil("投屏那一头被叫到") { [casts] in casts.all.count == asked + 1 }
        await connector.cancel()
        casts.letGo()
        try await wait(connector, "回到听到了") { if case .heard = $0 { true } else { false } }
        let abandoned = link
        try await waitUntil("用户在交接那一下不要了：放") { abandoned.closes == 1 }
        try await waitUntil("开始了的那一次投屏照旧停掉") { [stops] in stops.count == 1 }
    }

    /// 车机答「要到了」的那一下，正好一次平常的投屏先开始了（车机这时在网络上露了面，自动连上了）：蓝牙这一回
    /// 已经不算数，探测那一头却照「要到了」把连接留下了——没人用它，放手，照平常的规矩保满了断。
    func testAGrantThatArrivesJustAfterTheAskWasCalledOffIsLetGo() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        connector.heard(name: "车机")
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)
        // 探测收场、告诉通道「留着」的那一下，别的事先到：一次投屏开始了，蓝牙让开。
        link.onKeep { [connector] in connector.castBegan() }
        link.send(.connecting)
        link.send(.connected)
        link.send(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(1))
        try await waitUntil("车机答了、探测那一头说过留着") { link.keeps == 1 }
        XCTAssertTrue(casts.all.isEmpty, "这一回不算数了：不交给投屏")
        XCTAssertFalse(story.contains { $0.hasPrefix("state=granted") }, "\(story)")
        clock.advance(by: .seconds(3))
        XCTAssertEqual(link.closes, 1, "留下的那一条没人用：放")
        XCTAssertTrue(probes.last?.hasPrefix("state=released how=not_used") == true, "\(probes)")
    }

    // MARK: 对车机要轻

    /// 车机拿 `0x59` 应答身份报备的那一种情形重演：我们报完身份，车机拿 `0x59` 回（内容我们不解），另外自己推一条
    /// 裸文本通知。**收到 `0x59` 就当它收到了，接着请它建网**；它先答「在办」，隔 1 秒再问，拿到热点，交给投屏。
    /// 早期版本因未识别 `0x59` 会等满 6 秒超时断开、一次都不发「请建网」。记录里 `0x59` 只有命令号和字节数。
    func testACarThatAcknowledgesTheHelloWithItsOwnCommandIsAskedForTheNetworkAllTheSame() async throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.answersHelloAs = 0x59
        behavior.statuses = [-1, 1]
        let car = VirtualEasyConnBluetoothCar(behavior)
        let connector = connector(car)
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        link.send(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(1))
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50], "收到 0x59 就接着请建网，不等它回 0x30")
        // 车机自己推来的那一条通知：不是帧，不当成读不懂的，也不打断什么。
        car.pushRaw(Data("ftBindSuccess".utf8)).forEach { link.send(.received($0)) }
        clock.advance(by: EasyConnBluetooth.buildNetAsksAgainAfter)
        XCTAssertEqual(car.received.map(\.command), [0x30, 0x50, 0x50])
        try await casts.waitForOne()
        XCTAssertEqual(
            casts.all.first?.network, BluetoothCarNetwork(name: "CarAP-1234", password: "car-secret-1"))
        // 投屏那一头接了之后「交出去了」那一笔才记：等那一行收起来再核。
        try await wait(connector, "交出去了，那一行收起来") { $0 == .none }
        XCTAssertEqual(
            story,
            ["state=started", "state=opened", "state=waiting", "state=granted answer=join", "state=handed"],
            "车机先答了一条「在办」（又问了一遍的那一下记 waiting），再给的热点")

        let probe = notes.notes(about: "ble.probe").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        let acknowledged = try XCTUnwrap(probe.first { $0.contains("command=0x59") }, "\(probe)")
        XCTAssertFalse(acknowledged.contains("malformed=1"), acknowledged)
        XCTAssertTrue(acknowledged.contains("fields=payload"), "只记命令号和内容多少字节：\(acknowledged)")
        for secret in ["HU-0001-TEST", "uuid", "pwd", "blesdk", "1234"] {
            XCTAssertFalse(acknowledged.contains(secret), "0x59 的内容不进记录：\(acknowledged)")
        }
        XCTAssertTrue(probe.contains { $0.contains("command=bind") }, "那条通知记一笔：\(probe)")
        XCTAssertFalse(probe.contains { $0.contains("malformed=1") }, "没有一条被当成读不懂的：\(probe)")
    }

    /// 蓝牙连上之后至少保持 2 秒才断开（车机连上约 1.5 秒后自己要推一条通知）：连上不到 2 秒用户就点了停止的，
    /// 那一行当场回到「听到了」，连接到满 2 秒才放；已经连了 2 秒以上的当场断。
    func testTheLinkIsKeptForTwoSecondsAfterConnectingEvenWhenTheUserStops() async throws {
        XCTAssertEqual(BluetoothCarConnector.holdAfterConnecting, .seconds(2))
        XCTAssertEqual(BluetoothCarConnector.limits.holdsAtLeast, .seconds(2), "平常用的时限带着这一条")
        let car = VirtualEasyConnBluetoothCar()
        let connector = connector(car, asShipped: true)
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        clock.advance(by: .milliseconds(500))
        await connector.cancel()
        let stopped = await now(connector)
        XCTAssertEqual(stopped, .heard(name: "宽屏车机"), "用户点了停止：那一行当场回去")
        XCTAssertEqual(link.closes, 0, "连上才 0.5 秒：先不断")
        clock.advance(by: .milliseconds(1_499))
        XCTAssertEqual(link.closes, 0, "差 1 毫秒到 2 秒：还不断")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1, "满 2 秒：断开")

        // 连了 2 秒以上再停：当场断。（先过掉两回之间的间隔。）
        clock.advance(by: BluetoothCarConnector.gapBetweenAttempts)
        await connector.connect()
        let second = try XCTUnwrap(links.all.last)
        second.send(.connecting)
        second.send(.connected)
        clock.advance(by: .seconds(3))
        await connector.cancel()
        XCTAssertEqual(second.closes, 1)
        // 连接是怎么放的、从连上到放一共多久，各记一笔。
        // 这两回一次读写都没有过（通道没开）：不带「离最后一次读写多久」。
        let released = notes.notes(about: BluetoothProbeRun.topic).filter { $0["state"] == "released" }
        XCTAssertEqual(
            released.map { "\($0["how"] ?? "") \($0["heldMs"] ?? "") \($0["idleMs"] ?? "-")" },
            ["held 2000 -", "now 3000 -"])
    }

    /// 通道没建成的那几种（通知订不上、对面要求先配对、这种摆法不做）也一样：连上的确实是车机，没成当场说，蓝牙
    /// 连接到满 2 秒才放（原来通道自己当场断，漏了这几种）。
    func testAChannelThatCouldNotBeSetUpIsStillKeptForTwoSeconds() async throws {
        let failures: [(BluetoothCarLinkEnding, BluetoothCarConnection.Failure)] = [
            (.subscribeFailed, .interrupted), (.pairingRequired, .pairingNotCompleted),
            (.unsupported, .carDoesNotSupport),
        ]
        XCTAssertEqual(
            Set(failures.map(\.0)),
            Set(
                [
                    BluetoothCarLinkEnding.noCar, .unavailable, .connectFailed, .connectTimedOut,
                    .serviceMissing, .unsupported, .subscribeFailed, .pairingRequired, .setupTimedOut,
                    .peerClosed, .closed,
                ].filter(\.leavesTheConnectionUp)), "通道把连接留给拿着它的那一方来断的，就是这三种")
        for (ending, failure) in failures {
            let connector = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
            connector.heard(name: "宽屏车机")
            await connector.connect()
            let link = try XCTUnwrap(links.all.last)
            link.send(.connecting)
            link.send(.connected)
            clock.advance(by: .milliseconds(300))
            link.send(.failed(ending))
            let said = await now(connector)
            XCTAssertEqual(said, .failed(failure), "\(ending)：没成当场说")
            XCTAssertEqual(link.closes, 0, "\(ending)：连上才 0.3 秒，先不断")
            clock.advance(by: .milliseconds(1_699))
            XCTAssertEqual(link.closes, 0, "\(ending)：差 1 毫秒到 2 秒")
            clock.advance(by: .milliseconds(1))
            XCTAssertEqual(link.closes, 1, "\(ending)：满 2 秒，断开")
        }
    }

    /// 上一条蓝牙连接还保着没断（连上不到 2 秒就收场了）时再点：**先等它真的断开，再等够间隔**，才开下一条——
    /// 任何时候只有一条蓝牙连接，拿「断开了」当门、不拿钟估。那一行说「还要等」，最多
    /// `restsAtMost`（保着的 2 秒 + 间隔 5 秒）。
    func testTheNextLinkWaitsForThePreviousOneToBeReallyReleasedAndThenTheGap() async throws {
        XCTAssertEqual(BluetoothCarConnector.restsAtMost, .seconds(7))
        let connector = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let first = try XCTUnwrap(links.all.last)
        first.send(.connecting)
        first.send(.connected)
        await connector.cancel()
        XCTAssertEqual(first.closes, 0, "刚连上就点了停止：连接还保着")

        await connector.connect()
        let resting = await now(connector)
        XCTAssertEqual(resting, .working(.resting))
        XCTAssertEqual(story.last, "state=resting waitMs=5000 held=1")
        XCTAssertEqual(links.all.count, 1, "上一条没断：不开第二条")
        clock.advance(by: .seconds(2))
        XCTAssertEqual(first.closes, 1, "保满 2 秒：上一条断开")
        XCTAssertEqual(links.all.count, 1, "刚断开：还要等间隔")
        clock.advance(by: .milliseconds(4_999))
        XCTAssertEqual(links.all.count, 1, "断开之后差 1 毫秒到 5 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(links.all.count, 2, "断开之后满 5 秒：开了")
        let reaching = await now(connector)
        XCTAssertEqual(reaching, .working(.reaching))
        XCTAssertTrue(try XCTUnwrap(links.all.last).started)
    }

    /// 门是「上一条真的断开了」，不是钟：间隔给 0 的连接器，上一条还保着的时候再点照样不开，断开的那一下才开。
    func testTheGateIsTheReleaseItselfNotTheClock() async throws {
        let limits = BluetoothProbeRun.Limits(holdsAtLeast: .seconds(2))
        let connector = connector(VirtualEasyConnBluetoothCar(), limits: limits)
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let first = try XCTUnwrap(links.all.last)
        first.send(.connecting)
        first.send(.connected)
        await connector.cancel()
        await connector.connect()
        let resting = await now(connector)
        XCTAssertEqual(resting, .working(.resting), "间隔是 0，可上一条还没断")
        clock.advance(by: .milliseconds(1_999))
        XCTAssertEqual(links.all.count, 1)
        // 等的工夫里用户点了停止、又点了一回：还是等同一条断开，断开之后只开一条。
        await connector.cancel()
        await connector.connect()
        XCTAssertEqual(links.all.count, 1)
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(first.closes, 1)
        XCTAssertEqual(links.all.count, 2, "上一条断开的那一下：开了")
        clock.advance(by: .seconds(10))
        XCTAssertEqual(links.all.count, 2, "只开一条")
    }

    /// 两回连接之间至少隔 `gapBetweenAttempts`：上一条通道刚收场就再点的，那一行照样是「在连」，通道等够了才开；
    /// 等的工夫里再点什么都不做（任何时候只有一条蓝牙连接）；等的工夫里点了停止的，到点也不开。
    func testASecondAttemptWaitsUntilTheGapHasPassed() async throws {
        XCTAssertEqual(BluetoothCarConnector.gapBetweenAttempts, .seconds(5))
        let car = VirtualEasyConnBluetoothCar()
        let connector = connector(car, gap: BluetoothCarConnector.gapBetweenAttempts)
        connector.heard(name: "宽屏车机")
        await connector.connect()
        XCTAssertEqual(links.all.count, 1, "头一回：没有上一条，当场连")
        let first = try XCTUnwrap(links.all.last)
        first.send(.connecting)
        first.send(.closed(.connectFailed))
        let failed = await now(connector)
        XCTAssertEqual(failed, .failed(.carNotReached))

        // 上一条收场 2 秒之后再点：间隔从上一条收场算，还差 3 秒。那一行说「还要等」。
        clock.advance(by: .seconds(2))
        let tapped = clock.scheduledCount
        let second = Task { await connector.connect() }
        try await wait(connector, "那一行说还要等") { $0 == .working(.resting) }
        let waiting = await clock.newTimer(since: tapped, lasting: .seconds(3))
        XCTAssertTrue(waiting, "等够剩下 3 秒的闹钟挂上了（不是从点的那一下重新算 5 秒）")
        XCTAssertEqual(story.last, "state=resting waitMs=3000")
        XCTAssertEqual(links.all.count, 1, "还没等够：不开第二条通道")
        await connector.connect()
        XCTAssertEqual(links.all.count, 1, "等的工夫里再点：什么都不做")
        clock.advance(by: .seconds(2))
        XCTAssertEqual(links.all.count, 1, "又过 2 秒：还差 1 秒")
        clock.advance(by: .seconds(1))
        await second.value
        XCTAssertEqual(links.all.count, 2, "从上一条收场算满 5 秒：开了")
        XCTAssertTrue(try XCTUnwrap(links.all.last).started)
        let reaching = await now(connector)
        XCTAssertEqual(reaching, .working(.reaching), "等够了：那一行换回「在连」")

        // 这一条收场之后紧跟着再点，等的工夫里用户点了停止：到点也不开。
        let again = try XCTUnwrap(links.all.last)
        again.send(.connecting)
        again.send(.closed(.connectFailed))
        let retapped = clock.scheduledCount
        let third = Task { await connector.connect() }
        try await wait(connector, "又说还要等") { $0 == .working(.resting) }
        let waitingAgain = await clock.newTimer(since: retapped, lasting: .seconds(5))
        XCTAssertTrue(waitingAgain)
        await connector.cancel()
        clock.advance(by: .seconds(5))
        await third.value
        XCTAssertEqual(links.all.count, 2, "等的工夫里不要了：不开")
        let after = await now(connector)
        XCTAssertEqual(after, .heard(name: "宽屏车机"))

        // 等的工夫里点了停止、紧跟着又点了一回：前一回的闹钟到点不算数，只有后一回开一条、而且真的开始连。
        await connector.connect()
        XCTAssertEqual(links.all.count, 3, "间隔早过了：当场开")
        let fourth = try XCTUnwrap(links.all.last)
        fourth.send(.connecting)
        fourth.send(.closed(.connectFailed))
        await connector.connect()
        clock.advance(by: .seconds(1))
        await connector.cancel()
        await connector.connect()
        let restingAgain = await now(connector)
        XCTAssertEqual(restingAgain, .working(.resting))
        XCTAssertEqual(story.last, "state=resting waitMs=4000", "后一回：从上一条断开算，还差 4 秒")
        clock.advance(by: .seconds(4))
        XCTAssertEqual(links.all.count, 4, "只开一条")
        XCTAssertTrue(try XCTUnwrap(links.all.last).started, "开的是后一回的，真的开始连了")
        let last = await now(connector)
        XCTAssertEqual(last, .working(.reaching))
        clock.advance(by: .seconds(10))
        XCTAssertEqual(links.all.count, 4)
    }

    func testWithoutBluetoothOrWithoutAScriptItSaysSoAndOpensNothing() async {
        let car = VirtualEasyConnBluetoothCar()
        let noBluetooth = connector(car, bluetooth: false)
        noBluetooth.heard(name: nil)
        await noBluetooth.connect()
        let first = await now(noBluetooth)
        XCTAssertEqual(first, .failed(.bluetoothUnavailable))

        let noScript = connector(car, scripts: false)
        noScript.heard(name: nil)
        await noScript.connect()
        let second = await now(noScript)
        XCTAssertEqual(second, .failed(.interrupted))
        XCTAssertTrue(links.all.isEmpty)
        XCTAssertEqual(
            story,
            [
                "state=started", "state=failed reason=bluetoothUnavailable ending=noLink", "state=started",
                "state=failed reason=interrupted ending=noScript",
            ])
    }

    // MARK: 用户不要了

    func testCancellingBeforeTheNetworkIsGivenDropsTheLinkAndLateNewsIsIgnored() async throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [-1, 1]
        let car = VirtualEasyConnBluetoothCar(behavior)
        let connector = connector(car)
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.opened(maximumChunk: 20))

        await connector.cancel()
        let back = await now(connector)
        XCTAssertEqual(back, .heard(name: "宽屏车机"), "回到「听到了」，可以再点")
        XCTAssertEqual(link.closes, 1)
        // 脚本要等的那一秒到了、通道晚报的事：都不作数，一个字节都没写给车机。
        clock.advance(by: .seconds(2))
        link.send(.closed(.peerClosed))
        XCTAssertTrue(car.received.isEmpty)
        let after = await now(connector)
        XCTAssertEqual(after, .heard(name: "宽屏车机"))
        XCTAssertTrue(casts.all.isEmpty)
        XCTAssertEqual(story, ["state=started", "state=opened", "state=cancelled why=user"])
        XCTAssertEqual(clock.pendingCount, 0)

        // 没在办的时候点取消：什么都不做。
        await connector.cancel()
        XCTAssertEqual(story.count, 3)
    }

    /// 正在办的时候，「这一段没再听到」不把它打断；没成之后那一句留着（用户刚点过，要看得到为什么没成），
    /// 到用不着蓝牙这条路了才收起来。
    func testNoLongerHearingTheCarDoesNotInterruptWorkAndAFailureStaysUntilDismissed() async throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [-2]
        let connector = connector(VirtualEasyConnBluetoothCar(behavior))
        connector.heard(name: "宽屏车机")
        await connector.connect()
        connector.noLongerHeard()
        connector.heard(name: "宽屏车机")
        let working = await now(connector)
        XCTAssertEqual(working, .working(.reaching))

        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.opened(maximumChunk: 20))
        clock.advance(by: .seconds(1))
        let failed = await now(connector)
        XCTAssertEqual(failed, .failed(.carRefused))
        connector.heard(name: "宽屏车机")
        let kept = await now(connector)
        XCTAssertEqual(kept, .failed(.carRefused), "又听到了一包，那一句没成的话还在")
        connector.noLongerHeard()
        let stillSaid = await now(connector)
        XCTAssertEqual(stillSaid, .failed(.carRefused), "这一段没听到：那一句还在")
        // 没成之后还可以再点：这一次车机不在了，落到「没连上车机」。
        await connector.connect()
        let again = try XCTUnwrap(links.all.last)
        again.send(.closed(.noCar))
        let notReached = await now(connector)
        XCTAssertEqual(notReached, .failed(.carNotHeard))
        connector.dismiss()
        let cleared = await now(connector)
        XCTAssertEqual(cleared, .none)
        // 「听到了」的那一行，一段没听到就收起来（换成「没听到」）。
        connector.heard(name: "宽屏车机")
        connector.noLongerHeard()
        let gone = await now(connector)
        XCTAssertEqual(gone, .notHeard(stillListening: true))
    }

    // MARK: 等配对的那一句

    /// 蓝牙连上了、通道 2 秒还没建好：换成「请确认配对」那一步；通道建好了接着问。只换一句话，不收场。
    func testAfterTwoSecondsWithoutAChannelItSaysPairingMayBeWaiting() async throws {
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        behavior.statuses = [1]
        let connector = connector(VirtualEasyConnBluetoothCar(behavior))
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        clock.advance(by: .seconds(5))
        let reaching = await now(connector)
        XCTAssertEqual(reaching, .working(.reaching), "还没连上蓝牙：不说配对")
        link.send(.connected)
        clock.advance(by: .milliseconds(1999))
        let notYet = await now(connector)
        XCTAssertEqual(notYet, .working(.reaching))
        clock.advance(by: .milliseconds(1))
        let pairing = await now(connector)
        XCTAssertEqual(pairing, .working(.pairing))
        XCTAssertEqual(link.closes, 0, "只换一句话")

        link.send(.opened(maximumChunk: 20))
        let asking = await now(connector)
        XCTAssertEqual(asking, .working(.asking))
        clock.advance(by: .seconds(1))
        try await casts.waitForOne()
        try await wait(connector, "那一行收起来") { $0 == .none }
        XCTAssertEqual(
            story,
            [
                "state=started", "state=pairing", "state=opened", "state=granted answer=join",
                "state=handed",
            ])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 已经配过对的：通道在 2 秒里建好，那一句不出现，闹钟撤掉。配对没完成、用户不要了、退到后台：闹钟也都撤掉。
    func testThePairingHintIsWithdrawnOnEveryWayOut() async throws {
        // 2 秒里建好了通道。
        let quick = connector(VirtualEasyConnBluetoothCar())
        _ = try await askedAfterHearing(quick)
        try await casts.waitForOne()
        try await wait(quick, "那一行收起来") { $0 == .none }
        XCTAssertFalse(story.contains("state=pairing"))
        XCTAssertEqual(clock.pendingCount, 0)

        // 等着配对时，车机那一头说配对没过。
        let refused = connector(VirtualEasyConnBluetoothCar())
        refused.heard(name: "宽屏车机")
        await refused.connect()
        var link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        clock.advance(by: .seconds(1))
        link.send(.closed(.pairingRequired))
        let failed = await now(refused)
        XCTAssertEqual(failed, .failed(.pairingNotCompleted))
        XCTAssertEqual(clock.pendingCount, 0)
        clock.advance(by: .seconds(5))
        let still = await now(refused)
        XCTAssertEqual(still, .failed(.pairingNotCompleted), "撤掉的闹钟不回头改那一句")

        // 等着配对时用户点了停止。
        let cancelled = connector(VirtualEasyConnBluetoothCar())
        cancelled.heard(name: "宽屏车机")
        await cancelled.connect()
        link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        clock.advance(by: .seconds(2))
        let pairing = await now(cancelled)
        XCTAssertEqual(pairing, .working(.pairing))
        await cancelled.cancel()
        let back = await now(cancelled)
        XCTAssertEqual(back, .heard(name: "宽屏车机"))
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 通道连上的头一台不是车机（没有那个服务），回头又连一台：上一台的 2 秒闹钟不留着——不在没连着谁的时候
    /// 说「请确认配对」，也不顶掉这一台自己的闹钟；已经说了的退回「在连」。
    func testThePairingHintBelongsToTheDeviceBeingConnected() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)

        // 头一台：连上 1.5 秒发现不是车机，通道回头接着听。它的闹钟还差 0.5 秒。
        link.send(.connecting)
        link.send(.connected)
        clock.advance(by: .milliseconds(1500))
        // 第二台开始连：上一台的闹钟撤掉了。
        link.send(.connecting)
        XCTAssertEqual(clock.pendingCount, 0, "上一台的闹钟不留着")
        clock.advance(by: .seconds(3))
        let reaching = await now(connector)
        XCTAssertEqual(reaching, .working(.reaching), "还没连上第二台：不说配对")
        XCTAssertFalse(story.contains("state=pairing"))

        // 第二台连上：闹钟从这一下重新算 2 秒。
        link.send(.connected)
        clock.advance(by: .milliseconds(1999))
        let notYet = await now(connector)
        XCTAssertEqual(notYet, .working(.reaching))
        clock.advance(by: .milliseconds(1))
        let pairing = await now(connector)
        XCTAssertEqual(pairing, .working(.pairing))

        // 说了「请确认配对」之后这一台也断了、又连第三台：退回「在连」。
        link.send(.connecting)
        let back = await now(connector)
        XCTAssertEqual(back, .working(.reaching))
        XCTAssertEqual(clock.pendingCount, 0)
        link.send(.connected)
        link.send(.opened(maximumChunk: 20))
        let asking = await now(connector)
        XCTAssertEqual(asking, .working(.asking))
        // 通道建好：这一台的闹钟也撤掉了（这时钟上挂着的是脚本自己的，所以不数个数，看到点之后那一句变没变）。
        clock.advance(by: .milliseconds(500))
        let stillAsking = await now(connector)
        XCTAssertEqual(stillAsking, .working(.asking))
        XCTAssertEqual(story, ["state=started", "state=pairing", "state=opened"])
    }

    // MARK: 退到后台

    /// 连着车机问到一半时 App 退到后台：当场断开，那一行收起来。
    func testLeavingTheForegroundDropsTheLinkAndTheRow() async throws {
        // 通道开了、脚本要等的那一秒还没到：正停在「在问」上。
        let asking = connector(VirtualEasyConnBluetoothCar())
        asking.heard(name: "宽屏车机")
        await asking.connect()
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        link.send(.opened(maximumChunk: 20))
        asking.leftForeground()
        let gone = await now(asking)
        XCTAssertEqual(gone, .none)
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(story, ["state=started", "state=opened", "state=cancelled why=background"])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// App 退到后台之后才来叫的（控制器试投到点转来问车机，而它那一头晚一步才知道退了后台）：不起——不建通道，
    /// 一个字节都不碰车机，那一行不变，记一笔 `state=not_started why=background`。两种叫法都一样。回到前台之后
    /// 照常起。
    func testNothingStartsBetweenLeavingTheForegroundAndComingBack() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        connector.heard(name: "宽屏车机")
        connector.leftForeground()
        await connector.connectEvenIfNotHeard()
        let idle = await now(connector)
        XCTAssertEqual(idle, .none, "没听到也去连的那一种：不起")
        // 退到后台之后迟到的一包广播：那一行摆出来了，平常的那一下点按（要是有谁叫）也不起。
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let heard = await now(connector)
        XCTAssertEqual(heard, .heard(name: "宽屏车机"))
        XCTAssertEqual(links.all.count, 0, "没有建通道：没碰车机")
        XCTAssertEqual(story, ["state=not_started why=background", "state=not_started why=background"])
        XCTAssertEqual(clock.pendingCount, 0)

        connector.cameToForeground()
        await connector.connectEvenIfNotHeard()
        let working = await now(connector)
        XCTAssertEqual(working, .working(.reaching), "回到前台：照常起")
        XCTAssertEqual(links.all.count, 1)
        XCTAssertEqual(story.last, "state=started")
        await connector.cancel()
    }

    /// 连上车机不到 2 秒 App 就退到后台：那一行照样当场收起来，**蓝牙连接照样保满 2 秒**——向系统要一小段后台
    /// 时间（进程被挂起之后到点断开的那只闹钟不走，连接会一直占着车机）；连接断开的那一下
    /// 把后台时间还回去。
    func testLeavingTheForegroundKeepsTheTwoSecondsWithBackgroundTimeFromTheSystem() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        clock.advance(by: .milliseconds(500))
        connector.leftForeground()
        let gone = await now(connector)
        XCTAssertEqual(gone, .none)
        XCTAssertEqual(background.requests, 1, "连接还保着：向系统要了一段后台时间")
        XCTAssertEqual(link.closes, 0, "要到了：不当场断")
        XCTAssertEqual(
            story, ["state=started", "state=cancelled why=background", "state=background task=granted"])
        // 又退了一回后台（回了一下前台）：手上已经有一段，新要的当场还。
        connector.leftForeground()
        XCTAssertEqual([background.requests, background.ends], [2, 1])
        clock.advance(by: .milliseconds(1_499))
        XCTAssertEqual([link.closes, background.ends], [0, 1])
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1, "满 2 秒：断开")
        XCTAssertEqual(background.ends, 2, "断开的那一下把后台时间还回去")
        // 之后再退后台：没有保着的连接，不要。
        connector.leftForeground()
        XCTAssertEqual(background.requests, 2)
    }

    /// 投着的时候 App 在后台、投屏收场了：留着的那条连接这时放手，可它连上还不满 2 秒，要等够了才断。进程一被
    /// 挂起那只闹钟就不走，所以和退到后台时一样——向系统要一小段后台时间，断开的那一下还回去；系统说那一段快
    /// 用完了、或者要不到，当场断。
    func testACastEndingInTheBackgroundHoldsTheLinkOnBackgroundTimeOrDropsItAtOnce() async throws {
        var connector = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        var link = try await granted(connector)
        connector.castBegan()
        connector.leftForeground()
        XCTAssertEqual([link.closes, background.requests], [0, 0], "正投着：不放，也不要后台时间")
        connector.castEnded()
        XCTAssertEqual(link.closes, 0, "连上才 1 秒：先不断")
        XCTAssertEqual(background.requests, 1, "向系统要了一段后台时间")
        XCTAssertEqual(story.last, "state=background task=granted")
        clock.advance(by: .milliseconds(999))
        XCTAssertEqual([link.closes, background.ends], [0, 0], "差 1 毫秒满 2 秒")
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(link.closes, 1, "满 2 秒：断开")
        XCTAssertEqual(background.ends, 1, "断开的那一下把后台时间还回去")
        XCTAssertTrue(
            probes.last?.hasPrefix("state=released how=cast_ended heldMs=2000") == true, "\(probes)")

        // 系统说那一段快用完了：当场断、当场还。
        connector = self.connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        link = try await granted(connector)
        connector.castBegan()
        connector.leftForeground()
        connector.castEnded()
        XCTAssertEqual([link.closes, background.requests], [0, 2])
        background.expire()
        XCTAssertEqual(link.closes, 1, "后台时间快用完了：当场断")
        XCTAssertEqual(story.last, "state=background task=expired")
        XCTAssertEqual(background.ends, 2)

        // 要不到：当场断。
        background.refuse()
        connector = self.connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        link = try await granted(connector)
        connector.castBegan()
        connector.leftForeground()
        connector.castEnded()
        XCTAssertEqual(link.closes, 1, "要不到后台时间：当场断")
        XCTAssertEqual(story.last, "state=background task=refused")
        XCTAssertTrue(probes.last?.hasPrefix("state=released how=forced") == true, "\(probes)")

        // 留了一阵才收场的：放手的那一下当场就断了，没有要保满的，不向系统要。
        let asked = background.requests
        connector = self.connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        link = try await granted(connector)
        connector.castBegan()
        connector.leftForeground()
        clock.advance(by: .seconds(60))
        connector.castEnded()
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(background.requests, asked, "当场断了：不要后台时间")
    }

    /// 投屏收场的那一声是控制器在它自己的线程上说的，不在主线程上：向系统要后台时间的那个口子这时就是在那条
    /// 线程上被叫的。App 里接的那一头不能当自己在主线程上——系统的那一句只能在主线程上说，它得自己换过去
    /// （`testTheCompositionRootWiresTheWholeWay` 拿源码文字钉着）。
    func testACastEndingOffTheMainThreadAsksForBackgroundTimeOnThatThread() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        let link = try await granted(connector)
        connector.castBegan()
        connector.leftForeground()
        let said = expectation(description: "那一声在别的线程上说完了")
        Thread.detachNewThread {
            connector.castEnded()
            said.fulfill()
        }
        await fulfillment(of: [said], timeout: 10)
        XCTAssertEqual(link.closes, 0, "连上才 1 秒：先不断")
        XCTAssertEqual(background.requests, 1, "向系统要了一段后台时间")
        XCTAssertEqual(background.requestsOffTheMainThread, 1, "就是在说那一声的线程上要的，不是主线程")
    }

    /// 要不到后台时间：当场断（不能让连接挂在后台）。要到了、系统说那一段快用完了：也当场断、当场还。
    func testWithoutBackgroundTimeOrWhenItRunsOutTheLinkIsDroppedAtOnce() async throws {
        let refused = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        refused.heard(name: "宽屏车机")
        await refused.connect()
        let first = try XCTUnwrap(links.all.last)
        first.send(.connecting)
        first.send(.connected)
        background.refuse()
        refused.leftForeground()
        XCTAssertEqual(background.requests, 1)
        XCTAssertEqual(first.closes, 1, "要不到：当场断")
        XCTAssertEqual(story.last, "state=background task=refused")
        clock.advance(by: .seconds(2))
        XCTAssertEqual(first.closes, 1, "到点的那只闹钟撤了：不再断一回")
        let forced = notes.notes(about: BluetoothProbeRun.topic).filter { $0["state"] == "released" }
        XCTAssertEqual(forced.map { "\($0["how"] ?? "") \($0["heldMs"] ?? "")" }, ["forced 0"])
    }

    func testBackgroundTimeRunningOutDropsTheLinkAtOnce() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar(), asShipped: true)
        connector.heard(name: "宽屏车机")
        await connector.connect()
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        connector.leftForeground()
        XCTAssertEqual([link.closes, background.ends], [0, 0])
        clock.advance(by: .seconds(1))
        background.expire()
        XCTAssertEqual(link.closes, 1, "系统说时间快用完了：当场断")
        XCTAssertEqual(background.ends, 1, "当场还")
        XCTAssertEqual(story.suffix(2), ["state=background task=granted", "state=background task=expired"])
        clock.advance(by: .seconds(5))
        XCTAssertEqual([link.closes, background.ends], [1, 1])
        // 回到前台再点：上一条是 1 秒那一下真的断开的，从那里起算间隔——已经过了 5 秒，当场开。
        connector.cameToForeground()
        connector.heard(name: "宽屏车机")
        await connector.connect()
        XCTAssertEqual(links.all.count, 2)
    }

    /// 已经交给投屏的那一下 App 退到后台：不动它，投屏那一头接了就照常交出去。
    func testLeavingTheForegroundWhileHandingOverLeavesTheCastAlone() async throws {
        let handing = connector(VirtualEasyConnBluetoothCar())
        casts.holds = true
        _ = try await askedAfterHearing(handing)
        try await casts.waitForOne()
        handing.leftForeground()
        let unchanged = await now(handing)
        XCTAssertEqual(unchanged, .working(.handing))
        casts.letGo()
        try await wait(handing, "那一行收起来") { $0 == .none }
        XCTAssertEqual(story.last, "state=handed")
    }

    // MARK: 照平常那样开投了

    /// 连着车机问到一半，照平常那样开投了（车机在网络上露了面、自动连上了，或者用户点了清单里的那一行）：
    /// 当场断开、那一行收起来，不算没成；车机迟到的回答不理，热点不交出去——不然会把刚开始的那一次顶掉重来。
    func testACastThatBeganAnotherWayStandsTheBluetoothSideDown() async throws {
        let asking = connector(VirtualEasyConnBluetoothCar())
        asking.heard(name: "宽屏车机")
        await asking.connect()
        let link = try XCTUnwrap(links.all.last)
        link.send(.connecting)
        link.send(.connected)
        link.send(.opened(maximumChunk: 20))
        asking.castBegan()
        let gone = await now(asking)
        XCTAssertEqual(gone, .none)
        XCTAssertEqual(link.closes, 1)
        XCTAssertEqual(story, ["state=started", "state=opened", "state=cancelled why=cast"])
        // 脚本要等的那一秒到了：通道已经关了，什么都不再问、不再交。
        clock.advance(by: .seconds(1))
        let still = await now(asking)
        XCTAssertEqual(still, .none)
        XCTAssertTrue(casts.all.isEmpty, "热点没交出去")
        XCTAssertEqual(stops.count, 0, "在投的那一次不是这里起的，不去停它")
        XCTAssertEqual(clock.pendingCount, 0)

        // 没在办的时候（只是听到了、没成之后）叫它：那一行收起来，别的什么都不动。
        let heard = connector(VirtualEasyConnBluetoothCar())
        heard.heard(name: "宽屏车机")
        heard.castBegan()
        let dismissed = await now(heard)
        XCTAssertEqual(dismissed, .none)
        XCTAssertEqual(story.count, 3, "没点过的不记")
    }

    /// 已经交给投屏了，快照里出现的那一次投屏就是它自己起的（投屏那一头回的是「接了」）：不动它，照常交出去。
    func testACastBeginningWhileHandingOverIsItsOwnAndIsLeftAlone() async throws {
        let handing = connector(VirtualEasyConnBluetoothCar())
        casts.holds = true
        _ = try await askedAfterHearing(handing)
        try await casts.waitForOne()
        handing.castBegan()
        let unchanged = await now(handing)
        XCTAssertEqual(unchanged, .working(.handing))
        casts.letGo()
        try await wait(handing, "那一行收起来") { $0 == .none }
        XCTAssertEqual(story.last, "state=handed")
        XCTAssertEqual(stops.count, 0)
    }

    /// 交接的那一下别处先开投了（上次用的那一台自动连上了），投屏那一头把蓝牙这一次挡在外面、答「已经有一次
    /// 投屏了」：用户要的投屏在投着，不是没成——那一行静静收起来，不留一句「没成」等这一次投屏结束后冒出来；
    /// 也不去停那一次。认的是投屏那一头的回话，不看「开投了」那一声（`castBegan()`）到没到、先到后到。
    func testBeingTurnedAwayBecauseACastIsAlreadyOnIsNotAFailure() async throws {
        for toldThatACastBegan in [false, true] {
            let handing = connector(VirtualEasyConnBluetoothCar())
            casts.holds = true
            casts.takes = false
            casts.refusal = .alreadyCasting
            let before = story.count
            let handedOver = casts.all.count
            _ = try await askedAfterHearing(handing)
            try await waitUntil("投屏那一头被叫到") { [casts] in casts.all.count == handedOver + 1 }
            if toldThatACastBegan {
                handing.castBegan()
                let unchanged = await now(handing)
                XCTAssertEqual(unchanged, .working(.handing), "交接当中不动，等投屏那一头回话")
            }
            casts.letGo()
            try await wait(handing, "投屏那一头回话了") { $0 != .working(.handing) }
            let folded = await now(handing)
            XCTAssertEqual(folded, .none, "那一行收起来，不说没成")
            XCTAssertEqual(
                Array(story[before...]),
                ["state=started", "state=opened", "state=granted answer=join", "state=cancelled why=cast"])
            XCTAssertEqual(stops.count, 0, "在投的那一次不是这里起的")
        }
    }

    /// 「开投了」那一声到过，投屏那一头答的却是单单没接（这中间用户把投屏协议换成了别的一种……）：照旧是没成。
    /// 那一声不留记号：没成不成只看回话。
    func testBeingToldACastBeganDoesNotExcuseACastThatWasSimplyNotTaken() async throws {
        let handing = connector(VirtualEasyConnBluetoothCar())
        casts.holds = true
        casts.takes = false
        _ = try await askedAfterHearing(handing)
        try await casts.waitForOne()
        handing.castBegan()
        casts.letGo()
        try await wait(handing, "投屏那一头回话了") { $0 != .working(.handing) }
        let failed = await now(handing)
        XCTAssertEqual(failed, .failed(.interrupted))
        XCTAssertEqual(story.last, "state=failed reason=interrupted ending=castNotTaken")
        XCTAssertEqual(stops.count, 0)
    }

    /// 交接的那一下用户点了停止，投屏那一头答的是「已经有一次投屏了」：记的是用户不要了，回到「听到了」；在投的
    /// 那一次不是这里起的，不由这里去停（界面那一下「停止」自己会叫控制器）。
    func testStoppingWhileHandingOverToACastThatIsAlreadyOnStopsNothingHere() async throws {
        let handing = connector(VirtualEasyConnBluetoothCar())
        casts.holds = true
        casts.takes = false
        casts.refusal = .alreadyCasting
        _ = try await askedAfterHearing(handing)
        try await casts.waitForOne()
        await handing.cancel()
        casts.letGo()
        try await wait(handing, "投屏那一头回话了") { $0 != .working(.handing) }
        let back = await now(handing)
        XCTAssertEqual(back, .heard(name: "宽屏车机"))
        XCTAssertEqual(story.last, "state=cancelled why=user")
        XCTAssertEqual(stops.count, 0, "没接：没有要停的")
    }

    /// 订着的那一方看到的是每一步，按先后。
    func testWatchersSeeEveryStepInOrder() async throws {
        let connector = connector(VirtualEasyConnBluetoothCar())
        // 先订上（这一下就登记好了，之后的每一次变化都攒着），再开始走。
        let stream = connector.connections()
        _ = try await askedAfterHearing(connector)
        try await casts.waitForOne()
        try await wait(connector, "交出去了，那一行收起来") { $0 == .none }
        // 到这里每一步都已经攒在流里了：读到最后那个「收起来」为止（上面等不到就红了，到不了这里）。
        var all: [BluetoothCarConnection] = []
        for await state in stream {
            all.append(state)
            if all.count > 1, state == .none { break }
        }
        XCTAssertEqual(
            all.filter { $0 != .none },
            [.heard(name: "宽屏车机"), .working(.reaching), .working(.asking), .working(.handing)])
        XCTAssertEqual(all.last, BluetoothCarConnection.none)
    }

    // MARK: 组合根

    /// App 的组合根只在 Mac 上编，这里按源码钉住接上的那几处——少了哪一处，点了那一行都是「没动静」或者
    /// 「手机不去连车机的网」，而每一层自己的用例照样全过（有过这样的毛病）。
    func testTheCompositionRootWiresTheWholeWay() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func text(_ file: String) throws -> String {
            try String(contentsOf: repository.appendingPathComponent(file), encoding: .utf8)
        }
        let environment = try text("App/CastLinkApp/LiveEnvironment.swift")
        // 控制器的入口打开了；报给车机的手机种类是 1（0 会让车机等手机开热点）；请建网、把回答交出来。
        XCTAssertTrue(environment.contains("environment.allowsBluetoothCast = true"))
        // 蓝牙里车机给的那一组热点记到车机名下：控制器要拿得到库（漏了这一行它一声不吭地不存）。
        XCTAssertTrue(environment.contains("environment.carWiFi = carWiFi\n"))
        XCTAssertTrue(environment.contains("static let bluetoothPhoneType = 1"))
        XCTAssertTrue(environment.contains("phoneType: bluetoothPhoneType,"))
        XCTAssertTrue(environment.contains("requestsBuildNet: true,\n            answered: answered)"))
        XCTAssertFalse(environment.contains("phoneType: 0"))

        // 内容源拿的是这一次蓝牙给的那一组，而且知道要手机先去连它。
        let registration = try text("App/CastLinkApp/ExperimentalCarPlayRegistration.swift")
        XCTAssertTrue(registration.contains("forThisCast: request.wifiForThisCast,"))
        XCTAssertTrue(registration.contains("joinsWiFiFirst: request.joinsWiFiFirst,"))
        // 「不带凭据、只请手机来连」的那一次试投：带试投那一组，不自动重关联，不给上次报过的 Wi‑Fi 那份记录
        // （跨网段的护栏不拦它，试投的名称不进网段表）。
        for wired in [
            "let probing = CarWiFiForCast.probes(request, override: wifiOverride, notes: notes)",
            "? IAP2WiFiParameters.probe(channel: debugChannel)",
            "lastReportedWiFi: probing ? nil : lastReportedWiFi,",
            "autoReassociate: debugAutoReassociate && !probing,",
        ] {
            XCTAssertTrue(registration.contains(wired), "ExperimentalCarPlayRegistration.swift 里没有 \(wired)")
        }

        // 连接器建了、交给了界面；拿到热点之后叫的是控制器那个入口；听到的告诉它，退到后台、用不着时也告诉它。
        let app = try text("App/CastLinkApp/CastLinkApp.swift")
        for wired in [
            "bluetoothCar: bluetoothCar,", "await controller.castToCarHeardOverBluetooth(",
            "stopCast: { await controller.stopCasting() },",
            "via: LiveEnvironment.bluetoothCarProtocol)", "car?.heard(name: name)",
            "if listened, ears.heardNothingInAWholePart { car?.noLongerHeard(afterListening: seconds) }",
            "car?.listening()",
            "self.bluetoothCar?.leftForeground()", "self.bluetoothCar?.dismiss()",
            // 回到前台那一句和退到后台那一句成对：漏了它，退过一次后台之后蓝牙这条路再也不起。两句都在通知到的
            // 那一下当场说，不放进另起的任务里（两个任务不保证先后，「回」跑在「退」前面就卡在「不在前台」）。
            "forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main\n"
                + "        ) { [weak self] _ in\n            MainActor.assumeIsolated {\n"
                + "                guard let self else { return }\n"
                + "                self.bluetoothCar?.cameToForeground()\n            }\n",
            "forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main\n"
                + "        ) { [weak self] _ in\n            MainActor.assumeIsolated {\n"
                + "                guard let self else { return }\n"
                + "                self.bluetoothCar?.leftForeground()\n            }\n",
            // 被系统在后台拉起来的：挂好监听的那一下先说一声「不在前台」。
            "} else if UIApplication.shared.applicationState == .background {\n"
                + "            bluetoothCar?.leftForeground()\n",
            // 另一条不靠那一声通知的路：每回问要不要听一轮时，系统说 App 是活动的就再说一遍。
            "let inFront = UIApplication.shared.applicationState == .active\n",
            "        if inFront { bluetoothCar?.cameToForeground() }\n",
            "if snapshot.session == nil, !snapshot.receivers.rows.isEmpty {\n                self.bluetoothCar?.dismiss()",
        ] {
            XCTAssertTrue(app.contains(wired), "CastLinkApp.swift 里没有 \(wired)")
        }
        // 新的连接流程：自动连之前的那一句认「手机已在车机网段上」；控制器拿到那一套要问、
        // 要叫的；「经蓝牙向车机要」是后接上的——连接器建好了才接，叫的是「没听到也去连」的那一下。
        for wired in [
            "let askCar = HotspotAsker()", "probesOnCarNetwork: true)",
            "environment.hotspotFlow = CarWiFiForCast.hotspotFlow(",
            "askCar: { await askCar.ask() }, stopAsking: { await askCar.stop() },",
            "environment.castBegan = { askCar.castBegan() }",
            "{ await bluetoothCar.connectEvenIfNotHeard() }, castBegan: { bluetoothCar.castBegan() },",
            "stop: { await bluetoothCar.cancel() }, castEnded: { bluetoothCar.castEnded() },",
            // 控制器自己接着办的那一种（自动连上的那一次局域网那一路没投成，换到蓝牙）：叫的是「等这一回
            // 收了场才回来」的那一下，从控制器到连接器两头都接上了。
            "askCarAndWait: { await askCar.askAndWait() }, carIsHeard: { askCar.hearsACar() },",
            "askAndWait: { await bluetoothCar.connectEvenIfNotHeardAndWait() },",
            // 「此刻蓝牙里听不听得到车机」：带着存着的热点去连之前控制器要问，问的是连接器。
            "heard: { bluetoothCar.hearsACar }, located: { bluetoothCar.carLocated(as: $0) },",
            // 「App 在前台了」：控制器从后台回来、接着要被收掉的那一回之前先说，经后接上的那个口子到连接器。
            "appIsInFront: { askCar.appIsInFront() })", "inFront: { bluetoothCar.cameToForeground() })",
            // 「紧接着要的那一回只连这一台」：控制器说，经后接上的那个口子到连接器；连接器填进脚本，通道照它
            // 只认那一台。
            "aim: { askCar.aim($0) },", "aim: { bluetoothCar.aim($0) },",
            "notes: notes, seconds: seconds, channels: script.channels, only: script.only,",
            "notThese: script.notThese, mayStandIn: script.mayStandIn,",
            // 「经蓝牙要到热点的那一次，在那个网络上找到了这台车机」：控制器说，连接器记一笔核对；连接器拿得到
            // 存上一次记号的地方，通道拿得到取摘要的办法。
            "environment.bluetoothCarLocated = { askCar.carLocated($0) }",
            "notes: notes, clock: SystemClock(), marksStore: UserDefaultsKeyValueStore())",
            // 通道拿到的取摘要的办法就是组合根给的那一句（盐怎么来、摘要怎么算在 `BluetoothMarkDigest` 里）。
            "let marks = LiveEnvironment.bluetoothMarks()",
            "memory: memory, marks: marks, events: events)",
            "round: bluetoothRound, part: part, marks: LiveEnvironment.bluetoothMarks(),",
            // 「这一次投屏收场了」走同一个口子：要到热点之后留着的那条蓝牙连接，后台里投屏一收场就放。
            "environment.castEnded = { askCar.castEnded() }",
            "asksCarForHotspot: environment.hotspotFlow != nil)",
        ] {
            XCTAssertTrue(app.contains(wired), "CastLinkApp.swift 里没有 \(wired)")
        }
        // 通道那一层（只在苹果平台上编）：留着的那一条不照 35 秒那只兜底的闹钟断。
        let linkLayer = try text("Sources/Adapters/SystemRuntime/BluetoothCarLinkCentral.swift")
        for wired in [
            "public func keep() {\n        queue.async { [self] in kept = true }\n    }",
            "expire(after: Self.openTimeout) { [weak self] in\n"
                + "            // 留着的那一条（`keep()`）不照这只兜底的闹钟断。\n"
                + "            guard let self, !self.kept else { return }\n            self.end(.closed)\n        }",
            // 点了名的那一回：每一包都拿到现在为止见过的两样记号去判（`BluetoothNamedCar`），不是那一台的记一笔
            // 就到此为止，排在「进候选、连不连它」前面；认不出的像车机的先记着，对上另一台记着的车的拿掉。
            "        named = only.flatMap {\n            $0.namesACar ? BluetoothNamedCar("
                + "only: $0, notThese: notThese, mayStandIn: mayStandIn) : nil\n        }\n",
            "            let heard = named?.heard(\n"
                + "                key: key, device: Self.digest(of: peripheral.identifier),\n"
                + "                advertisement: advertisedMarks[key], looksLikeCar: judged.looksLikeCar)\n"
                + "            if heard != .theOne {\n",
            "                if heard == .anotherCarWeKnow {\n                    strangers[key] = nil\n"
                + "                } else if judged.looksLikeCar || strangers[key] != nil {\n",
            "                }\n                return\n            }\n        }\n",
            // 听的工夫到头：先看退不退（点名的那一台没听到、恰好一台认不出的、只退一回、还没连过谁），不退才收场。
            "            if self.standsInForTheNamedCar() { return }\n"
                + "            self.end(self.lastFailure ?? .noCar)\n",
            "        guard !stoodIn, tries == 0, let key = named?.standIn, let stranger = strangers[key] else {\n"
                + "            return false\n        }\n        stoodIn = true\n",
        ] {
            XCTAssertTrue(linkLayer.contains(wired), "BluetoothCarLinkCentral.swift 里没有 \(wired)")
        }
        // 「开投了，蓝牙让开」只从控制器那一侧说（和「向车机要」同一个先后）：组合根里不再看着快照叫它——快照是
        // 隔着线程晚到的，晚到一步会把试投到点之后刚起的蓝牙连接停掉。
        XCTAssertFalse(app.contains("self.bluetoothCar?.castBegan()"), "组合根不该再看着快照叫 castBegan")
        // 界面那一头：新流程开着时首页不再先拦着叫人填（存没存着由控制器看着办）；蓝牙没要到、说的是清单里那台
        // 车机时，那一组多给「填写热点名称和密码」，存好接着投它。
        let viewModel = try text("Sources/AppUI/CastViewModel.swift")
        for wired in [
            "if asksCarForHotspot, snapshot.selectedReceiverProtocol != SinkID(\"browser.receiver\") {\n            return nil\n        }",
            "let gatesWiFi = !asksCarForHotspot || row.peer.sinkID == SinkID(\"browser.receiver\")",
            "let pending = carWiFi != nil && !carWiFiRead && !hasWiFiOverride && gatesWiFi",
            // 表单存好接着投的那一下：已经有一次投屏了就不投（行为在只在 Mac 上
            // 编的 `CarWiFiEditorInAppTests` 里）。
            "            if snapshot.session == nil { cast(to: row) }\n",
        ] {
            XCTAssertTrue(viewModel.contains(wired), "CastViewModel.swift 里没有 \(wired)")
        }
        let homeView = try text("Sources/AppUI/Views/HomeView.swift")
        // 存好接着投谁：首页那张车机表里的一组照表里的入口投那一台，别的时候投清单里那一行。
        for wired in [
            "if let receiver = card.fillsHotspotFor {\n                button(copy.fillInHotspot) {\n",
            "model.showWiFiEditor(for: receiver.peer, thenCastCar: car)",
            "model.showWiFiEditor(for: receiver.peer, thenCast: receiver)",
        ] {
            XCTAssertTrue(homeView.contains(wired), "HomeView.swift 里没有 \(wired)")
        }
        // 一轮到此为止、之后不会自己再听，要告诉它的只有一处：一段听满了回来问下一段时 App 不在前台活动状态
        // （一轮没有时间上限，「听满了」的那几处没有了）。
        XCTAssertEqual(app.components(separatedBy: "bluetoothCar?.stoppedListening()").count - 1, 1)
        // 一轮收尾的三处（被打断、一段听满了回来却听不了、没听上）各记一笔，都带这一轮起听过几段。
        XCTAssertEqual(
            app.components(separatedBy: "\"parts\": \"\\(bluetoothPlanner.partsThisRound)\"").count - 1, 3)
        // 蓝牙「听一轮」那一串只在苹果平台上编、没有能跑的用例，照写法钉：一段听满了回来那一问不算起头、确实
        // 去问（当成起头的话每段都算第 1 段、逐段照记，记录的额度 25 分钟用完）；没听上的只记一笔收尾、不再问，
        // 听上没听上照实交给规矩（照「听满了」报的话蓝牙关着时一段接一段空转）；蓝牙帮不帮得上交给规矩；
        // 每一段开始前告诉这一轮的记性。
        for wired in [
            "        case .again:\n            surveyBluetoothIfIdle(\n"
                + "                notes: notes, seconds: BluetoothSurveyPlanner.seconds, why: why, opens: false)\n"
                + "        case .roundAbandoned:\n            notes.note(\n                \"debug.ble\",\n"
                + "                [\"param\": \"stopped\", \"why\": \"unavailable\", "
                + "\"parts\": \"\\(bluetoothPlanner.partsThisRound)\"])\n"
                + "        case .stale:\n            break\n",
            "let finish = self.bluetoothPlanner.finished(ticket, listened: listened)\n",
            // 清单里有没有车机不再递给它：局域网上搜到了一台，蓝牙照常听（另一台可能只在蓝牙里）。
            "            mustBeInFront: onlyInFront, useful: useful || opens)\n",
            "        bluetoothRound.begins(part: part, now: clock.now())\n",
            // 约着探测的时候一轮里只有头 8 段拿去探测，之后照平常那样只听不连。
            "    private static let bluetoothProbeParts = 8\n",
            "        if part <= Self.bluetoothProbeParts,\n            probeBluetoothIfBooked(\n",
        ] {
            XCTAssertTrue(app.contains(wired), "CastLinkApp.swift 里没有 \(wired)")
        }
        // 把「连上至少保持 2 秒」保满的那一段后台时间：向系统要，要不到给 nil（连接器当场断），用完交还。
        // 来要的不一定在主线程上（在后台里投屏收场的那一下是控制器的线程）：不在的换到主线程上问，不当成在。
        for wired in [
            "backgroundTime: { expiring in",
            "let asks: @MainActor @Sendable () -> Int? = {",
            "Thread.isMainThread\n                    ? MainActor.assumeIsolated(asks)\n"
                + "                    : DispatchQueue.main.sync { MainActor.assumeIsolated(asks) }",
            "let identifier = UIApplication.shared.beginBackgroundTask(\n"
                + "                        withName: \"castlink.ble.hold\"\n"
                + "                    ) { expiring() }",
            "return identifier == .invalid ? nil : identifier.rawValue",
            "guard let task = granted else { return nil }",
            "UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: task))",
        ] {
            XCTAssertTrue(app.contains(wired), "CastLinkApp.swift 里没有 \(wired)")
        }
        // 真的那条蓝牙通道：连上了车机、通道没建成的那几种不自己断，报 `failed`、把连接留给拿着它的那一方（它管着
        // 「连上至少保持多久」）；那一方不来的兜底比要保的那一段长。
        let central = try text("Sources/Adapters/SystemRuntime/BluetoothCarLinkCentral.swift")
        for wired in [
            "if tells, peripheral != nil, was == .settingUp || was == .open, ending.leavesTheConnectionUp {",
            "events(.failed(ending))",
            "expire(after: Self.failedLinger) { [weak self] in self?.end(.closed, tells: false) }",
            "guard stage != .failed else { return end(.peerClosed) }",
            "let tells = tells && (was != .failed || ending == .peerClosed)",
            "public static let failedLinger: TimeInterval = 5",
            // 连上的那一下记的是设备标识的摘要（SHA‑256 的前 4 个字节），不是标识本身。
            "log.connected(number: number, deviceDigest: Self.digest(of: peripheral.identifier))",
            // 连上哪一台，就把那一台的两样记号报出去：广播里厂商数据的摘要（加盐的，取的办法是组合根给的）、
            // 设备标识的摘要。原文都不出这个文件。
            "let mark = manufacturer.flatMap { data in marks?(data) }",
            "if let mark { advertisedMarks[key] = mark }",
            "let mark = key.flatMap { advertisedMarks[$0] }",
            "BluetoothCarMarks(advertisement: mark, device: Self.digest(of: peripheral.identifier))))",
            "let hash = SHA256.hash(data: Data(identifier.uuidString.utf8))",
            "return \"sha256:\" + hash.prefix(4).map { String(format: \"%02x\", $0) }.joined()",
        ] {
            XCTAssertTrue(central.contains(wired), "BluetoothCarLinkCentral.swift 里没有 \(wired)")
        }
        // 标识的原文在那个文件里只有两处用：记「见过哪几台」的下标（不出进程），和上面取摘要的那一句。
        XCTAssertEqual(central.components(separatedBy: "identifier.uuidString").count - 1, 2)
        // 厂商数据的摘要怎么取、盐怎么来，都在两头都编的 `BluetoothMarkDigest` 里（`BluetoothMarkDigestTests` 真跑）；
        // 只在苹果平台上编的这三处只把数据递进去、把存储递过去，自己不取盐、不拼摘要。
        let scanner = try text("Sources/Adapters/SystemRuntime/BluetoothSurveyScanner.swift")
        XCTAssertTrue(scanner.contains("manufacturerDigest: manufacturer.flatMap { data in marks?(data) })"))
        let live = try text("App/CastLinkApp/LiveEnvironment.swift")
        XCTAssertTrue(
            live.contains(
                "static func bluetoothMarks() -> (@Sendable (Data) -> String)? {\n"
                    + "        guard let store = UserDefaultsKeyValueStore() else { return nil }\n"
                    + "        return BluetoothMarkDigest.digester(in: store)\n    }"))
        for (name, source) in [("通道", central), ("扫描器", scanner), ("组合根", live), ("App 入口", app)] {
            XCTAssertFalse(source.contains("salted:"), "\(name)：摘要不在这里拼")
            XCTAssertFalse(source.contains("salt.utf8"), "\(name)：盐不在这里用")
            XCTAssertFalse(source.contains("castlink.diagnostics.salt"), "\(name)：盐不在这里取")
        }
        XCTAssertGreaterThan(5, Double(BluetoothCarConnector.holdAfterConnecting.nanos) / 1_000_000_000)
        // 界面那一头：控制器自己存了热点（快照里那个数变了）就重读手里那一份。
        let model = try text("Sources/AppUI/CastViewModel.swift")
        XCTAssertTrue(
            model.contains(
                "if let self, snapshot.carWiFiSaves != self.snapshot.carWiFiSaves {\n"
                    + "                        await self.reloadCarWiFi()"))
        // 两头说的是同一种投屏协议：界面按它决定摆不摆那一组，控制器按它决定接不接。
        XCTAssertTrue(environment.contains("static let bluetoothCarProtocol = SinkID(\"easyconn.reverse\")"))
        let card = try text("Sources/Presentation/BluetoothCar.swift")
        XCTAssertTrue(card.contains("public static let bluetoothCarProtocol = SinkID(\"easyconn.reverse\")"))
    }
}
