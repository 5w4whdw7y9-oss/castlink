import CarPlaySameDevice
import Foundation
import XCTest

/// `POST /auth-setup` 的应答，和照参考实现的写法独立算出来的字节逐个比。
///
/// 期望值不是用我们的代码生成的（`Tools/reference-vectors/auth_setup_bytes.py`）。签名本身由系统接口生成、每次不一样，不在这里核：这里给一个
/// 固定的假签名，核的是交给签名器的摘要，和应答里签名之外的每一个字节——临时公钥、两个长度、证书链、
/// 密文（共享值、两个派生串、计数块的递增方式有一样不对，密文就对不上）。密钥和证书链都是编的假值。
final class AuthSetupReferenceBytesTests: XCTestCase {
    private let accessoryPrivate = Data((0x40..<0x60).map { UInt8($0) })
    private let accessoryPublic = Data(
        hex: "79a631eede1bf9c98f12032cdeadd0e7a079398fc786b88cc846ec89af85a51a")
    private let request = Data(hex: "01605a725d2a4adfeeb1a29e17edd621c1b7593ee8cdbc44ac6c4ab6e2f805d23c")
    private let chain = Data(hex: "308201020366616b652d636861696e")

    func testTheResponseIsTheReferenceBytes() throws {
        let signer = RecordingSigner(chain: chain, signature: Data((0..<64).map { UInt8($0) }))
        let keys = (privateKey: accessoryPrivate, publicKey: accessoryPublic)
        let responder = CarPlayAuthSetupResponder(signer: signer, generateEphemeral: { keys })

        let response = try responder.respond(to: request)

        XCTAssertEqual(
            signer.challenges,
            [Data(hex: "6e2b03eda4695650cc08a77c7f1b31a0220b1459f6372dcaef1dc6ddac206ad6")],
            "交给签名器的是 SHA-256(我们的临时公钥 + 手机的临时公钥)，只签一次")
        XCTAssertEqual(
            response,
            Data(
                hex:
                    "79a631eede1bf9c98f12032cdeadd0e7a079398fc786b88cc846ec89af85a51a0000000f308201020366616b652d6368"
                    + "61696e00000040b503e0ab6f37f5f88cdc063c3a78fbcaf80fc3d6e17617a6a52cd05c7ae958aa2cab93e210bf6b24f9"
                    + "396d2d88d071d63394b4b642c13c373d6b8f9c82c6a2f5"))
    }
}

private final class RecordingSigner: CarPlayAuthSigner, @unchecked Sendable {
    private let chain: Data
    private let signature: Data
    private let lock = NSLock()
    private var seen: [Data] = []

    init(chain: Data, signature: Data) {
        self.chain = chain
        self.signature = signature
    }

    var challenges: [Data] { lock.withLock { seen } }

    func certificateChain() throws -> Data { chain }

    func sign(challenge: Data) throws -> Data {
        lock.withLock { seen.append(challenge) }
        return signature
    }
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
