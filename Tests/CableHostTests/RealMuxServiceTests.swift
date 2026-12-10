import Foundation
import XCTest

@testable import CableHost

/// 对着这台机器上真的复用服务问两句不改变任何状态的话。只有 macOS 上有这个服务，别处跳过。
///
/// 假服务是照格式自己写的；这两条是唯一能在没有手机的情况下说明「真服务认我们发的格式、它的应答我们读得懂」的检查。
final class RealMuxServiceTests: XCTestCase {
    private func realClient() throws -> UsbmuxClient {
        guard FileManager.default.fileExists(atPath: Usbmux.defaultSocketPath) else {
            throw XCTSkip("这台机器上没有复用服务（\(Usbmux.defaultSocketPath)）")
        }
        return UsbmuxClient(replyTimeout: 5)
    }

    func testTheRealServiceAnswersOurListRequest() throws {
        let devices = try realClient().listDevices()
        for device in devices {
            XCTAssertFalse(device.serialNumber.isEmpty, "\(device)")
            XCTAssertTrue(["USB", "Network"].contains(device.connectionType), "\(device)")
        }
    }

    func testTheRealServiceSaysNoSuchDeviceInAWayWeUnderstand() throws {
        let client = try realClient()
        // 编号是服务从 1 起按插入次序发的，这个数不会有设备用到。
        XCTAssertThrowsError(try client.openTunnel(deviceID: 0x7fff_fff0, port: 10922)) {
            XCTAssertEqual($0 as? UsbmuxClient.Failure, .refused(code: 2), "真服务对不存在的设备回的结果码")
        }
    }
}
