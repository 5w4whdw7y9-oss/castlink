import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

/// 仿真里成套的车机身份（`VirtualCarIdentity`）：一台假车在蓝牙里、局域网上、会话握手里露出来的那几样要对得上，
/// 别的用例才能拿它摆「是同一台车」。假车机报编号的那两个口子也在这里看。
final class VirtualCarIdentityTests: XCTestCase {
    private static let cars = [VirtualCarIdentity.wagon, .camper, .pickup]

    /// 写死的那几串「宣告的编号」，照产品认的那层关系（会话里报的编号取摘要 = 宣告的那个）和各自的出厂编号对得上，
    /// 和别台的对不上；蓝牙里的两样摘要是记录那一层认的样子；三台各样都不相同。
    func testEachBundledCarAgreesWithItselfAndDiffersFromTheOthers() {
        for car in Self.cars {
            var info = EasyConnClientInfo()
            info.huid = car.serial
            XCTAssertEqual(info.identityCheck(against: car.announcedHUID).verdict, .same, car.name)
            for other in Self.cars where other != car {
                XCTAssertEqual(
                    info.identityCheck(against: other.announcedHUID).verdict, .different,
                    "\(car.name) 对 \(other.name)")
            }
            XCTAssertEqual(car.serial.utf8.count, 8, "\(car.name)：实车报的出厂编号是 8 个字节")
            XCTAssertTrue(BluetoothSurveyLog.isDeviceDigest(car.bluetoothDevice), car.name)
            XCTAssertTrue(BluetoothSurveyLog.isSaltedDigest(car.bluetoothAdvertisement), car.name)
            XCTAssertEqual(
                car.heard,
                BluetoothCarHeard(
                    device: car.bluetoothDevice, advertisement: car.bluetoothAdvertisement, name: car.name))
            XCTAssertEqual(
                car.marks,
                BluetoothCarMarks(advertisement: car.bluetoothAdvertisement, device: car.bluetoothDevice))
            XCTAssertEqual(
                car.announcement(), ["ec_name": car.name, "port": "10930", "huid": car.announcedHUID])
        }
        XCTAssertEqual(Set(Self.cars.map(\.name)).count, 3)
        XCTAssertEqual(Set(Self.cars.map(\.serial)).count, 3)
        XCTAssertEqual(Set(Self.cars.map(\.announcedHUID)).count, 3)
        XCTAssertEqual(Set(Self.cars.map(\.bluetoothDevice)).count, 3)
        XCTAssertEqual(Set(Self.cars.map(\.bluetoothAdvertisement)).count, 3)
    }

    /// 假蓝牙车机回手机的头一问时报的编号照给的报；不给还是原来那个值。
    func testTheVirtualBluetoothCarReportsTheSerialItIsGiven() throws {
        // 手机的头一问（命令 `0x30`，没有内容）：`$`、命令、长度、校验、换行。
        let hello = Data([0x24, 0x30, 0x04, 0x24 ^ 0x30 ^ 0x04, 0x0A])
        func reported(by car: VirtualEasyConnBluetoothCar) throws -> String? {
            let frame = car.written(hello).reduce(into: Data()) { $0.append($1) }
            XCTAssertEqual(frame.first, 0x24)
            let body = frame.dropFirst(3).dropLast(2)
            let object = try JSONSerialization.jsonObject(with: Data(body)) as? [String: Any]
            return object?["uuid"] as? String
        }
        var behavior = VirtualEasyConnBluetoothCar.Behavior()
        XCTAssertEqual(try reported(by: VirtualEasyConnBluetoothCar(behavior)), "HU-0001-TEST")
        behavior.serial = VirtualCarIdentity.camper.serial
        XCTAssertEqual(try reported(by: VirtualEasyConnBluetoothCar(behavior)), "SIM00002")
    }

    /// 假车机在会话握手里报的编号照给的报：给成套的那一份、宣告里给它的摘要，真的宿记下的是「对得上」；
    /// 给 nil 就是握手里没报；不给还是原来写死的那个值，和这份宣告对不上。
    func testTheVirtualCarReportsTheNumberItIsGivenInItsHandshake() async throws {
        let identity = VirtualCarIdentity.wagon
        let endpoint = TransportEndpoint(host: "192.168.43.77", port: 10930)
        /// 起这台假车机、照成套的那一份宣告它、投到出画面：宿把握手里报的编号和宣告的放在一起看的结果。
        func noted(with car: VirtualEasyConnCar) async throws -> String? {
            let world = World()
            car.start(env: world.runtime)
            let controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store))
            await controller.startDiscovery()
            world.directory.publish(
                ServiceInstance(
                    id: carServiceID, addresses: ["192.168.43.77"], port: 49850,
                    txt: identity.announcement()))
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            let row = try unwrap(await controller.snapshot.receivers.rows.first)
            await controller.cast(to: row)
            try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
            let said = world.notes.notes(about: "easyconn.car").last?["identity"]
            await controller.stopCasting()
            return said
        }
        func car(reporting huid: String?) -> VirtualEasyConnCar {
            VirtualEasyConnCar(
                inviteEndpoint: endpoint, width: 1908, height: 672, pullCount: 50,
                enforceFirstFrameCheck: true, reconnectable: true, reportedHUID: huid)
        }
        let matching = try await noted(with: car(reporting: identity.serial))
        XCTAssertEqual(matching, "same")
        let missing = try await noted(with: car(reporting: nil))
        XCTAssertEqual(missing, "not_reported")
        let untouched = VirtualEasyConnCar(
            inviteEndpoint: endpoint, width: 1908, height: 672, pullCount: 50, enforceFirstFrameCheck: true,
            reconnectable: true)
        let byDefault = try await noted(with: untouched)
        XCTAssertEqual(byDefault, "different", "不给还是原来写死的那个值")
    }
}
