import CarPlayPairing
import CastLinkCore
import Foundation
import TLV8
import XCTest

@testable import CarPlayCrypto

/// 配对第 5 / 6 步、验证四步、验证之后控制通道的加密，对到字节。
///
/// 期望值由 `Tools/reference-vectors/pairing_bytes.py` 站在手机一侧按配件侧协议布局独立算出，
/// 那份脚本不调用我们的代码，其中所有密钥与配对标识（含下方两个 UUID）均为编造的测试占位值。
/// 本包里原有的握手用例是我们的两头互相对，两头错成一样时看不出来；这一组的另一头不是我们写的。
///
/// 配件的签名不比字节（系统的签名接口每次给的不一样）：解开密文，核签名之前的每个字节，再拿脚本给的
/// 「签的是哪一段」去验签名。
final class PairingReferenceBytesTests: XCTestCase {
    private enum Vector {
        // <向量>
        static let accessoryLtpk = "29acbae141bccaf0b22e1a94d34d0bc7361e526d0bfe12c89794bc9322966dd7"
        static let controllerLtpk = "2543b92ff1095511476adc8369db6ddc933665a11978dda1404ee1066ca9559d"
        static let setupKey = "666aa04f63605ff97c1bb8dd00b03fdfb123a1fa614dfddffebd9fb348f572e1"
        static let accessorySignedMaterial =
            "6004b1fae15e67baee3aac0b3f9cab900385ac260c18e21bf82be8871f459d4d34443042394336452d334137"
            + "462d344532312d394235442d36433241314630453844333329acbae141bccaf0b22e1a94d34d0bc7361e526d"
            + "0bfe12c89794bc9322966dd7"
        static let m6PlainBeforeSignature =
            "012434443042394336452d334137462d344532312d394235442d364332413146304538443333032029acbae1"
            + "41bccaf0b22e1a94d34d0bc7361e526d0bfe12c89794bc9322966dd70a40"
        static let m5Encrypted =
            "09fe55949936550e8c28391c5308ecebbeec797e4b9f695ced50c51c88a348e03a925236beb084570e2d440f"
            + "8341f009df137001df10c9701656565a246850bf108c22107164d32df8376ea16b2b11a049f855c4edfb6ae9"
            + "403bb651e6e9c8103acccbbcafe6faf0cd165e054d7fd8bcce498e5cb2da2cdd7c81183b538cfddb6bf1bd7b"
            + "62a9c260ae4d643ef2ec168d59d4d0bb6e46ebbf7009"
        static let m5BadSignature =
            "09fe55949936550e8c28391c5308ecebbeec797e4b9f695ced50c51c88a348e03a925236beb084570e2d440f"
            + "8341f009df137001df10c9701656565a246850bf108c22107164d32df8376ea16b2b11a049f855c4edfb6ae9"
            + "403bb651e6e9c8103acccbbcafe6faf0cd165e054d7fd8bcce498e5cb2da2cdd7c81183b538cfddb6bf1bd7b"
            + "62a9c260ae4cfa4bba873c93d5c28ea1a4b0d7988571"
        static let accessoryEphemeralPublic =
            "07a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c"
        static let shared = "f14f39609e38389ffdbbd30e7f789ef10ba2d111f891063485de45fcb2700f58"
        static let verifyKey = "61c20cb58f65758656b31671f340c10cb2d53b83d2f3c2df814fe178080b9ca3"
        static let m1Body = "0601010320244fe3b963e899dd295baffce248d3530f3a9a7479ba063002680ebfe7adad49"
        static let m2BodyBeforeCiphertext =
            "060102032007a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c0578"
        static let m2PlainBeforeSignature =
            "012434443042394336452d334137462d344532312d394235442d3643324131463045384433330a40"
        static let m2SignedMaterial =
            "07a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c34443042394336452d334137"
            + "462d344532312d394235442d364332413146304538443333244fe3b963e899dd295baffce248d3530f3a9a74"
            + "79ba063002680ebfe7adad49"
        static let m3Body =
            "06010305786924c4ad933adce917d8296c7b4c78b27d88e0f50e3970703b06122dfe8d982b09b07d23b8c60e"
            + "c1c87d9aee73a6dd608aca5c3619296ac95ea87b222eefb2b6f9328b2867fdf1154d85bbe26285b594822156"
            + "75ae1258b0c5c541727f995cb0caf46e859a7186df33ec2ea1a7fbb97b036d7d83bb269c24"
        static let m4Body = "060104"
        static let m3SwappedBody =
            "06010305786924c4ad933adce917d8296c7b4c78b27d88e0f50e3970703b06122dfe8d982b09b07d23b8c60e"
            + "c1b575fe6d1287e5e58ae5a2b1563451252788adde6eaf96539f71e54f0b50e704f5aa3e9341891f8e30c099"
            + "204fce9d045b369387e5fc004d17b28c4cf85ad7dede322d14b97815ffeb5afcf206fda43a"
        static let accessoryReadsWith = "db817a61582da00ebbf151991bb3a4c87504afc9026ebaf677a076b38047bcf8"
        static let accessoryWritesWith = "52a9405f40d3624c76e3d65e70e6e6d28a5aa3501c151f204de0406202312d10"
        static let requestPlain = "4f5054494f4e53202a20525453502f312e300d0a435365713a20370d0a0d0a"
        static let requestFrame0 =
            "1f003351f6959b8e2fee7f7ca3396e1d49d4f86ce48a55d1a2b07bbb9b20516296e5bb3bece181cb6dd4a16c"
            + "a996b55c15"
        static let requestFrame1 =
            "1f0058576dccf3d24c9ead288aec7540e16b7615f4a3fef86630dc79c68927142c36cc16116ba91b0ef238ea"
            + "a6a7e4c962"
        static let replyPlain = "525453502f312e3020323030204f4b0d0a435365713a20370d0a0d0a"
        static let replyFrame0 =
            "1c002b01e7c76f2e4b77068d7b13e8867458196b233a9dc432296413495a7112a216e0bcce949c3b147410b2"
            + "1111"
        static let replyFrame1 =
            "1c00888a8556ea6867ac630b82d97f0793d761177404ce9a3ad56fe15d5c6be9c5834ecd7de9360c32c42649"
            + "30a2"
        static let fullRequestHead = "0040fe29c2a33826aa22bd46adaa703e5d4c"
        static let fullRequestTail = "4be93263a100f0c47806f6ffc397e1e65c30383b2553247505b8596c8a758d9b"
        static let fullReplyHead = "0040bb28f277ca8c9009396686d1ae5ad412"
        static let fullReplyTail = "a02f986f1f38167b2050e269be91018e49c4d1aadd90397c6b6509817823b290"
        static let setupM1Body = "060101000100"
        static let setupM2Body =
            "06010203ff030a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3eaf1f8ff060d"
            + "141b222930373e454c535a61686f767d848b9299a0a7aeb5bcc3cad1d8dfe6edf4fb020910171e252c333a41"
            + "484f565d646b727980878e959ca3aab1b8bfc6cdd4dbe2e9f0f7fe050c131a21282f363d444b525960676e75"
            + "7c838a91989fa6adb4bbc2c9d0d7dee5ecf3fa01080f161d242b323940474e555c636a71787f868d949ba2a9"
            + "b0b7bec5ccd3dae1e8eff6fd040b121920272e353c434a51585f666d747b828990979ea5acb3bac1c8cfd6dd"
            + "e4ebf2f900070e151c232a31383f464d545b626970777e858c939aa1a8afb6bdc4cbd2d9e0e7eef50381fc03"
            + "0a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3eaf1f8ff060d141b22293037"
            + "3e454c535a61686f767d848b9299a0a7aeb5bcc3cad1d8dfe6edf4fb020910171e252c333a41484f565d646b"
            + "727980878e959ca3aab1b8bfc6cdd4dbe2e9f0f7fe050c131a21282f363d444b525960676e757c0210d0d1d2"
            + "d3d4d5d6d7d8d9dadbdcdddedf"
        static let setupM3Body =
            "06010303ff01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babf"
            + "c4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41464b50555a5f64696e73787d82878c91969b"
            + "a0a5aaafb4b9bec3c8cdd2d7dce1e6ebf0f5faff04090e13181d22272c31363b40454a4f54595e63686d7277"
            + "7c81868b90959a9fa4a9aeb3b8bdc2c7ccd1d6dbe0e5eaeff4f9fe03080d12171c21262b30353a3f44494e53"
            + "585d62676c71767b80858a8f94999ea3a8adb2b7bcc1c6cbd0d5dadfe4e9eef3f8fd02070c11161b20252a2f"
            + "34393e43484d52575c61666b70757a7f84898e93989da2a7acb1b6bbc0c5cacfd4d9dee3e8edf2f70381fc01"
            + "060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dd"
            + "e2e7ecf1f6fb00050a0f14191e23282d32373c41464b50555a5f64696e73787d82878c91969ba0a5aaafb4b9"
            + "bec3c8cdd2d7dce1e6ebf0f5faff04090e13181d22272c31363b40454a4f54595e63686d72777c0440101112"
            + "131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e"
            + "3f404142434445464748494a4b4c4d4e4f"
        static let setupM4Body =
            "0601040440505152535455565758595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f70717273747576"
            + "7778797a7b7c7d7e7f808182838485868788898a8b8c8d8e8f"
        static let setupM5Body =
            "060105059a09fe55949936550e8c28391c5308ecebbeec797e4b9f695ced50c51c88a348e03a925236beb084"
            + "570e2d440f8341f009df137001df10c9701656565a246850bf108c22107164d32df8376ea16b2b11a049f855"
            + "c4edfb6ae9403bb651e6e9c8103acccbbcafe6faf0cd165e054d7fd8bcce498e5cb2da2cdd7c81183b538cfd"
            + "db6bf1bd7b62a9c260ae4d643ef2ec168d59d4d0bb6e46ebbf7009"
        static let setupM6BodyBeforeCiphertext = "060106059a"
        // </向量>
    }

