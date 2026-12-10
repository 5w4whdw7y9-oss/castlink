import CastLinkPorts
import Foundation
import XCTest

/// 听到好几台像车机的时候先连哪一台。
final class BluetoothCarPickerTests: XCTestCase {
    private let start = Instant(nanos: 1_000_000_000)

    private func at(_ millis: Int64) -> Instant { start.adding(.milliseconds(millis)) }

    private func picker(_ memory: BluetoothCarPicker.Memory = BluetoothCarPicker.Memory())
        -> BluetoothCarPicker
    {
        BluetoothCarPicker(memory: memory, listeningSince: start)
    }

    func testTheOneAdvertisingTheServiceIsConnectedAtOnce() {
        var picker = picker()
        picker.saw(key: "car", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(10)), "car")
        XCTAssertNil(picker.pick(at: at(20)), "这一轮里点过的不再点")
    }

    /// 车上另有一台同名的普通蓝牙：它先被听到也得让着，带着那个服务的后到先连。
    func testANameOnlyDeviceWaitsForOneThatAdvertisesTheService() {
        var picker = picker()
        picker.saw(key: "handsfree", looksLikeCar: true, advertisesService: false, connectable: true)
        XCTAssertNil(picker.pick(at: at(100)))
        XCTAssertTrue(picker.hasNameOnlyWaiting(at: at(100)))
        picker.saw(key: "car", looksLikeCar: false, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(900)), "car")
    }

    /// 让的那一段过了还没有带着服务的：连名字像的那一台（实车的车机可能就不在广播里带服务标识）。
    func testANameOnlyDeviceIsConnectedOnceTheGraceIsOver() {
        var picker = picker()
        picker.saw(key: "named", looksLikeCar: true, advertisesService: false, connectable: nil)
        let grace = BluetoothCarPicker.nameOnlyGrace.nanos / 1_000_000
        XCTAssertNil(picker.pick(at: at(grace - 1)))
        XCTAssertEqual(picker.graceEnds, at(grace))
        XCTAssertFalse(picker.hasNameOnlyWaiting(at: at(grace)))
        XCTAssertEqual(picker.pick(at: at(grace)), "named")
    }

    /// 头一包说不可连，后面的包可连了：照样连得上。
    func testADeviceFirstSeenAsNotConnectableIsPickedOnceItIs() {
        var picker = picker()
        picker.saw(key: "car", looksLikeCar: true, advertisesService: true, connectable: false)
        XCTAssertNil(picker.pick(at: at(10)))
        picker.saw(key: "car", looksLikeCar: false, advertisesService: false, connectable: nil)
        XCTAssertNil(picker.pick(at: at(20)), "这一包没说能不能连：还是上一次说的不可连")
        picker.saw(key: "car", looksLikeCar: false, advertisesService: false, connectable: true)
        XCTAssertEqual(picker.pick(at: at(30)), "car", "名字和服务标识是先前的包里的，见过一次就算")
    }

    /// 名字在这一包、服务标识在另一包：合起来看。
    func testWhatLaterPacketsSayIsAddedUp() {
        var picker = picker()
        picker.saw(key: "car", looksLikeCar: true, advertisesService: false, connectable: true)
        XCTAssertNil(picker.pick(at: at(10)))
        picker.saw(key: "car", looksLikeCar: false, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(20)), "car")
    }

    func testDevicesThatDoNotLookLikeCarsAreNeverPicked() {
        var picker = picker()
        picker.saw(key: "watch", looksLikeCar: false, advertisesService: false, connectable: true)
        XCTAssertNil(picker.pick(at: at(60_000)))
        XCTAssertFalse(picker.hasNameOnlyWaiting(at: at(10)))
    }

    /// 两台都带着服务：先听到的先连；它不成，回头接着听的时候轮到另一台。
    func testTheNextOneIsPickedAfterTheFirstFails() {
        let memory = BluetoothCarPicker.Memory()
        var picker = picker(memory)
        picker.saw(key: "first", looksLikeCar: true, advertisesService: true, connectable: true)
        picker.saw(key: "second", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(10)), "first")
        memory.lacksService("first")
        picker.resumed(at: at(4000))
        XCTAssertEqual(picker.pick(at: at(4010)), "second")
        XCTAssertNil(picker.pick(at: at(9000)))
    }

    /// 回头接着听：只凭名字像的那一段重新让。
    func testTheGraceStartsOverWhenListeningResumes() {
        var picker = picker()
        picker.saw(key: "a", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(10)), "a")
        picker.resumed(at: at(5000))
        picker.saw(key: "named", looksLikeCar: true, advertisesService: false, connectable: true)
        XCTAssertNil(picker.pick(at: at(5100)))
        XCTAssertEqual(
            picker.pick(at: at(5000 + BluetoothCarPicker.nameOnlyGrace.nanos / 1_000_000)), "named")
    }

    /// 连上发现没有那个服务的，这个进程里下一轮也不再连；总连不上的最多连两次。
    func testTheMemoryCarriesOverToTheNextRound() {
        let memory = BluetoothCarPicker.Memory()
        memory.lacksService("handsfree")
        memory.connectFailed("flaky")
        XCTAssertTrue(memory.skips("handsfree"))
        XCTAssertFalse(memory.skips("flaky"))
        XCTAssertFalse(memory.skips("car"))

        var round = picker(memory)
        round.saw(key: "handsfree", looksLikeCar: true, advertisesService: false, connectable: true)
        round.saw(key: "flaky", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertEqual(round.pick(at: at(10)), "flaky")
        XCTAssertNil(round.pick(at: at(60_000)), "没有那个服务的那一台，让的那一段过了也不连")
        XCTAssertFalse(round.hasNameOnlyWaiting(at: at(10)))

        memory.connectFailed("flaky")
        XCTAssertTrue(memory.skips("flaky"))
        var next = picker(memory)
        next.saw(key: "flaky", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertNil(next.pick(at: at(10)))
    }
}
