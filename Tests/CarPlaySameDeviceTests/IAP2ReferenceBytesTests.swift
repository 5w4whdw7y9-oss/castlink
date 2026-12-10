import CarPlaySameDevice
import Foundation
import XCTest

/// 我们发出去的 iAP2 字节，和照参考实现的报文布局独立算出来的字节逐个比。
///
/// 期望值不是用我们的编码器生成的：是照参考的布局（链路包、参数表、识别报文、发起会话的报文）用另一份
/// 独立的实现算出来、再抄进来的。
/// 所以编码器哪一个字节走了样，这里会红；光是「自己编、自己解」的往返用例看不出来。
final class IAP2ReferenceBytesTests: XCTestCase {
    private let deviceID = "02:43:4C:53:44:01"

    // MARK: 链路

    func testPresenceAndTheFirstSYNAreTheReferenceBytes() throws {
        var session = makeSession()
        XCTAssertEqual(session.begin().outboundFrames, [Data(hex: "ff550200ee10")])
        // 控制位 0x80，序号从 0x10 起，确认号 0，会话 0，载荷 13 字节。
        XCTAssertEqual(
            try session.makeInitialSYN(), Data(hex: "ff5a001780100000000105080007d000fa030301000119"))
    }

    func testAcknowledgementsAndTheFirstMessageAreFramedLikeTheReference() throws {
        var session = makeSession()
        _ = session.begin()

        // 手机的 SYN：序号 0x2A，载荷第 11 个字节是它定的会话号 4。
        var synPayload: [UInt8] = [1, 5, 8, 0, 7, 0xD0, 0, 0xFA, 3, 3, 4, 0, 1]
        synPayload[10] = 4
        let hostSYN = try IAP2LinkPacket(
            control: 0xC0, sequence: 0x2A, acknowledgement: 0x10, session: 0, payload: Data(synPayload)
        ).encoded()
        let linked = session.receive(hostSYN, signer: StubSigner())
        // 我们的确认：序号还是 0x10（没发过带载荷的包），确认号是它的序号，会话 0，没有载荷。
        XCTAssertEqual(linked.outboundFrames, [Data(hex: "ff5a000940102a0024")])

        // 它要证书（序号 0x2B，会话 4）：先回一个确认，再发 0xAA01；带载荷的包序号加一成 0x11，会话用它定的 4。
        let request = try IAP2LinkPacket(
            control: 0x40, sequence: 0x2B, acknowledgement: 0x10, session: 4,
            payload: try IAP2ControlMessage(id: 0xAA00).encoded()
        ).encoded()
        let reply = session.receive(request, signer: StubSigner())
        XCTAssertEqual(
            reply.outboundFrames,
            [
                Data(hex: "ff5a000940102b0023"),
                Data(hex: "ff5a001840112b040f4040000eaa0100080000deadbeef87"),
            ])
    }

    // MARK: 识别

    /// 整条识别报文和参考逐字节相同：15 项的编号、次序、值，连型号（`CP-Receiver-1`）和厂商（`OEM`）两项的字样。
    func testIdentificationIsTheReferenceBytes() throws {
        XCTAssertEqual(
            try IAP2AccessoryMessages.buildIdentification(name: "CastLink", deviceID: deviceID).encoded(),
            Data(
                hex:
                    "404000de1d01000d0000436173744c696e6b000012000143502d52656365697665722d3100000800024f454d00000d00"
                    + "03534e30303030303100000a0004312e302e3000000a0005312e302e3000000600064301000600074300000500080000"
                    + "06000900000007000c656e000007000d656e0000230010000600000001000c0001555342486f73740000040002000500"
                    + "03010004000400260011000600000002000e0001426c7565746f6f74680000040002000a000302434c53440100220018"
                    + "0006000000030010000157694669436172506c6179000004000200040004"))
    }

    // MARK: 发起会话

    func testStartSessionIsTheReferenceBytesWithAndWithoutTheWiFiGroup() throws {
        // 不带 Wi‑Fi 那一组（手机开着热点时参考的写法）。
        XCTAssertEqual(
            try IAP2AccessoryMessages.buildStartSession(
                address: "192.168.1.23", port: 7000, deviceID: deviceID, wifi: nil
            ).encoded(),
            Data(
                hex:
                    "40400049430100150000001100003139322e3136382e312e3233000008000200001b580016000330323a34333a34433a"
                    + "35333a34343a3031000005000400000b00053530392e313100"))

        // 带 Wi‑Fi 那一组：名称、密码、信道（一个字节）、本机地址、安全类型（有密码是 2）。
        let secured = try IAP2WiFiParameters(ssid: "CarAP", password: "password123", channel: 36)
        XCTAssertEqual(
            try IAP2AccessoryMessages.buildStartSession(
                address: "192.168.1.23", port: 7000, deviceID: deviceID, wifi: secured
            ).encoded(),
            Data(
                hex:
                    "40400082430100150000001100003139322e3136382e312e32330000390001000a000043617241500000100001706173"
                    + "73776f7264313233000005000224001100033139322e3136382e312e32330000050004020008000200001b5800160003"
                    + "30323a34333a34433a35333a34343a3031000005000400000b00053530392e313100"))

        // 没有密码的网络：密码那一项只有结尾的零，安全类型是 0。
        let open = try IAP2WiFiParameters(ssid: "Guest", password: "", channel: 149)
        XCTAssertEqual(
            try IAP2AccessoryMessages.buildStartSession(
                address: "172.20.10.1", port: 7000, deviceID: deviceID, wifi: open
            ).encoded(),
            Data(
                hex:
                    "40400075430100140000001000003137322e32302e31302e3100002d0001000a00004775657374000005000100000500"
                    + "0295001000033137322e32302e31302e310000050004000008000200001b580016000330323a34333a34433a35333a34"
                    + "343a3031000005000400000b00053530392e313100"))
    }

    // MARK: 辅助

    private func makeSession() -> IAP2AccessorySession {
        IAP2AccessorySession(
            parameters: IAP2AccessorySession.Parameters(
                accessoryName: "CastLink", deviceID: deviceID, localAddress: "192.168.1.23",
                controlPort: 7000, wifi: nil))
    }
}

private struct StubSigner: CarPlayAuthSigner {
    func certificateChain() throws -> Data { Data([0xDE, 0xAD, 0xBE, 0xEF]) }
    func sign(challenge: Data) throws -> Data { challenge }
}

extension Data {
    fileprivate init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