    private let accessoryID = Data("4D0B9C6E-3A7F-4E21-9B5D-6C2A1F0E8D33".utf8)
    private let controllerID = Data("9A6F1C0E-7B2D-4F3A-8E15-0D4C6B7A2E91".utf8)
    private let accessorySigningKey = Data(UInt8(0x20)..<0x40)
    private let accessoryEphemeralKey = Data(UInt8(0x01)..<0x21)
    private let setupSessionKey = Data(UInt8(0x80)..<0xC0)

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

    private func labelled(_ label: String) -> Data {
        Data(repeating: 0, count: 4) + Data(label.utf8)
    }

    /// 把「密文 + 16 字节校验」解开。
    private func open(_ sealed: Data, key: String, label: String) throws -> Data {
        try CarPlayCrypto.chachaPolyOpen(
            key: hex(key), nonce: labelled(label), aad: Data(), ciphertext: Data(sealed.dropLast(16)),
            tag: Data(sealed.suffix(16)))
    }

    private func makeSetup() -> CarPlaySetupCrypto {
        CarPlaySetupCrypto(
            pin: "3939", accessoryID: accessoryID, accessoryLTSK: accessorySigningKey,
            accessoryLTPK: hex(Vector.accessoryLtpk))
    }

    private func makeVerify() -> CarPlayVerifyCrypto {
        let known = [controllerID: hex(Vector.controllerLtpk)]
        let ephemeral = (privateKey: accessoryEphemeralKey, publicKey: hex(Vector.accessoryEphemeralPublic))
        return CarPlayVerifyCrypto(
            accessoryID: accessoryID, accessoryLTSK: accessorySigningKey, controllerKey: { known[$0] },
            ephemeral: { ephemeral })
    }

