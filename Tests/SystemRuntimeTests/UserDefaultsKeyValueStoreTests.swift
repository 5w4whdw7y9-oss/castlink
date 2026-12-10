import CastLinkPorts
import Foundation
import PortContracts
import SystemRuntime
import XCTest

/// UserDefaults 键值存储对着真的 UserDefaults 过键值存储契约，外加这个适配器自己的行为（套件、键前缀）。
///
/// 每个用例用一个随机名字的套件。套件名给的是临时目录下的绝对路径：这种名字的数据文件落在
/// 「路径.plist」，不进用户的 ~/Library/Preferences（macOS 12 实测）。macOS 会在套件删掉之后
/// 晚几秒再写回一个空文件（实测 1.3–5.7 秒），所以临时目录里可能留下几十字节的空 plist，随系统清理临时目录带走。
final class UserDefaultsKeyValueStoreTests: XCTestCase {
    private var suite = ""

    override func setUp() {
        suite = NSTemporaryDirectory() + "castlink.tests.\(UInt64.random(in: 0...UInt64.max))"
    }

    override func tearDown() {
        Self.remove(suite)
    }

    private static func remove(_ suite: String) {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(atPath: suite + ".plist")
    }

    private func open(prefix: String = "") throws -> UserDefaultsKeyValueStore {
        try XCTUnwrap(UserDefaultsKeyValueStore(suiteName: suite, keyPrefix: prefix), "打不开套件 \(suite)")
    }

    private func setup() throws -> KeyValueStoreContract.Setup {
        _ = try open()
        let suite = self.suite
        return KeyValueStoreContract.Setup {
            guard let store = UserDefaultsKeyValueStore(suiteName: suite) else {
                fatalError("打不开套件 \(suite)")
            }
            return store
        }
    }

    func testUnknownKeyReadsNil() throws { try KeyValueStoreContract.unknownKeyReadsNil(setup()) }
    func testRoundTripsBytesExactly() throws { try KeyValueStoreContract.roundTripsBytesExactly(setup()) }
    func testEmptyDataIsNotAbsence() throws { try KeyValueStoreContract.emptyDataIsNotAbsence(setup()) }
    func testOverwriteReplaces() throws { try KeyValueStoreContract.overwriteReplaces(setup()) }
    func testNilDeletes() throws { try KeyValueStoreContract.nilDeletes(setup()) }
    func testKeysAreIndependent() throws { try KeyValueStoreContract.keysAreIndependent(setup()) }
    func testSurvivesReopening() throws { try KeyValueStoreContract.survivesReopening(setup()) }
    func testToleratesConcurrentUse() throws { try KeyValueStoreContract.toleratesConcurrentUse(setup()) }

    func testContractLeavesTheSuiteEmpty() throws {
        let setup = try setup()
        for clause in KeyValueStoreContract.clauses { try clause.run(setup) }
        let left = UserDefaults().persistentDomain(forName: suite) ?? [:]
        XCTAssertEqual(left.keys.sorted(), [], "契约跑完套件里不应留下键")
    }

    /// 默认不加前缀：上层的键名（`castlink.settings` 这类）原样落进存储。
    func testKeysAreStoredVerbatimByDefault() throws {
        let store = try open()
        store.set(Data([1]), forKey: "castlink.settings")
        let raw = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(raw.data(forKey: "castlink.settings"), Data([1]))
        XCTAssertEqual((raw.persistentDomain(forName: suite) ?? [:]).keys.sorted(), ["castlink.settings"])
    }

    func testKeysAreStoredUnderThePrefix() throws {
        let store = try open(prefix: "mine.")
        store.set(Data([1]), forKey: "settings")
        let raw = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(raw.data(forKey: "mine.settings"), Data([1]))
        XCTAssertNil(raw.data(forKey: "settings"))
    }

    func testDifferentPrefixesDoNotSeeEachOther() throws {
        let one = try open(prefix: "a.")
        let other = try open(prefix: "b.")
        one.set(Data([1]), forKey: "k")
        XCTAssertNil(other.data(forKey: "k"))
        other.set(Data([2]), forKey: "k")
        XCTAssertEqual(one.data(forKey: "k"), Data([1]))
        other.set(nil, forKey: "k")
        XCTAssertEqual(one.data(forKey: "k"), Data([1]), "删掉另一个前缀下的同名键不应连带")
    }

    func testDifferentSuitesDoNotSeeEachOther() throws {
        let other = suite + ".other"
        defer { Self.remove(other) }
        let here = try open()
        let there = try XCTUnwrap(UserDefaultsKeyValueStore(suiteName: other))
        here.set(Data([1]), forKey: "k")
        XCTAssertNil(there.data(forKey: "k"))
    }

    /// 存进去的不是 Data（别的代码往同一个键写了字符串）：读出 nil，不崩。
    func testForeignValueTypeReadsNil() throws {
        let raw = try XCTUnwrap(UserDefaults(suiteName: suite))
        raw.set("不是 Data", forKey: "k")
        XCTAssertNil(try open().data(forKey: "k"))
    }

    /// 不给套件名时用进程自己的标准存储。这里只读不写：往标准存储里写会在开发机的
    /// ~/Library/Preferences 里留下文件；读写的代码与带套件名时是同一段。
    func testStandardStoreOpensWithoutASuite() throws {
        let store = try XCTUnwrap(UserDefaultsKeyValueStore())
        XCTAssertNil(store.data(forKey: "castlink.tests.absent.\(UInt64.random(in: 0...UInt64.max))"))
    }

    /// `removeKeys(withPrefixes:keeping:)` 只清登记前缀下不在白名单里的键，不碰系统替 App 存的键。
    func testRemoveKeysWithPrefixesDeletesOnlyOwnedKeysAndKeepsSystemAndWhitelistKeys() throws {
        let store = try open()
        store.set(Data("keep-me".utf8), forKey: "castlink.install.identifier")
        store.set(Data("sys-lang".utf8), forKey: "AppleLanguages")
        store.set(Data("drop-1".utf8), forKey: "castlink.onboarded")
        store.set(Data("drop-2".utf8), forKey: "easyconn.connectedEndpoints.v1")
        store.set(Data("drop-3".utf8), forKey: "carplay.wifi_ssid_subnets")
        store.set(Data("drop-4".utf8), forKey: "castlink.totally.unknown.key")

        store.removeKeys(
            withPrefixes: ["castlink.", "easyconn.", "carplay."],
            keeping: ["castlink.install.identifier"])
        XCTAssertEqual(store.data(forKey: "castlink.install.identifier"), Data("keep-me".utf8))
        XCTAssertEqual(store.data(forKey: "AppleLanguages"), Data("sys-lang".utf8), "系统键必须保留")
        XCTAssertNil(store.data(forKey: "castlink.onboarded"))
        XCTAssertNil(store.data(forKey: "easyconn.connectedEndpoints.v1"))
        XCTAssertNil(store.data(forKey: "carplay.wifi_ssid_subnets"))
        XCTAssertNil(store.data(forKey: "castlink.totally.unknown.key"))
    }
}
