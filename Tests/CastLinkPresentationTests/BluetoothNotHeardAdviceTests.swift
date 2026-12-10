import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

/// 蓝牙听了一阵没听到车机、首页又一台车机都没找到时，「正在搜索车机」下面那一句
/// （`CastPresentation.bluetoothNotHeardAdvice`；实车上见过：蓝牙一直没听到车机，首页什么都不说）。
final class BluetoothNotHeardAdviceTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")
    private static let listening = BluetoothCarConnection.notHeard(stillListening: true)
    private static let over = BluetoothCarConnection.notHeard(stillListening: false)

    private func snapshot(at scene: DemoScene = .firstLaunch) async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: scene)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        return snapshot
    }

    private func advice(
        _ connection: BluetoothCarConnection?, _ snapshot: CastSnapshot,
        in presentation: CastPresentation? = nil
    ) -> String? {
        let presentation = presentation ?? chinese
        let home = presentation.castHome(snapshot, receiverProtocol: snapshot.selectedReceiverProtocol)
        return presentation.bluetoothNotHeardAdvice(connection, home: home, snapshot: snapshot)
    }

    /// 一台车机都没找到、蓝牙听满了一段没听到：说没发现、在车机上做什么、另一条路（不管这一轮是否仍在听，
    /// 都用同一句平常提示，不再另说「然后重新打开 CastLink」）。这时没有「蓝牙听到车机」那一组。
    func testItSaysWhatToDoOnTheCarWhenBluetoothHeardNothingAndNoCarIsListed() async throws {
        let snapshot = try await snapshot()
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn)
        XCTAssertTrue(home.searching, "前提：首页是「正在搜索车机」")

        let expectedChinese =
            "未通过蓝牙发现车机。请在车机上打开投屏应用，并停留在其界面。也可在手机的「设置 › 无线局域网」中连接车机热点。"
        let expectedEnglish =
            "The car wasn’t found over Bluetooth. Open the projection app on the car and keep it on screen. "
            + "Or join the car’s hotspot in the phone’s Settings › Wi‑Fi."
        XCTAssertEqual(advice(Self.listening, snapshot), expectedChinese)
        XCTAssertEqual(advice(Self.over, snapshot), expectedChinese)
        XCTAssertEqual(advice(Self.listening, snapshot, in: english), expectedEnglish)
        XCTAssertEqual(advice(Self.over, snapshot, in: english), expectedEnglish)

        for connection in [Self.listening, Self.over] {
            XCTAssertNil(
                chinese.bluetoothCar(connection, name: "试驾车", home: home, snapshot: snapshot),
                "没听到的时候没有「蓝牙听到车机」那一组")
        }
    }

    /// 只在「听满了一段、没听到」时说：没接蓝牙这件事、还没听满一段、听到了、正在办、没成，都不说。
    func testItSaysNothingUnlessBluetoothListenedAWholePartWithoutTheCar() async throws {
        let snapshot = try await snapshot()
        let others: [BluetoothCarConnection?] = [
            nil, BluetoothCarConnection.none, .heard(name: "试驾车"), .heard(name: nil), .working(.reaching),
            .working(.handing), .failed(.timedOut), .failed(.pairingNotCompleted),
        ]
        for connection in others {
            XCTAssertNil(advice(connection, snapshot), "\(String(describing: connection))")
        }
        XCTAssertNotNil(advice(Self.listening, snapshot), "对照")
    }

    /// 首页在说别的事的时候不说：清单里已经有车机（用不着蓝牙）、正在连、正在投、没有本地网络权限、没有证书。
    func testItSaysNothingWhileTheHomePageHasSomethingElseToSay() async throws {
        for scene in [DemoScene.carNearby, .connecting, .casting, .localNetworkDenied, .failedUnreachable] {
            let snapshot = try await snapshot(at: scene)
            let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn)
            XCTAssertFalse(home.searching, "前提：\(scene) 不是「正在搜索车机」")
            for connection in [Self.listening, Self.over] {
                XCTAssertNil(advice(connection, snapshot), "\(scene)")
            }
        }

        var snapshot = try await snapshot()
        snapshot.accessoryIdentity = .missing
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, canImportCertificate: true)
        XCTAssertEqual(home.certificateIssue?.hidesReceivers, true, "前提：这时车机不列")
        XCTAssertNil(chinese.bluetoothNotHeardAdvice(Self.listening, home: home, snapshot: snapshot))
    }

    /// 选的投屏协议不是亿连：蓝牙帮不上（那时根本不去听），不说。
    func testItIsOnlySaidForTheProtocolTheCarSpeaksOverBluetooth() async throws {
        var snapshot = try await snapshot()
        for other in ["carlife", "browser.http", "browser.receiver"] {
            snapshot.selectedReceiverProtocol = SinkID(other)
            XCTAssertNil(advice(Self.listening, snapshot), other)
            XCTAssertNil(advice(Self.over, snapshot), other)
        }
    }

    /// 那一句的规矩：句子都带句号；不写第三方的名字，不写「广播」，不写车机多久之后不露面（没有实测的数）；
    /// 说了在车机上做什么、也留着手动连那条路，不再叫人「重新打开 CastLink」。
    func testTheWordsStayPlain() {
        for copy in [CastCopy.chineseSimplified, .english] {
            let text = copy.bluetoothNotHeardAdvice
            XCTAssertTrue(text.hasSuffix("。") || text.hasSuffix("."), text)
            for banned in ["亿连", "EasyConn", "Carbit", "广播", "advertis", "180", "分钟", "minute"] {
                XCTAssertFalse(text.contains(banned), "\(banned)：\(text)")
            }
        }
        let text = CastCopy.chineseSimplified.bluetoothNotHeardAdvice
        XCTAssertTrue(text.contains("在车机上打开投屏应用"), text)
        XCTAssertTrue(text.contains("停留在其界面"), text)
        XCTAssertTrue(text.contains("连接车机热点"), text)
        XCTAssertFalse(text.contains("重新打开 CastLink"), "一直听着时不用叫人回 App")
    }
}
