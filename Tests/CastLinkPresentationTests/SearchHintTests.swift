import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

/// 一台车机都没找到、搜了一阵之后「正在搜索车机」下面那一句怎么连（`CastPresentation.searchHint`）。
/// 蓝牙这条路用得上时 App 自己在蓝牙里找车机、找到了点一下就去取热点：这时一上来叫人「把手机连到车机热点」
/// 是在指一条用不着走的路。
final class SearchHintTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")

    private func snapshot(selecting sink: SinkID = SearchHintTests.easyConn) async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: .firstLaunch)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = sink
        return snapshot
    }

    /// 手机的蓝牙能用、选的是蓝牙帮得上的那种协议：只说车机那一头要做什么，不提热点、不提系统设置。
    func testItDoesNotSendPeopleToTheHotspotWhileBluetoothCanFindTheCar() async throws {
        let snapshot = try await snapshot()
        XCTAssertEqual(chinese.searchHint(bluetooth: .usable, snapshot: snapshot), "请在车机上打开投屏应用，并让手机靠近车机。")
        XCTAssertEqual(
            english.searchHint(bluetooth: .usable, snapshot: snapshot),
            "Open the projection app on the car and keep the phone near the car.")
        for presentation in [chinese, english] {
            let hint = try XCTUnwrap(presentation.searchHint(bluetooth: .usable, snapshot: snapshot))
            for word in ["热点", "无线局域网", "设置", "hotspot", "Wi‑Fi", "Settings"] {
                XCTAssertFalse(hint.contains(word), "「\(hint)」里提了「\(word)」")
            }
        }
    }

    /// 蓝牙这条路用不上、或者还不知道用不用得上：手动连车机热点就是正路，照原来那一句。
    func testItKeepsTheManualSentenceWhenBluetoothCannotHelp() async throws {
        let manual = "请将手机连接到车机热点，并在车机上打开投屏应用。"
        let easyConn = try await snapshot()
        for bluetooth: BluetoothAvailability? in [.off, .notAllowed, nil] {
            XCTAssertEqual(
                chinese.searchHint(bluetooth: bluetooth, snapshot: easyConn), manual,
                "\(String(describing: bluetooth))")
        }
        XCTAssertEqual(
            english.searchHint(bluetooth: .off, snapshot: easyConn),
            "Connect the phone to the car’s hotspot and open the projection app on the car.")

        // 选的协议用不着蓝牙：蓝牙能用也照手动那一句。
        for sink in ["carlife", "browser.receiver"] {
            let other = try await snapshot(selecting: SinkID(sink))
            XCTAssertEqual(chinese.searchHint(bluetooth: .usable, snapshot: other), manual, sink)
        }
    }

    /// 这一句和「听满一段没听到」之后换上来的那一句是一套：先后出现，说的是同一件事（在车机上打开投屏应用），
    /// 后一句才补上手动连这条路。
    func testItReadsAsOneSetWithTheNotHeardAdvice() async throws {
        let snapshot = try await snapshot()
        for (presentation, shared, manual) in [
            (chinese, "在车机上打开投屏应用", "无线局域网"), (english, "the projection app on the car", "Wi‑Fi"),
        ] {
            let first = try XCTUnwrap(presentation.searchHint(bluetooth: .usable, snapshot: snapshot))
            let later = presentation.copy.bluetoothNotHeardAdvice
            XCTAssertTrue(first.contains(shared), first)
            XCTAssertTrue(later.contains(shared), later)
            XCTAssertFalse(first.contains(manual), first)
            XCTAssertTrue(later.contains(manual), later)
        }
    }

    /// 最前面有蓝牙那一组在说话时（听到了车机、那一回没成）这一行下面不另说：听到了的再叫人「打开投屏应用、靠近车机」，
    /// 读着像车机还没找到；没成的那一组自己的页脚已经说了下一步。「正在搜索车机」那一行照样在。
    func testItSaysNothingWhileTheBluetoothGroupInFrontIsTalking() async throws {
        let snapshot = try await snapshot()
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn)
        let talking: [BluetoothCarConnection] = [
            .heard(name: "试驾车"), .failed(.timedOut), .failed(.carNotHeard), .failed(.pairingNotCompleted),
        ]
        for connection in talking {
            let cars = chinese.carsAtHome(
                connection, name: "试驾车", home: home, snapshot: snapshot, bluetooth: .usable, savedWiFi: [:])
            XCTAssertNotNil(cars.card, "前提：最前面有那一组（\(connection)）")
            XCTAssertTrue(cars.searching, "前提：「正在搜索车机」那一行照样在（\(connection)）")
            XCTAssertNil(
                chinese.searchHint(bluetooth: .usable, snapshot: snapshot, inFront: cars.card),
                "\(connection)")
        }
        // 没有那一组时照旧说。
        let alone = chinese.carsAtHome(
            nil, name: nil, home: home, snapshot: snapshot, bluetooth: .usable, savedWiFi: [:])
        XCTAssertNil(alone.card)
        XCTAssertEqual(
            chinese.searchHint(bluetooth: .usable, snapshot: snapshot, inFront: alone.card),
            "请在车机上打开投屏应用，并让手机靠近车机。")
    }

    /// 首页那一行写的是展示层选出来的那一句，不是直接拿手动那一句（视图只在 Mac 上编，这里按写法钉）。
    func testTheHomePageAsksThePresentationWhichSentence() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let home = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/HomeView.swift"), encoding: .utf8)
        let code = home.split(separator: "\n").filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }
            .joined(separator: "\n")
        XCTAssertTrue(code.contains("model.presentation.searchHint("), "首页没有问展示层要那一句")
        XCTAssertTrue(
            code.contains(
                "bluetooth: model.bluetoothAvailability, snapshot: model.snapshot, inFront: cars.card)"),
            "没把蓝牙此刻能不能用、最前面有没有那一组交给展示层")
        XCTAssertFalse(code.contains("copy.searchHint"), "首页直接写了手动那一句")
    }
}