    // MARK: - 配对第 5 / 6 步

    func testTheSixthSetupStepIsLaidOutTheWayAnIndependentPhoneExpects() throws {
        let setup = makeSetup()

        let sixth = try setup.exchange(encrypted: hex(Vector.m5Encrypted), sessionKey: setupSessionKey)

        let plain = try open(sixth, key: Vector.setupKey, label: "PS-Msg06")
        let beforeSignature = hex(Vector.m6PlainBeforeSignature)
        XCTAssertEqual(plain.count, beforeSignature.count + 64)
        XCTAssertEqual(Data(plain.prefix(beforeSignature.count)), beforeSignature)
        XCTAssertTrue(
            CarPlayCrypto.ed25519Verify(
                publicKey: hex(Vector.accessoryLtpk), message: hex(Vector.accessorySignedMaterial),
                signature: Data(plain.suffix(64))),
            "第 6 步的签名签的不是「派生值 + 配件标识 + 配件长期公钥」")
        XCTAssertEqual(setup.pairedControllers, [controllerID: hex(Vector.controllerLtpk)])
    }

    func testAFifthSetupStepWithABrokenSignatureIsRefusedAndNothingIsRemembered() {
        let setup = makeSetup()

        XCTAssertThrowsError(
            try setup.exchange(encrypted: hex(Vector.m5BadSignature), sessionKey: setupSessionKey))
        XCTAssertTrue(setup.pairedControllers.isEmpty)
    }

