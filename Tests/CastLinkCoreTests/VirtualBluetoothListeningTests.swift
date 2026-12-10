import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 仿真里听车机的那一圈（`VirtualBluetoothListening`）：它往外报的那一串要和真手机那一圈一个样——别的用例拿它
/// 当「听」的那一头，它报错了先后，那些用例看到的就不是产品会碰到的。
final class VirtualBluetoothListeningTests: XCTestCase {
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [BluetoothListeningEvent] = []
        func take(_ event: BluetoothListeningEvent) { lock.withLock { events.append(event) } }
        var all: [BluetoothListeningEvent] { lock.withLock { events } }
    }

    private struct Rig: Sendable {
        let clock = VirtualClock()
        let air = VirtualBluetoothAir()
        let listening: VirtualBluetoothListening
        let heard = Heard()
        let delivering: Task<Void, Never>

        init(connector: BluetoothCarConnector? = nil) {
            let listening = VirtualBluetoothListening(air: air, clock: clock, connector: connector)
            self.listening = listening
            let heard = self.heard
            delivering = Task { await listening.deliver { heard.take($0) } }
        }

        /// 报出去的都交到了之后，从头到现在的那一串。
        func reported(file: StaticString = #filePath, line: UInt = #line) async throws
            -> [BluetoothListeningEvent]
        {
            let listening = self.listening
            try await waitUntil("报出去的都交到了", file: file, line: line) { listening.isCaughtUp }
            return heard.all
        }

        /// 过这么多秒，没有新的一声报出来。
        func staysQuiet(for seconds: Int64, file: StaticString = #filePath, line: UInt = #line) async throws {
            let before = try await reported(file: file, line: line)
            clock.advance(by: .seconds(seconds))
            let after = try await reported(file: file, line: line)
            XCTAssertEqual(after, before, file: file, line: line)
        }

        func close() { delivering.cancel() }
    }

    private static let wagon = VirtualCarIdentity.wagon.heard
    private static let camper = VirtualCarIdentity.camper.heard
    private static let part = Int64(BluetoothSurveyPlanner.seconds)

    /// 一段听上了先报「听上了」、把正在广播的各报一次；听着的时候新开始广播的当场报；听满了紧接着下一段，
    /// 还在广播的每一段都再报一次，不广播了的不报。
    func testEachPartReportsWhoIsAdvertisingAndTheNextPartFollowsAtOnce() async throws {
        let rig = Rig()
        defer { rig.close() }
        rig.air.advertise(Self.wagon)
        var said = try await rig.reported()
        XCTAssertEqual(said, [], "App 还没到前台：不听")

        rig.listening.cameToFront()
        said = try await rig.reported()
        XCTAssertEqual(said, [.partBegan, .heard(Self.wagon)])
        XCTAssertTrue(rig.listening.isListening)

        rig.clock.advance(by: .seconds(5))
        rig.air.advertise(Self.camper)
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(1), [.heard(Self.camper)], "听着的时候新开始广播的当场报")

        rig.clock.advance(by: .seconds(Self.part - 5))
        said = try await rig.reported()
        XCTAssertEqual(
            said.suffix(4), [.partEnded(whole: true), .partBegan, .heard(Self.wagon), .heard(Self.camper)])

        rig.air.silence(device: Self.wagon.device)
        rig.clock.advance(by: .seconds(Self.part))
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(3), [.partEnded(whole: true), .partBegan, .heard(Self.camper)])
        XCTAssertEqual(rig.listening.partsBegun, 3)

        // 一口气过四段：一段接一段，不歇。
        rig.clock.advance(by: .seconds(Self.part * 4))
        said = try await rig.reported()
        XCTAssertEqual(rig.listening.partsBegun, 7)
        XCTAssertEqual(said.filter { $0 == .partEnded(whole: true) }.count, 6)
    }

    /// 开投了：正听着的那一段当场收掉——先说为什么不听了，再说这一段没听满；投着的时候不听。投屏结束了是
    /// 一次起头。App 离开前台也一样，回来再听。
    func testCastingOrLeavingTheFrontCutsThePartShort() async throws {
        let rig = Rig()
        defer { rig.close() }
        rig.listening.cameToFront()
        rig.clock.advance(by: .seconds(5))
        rig.listening.castingChanged(to: true)
        var said = try await rig.reported()
        XCTAssertEqual(said, [.partBegan, .stopped(.casting), .partEnded(whole: false)])
        XCTAssertFalse(rig.listening.isListening)
        try await rig.staysQuiet(for: 60)

        rig.listening.castingChanged(to: false)
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(1), [.partBegan], "投屏结束：新的一轮")

        rig.listening.leftFront()
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(2), [.stopped(.notInFront), .partEnded(whole: false)])
        try await rig.staysQuiet(for: 60)
        // 不在前台的时候投屏开始又结束：不听。
        rig.listening.castingChanged(to: true)
        rig.listening.castingChanged(to: false)
        try await rig.staysQuiet(for: 60)

        rig.listening.cameToFront()
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(1), [.partBegan])
        XCTAssertEqual(rig.listening.partsBegun, 3)
    }

    /// 「在投」是两件事合起来的——有一次投屏、连接器正连着车机问热点，各说各的：哪一件在都不听，两件都不在了
    /// 才接着听。两件事交错着变（连接器先办上、投屏接上、连接器先收、投屏后收），只停一次、只再起一次；同一句
    /// 再说一遍不动。
    func testASessionAndTheConnectorWorkingEachCountAsCasting() async throws {
        let rig = Rig()
        defer { rig.close() }
        rig.listening.cameToFront()
        rig.listening.connectorIsWorking(true)
        var said = try await rig.reported()
        XCTAssertEqual(said, [.partBegan, .stopped(.casting), .partEnded(whole: false)])

        rig.listening.castingChanged(to: true)
        rig.listening.connectorIsWorking(false)
        try await rig.staysQuiet(for: 60)
        XCTAssertFalse(rig.listening.isListening, "连接器收了，投屏还在：不听")

        rig.listening.castingChanged(to: false)
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(1), [.partBegan], "两件都不在了：新的一轮")
        rig.listening.connectorIsWorking(false)
        rig.listening.castingChanged(to: false)
        said = try await rig.reported()
        XCTAssertEqual(said.count, 4)
        XCTAssertEqual(rig.listening.partsBegun, 2)
    }

    /// 蓝牙关着、没许可：报是哪一种，这一轮到此为止——蓝牙又能用了也不紧接着试，下一次起头才听。听着的时候
    /// 被关掉的也一样。
    func testWithBluetoothOffOrNotAllowedNothingIsListenedUntilTheNextOpening() async throws {
        let rig = Rig()
        defer { rig.close() }
        rig.air.bluetoothIs(.off)
        rig.listening.cameToFront()
        var said = try await rig.reported()
        XCTAssertEqual(said, [.unavailable(.poweredOff)])
        try await rig.staysQuiet(for: 60)
        rig.air.bluetoothIs(.usable)
        try await rig.staysQuiet(for: 60)

        rig.listening.cameToFront()
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(1), [.partBegan])
        rig.air.bluetoothIs(.notAllowed)
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(1), [.unavailable(.unauthorized)])
        XCTAssertFalse(rig.listening.isListening)
        try await rig.staysQuiet(for: 60)
    }

    /// 系统还没说能不能用（许可框还开着）：干等满一段，照「还没说」报，这一轮到此为止。等着的时候用户点了
    /// 允许：从那一下听上，时候还照原来那一段算。
    func testWhileTheSystemHasNotSaidThePartWaitsItOut() async throws {
        let rig = Rig()
        defer { rig.close() }
        rig.air.advertise(Self.wagon)
        rig.air.bluetoothIs(.undetermined)
        rig.listening.cameToFront()
        var said = try await rig.reported()
        XCTAssertEqual(said, [])
        rig.clock.advance(by: .seconds(Self.part))
        said = try await rig.reported()
        XCTAssertEqual(said, [.unavailable(.unknown)])
        try await rig.staysQuiet(for: 60)

        rig.listening.cameToFront()
        rig.clock.advance(by: .seconds(5))
        rig.air.bluetoothIs(.usable)
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(2), [.partBegan, .heard(Self.wagon)])
        rig.clock.advance(by: .seconds(Self.part - 5))
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(3), [.partEnded(whole: true), .partBegan, .heard(Self.wagon)])
    }

    /// 选的投屏协议蓝牙帮不上：起头时不听，报「协议用不着」；换成帮得上的是一次起头。听着的时候换成帮不上的：
    /// 这一段听满了就到此为止。
    func testAProtocolBluetoothCannotHelpIsNotListenedFor() async throws {
        let rig = Rig()
        defer { rig.close() }
        rig.listening.protocolChanged(useful: false)
        rig.listening.cameToFront()
        var said = try await rig.reported()
        XCTAssertEqual(said, [.stopped(.otherProtocol)])

        rig.listening.protocolChanged(useful: true)
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(1), [.partBegan])
        rig.listening.protocolChanged(useful: false)
        try await rig.staysQuiet(for: Self.part - 1)
        rig.clock.advance(by: .seconds(1))
        said = try await rig.reported()
        XCTAssertEqual(said.suffix(2), [.partEnded(whole: true), .stopped(.otherProtocol)])
        try await rig.staysQuiet(for: 60)
    }

    /// 给了连接器：真手机那一圈顺带告诉它的那几句这里也照说——听到了一台它就「听得到车机」，整整一段没再
    /// 听到才不算。
    func testTheConnectorIsToldWhatTheLoopOnThePhoneTellsIt() async throws {
        let clock = VirtualClock()
        let connector = BluetoothCarConnector(
            makeScript: { _ in nil }, openLink: { _, _ in nil }, cast: { _, _ in .notTaken }, stopCast: {},
            notes: RecordingNotes(), clock: clock)
        let rig = Rig(connector: connector)
        defer { rig.close() }
        rig.air.advertise(Self.wagon)
        rig.listening.cameToFront()
        _ = try await rig.reported()
        XCTAssertTrue(connector.hearsACar)

        rig.air.silence(device: Self.wagon.device)
        rig.clock.advance(by: .seconds(Self.part))
        _ = try await rig.reported()
        XCTAssertTrue(connector.hearsACar, "头一段里听到过：还算听得到")
        rig.clock.advance(by: .seconds(Self.part))
        _ = try await rig.reported()
        XCTAssertFalse(connector.hearsACar, "整整一段没再听到：不算了")
    }
}
