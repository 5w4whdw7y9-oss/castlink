#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 仿真里那台车机的投屏协议。写在类外面：用例类隔离在主线程上，等待用的闭包不在。
private let easyConn = SinkID("easyconn.reverse")

/// 热点表单打开时带着存着的密码：视图模型把
/// 表单要填的那一台存着的密码读出来交给它；别的车机的不拿，没存过的是 nil。表单照它填之后几时算「改了」在
/// `WiFiSettingsTests`。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的）；存储是只在内存里的
/// 那一个，不碰本机钥匙串。名称和密码都是这里现编的。
@MainActor
final class CarWiFiEditorInAppTests: XCTestCase {
    func testTheEditorIsHandedTheSavedPasswordOfTheCarItIsOpenedFor() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let mine = "easyconn.reverse|HU-0001"
        let other = "easyconn.reverse|HU-0002"
        let store = InMemoryCarWiFiStore([
            mine: CarWiFiCredentials(networkName: "Car-AP-AB12", password: "12345678"),
            other: CarWiFiCredentials(networkName: "Car-AP-CD34", password: ""),
        ])
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            carWiFi: store)

        let minePeer = DiscoveredPeer(id: "HU-0001", name: "我的车", sinkID: easyConn, identity: "HU-0001")
        let otherPeer = DiscoveredPeer(id: "HU-0002", name: "家里的车", sinkID: easyConn, identity: "HU-0002")
        let newPeer = DiscoveredPeer(id: "HU-0003", name: "新车", sinkID: easyConn, identity: "HU-0003")

        model.showWiFiEditor(for: minePeer)
        await model.reloadCarWiFi()
        XCTAssertEqual(model.carWiFiSummary, CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true))
        let password = await model.savedCarWiFiPassword()
        XCTAssertEqual(password, "12345678", "这一台存着的那个密码")
        // 表单照它填：没动过就没有可存的
        let untouched = model.presentation.wifiSection(
            WiFiForm(model.carWiFiSummary, password: password), saved: model.carWiFiSummary,
            savedPassword: password)
        XCTAssertNil(untouched.save)

        // 另一台存的是没有密码的网络：读出来是空串，不是前一台的
        model.showWiFiEditor(for: otherPeer)
        let open = await model.savedCarWiFiPassword()
        XCTAssertEqual(open, "")

        // 没存过的那一台：没有
        model.showWiFiEditor(for: newPeer)
        XCTAssertNil(model.carWiFiSummary)
        let none = await model.savedCarWiFiPassword()
        XCTAssertNil(none)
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

    /// 车机在列表里、热点一台都没存，界面这一头还没起。每条用例各建一个、只投一次：同一台车机再邀请前要等满
    /// 200 毫秒的冷却，按注入的时钟睡（`EasyConnReverseSink.defaultInviteCooldown`）；这里的虚拟时钟没人推，停了
    /// 再投的第二次一直停在「正在连接」（`PreviewOperationInAppTests` 里写着同一件事）。所以「没有投屏时存好照旧
    /// 投」另开一条、另建一个世界。
    private func worldWithTheCarListed() async throws -> (DemoWorld, ReceiverRow, CastViewModel) {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == easyConn }
        }
        let listed = await world.controller.snapshot
        let receiver = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == easyConn })
        let model = CastViewModel(
            controller: world.controller, initial: listed, copy: .chineseSimplified,
            carWiFi: InMemoryCarWiFiStore())
        return (world, receiver, model)
    }

    /// 从「开始投屏」点进来填热点（存好接着投）。填表的那十几秒里车机露面、自动连上了（或者从别处开投了）：热点
    /// 照存，可是不再投——不把正投着的停掉重来。视图模型不看
    /// 存好那一下有没有会话的话，它会照「开始投屏」再办一遍（标签切回「投屏」），红。对照在下一条。
    func testSavingFromStartDoesNotCastOverACastThatBeganWhileTheFormWasOpen() async throws {
        let (world, receiver, model) = try await worldWithTheCarListed()
        let key = ReceiverInterfaceSize.key(for: receiver.peer)
        model.start()
        defer { model.stop() }

        // 表单开着的时候，投屏从别处起来了（不经界面：自动连上的那一种）。
        model.showWiFiEditor(for: receiver.peer, thenCast: receiver)
        XCTAssertTrue(model.wifiEditorCastsAfterSaving, "前提：从「开始投屏」点进来的，存好接着投")
        await world.controller.cast(to: receiver)
        try await eventually("界面看到出画面了") {
            if case .streaming? = model.snapshot.session?.phase { return true }
            return false
        }
        model.tab = .settings
        let kept = await model.saveCarWiFi(WiFiSection.Save(networkName: "Car-AP-AB12", password: "12345678"))
        XCTAssertTrue(kept)
        XCTAssertEqual(
            model.savedWiFi?[key], CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true), "热点照存")
        XCTAssertEqual(model.tab, .settings, "已经有一次投屏了：不照「开始投屏」再办一遍")
        // 要是又投了一遍，停掉重来排在投屏那条队上、挨着：再等一会儿还是原来那一次在出画面。
        try await Task.sleep(nanoseconds: 300_000_000)
        let after = await world.controller.snapshot
        guard case .streaming? = after.session?.phase else {
            return XCTFail("正投着的那一次没有被动过；实际 \(String(describing: after.session?.phase))")
        }
        await world.controller.stopCasting()
    }

    /// 对照：表单开着的时候没有投屏——存好照旧投这一台（照「开始投屏」办：回到投屏那一页、投上）。
    func testSavingFromStartCastsWhenNothingIsBeingCast() async throws {
        let (world, receiver, model) = try await worldWithTheCarListed()
        let key = ReceiverInterfaceSize.key(for: receiver.peer)
        model.start()
        defer { model.stop() }

        model.showWiFiEditor(for: receiver.peer, thenCast: receiver)
        XCTAssertTrue(model.wifiEditorCastsAfterSaving)
        model.tab = .settings
        let stored = await model.saveCarWiFi(
            WiFiSection.Save(networkName: "Car-AP-AB12", password: "12345678"))
        XCTAssertTrue(stored)
        XCTAssertEqual(
            model.savedWiFi?[key], CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true))
        XCTAssertEqual(model.tab, .cast, "存好接着投：照「开始投屏」办")
        try await world.waitUntil("投上了") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
        await world.controller.stopCasting()
    }

    /// 上次用的那一台此刻不在清单里：从它的详情（首页最前面那一组的名字那一行进）点「车机热点」那一行，开的是它
    /// 名下的那张表单——存着的名称和密码读得出来（表单里密码遮着、点眼睛看），改了存回它名下，清得掉；别的车机的
    /// 不动。不用先开始投屏：从头到尾没有一次投屏。
    func testTheLastCarsHotspotIsEditedFromItsDetailsWhileItIsNotListed() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let mine = ReceiverInterfaceSize.key(sinkID: easyConn.raw, identity: "HU-CAR")
        let other = "easyconn.reverse|HU-0002"
        let store = InMemoryCarWiFiStore([
            mine: CarWiFiCredentials(networkName: "Car-AP-AB12", password: "12345678"),
            other: CarWiFiCredentials(networkName: "Car-AP-CD34", password: "abcdefgh"),
        ])
        var snapshot = await world.controller.snapshot
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: easyConn.raw, identity: "HU-CAR", name: "试驾车 中控")
        let model = CastViewModel(
            controller: world.controller, initial: snapshot, copy: .chineseSimplified, carWiFi: store)
        XCTAssertTrue(model.snapshot.receivers.rows.isEmpty, "前提：清单空着")

        let car = try XCTUnwrap(model.presentation.carDetails(forKey: mine, in: model.snapshot))
        XCTAssertFalse(car.isListed)
        model.showWiFiEditor(for: car.row.peer)
        XCTAssertEqual(model.carWiFiReceiver, mine, "表单是为这一台开的")
        XCTAssertEqual(model.wifiEditorName, "试驾车 中控")
        XCTAssertFalse(model.wifiEditorCastsAfterSaving, "只是改设置：存好不接着投")
        await model.reloadCarWiFi()
        XCTAssertEqual(model.carWiFiSummary, CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true))
        let password = await model.savedCarWiFiPassword()
        XCTAssertEqual(password, "12345678", "点眼睛看得到的就是这一台存着的密码")

        let saved = await model.saveCarWiFi(
            WiFiSection.Save(networkName: "Car-AP-EF56", password: "87654321"))
        XCTAssertTrue(saved)
        XCTAssertEqual(
            model.carWiFiSummaries[mine], CarWiFiSummary(networkName: "Car-AP-EF56", hasPassword: true))
        let changed = await model.savedCarWiFiPassword(for: mine)
        XCTAssertEqual(changed, "87654321")

        let cleared = await model.clearCarWiFi()
        XCTAssertTrue(cleared)
        XCTAssertNil(model.carWiFiSummaries[mine])
        XCTAssertEqual(
            model.carWiFiSummaries[other], CarWiFiSummary(networkName: "Car-AP-CD34", hasPassword: true),
            "别的车机的不动")
        let after = await world.controller.snapshot
        XCTAssertNil(after.session, "从头到尾没有开始过投屏")
    }

    /// 没接热点存取的组合根（预览、演示）：没有可读的。
    func testWithoutAStoreThereIsNothingToRead() async {
        let world = DemoWorld(clock: VirtualClock())
        let model = CastViewModel(controller: world.controller, initial: await world.controller.snapshot)
        model.showWiFiEditor(
            for: DiscoveredPeer(id: "HU-0001", name: "我的车", sinkID: easyConn, identity: "HU-0001"))
        let none = await model.savedCarWiFiPassword()
        XCTAssertNil(none)
        let browserNone = await model.savedCarWiFiPassword(for: "browser.receiver|")
        XCTAssertNil(browserNone)
    }

    /// 老版本存在 `"browser.receiver|"` 下的浏览器投屏 Wi‑Fi 搬到浏览器详情页后仍在、可按键查看明文、可修改、可清除，
    /// 不影响其他车机的热点，且密码明文与网络名称均不进快照和诊断记录。
    func testBrowserWiFiPreservesLegacyKeySupportsRevealModifyAndClearWithoutLoggingSecrets() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let browserKey = "browser.receiver|"
        let carKey = "easyconn.reverse|HU-0001"
        let secret = "HomePass-987654"
        let store = InMemoryCarWiFiStore([
            browserKey: CarWiFiCredentials(networkName: "Home-5G", password: secret),
            carKey: CarWiFiCredentials(networkName: "Car-AP-AB12", password: "car-password-1"),
        ])
        let diagStore = InMemoryDiagnosticsStore()
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            diagnostics: DiagnosticsSetup(
                recorder: DiagnosticsRecorder(store: diagStore), stores: [diagStore],
                info: DiagnosticsInfo(
                    app: "0.1.0 (1)", device: "iPhone15,2", system: "iOS 26.1", language: "zh-Hans",
                    timeZone: "Asia/Shanghai")),
            carWiFi: store)

        await model.reloadCarWiFi()
        XCTAssertEqual(
            model.carWiFiSummaries[browserKey], CarWiFiSummary(networkName: "Home-5G", hasPassword: true))
        let revealed = await model.savedCarWiFiPassword(for: browserKey)
        XCTAssertEqual(revealed, secret, "老版本存储的浏览器投屏 Wi‑Fi 密码可原地读出")
        XCTAssertFalse(String(describing: model.snapshot).contains(secret), "明文密码不进快照")
        XCTAssertFalse(String(describing: model.snapshot).contains("Home-5G"), "网络名称不进快照")

        // 通过浏览器详情的编辑入口修改后，仍写入同一个存储键 `"browser.receiver|"`。
        let browserPeer = DiscoveredPeer(id: "0.0.0.0:8080", name: "", sinkID: SinkID("browser.receiver"))
        model.showWiFiEditor(for: browserPeer)
        let saved = await model.saveCarWiFi(
            WiFiSection.Save(networkName: "Office-5G", password: "NewPass-123456"))
        XCTAssertTrue(saved)
        XCTAssertEqual(
            model.carWiFiSummaries[browserKey], CarWiFiSummary(networkName: "Office-5G", hasPassword: true))
        let updated = await model.savedCarWiFiPassword(for: browserKey)
        XCTAssertEqual(updated, "NewPass-123456")

        // 详情页独立「清除投屏 Wi‑Fi 信息」只清浏览器那一份，不动其他车机热点。
        let cleared = await model.clearCarWiFi(for: browserKey)
        XCTAssertTrue(cleared)
        XCTAssertNil(model.carWiFiSummaries[browserKey])
        let afterClear = await model.savedCarWiFiPassword(for: browserKey)
        XCTAssertNil(afterClear)
        XCTAssertEqual(
            model.carWiFiSummaries[carKey], CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true),
            "清除浏览器投屏 Wi‑Fi 不影响车机热点")

        // 全程诊断记录里绝不出现任何明文密码或网络名称。
        let recordedText = diagStore.records().map { String(describing: $0) }.joined(separator: "\n")
        for forbidden in [secret, "NewPass-123456", "Home-5G", "Office-5G", "car-password-1"] {
            XCTAssertFalse(recordedText.contains(forbidden), "诊断记录不得泄露 \(forbidden)")
        }
    }

    /// 设置页拿掉全局车机热点入口后，各台车机、浏览器与协议共用键中的热点数据
    /// 均留在原存储键下不丢不串，车机与浏览器可通过详情入口独立读写与清除。
    func testRemovingGlobalWiFiFromSettingsPreservesAllSavedHotspotKinds() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let carKey = "easyconn.reverse|HU-0001"
        let browserKey = "browser.receiver|"
        let sharedKey = "easyconn.reverse|"
        let store = InMemoryCarWiFiStore(
            [
                carKey: CarWiFiCredentials(networkName: "Car-AP-AB12", password: "car-password-1"),
                browserKey: CarWiFiCredentials(networkName: "Home-5G", password: "home-password-2"),
                sharedKey: CarWiFiCredentials(networkName: "Shared-AP", password: "shared-password-3"),
            ])
        var snapshot = await world.controller.snapshot
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: easyConn.raw, identity: "HU-0001", name: "我的车")
        let model = CastViewModel(
            controller: world.controller, initial: snapshot, copy: .chineseSimplified,
            carWiFi: store)

        await model.reloadCarWiFi()
        XCTAssertEqual(
            model.carWiFiSummaries[carKey], CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true))
        XCTAssertEqual(
            model.carWiFiSummaries[browserKey], CarWiFiSummary(networkName: "Home-5G", hasPassword: true))
        XCTAssertEqual(
            model.carWiFiSummaries[sharedKey], CarWiFiSummary(networkName: "Shared-AP", hasPassword: true))
        let carPassword = await model.savedCarWiFiPassword(for: carKey)
        let browserPassword = await model.savedCarWiFiPassword(for: browserKey)
        let sharedPassword = await model.savedCarWiFiPassword(for: sharedKey)
        XCTAssertEqual(carPassword, "car-password-1")
        XCTAssertEqual(browserPassword, "home-password-2")
        XCTAssertEqual(sharedPassword, "shared-password-3")

        // 通过车机详情真走的入口（carDetails + showWiFiEditor(for:)）更新该车机热点，浏览器与协议共用键均不受影响。
        let car = try XCTUnwrap(model.presentation.carDetails(forKey: carKey, in: model.snapshot))
        model.showWiFiEditor(for: car.row.peer)
        let updated = await model.saveCarWiFi(
            WiFiSection.Save(networkName: "Car-AP-CD34", password: "car-password-9"))
        XCTAssertTrue(updated)
        let savedCar = try await store.credentials(for: carKey)
        let untouchedBrowser = try await store.credentials(for: browserKey)
        let untouchedShared = try await store.credentials(for: sharedKey)
        XCTAssertEqual(savedCar, CarWiFiCredentials(networkName: "Car-AP-CD34", password: "car-password-9"))
        XCTAssertEqual(
            untouchedBrowser, CarWiFiCredentials(networkName: "Home-5G", password: "home-password-2"))
        XCTAssertEqual(
            untouchedShared, CarWiFiCredentials(networkName: "Shared-AP", password: "shared-password-3"))
    }

    /// 经蓝牙暂定连法失败后在失败详情页改热点并「保存并投屏」：
    /// 1. 凭据更新到真车机键 `"easyconn.reverse|HU-0001"`，不得产生无身份孤立键 `"easyconn.reverse|"`；
    /// 2. 随后触发 `joinCarHotspotAndCast`，不得对永不出现在局域网发现里的 `bluetooth` 调 `castWhenListed` 白等。
    func testSavingWiFiFromProvisionalBluetoothFailureDetailUpdatesRealCarKeyAndNeverAwaitsBluetoothPeer()
        async throws
    {
        let world = DemoWorld(clock: VirtualClock())
        let carKey = "easyconn.reverse|HU-0001"
        let orphanKey = "easyconn.reverse|"
        let store = InMemoryCarWiFiStore([
            carKey: CarWiFiCredentials(networkName: "Car-AP-OLD", password: "old-password-1")
        ])
        var snapshot = await world.controller.snapshot
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: easyConn.raw, identity: "HU-0001", name: "我的车")
        snapshot.lastEnding = SessionEnding(
            peer: DiscoveredPeer(id: "bluetooth", name: "我的车", sinkID: easyConn, origin: .bluetooth),
            source: SourceID("carplay.same-device"),
            cause: .failed(CastFailure(stage: .link, reason: .wifiCredentialsFailed, detail: "")))
        let model = CastViewModel(
            controller: world.controller, initial: snapshot, copy: .chineseSimplified, carWiFi: store)
        await model.reloadCarWiFi()

        let settingsCar = try XCTUnwrap(model.presentation.settingsCar(about: nil, in: model.snapshot))
        model.showWiFiEditor(for: settingsCar.peer, thenRetry: true)
        let saved = await model.saveCarWiFi(
            WiFiSection.Save(networkName: "Car-AP-NEW", password: "new-password-88"))
        XCTAssertTrue(saved)
        for _ in 0..<40 { await Task.yield() }

        let updatedCar = try await store.credentials(for: carKey)
        let orphan = try await store.credentials(for: orphanKey)
        XCTAssertEqual(
            updatedCar, CarWiFiCredentials(networkName: "Car-AP-NEW", password: "new-password-88"))
        XCTAssertNil(orphan, "不得写入无身份孤立键")
        let awaited = await world.controller.snapshot.awaitedReceiver
        XCTAssertNil(awaited, "不得对暂定蓝牙 peer 调 castWhenListed 干等 60 秒")
    }
}
#endif
