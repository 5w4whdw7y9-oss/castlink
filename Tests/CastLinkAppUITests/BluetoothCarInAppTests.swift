#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 仿真里那台车机的投屏协议。写在类外面：用例类隔离在主线程上，等待用的闭包不在。
private let easyConn = SinkID("easyconn.reverse")

/// 首页「蓝牙听到车机」那一组在视图模型里的那几句：情形跟着连接器走、名字点了之后不换；
/// 「开始投屏」「重试」叫连接器；「停止投屏」两头都说一声——连接器那一头，和控制器那一头（已经交出去、那一组还
/// 没来得及换成投屏自己那一组的那一下）。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的）；连接器是假的，
/// 情形由用例给；控制器是仿真里的那一个。
@MainActor
final class BluetoothCarInAppTests: XCTestCase {
    /// 假的那一头：现在是哪一种情形由用例说，被叫了几次开始、几次停止记着。
    private final class FakeCar: BluetoothCarConnecting, @unchecked Sendable {
        private let lock = NSLock()
        private var connects = 0
        private var cancels = 0
        private let broadcast = StateBroadcast<BluetoothCarConnection>(initial: BluetoothCarConnection.none)

        var connectCount: Int { lock.withLock { connects } }
        var cancelCount: Int { lock.withLock { cancels } }

        private let availability = StateBroadcast<BluetoothAvailability?>(
            initial: BluetoothAvailability??.some(nil))

        func connections() -> AsyncStream<BluetoothCarConnection> { broadcast.subscribe() }
        func availabilities() -> AsyncStream<BluetoothAvailability?> { availability.subscribe() }
        func connect() async { lock.withLock { connects += 1 } }
        func cancel() async { lock.withLock { cancels += 1 } }
        func show(_ connection: BluetoothCarConnection) { broadcast.send(connection) }
        func say(_ now: BluetoothAvailability) { availability.send(now) }
    }