    /// 同一段密文换一把会话密钥就解不开：第 5 步的密钥确实是从会话密钥派生的，不是定值。
    func testTheFifthSetupStepOnlyOpensWithTheSessionKeyItWasBuiltFor() {
        var other = setupSessionKey
        other[0] ^= 0x01

        XCTAssertThrowsError(try makeSetup().exchange(encrypted: hex(Vector.m5Encrypted), sessionKey: other))
    }

    // MARK: - 配对六步的外层

    /// 口令证明那四步的数值另有用例对到了字节（`SRPReferenceVectorTests`）；这里要核的是每条正文的外层——
    /// 各项的编号、次序、384 字节的公钥拆成 255 + 129 两段——所以公钥、盐、证明都用编的定值。
    /// 第 5 步交给真的实现，会话密钥用给定的那一把。
    private final class FixedSetup: PairSetupCrypto, @unchecked Sendable {
        static let serverPublic = Data((0..<384).map { UInt8(($0 * 7 + 3) & 0xFF) })
        static let clientPublic = Data((0..<384).map { UInt8(($0 * 5 + 1) & 0xFF) })
        static let salt = Data(UInt8(0xD0)..<0xE0)
        static let clientProof = Data(UInt8(0x10)..<0x50)
        static let serverProof = Data(UInt8(0x50)..<0x90)

        private let real: CarPlaySetupCrypto
        private let sessionKey: Data
        private(set) var seenPublicKey: Data?
        private(set) var seenProof: Data?

        init(real: CarPlaySetupCrypto, sessionKey: Data) {
            self.real = real
            self.sessionKey = sessionKey
        }

        func begin() throws -> (salt: Data, serverPublicKey: Data) { (Self.salt, Self.serverPublic) }

        func verifyClient(publicKey: Data, proof: Data) throws -> Data {
            seenPublicKey = publicKey
            seenProof = proof
            return Self.serverProof
        }

        func exchange(encrypted: Data) throws -> Data {
            try real.exchange(encrypted: encrypted, sessionKey: sessionKey)
        }
    }

    func testTheSixSetupStepsAreFramedTheWayAnIndependentPhoneExpects() throws {
        let crypto = FixedSetup(real: makeSetup(), sessionKey: setupSessionKey)
        var server = PairSetupServer(crypto: crypto)

        XCTAssertEqual(server.step(hex(Vector.setupM1Body)), hex(Vector.setupM2Body))

        XCTAssertEqual(server.step(hex(Vector.setupM3Body)), hex(Vector.setupM4Body))
        XCTAssertEqual(crypto.seenPublicKey, FixedSetup.clientPublic, "拆成两段来的公钥要接回 384 字节")
        XCTAssertEqual(crypto.seenProof, FixedSetup.clientProof)

        let sixth = server.step(hex(Vector.setupM5Body))
        let beforeCiphertext = hex(Vector.setupM6BodyBeforeCiphertext)
        XCTAssertEqual(Data(sixth.prefix(beforeCiphertext.count)), beforeCiphertext)
        XCTAssertEqual(server.stage, .completed)
        let plain = try open(
            Data(sixth.dropFirst(beforeCiphertext.count)), key: Vector.setupKey, label: "PS-Msg06")
        XCTAssertEqual(
            Data(plain.prefix(hex(Vector.m6PlainBeforeSignature).count)), hex(Vector.m6PlainBeforeSignature))
    }

    // MARK: - 验证四步

    func testTheSecondVerifyStepIsLaidOutTheWayAnIndependentPhoneExpects() throws {
        var server = PairVerifyServer(crypto: makeVerify())

        let second = server.step(hex(Vector.m1Body))

        let beforeCiphertext = hex(Vector.m2BodyBeforeCiphertext)
        XCTAssertEqual(Data(second.prefix(beforeCiphertext.count)), beforeCiphertext)
        let plain = try open(
            Data(second.dropFirst(beforeCiphertext.count)), key: Vector.verifyKey, label: "PV-Msg02")
        let beforeSignature = hex(Vector.m2PlainBeforeSignature)
        XCTAssertEqual(plain.count, beforeSignature.count + 64)
        XCTAssertEqual(Data(plain.prefix(beforeSignature.count)), beforeSignature)
        XCTAssertTrue(
            CarPlayCrypto.ed25519Verify(
                publicKey: hex(Vector.accessoryLtpk), message: hex(Vector.m2SignedMaterial),
                signature: Data(plain.suffix(64))),
            "第 2 步的签名签的不是「配件临时公钥 + 配件标识 + 手机临时公钥」")
    }

