import BigInteger
import Foundation
import XCTest

@testable import CarPlayCrypto

/// 用 srptools 生成的 SRP-6a 黄金向量验证（3072-bit 群、SHA-512、username="Pair-Setup"）。
final class SRP6aClientTests: XCTestCase {

    private func big(_ hex: String) -> BigUInt { BigUInt(hex: hex)! }
    private func hex(_ s: String) -> Data {
        var d = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    func testKConstant() {
        // k = H(N | PAD(g))，与 srptools 的 _mult 对齐。
        let client = SRP6aClient()
        XCTAssertEqual(
            client.multiplier,
            big(
                "a9c2e2559bf0ebb53f0cbbf62282906bede7f2182f00678211fbd5bde5b285033a49"
                    + "93503b87397f9be5ec02080fedbc0835587ad039060879b8621e8c3659e0"))
    }

    func testSRPGoldenVector() {
        let client = SRP6aClient()
        let salt = hex("beefcafe00112233")
        let clientPriv = big("1122334455667788990011223344556677889900112233445566778899001122")
        let serverPub = big(
            "5198b8e826dc4c39e91ca87bfd416de76e2d0660a4bfe5b4d8c38c8e3a90bd0c5065fd8e019501e692281"
                + "54003a499f1c812ca51bfba14b5540207ef59f0a16b3f1647e9595107bb602f7baae06bb509acd9b7ccce04"
                + "0ff8cd09ad22aea2bff8b2360b9ebd1b0cf3809aefaf134ba5d86ff67de72799751da6a70ea6972678d063"
                + "66cbccff78515312ea20e30eb674f3c78378e4884d7579d4b157e942c5d0a1e9a6d319bfb4a8c3ed95efee6"
                + "21ecd540c16dc081e51174779d2f6fff01fc4a85f910c6b76532009480746b792e74a2d0a7171c4963da528"
                + "a88668029c3f1719fcb21db11862907958ed40b7afdfa23e1bc40b5f79b2f61e22c164058e1418b4f065c9c"
                + "b9e3e32813918167fb71baf9274db7e074c26ad8e94cceda0cf75faaf7c7a25d684daecb72d49037ba2900d"
                + "f849fe898c6c0bec4711d76a88f85542c75ccf87689dc4eda00af97975f6caa423ec050665f16d46a938f3b"
                + "df739daca81011ad90e0c7d4a5aeb766f3f8b8b90bf3512430dfe04b282e948ad7f44cd4698")
        let result = client.compute(
            pin: "1234", salt: salt, serverPublic: serverPub, clientPrivate: clientPriv)

        let expectedA =
            "175d028d67e4f0361d83eb0891e298c4ceebbade70030a0d87523e1e24490f62e40f2a431550dce484759"
            + "c2c5bc1923154de3674f93e7c69c4bebc0b89565fb8d96133bead3a87483602a40235fb9215d865c31a8a9f14"
            + "22ecc1dd57094e7c1e729b8eb5645452549b901f3533f4b9f8637638c3098920c8ca7ebd92dd15f3cd379c832"
            + "468cf95ca4cf20e259c9d83267dd46d6b3ae1fc73dad6a67d49b0169c3f55c44e4a8555486b75ff9db059cdaa"
            + "1cfc49558bdcb6945a69866482f7b4c08f7b55132b0b7100c32d5f7a4a9767ee677a7a7ca1d59e45c921a2cf2"
            + "c40db3acd90132821d338ad1cc6355de1932718f9d533daf164fe4642d19aee3f1f5d0bfed1a6b1b5d8a6d049"
            + "1280cc2fe4d7ac6bc0b22eb21721a0c2c85e6cda20f45637b2d4dd86c5b0a3e2aac35bf5a58ce6a0be86c5180"
            + "d76589462557bd46848cac475e5bd108b3de53149f6ebd490bb72b9adc8b70bae9d7e6213bdd411ff670d2e1c"
            + "58fb9cb78f39f2938d6f138209753665f5ff24c329eb97d20b2b0f19b552"
        XCTAssertEqual(result.clientPublic.map { String(format: "%02x", $0) }.joined(), expectedA)
        XCTAssertEqual(
            result.sessionKey.map { String(format: "%02x", $0) }.joined(),
            "1e7ab0e825bdad30aecdc47510d74a76f9512a24a677d558c1bd7afbc1b620032b43fb07bc9c02ef6870d9"
                + "2a79706b7807fee6f8981a5df890756cb4b37ed446")
        XCTAssertEqual(
            result.clientProof.map { String(format: "%02x", $0) }.joined(),
            "9d9589a754a2c73d5cfc32763f57e10905a831928223d00d478ef69434dd144730bc8685572ee46a5f0fcb"
                + "8d94d66b8c37c5a49177338094eb0164fdc74dcb8c")
    }

    func testSRPServerGoldenVector() {
        let server = SRP6aServer()
        let salt = hex("beefcafe00112233")
        let b = big("99887766554433221100aabbccddeeff00112233445566778899aabbccddeeff")
        let clientPub = big(
            "175d028d67e4f0361d83eb0891e298c4ceebbade70030a0d87523e1e24490f62e40f2a431550dce484759"
                + "c2c5bc1923154de3674f93e7c69c4bebc0b89565fb8d96133bead3a87483602a40235fb9215d865c31a8a9f14"
                + "22ecc1dd57094e7c1e729b8eb5645452549b901f3533f4b9f8637638c3098920c8ca7ebd92dd15f3cd379c832"
                + "468cf95ca4cf20e259c9d83267dd46d6b3ae1fc73dad6a67d49b0169c3f55c44e4a8555486b75ff9db059cdaa"
                + "1cfc49558bdcb6945a69866482f7b4c08f7b55132b0b7100c32d5f7a4a9767ee677a7a7ca1d59e45c921a2cf2"
                + "c40db3acd90132821d338ad1cc6355de1932718f9d533daf164fe4642d19aee3f1f5d0bfed1a6b1b5d8a6d049"
                + "1280cc2fe4d7ac6bc0b22eb21721a0c2c85e6cda20f45637b2d4dd86c5b0a3e2aac35bf5a58ce6a0be86c5180"
                + "d76589462557bd46848cac475e5bd108b3de53149f6ebd490bb72b9adc8b70bae9d7e6213bdd411ff670d2e1c"
                + "58fb9cb78f39f2938d6f138209753665f5ff24c329eb97d20b2b0f19b552")
        let v = server.verifier(pin: "1234", salt: salt)
        XCTAssertEqual(
            v.hexString,
            "5c50cd44a17ce09ae5c8d1e83b2f12553c39f45a864af2543dda8582f78476cdb03c1fb35aa701b206a2da"
                + "d031c703e26ed2481506e657e44a72a3352be72dd1084fc0bcd0d755fa0f25fe6c029a06bc4d644a5493c4046"
                + "bd54a895f270ec874cc54128e625c429a96a3919aa98418b7f5990578bde03670d4a26d24d7b7d621ebd8457a"
                + "7be842c179884c901c1ae24b1acf4ba4099e85641ebb509088597820bf13393eb7da96b1f846ec8fea3227bf2"
                + "9863c3d9512f6499c9a3721de1b991d8661849a961387a75490b38231b16df281b3eb19f8912c4a6f7f800fbb"
                + "2048bd53c45536dc2a0cc70d1a87560dbb2bd6cd99474204069f862037d757f8b41b72fe203a06879a6947588"
                + "160efc9eaff98b132ab7bb929497803bc88a31fd8db3e9c4e679342568b5401d8fa669f21097240194939cf45"
                + "6ad709af17d29b158e3dcf283d82565e43c0f9ecd59b12d08c8227dad9b1ce3d0737d62a0cec34c22c9b96892"
                + "69c54e5558816fc0489aa2411196b539fbdcefe183dc63834421fff7479")
        let serverPub = server.serverPublic(verifier: v, serverPrivate: b)
        let s = server.session(
            clientPublic: clientPub, serverPrivate: b, verifier: v, salt: salt, serverPublic: serverPub)
        XCTAssertEqual(
            s.sessionKey.map { String(format: "%02x", $0) }.joined(),
            "1e7ab0e825bdad30aecdc47510d74a76f9512a24a677d558c1bd7afbc1b620032b43fb07bc9c02ef6870d9"
                + "2a79706b7807fee6f8981a5df890756cb4b37ed446")
        XCTAssertEqual(
            s.expectedClientProof.map { String(format: "%02x", $0) }.joined(),
            "9d9589a754a2c73d5cfc32763f57e10905a831928223d00d478ef69434dd144730bc8685572ee46a5f0fcb"
                + "8d94d66b8c37c5a49177338094eb0164fdc74dcb8c")
        XCTAssertEqual(
            s.serverProof.map { String(format: "%02x", $0) }.joined(),
            "1ed41154cad090fc4983b1772f163abccb7ee404bedf66227e2ce47bce36aa0d22ad021b957af495707a63"
                + "92947145d0f01ef77070b2c82313681865c17f33c3")
    }
}
