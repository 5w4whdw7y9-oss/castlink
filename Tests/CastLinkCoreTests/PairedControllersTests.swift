import Foundation
import XCTest

@testable import CarPlayLoopback

/// `PairedControllers`：配过对的手机（ID → 长期公钥），整个接收端共用、运行中会添。
final class PairedControllersTests: XCTestCase {
    private let phone = Data("phone".utf8)
    private let other = Data("other".utf8)
    private let key = Data(repeating: 1, count: 32)
    private let newKey = Data(repeating: 2, count: 32)

    func testStartsWithWhatItWasGiven() {
        let paired = PairedControllers([phone: key])
        XCTAssertEqual(paired.key(for: phone), key)
        XCTAssertNil(paired.key(for: other), "没配过的查不到")
        XCTAssertEqual(paired.all, [phone: key])
    }

    /// 新配上的记下来并报「新的」；同一部手机同一把公钥再来一次不算新的（上层不用再存一遍）。
    func testAddingReportsOnlyWhatIsNew() {
        let paired = PairedControllers([:])
        XCTAssertTrue(paired.add(phone, key: key), "头一次配上是新的")
        XCTAssertFalse(paired.add(phone, key: key), "同一把公钥再配一次不是新的")
        XCTAssertTrue(paired.add(other, key: key), "另一部手机是新的，哪怕公钥碰巧一样")
        XCTAssertEqual(paired.all, [phone: key, other: key])
    }

    /// 手机换了公钥（抹掉重来）重新配对：认新的那把，并报「新的」好让上层更新存的那份。
    func testAChangedKeyReplacesTheOldOne() {
        let paired = PairedControllers([phone: key])
        XCTAssertTrue(paired.add(phone, key: newKey))
        XCTAssertEqual(paired.key(for: phone), newKey)
        XCTAssertEqual(paired.all, [phone: newKey])
    }

    /// 构造时就认得的手机再配一次（它那头忘了重配）：同一把公钥，不算新的。
    func testPairingAgainWithAKnownKeyIsNotNew() {
        let paired = PairedControllers([phone: key])
        XCTAssertFalse(paired.add(phone, key: key))
    }

    /// 多条连接同时查、同时添：不丢、不崩。
    func testConcurrentUse() async {
        let paired = PairedControllers([:])
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask {
                    let id = Data("phone-\(index)".utf8)
                    _ = paired.add(id, key: Data(repeating: UInt8(index % 251), count: 32))
                    _ = paired.key(for: id)
                    _ = paired.all
                }
            }
        }
        XCTAssertEqual(paired.all.count, 200)
    }
}
