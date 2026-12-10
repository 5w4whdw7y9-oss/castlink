import CarPlayPairing
import CastLinkCore
import Foundation
import XCTest

@testable import CarPlayCrypto
@testable import CarPlayReceiverControl

/// 控制口从验证走到加密通道，另一头是独立算出来的手机：`Tools/reference-vectors/pairing_bytes.py`
/// 按协议布局算出验证的两条请求、两把控制密钥和加密好的请求帧，那份脚本不调用我们的代码，
/// 其中所有密钥与配对标识（含下方两个 UUID）均为编造的测试占位值。
///
/// 本包别的用例里，手机一侧的密钥是拿我们自己的派生函数算的——两把密钥的方向、派生用的字样要是整个写错，
/// 两头错成一样，看不出来。这里的密钥和密文都是外面给的定值。
final class ControlChannelReferenceBytesTests: XCTestCase {
    private enum Vector {
        // <向量>
        static let accessoryEphemeralPublic =
            "07a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c"
        static let controllerLtpk = "2543b92ff1095511476adc8369db6ddc933665a11978dda1404ee1066ca9559d"
        static let m1Body = "0601010320244fe3b963e899dd295baffce248d3530f3a9a7479ba063002680ebfe7adad49"
        static let m3Body =
            "06010305786924c4ad933adce917d8296c7b4c78b27d88e0f50e3970703b06122dfe8d982b09b07d23b8c60e"
            + "c1c87d9aee73a6dd608aca5c3619296ac95ea87b222eefb2b6f9328b2867fdf1154d85bbe26285b594822156"
            + "75ae1258b0c5c541727f995cb0caf46e859a7186df33ec2ea1a7fbb97b036d7d83bb269c24"
        static let m4Body = "060104"
        static let shared = "f14f39609e38389ffdbbd30e7f789ef10ba2d111f891063485de45fcb2700f58"
        static let accessoryWritesWith = "52a9405f40d3624c76e3d65e70e6e6d28a5aa3501c151f204de0406202312d10"
        static let requestFrame0 =
            "1f003351f6959b8e2fee7f7ca3396e1d49d4f86ce48a55d1a2b07bbb9b20516296e5bb3bece181cb6dd4a16c"
            + "a996b55c15"
        static let requestFrame1 =
            "1f0058576dccf3d24c9ead288aec7540e16b7615f4a3fef86630dc79c68927142c36cc16116ba91b0ef238ea"
            + "a6a7e4c962"
        // </向量>
    }

    private func hex(_ text: String) -> Data {
        var out = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            out.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    private func makeReceiver() -> CarPlayReceiverControl {
        let accessoryID = Data("4D0B9C6E-3A7F-4E21-9B5D-6C2A1F0E8D33".utf8)
        let signingKey = Data(UInt8(0x20)..<0x40)
        let known = [Data("9A6F1C0E-7B2D-4F3A-8E15-0D4C6B7A2E91".utf8): hex(Vector.controllerLtpk)]
        let ephemeral = (
            privateKey: Data(UInt8(0x01)..<0x21), publicKey: hex(Vector.accessoryEphemeralPublic)
        )
        let verify = CarPlayVerifyCrypto(
            accessoryID: accessoryID, accessoryLTSK: signingKey, controllerKey: { known[$0] },
            ephemeral: { ephemeral })
        let setup = CarPlaySetupCrypto(
            pin: "3939", accessoryID: accessoryID, accessoryLTSK: signingKey,
            accessoryLTPK: Data(repeating: 0, count: 32))
        return CarPlayReceiverControl(
            pairSetup: PairSetupServer(crypto: setup), pairVerify: PairVerifyServer(crypto: verify),
            verifyCrypto: verify, handlers: CarPlayReceiverControl.Handlers())
    }

    private func verifyRequest(_ body: Data, cseq: Int) -> Data {
        var out = Data("POST /pair-verify RTSP/1.0\r\nCSeq: \(cseq)\r\n".utf8)
        out.append(Data("Content-Type: application/octet-stream\r\n".utf8))
        out.append(Data("Content-Length: \(body.count)\r\n\r\n".utf8))
        out.append(body)
        return out
    }

    /// 拿脚本给的「配件写」密钥解一帧：计数是第几帧，附加数据是开头两个字节的长度。
    private func openReply(_ frame: Data, counter: UInt64) throws -> String {
        let length = Int(frame[frame.startIndex]) | Int(frame[frame.startIndex + 1]) << 8
        XCTAssertEqual(frame.count, 2 + length + 16, "应答应当正好是一帧")
        var nonce = Data(repeating: 0, count: 4)
        for shift in 0..<8 { nonce.append(UInt8((counter >> (8 * UInt64(shift))) & 0xFF)) }
        let plain = try CarPlayCrypto.chachaPolyOpen(
            key: hex(Vector.accessoryWritesWith), nonce: nonce, aad: Data(frame.prefix(2)),
            ciphertext: Data(frame.dropFirst(2).dropLast(16)), tag: Data(frame.suffix(16)))
        return String(decoding: plain, as: UTF8.self)
    }

    func testAnIndependentPhoneGetsThroughVerifyAndTalksOverTheEncryptedChannel() throws {
        let receiver = makeReceiver()

        let second = try receiver.receive(verifyRequest(hex(Vector.m1Body), cseq: 1))
        XCTAssertTrue(String(decoding: second.prefix(15), as: UTF8.self) == "RTSP/1.0 200 OK")
        XCTAssertFalse(receiver.encrypted)

        let fourth = try receiver.receive(verifyRequest(hex(Vector.m3Body), cseq: 2))
        XCTAssertEqual(Data(fourth.suffix(3)), hex(Vector.m4Body), "最后一步的应答是明文回的")
        XCTAssertTrue(receiver.encrypted)
        XCTAssertEqual(receiver.mediaSecret, hex(Vector.shared))

        // 手机加密好的头两条请求（都是 `OPTIONS *`、`CSeq: 7`），一条一条来。
        let firstReply = try openReply(try receiver.receive(hex(Vector.requestFrame0)), counter: 0)
        XCTAssertTrue(firstReply.hasPrefix("RTSP/1.0 200 OK\r\n"), firstReply)
        XCTAssertTrue(firstReply.contains("\r\nCSeq: 7\r\n"), firstReply)
        let secondReply = try openReply(try receiver.receive(hex(Vector.requestFrame1)), counter: 1)
        XCTAssertEqual(secondReply, firstReply)
    }

    /// 手机的第二帧先到（计数对不上）：解不开，这条连接到此为止。
    func testAFrameThatArrivesOutOfTurnIsRefused() throws {
        let receiver = makeReceiver()
        _ = try receiver.receive(verifyRequest(hex(Vector.m1Body), cseq: 1))
        _ = try receiver.receive(verifyRequest(hex(Vector.m3Body), cseq: 2))

        XCTAssertThrowsError(try receiver.receive(hex(Vector.requestFrame1)))
        XCTAssertThrowsError(try receiver.receive(hex(Vector.requestFrame0)))
    }
}
