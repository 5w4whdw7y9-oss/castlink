import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkPresentation

/// 蓝牙广播里的厂商数据进诊断时不写原文，写加了盐的短摘要（`BluetoothMarkDigest`）：摘要是怎么算的、盐是
/// 这台手机上生成一次就不变的一份。取盐、取摘要都在这里真跑；苹果平台上的那几个文件只把数据递进来。
final class BluetoothMarkDigestTests: XCTestCase {
    private let raw = Data([0x4c, 0x00, 0x12, 0x34, 0xab, 0xcd])
    private let long = Data((1...24).map { UInt8($0) })

    /// 「盐接着数据」的 SHA‑256 前 8 位小写十六进制（期望值拿 Python 的 hashlib 另算的）。
    func testTheDigestIsTheStartOfTheHashOfTheSaltFollowedByTheData() {
        XCTAssertEqual(BluetoothMarkDigest.of(raw, salt: "salt-one"), "salted:8ac988a4")
        XCTAssertEqual(BluetoothMarkDigest.of(long, salt: "salt-one"), "salted:a94d5ce4")
        XCTAssertEqual(BluetoothMarkDigest.of(Data(), salt: "salt-one"), "salted:635f6706")
    }

    /// 同一份盐、同一段数据：摘要相同（前后几趟才比得了）。换一份盐、或者数据差一个字节：不同。
    func testTheSameSaltAndDataGiveTheSameDigestAndAnotherSaltOrDataGivesAnother() {
        XCTAssertEqual(
            BluetoothMarkDigest.of(raw, salt: "salt-one"), BluetoothMarkDigest.of(raw, salt: "salt-one"))
        XCTAssertEqual(BluetoothMarkDigest.of(raw, salt: "salt-two"), "salted:958cb5ac")
        XCTAssertNotEqual(
            BluetoothMarkDigest.of(raw, salt: "salt-one"), BluetoothMarkDigest.of(raw, salt: "salt-two"))
        let oneByteOff = Data([0x4c, 0x00, 0x12, 0x34, 0xab, 0xce])
        XCTAssertEqual(BluetoothMarkDigest.of(oneByteOff, salt: "salt-one"), "salted:1fd269b6")
    }

    /// 写出来的是记录那一层认的样子，里面找不到原文的任何一段（原文写成十六进制，连着 2 个字节的每一段都不在
    /// 摘要里）——把原文的头几个字节当摘要写出去的话，样子一样，记录那一层拦不住，要在这里红。
    func testTheDigestLooksLikeOneAndHoldsNoPieceOfTheData() {
        func hex(_ data: Data) -> String {
            data.map { byte in
                let text = String(byte, radix: 16)
                return text.count == 1 ? "0" + text : text
            }.joined()
        }
        func pieces(_ text: String) -> Set<String> {
            let characters = Array(text)
            guard characters.count >= 4 else { return [] }
            return Set((0...(characters.count - 4)).map { String(characters[$0..<($0 + 4)]) })
        }
        for salt in ["salt-one", "salt-two"] {
            for data in [raw, long] {
                let digest = BluetoothMarkDigest.of(data, salt: salt)
                XCTAssertTrue(BluetoothSurveyLog.isSaltedDigest(digest), digest)
                let body = String(digest.dropFirst(BluetoothMarkDigest.marker.count))
                XCTAssertEqual(pieces(body).intersection(pieces(hex(data))), [], "\(salt) \(hex(data))")
            }
        }
    }

    /// 盐：头一次用到时生成一份、存在本机那个键下；之后每次取都是它，不再生成。
    func testTheSaltIsMadeOnceAndIsTheSameEveryTimeAfterThat() {
        let store = InMemoryKeyValueStore()
        var made = 0
        let make = { () -> String in
            made += 1
            return "made-\(made)"
        }
        XCTAssertNil(store.data(forKey: BluetoothMarkDigest.saltKey), "前提：还没有")
        XCTAssertEqual(BluetoothMarkDigest.salt(in: store, make: make), "made-1")
        XCTAssertEqual(store.data(forKey: BluetoothMarkDigest.saltKey), Data("made-1".utf8), "存下来了")
        XCTAssertEqual(BluetoothMarkDigest.salt(in: store, make: make), "made-1")
        XCTAssertEqual(BluetoothMarkDigest.salt(in: store, make: make), "made-1")
        XCTAssertEqual(made, 1, "只生成这一次")
        XCTAssertEqual(BluetoothMarkDigest.saltKey, "castlink.diagnostics.salt")

        // 存着的是空的（写坏了）：当作没有，重新生成一份。
        store.set(Data(), forKey: BluetoothMarkDigest.saltKey)
        XCTAssertEqual(BluetoothMarkDigest.salt(in: store, make: make), "made-2")
    }

    /// 不给 `make` 的时候盐是随机的：两次安装（两个空的存储）各是各的，够长。
    func testTheDefaultSaltIsRandomPerInstall() {
        let (first, second) = (InMemoryKeyValueStore(), InMemoryKeyValueStore())
        let one = BluetoothMarkDigest.salt(in: first)
        let other = BluetoothMarkDigest.salt(in: second)
        XCTAssertNotEqual(one, other, "不是写死的")
        XCTAssertGreaterThanOrEqual(one.count, 32)
        XCTAssertEqual(BluetoothMarkDigest.salt(in: first), one, "同一次安装再取还是它")
    }

    /// 组合根拿到的那一句「数据 → 摘要」：用的是这台手机上存着的那一份盐——再开一次 App（同一个存储另拿一句）
    /// 同一段数据还是同一个摘要；另一次安装的不同。
    func testTheDigesterUsesTheSaltKeptOnThisPhone() {
        let store = InMemoryKeyValueStore()
        let digest = BluetoothMarkDigest.digester(in: store)
        let salt = BluetoothMarkDigest.salt(in: store)
        XCTAssertEqual(digest(raw), BluetoothMarkDigest.of(raw, salt: salt))
        XCTAssertEqual(BluetoothMarkDigest.digester(in: store)(raw), digest(raw), "下一次启动：同一份盐")
        XCTAssertNotEqual(BluetoothMarkDigest.digester(in: InMemoryKeyValueStore())(raw), digest(raw))
        XCTAssertFalse(
            String(data: store.data(forKey: BluetoothMarkDigest.saltKey) ?? Data(), encoding: .utf8)?.isEmpty
                ?? true)
    }
}
