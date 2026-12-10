import XCTest

@testable import EasyConnProtocol

/// 锁定关键业务命令号，防止回归。
final class EasyConnCommandTests: XCTestCase {
    func testValidatedCommandIDs() {
        // 用天气命令与参考实现交叉验证过。
        XCTAssertEqual(EasyConnCommand.C2P.queryWeather, 0x0001_0630)
        XCTAssertEqual(EasyConnCommand.C2P.vehicleSpeed, 0x0001_00A0)
        XCTAssertEqual(EasyConnCommand.C2P.btnEvent, 0x0001_0350)
        XCTAssertEqual(EasyConnCommand.C2P.customData, 0x0001_0600)
        // 控车双向
        XCTAssertEqual(EasyConnCommand.P2C.phoneControlCar, 0x0002_03C0)
        XCTAssertEqual(EasyConnCommand.C2P.phoneControlCarResult, 0x0001_0680)
        // 系统
        XCTAssertEqual(EasyConnCommand.Sys.heartBeat, 0x7000_0001)
        XCTAssertEqual(EasyConnCommand.Sys.unSupport, 0x8000_0010)
        // 其余系统类命令值
        XCTAssertEqual(EasyConnCommand.Sys.appTouchEventSDK, 0x6000_0050)
        XCTAssertEqual(EasyConnCommand.Sys.inputSelection, 0x7000_0030)
    }

    func testDispatcherResolvedP2C() {
        // 手机→车机请求基值（偶数请求号，奇数 +1 为对应回执号）。
        XCTAssertEqual(EasyConnCommand.P2C.naviStatus & ~UInt32(0xF), 0x0002_01E0)
        XCTAssertEqual(EasyConnCommand.P2C.checkSNResult & ~UInt32(0xF), 0x0002_01C0)
        XCTAssertEqual(EasyConnCommand.P2C.dlnaAction & ~UInt32(0xF), 0x0002_03B0)
        XCTAssertEqual(EasyConnCommand.P2C.speechAction & ~UInt32(0xF), 0x0002_03D0)
        XCTAssertEqual(EasyConnCommand.P2C.mobilePhoneNotification & ~UInt32(0xF), 0x0002_0420)
        XCTAssertEqual(EasyConnCommand.P2C.virtualInstStateChanged & ~UInt32(0xF), 0x0002_04B0)
    }

    func testCommandRanges() {
        // 分区前缀应自洽。
        XCTAssertEqual(EasyConnCommand.C2P.engineRpm & 0xFFFF_0000, 0x0001_0000)
        XCTAssertEqual(EasyConnCommand.P2C.weatherResult & 0xFFFF_0000, 0x0002_0000)
    }
}