    /// 控制器经蓝牙向车机要了几回（`HotspotFlow.askCar`）。
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var times = 0
        var count: Int { lock.withLock { times } }
        func add() { lock.withLock { times += 1 } }
    }

    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    /// 等到界面这一头成了某个样子：等不到就红，不卡死。
    private func eventually(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { throw TimedOut(description: "等不到：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// 界面看到的情形跟着连接器走；车机的名字从「听到了」那一下记着，办着、没成的时候还是它，收起来才忘。
    func testTheGroupFollowsTheConnectorAndKeepsTheNameAfterTheTap() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let car = FakeCar()
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            bluetoothCar: car)
        XCTAssertNil(model.bluetoothCarConnection, "还没订上：什么都不摆")
        model.start()
        defer { model.stop() }
        try await eventually("订上了，先拿到现在的情形") {
            model.bluetoothCarConnection == BluetoothCarConnection.none
        }

        car.show(.heard(name: "试驾车"))
        try await eventually("听到了") { model.bluetoothCarConnection == .heard(name: "试驾车") }
        XCTAssertEqual(model.bluetoothCarName, "试驾车")

        car.show(.working(.reaching))
        try await eventually("在连") { model.bluetoothCarConnection == .working(.reaching) }
        XCTAssertEqual(model.bluetoothCarName, "试驾车", "点了之后名字不换")
        car.show(.failed(.timedOut))
        try await eventually("没成") { model.bluetoothCarConnection == .failed(.timedOut) }
        XCTAssertEqual(model.bluetoothCarName, "试驾车")
        // 没成之后又听到一包、这一包没带名字：记着的那个不丢。
        car.show(.heard(name: nil))
        try await eventually("又听到") { model.bluetoothCarConnection == .heard(name: nil) }
        XCTAssertEqual(model.bluetoothCarName, "试驾车")

        car.show(.none)
        try await eventually("收起来") { model.bluetoothCarConnection == BluetoothCarConnection.none }
        XCTAssertNil(model.bluetoothCarName, "收起来了：名字不留到下一台")
    }

    /// 首页「填写热点名称和密码」只在那台车机名下没存着热点时给，看的是视图模型照实说的那一份
    /// （`hotspotsOnRecord`）。真 App 里新的连接流程开着，`savedWiFi` 在车机协议下是 nil（不拦「开始投屏」）——拿它
    /// 去问永远是「不知道」，那个按钮就永远照给。
    func testTheHomeIsToldWhichCarsHaveAHotspotOnRecordWithTheNewFlowOn() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let key = "easyconn.reverse|HU-0001"
        let store = InMemoryCarWiFiStore([
            key: CarWiFiCredentials(networkName: "Car-AP-AB12", password: "12345678")
        ])
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            carWiFi: store, asksCarForHotspot: true)
        XCTAssertNil(model.hotspotsOnRecord, "还没读到：不知道")
        await model.reloadCarWiFi()
        XCTAssertNil(model.savedWiFi, "前提：新的连接流程开着，车机协议下这一份是 nil")
        XCTAssertEqual(
            model.hotspotsOnRecord, [key: CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true)])

        let none = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            asksCarForHotspot: true)
        await none.reloadCarWiFi()
        XCTAssertNil(none.hotspotsOnRecord, "没有存取口：不知道")
    }

    /// 手机的蓝牙用不用得了：视图模型留着连接器最新说的那一个，首页照它拼那一句、那一句带不带去系统设置的
    /// 箭头；连接器还没说过的时候不知道，首页照平常说。
    func testTheHomeSaysWhatTheConnectorSaysAboutBluetooth() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let car = FakeCar()
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            bluetoothCar: car)
        XCTAssertNil(model.bluetoothAvailability)
        model.start()
        defer { model.stop() }
        try await eventually("订上了") { model.bluetoothCarConnection == BluetoothCarConnection.none }
        XCTAssertNil(model.bluetoothAvailability, "连接器还没说过：不知道")

        /// 首页车机那几组照视图模型手里的拼出来（和首页那个视图传的是同一样东西）。
        func atHome() -> BluetoothCarHome {
            let home = model.presentation.castHome(
                model.snapshot, receiverProtocol: easyConn, savedWiFi: model.savedWiFi)
            return model.presentation.carsAtHome(
                model.bluetoothCarConnection, name: model.bluetoothCarName, home: home,
                snapshot: model.snapshot, bluetooth: model.bluetoothAvailability)
        }
        /// 没允许时去系统设置的那一行，照视图模型手里的问（车机那一页和「设置」页问的是同一句）。
        func toSettings() -> BluetoothPermissionRow? {
            model.presentation.bluetoothPermissionRow(model.bluetoothAvailability, in: model.snapshot)
        }
        XCTAssertTrue(atHome().searching, "前提：一台车机都没找到，画着「正在搜索车机」")
        XCTAssertNil(atHome().searchingLine, "不知道的时候照平常说")

        car.say(.off)
        try await eventually("界面拿到：关着") { model.bluetoothAvailability == .off }
        XCTAssertEqual(atHome().searchingLine, "正在搜索车机（蓝牙已关闭）")
        XCTAssertNil(toSettings(), "蓝牙关着的不给入口")

        car.say(.notAllowed)
        try await eventually("界面拿到：没允许") { model.bluetoothAvailability == .notAllowed }
        XCTAssertEqual(atHome().searchingLine, "正在搜索车机（未允许使用蓝牙）")
        XCTAssertEqual(
            toSettings(), BluetoothPermissionRow(title: "蓝牙", value: "未允许使用"),
            "没允许：车机那一页和「设置」页给去系统设置的那一行")

        car.say(.usable)
        try await eventually("界面拿到：能用了") { model.bluetoothAvailability == .usable }
        XCTAssertNil(atHome().searchingLine, "能用了：那一句撤掉")
        XCTAssertNil(toSettings())
    }

    /// 用户一直在前台：蓝牙里拿到热点、在车机的网络上找到了车机（热点这一下记到它名下），可出画面之前没成——首页
    /// 那一行是真的那一台，**不叫人去「设置车机热点」**（热点是车机刚给的）。控制器存成的那一下快照里
    /// `carWiFiSaves` 加一，界面看到就重读手里那一份——原来只在启动、回前台、表单存完时读，这种时候首页照旧的那
    /// 一份说「尚未设置」。
    func testAHotspotSavedByTheBluetoothCastReachesTheHomePageWithoutLeavingTheForeground() async throws {
        let store = InMemoryCarWiFiStore()
        let world = DemoWorld(clock: VirtualClock(), bluetoothCastSavingInto: store)
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            carWiFi: store)
        model.start()
        defer { model.stop() }
        try await eventually("启动时读过一遍：一台都没存") { model.savedWiFi == [:] }

        // 蓝牙里拿到了热点、开投；车机在网络上露面了，可它的投屏应用没在听：找到了、连不上，出画面之前没成。
        let taken = await world.controller.castToCarHeardOverBluetooth(
            named: "试驾车", wifi: CarWiFiCredentials(networkName: "Car-AP-AB12", password: "12345678"),
            via: easyConn)
        XCTAssertEqual(taken, .taken)
        world.announceCar()
        try await eventually("这一次没成，失败的是网络上找到的那一台") {
            model.snapshot.session == nil && model.snapshot.failedPeer?.origin == .announced
        }
        // 连不上是过一会儿可能就好的那一种，App 会隔几秒自己再试；这里说的是停下之后那一行给什么按钮：在等的
        // 时候点了停止。
        await world.controller.stopCasting()
        try await eventually("不再自己接着办") {
            model.snapshot.autoRetry == nil && model.snapshot.failedPeer?.origin == .announced
        }
        // 没有人叫它重读（没回过前台、没开过表单）：手里那一份自己跟上了。
        let saved = [
            "easyconn.reverse|HU-0001": CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true)
        ]
        try await eventually("界面手里那一份有了这台车机的热点") { model.savedWiFi == saved }

        func row(_ savedWiFi: [String: CarWiFiSummary]?) throws -> CastHomeRow {
            let home = model.presentation.castHome(
                model.snapshot, receiverProtocol: easyConn, savedWiFi: savedWiFi)
            let id = try XCTUnwrap(model.snapshot.failedPeer).id
            return try XCTUnwrap((home.rows + home.fallbacks).first { $0.id == id })
        }
        let shown = try row(model.savedWiFi)
        guard case .retry = shown.action else {
            return XCTFail("首页那一行给「重试」，不是「设置车机热点」；实际 \(shown.action)")
        }
        // 对照：照旧的那一份（一台都没存）说的话，这一行是「设置车机热点」。
        XCTAssertEqual(try row([:]).action, .setWiFi)
    }

    /// 听了一阵没听到车机：界面拿得到这一种情形，「正在搜索车机」下面那一句照它说；先前听到的那个名字不留
    /// （下一次听到的可能是另一台）。
    func testNotHeardReachesTheHomePageAndForgetsTheName() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let car = FakeCar()
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            bluetoothCar: car)
        model.start()
        defer { model.stop() }
        car.show(.heard(name: "试驾车"))
        try await eventually("听到了") { model.bluetoothCarConnection == .heard(name: "试驾车") }

        car.show(.notHeard(stillListening: true))
        try await eventually("没听到") { model.bluetoothCarConnection == .notHeard(stillListening: true) }
        XCTAssertNil(model.bluetoothCarName, "没听到了：名字不留到下一台")
        // 首页那一句照界面手里的情形说（选的协议在这里定成亿连：蓝牙只帮得上这一种）。
        let presentation = model.presentation
        var snapshot = model.snapshot
        snapshot.selectedReceiverProtocol = CastPresentation.bluetoothCarProtocol
        let home = presentation.castHome(snapshot, receiverProtocol: CastPresentation.bluetoothCarProtocol)
        XCTAssertTrue(home.searching, "前提：一台车机都没找到")
        let advice = { (connection: BluetoothCarConnection?) in
            presentation.bluetoothNotHeardAdvice(connection, home: home, snapshot: snapshot)
        }
        let copy = CastCopy.chineseSimplified
        XCTAssertEqual(advice(model.bluetoothCarConnection), copy.bluetoothNotHeardAdvice)

        car.show(.notHeard(stillListening: false))
        try await eventually("这一轮听完了") {
            model.bluetoothCarConnection == .notHeard(stillListening: false)
        }
        XCTAssertEqual(advice(model.bluetoothCarConnection), copy.bluetoothNotHeardAdvice)
    }

    /// 「开始投屏」「重试」各叫连接器一次；紧跟着点到的「停止投屏」不当真（按钮是在「开始投屏」原地换的字，
    /// 和平常的停止同一条规矩）。
    func testStartAndRetryReachTheConnectorAndAStopRightAfterIsNotTaken() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let car = FakeCar()
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            bluetoothCar: car)

        model.connectBluetoothCar()
        try await eventually("开始叫到了连接器") { car.connectCount == 1 }
        // 连点到的那一下停止：不排进去。后面再排一次开始——它到了，排在它前面的（要是有）早该到了。
        model.stopBluetoothCar()
        model.connectBluetoothCar()
        try await eventually("重试叫到了连接器") { car.connectCount == 2 }
        XCTAssertEqual(car.cancelCount, 0, "紧跟着点到的停止没有排进去")
    }

    /// 点那一组的「开始投屏」先告诉控制器、再叫连接器：取热点取到一半 App 退到后台、那一回被收掉，回到前台
    /// 控制器接着要，不用再点一次。视图模型只叫连接器、不告诉控制器的话，回来没有人接着要，红。
    func testAnAskBegunFromTheGroupIsTakenUpAgainByTheControllerAfterTheBackground() async throws {
        let asked = Asked()
        let world = DemoWorld(clock: VirtualClock(), askingCarOverBluetooth: { asked.add() })
        let car = FakeCar()
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            bluetoothCar: car)

        model.connectBluetoothCar()
        try await eventually("开始叫到了连接器") { car.connectCount == 1 }
        // 连接器走到哪一步是 App 的组合根照先后报给控制器的；这里替它报。
        await world.controller.bluetoothConnection(.working(.reaching))
        await world.controller.applicationDidEnterBackground()
        await world.controller.bluetoothConnection(.heard(name: nil))
        XCTAssertEqual(asked.count, 0, "在后台不去要")
        await world.controller.applicationWillEnterForeground()
        XCTAssertEqual(asked.count, 1, "回到前台：控制器接着要")
    }

    /// 「停止投屏」两头都说：连接器那一头叫一次停止；控制器那一头把已经开始的那一次投屏停掉——那一组还摆着、
    /// 投屏其实已经交出去开始了的那一下，点它也停得住。
    func testStopTellsTheConnectorAndStopsACastThatAlreadyStarted() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == easyConn }
        }
        let listed = await world.controller.snapshot
        let receiver = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == easyConn })
        let car = FakeCar()
        let model = CastViewModel(
            controller: world.controller, initial: listed, copy: .chineseSimplified, bluetoothCar: car)

        // 不经界面开投（界面记着点开始的时刻，一秒之内的停止不当真）：这里要停止立刻算数。
        await world.controller.cast(to: receiver)
        try await world.waitUntil("出画面") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }

        model.stopBluetoothCar()
        try await eventually("停止叫到了连接器") { car.cancelCount == 1 }
        try await world.waitUntil("已经开始的那一次投屏也停了", seconds: 5) { $0.session == nil }
        XCTAssertEqual(car.connectCount, 0)
    }

    /// 组合根没接这件事：那两个入口什么都不做，情形一直是空的。
    func testWithoutTheFeatureTheEntriesDoNothing() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)
        XCTAssertNil(model.bluetoothCar)
        model.start()
        defer { model.stop() }
        model.connectBluetoothCar()
        model.stopBluetoothCar()
        XCTAssertNil(model.bluetoothCarConnection)
        XCTAssertNil(model.bluetoothCarName)
    }
}
#endif