    func testAThirdVerifyStepBuiltByAnIndependentPhoneIsAccepted() {
        let crypto = makeVerify()
        var server = PairVerifyServer(crypto: crypto)
        _ = server.step(hex(Vector.m1Body))

        let fourth = server.step(hex(Vector.m3Body))

        XCTAssertEqual(fourth, hex(Vector.m4Body))
        XCTAssertEqual(server.stage, .completed)
        XCTAssertEqual(crypto.sharedSecret, hex(Vector.shared))
        XCTAssertEqual(crypto.verifiedControllerID, controllerID)
    }

    /// 手机签名时把两把临时公钥放反了（配件的在前）：别的都对，也不能收。
    func testAThirdVerifyStepSignedOverTheTwoKeysInTheWrongOrderIsRefused() {
        let crypto = makeVerify()
        var server = PairVerifyServer(crypto: crypto)
        _ = server.step(hex(Vector.m1Body))

        let fourth = server.step(hex(Vector.m3SwappedBody))

        XCTAssertNotEqual(fourth, hex(Vector.m4Body))
        XCTAssertEqual(server.stage, .failed)
        XCTAssertNil(crypto.sharedSecret)
        XCTAssertNil(crypto.verifiedControllerID)
    }

    // MARK: - 控制通道

    func testControlFramesMatchAnIndependentPhoneByteForByteInBothDirections() throws {
        let accessory = HAPSecureSession(
            sendKey: hex(Vector.accessoryWritesWith), recvKey: hex(Vector.accessoryReadsWith))
        let request = hex(Vector.requestPlain)
        let reply = hex(Vector.replyPlain)

        // 发：计数从 0 起，每帧加一——同一段明文的头两帧各不相同。
        XCTAssertEqual(try accessory.encrypt(reply), hex(Vector.replyFrame0))
        XCTAssertEqual(try accessory.encrypt(reply), hex(Vector.replyFrame1))
        // 收：手机的头两帧粘在一起来。
        XCTAssertEqual(
            try accessory.pushInbound(hex(Vector.requestFrame0) + hex(Vector.requestFrame1)),
            [request, request])
    }

    /// 一帧装满 16384 字节（参考实现一帧最多这么多）：长度的两个字节是 `00 40`，低位在前。
    func testAFullControlFrameMatchesAnIndependentPhoneInBothDirections() throws {
        let accessory = HAPSecureSession(
            sendKey: hex(Vector.accessoryWritesWith), recvKey: hex(Vector.accessoryReadsWith))
        let phone = HAPSecureSession(
            sendKey: hex(Vector.accessoryReadsWith), recvKey: hex(Vector.accessoryWritesWith))
        let full = Data((0..<16384).map { UInt8($0 & 0xFF) })
        // 两头各先发两帧，把计数走到 2（脚本里满帧用的就是 2）。
        for _ in 0..<2 {
            _ = try accessory.encrypt(Data())
            XCTAssertEqual(try accessory.pushInbound(try phone.encrypt(Data())), [Data()])
        }

        let fullReply = try accessory.encrypt(full)
        XCTAssertEqual(fullReply.count, 2 + 16384 + 16)
        XCTAssertEqual(Data(fullReply.prefix(18)), hex(Vector.fullReplyHead))
        XCTAssertEqual(Data(fullReply.suffix(32)), hex(Vector.fullReplyTail))

        // 手机一侧的满帧：先核它和脚本算的是同一帧（尾上的校验值盖着整条密文），再交给配件解。
        let fullRequest = try phone.encrypt(full)
        XCTAssertEqual(Data(fullRequest.prefix(18)), hex(Vector.fullRequestHead))
        XCTAssertEqual(Data(fullRequest.suffix(32)), hex(Vector.fullRequestTail))
        XCTAssertEqual(try accessory.pushInbound(fullRequest), [full])
    }
}
