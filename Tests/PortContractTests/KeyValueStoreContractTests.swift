import CastLinkPorts
import Foundation
import PortContracts
import Simulation
import XCTest

/// 内存键值存储过键值存储契约。
final class InMemoryKeyValueStoreContractTests: XCTestCase {
    private func setup() -> KeyValueStoreContract.Setup {
        let store = InMemoryKeyValueStore()
        return KeyValueStoreContract.Setup { store }
    }

    func testUnknownKeyReadsNil() throws { try KeyValueStoreContract.unknownKeyReadsNil(setup()) }
    func testRoundTripsBytesExactly() throws { try KeyValueStoreContract.roundTripsBytesExactly(setup()) }
    func testEmptyDataIsNotAbsence() throws { try KeyValueStoreContract.emptyDataIsNotAbsence(setup()) }
    func testOverwriteReplaces() throws { try KeyValueStoreContract.overwriteReplaces(setup()) }
    func testNilDeletes() throws { try KeyValueStoreContract.nilDeletes(setup()) }
    func testKeysAreIndependent() throws { try KeyValueStoreContract.keysAreIndependent(setup()) }
    func testSurvivesReopening() throws { try KeyValueStoreContract.survivesReopening(setup()) }
    func testToleratesConcurrentUse() throws { try KeyValueStoreContract.toleratesConcurrentUse(setup()) }

    func testClauseListCoversEveryClause() {
        XCTAssertEqual(KeyValueStoreContract.clauses.count, 8)
    }

    func testContractLeavesNothingBehind() throws {
        let store = InMemoryKeyValueStore()
        for clause in KeyValueStoreContract.clauses {
            try clause.run(KeyValueStoreContract.Setup { store })
        }
        XCTAssertEqual(store.keys, [], "契约跑完应当把自己写的键删干净")
    }
}

/// 契约得抓得住错：把内存存储包一层、逐个犯真实存储会犯的错，对应条款必须判违约。
final class KeyValueStoreContractTeethTests: XCTestCase {
    private enum Defect: Sendable {
        /// 没有的键读出空数据。
        case absentReadsEmpty
        /// 把数据当字符串存（不是合法 UTF-8 的字节会坏）。
        case storesAsString
        /// 把空数据当成删除。
        case emptyMeansDelete
        /// 覆盖时只盖住开头，旧值更长的部分留着。
        case overwriteKeepsTail
        /// 删除不生效。
        case ignoresDelete
        /// 键不分大小写。
        case caseInsensitiveKeys
        /// 写入是「整份读出、改、整份写回」，中间不加锁：并发时互相覆盖。
        case lostUpdates
    }

    private final class DefectiveStore: KeyValueStore, @unchecked Sendable {
        private let inner = InMemoryKeyValueStore()
        private let defect: Defect
        private let lock = NSLock()
        private var snapshot: [String: Data] = [:]

        init(_ defect: Defect) { self.defect = defect }

        private func name(_ key: String) -> String {
            if case .caseInsensitiveKeys = defect { return key.lowercased() }
            return key
        }

        func data(forKey key: String) -> Data? {
            if case .lostUpdates = defect { return lock.withLock { snapshot[key] } }
            let stored = inner.data(forKey: name(key))
            if case .absentReadsEmpty = defect { return stored ?? Data() }
            return stored
        }

        func set(_ data: Data?, forKey key: String) {
            switch defect {
            case .lostUpdates:
                var copy = lock.withLock { snapshot }
                copy[key] = data
                usleep(20)
                lock.withLock { snapshot = copy }
            case .storesAsString:
                inner.set(data.map { Data(String(decoding: $0, as: UTF8.self).utf8) }, forKey: key)
            case .emptyMeansDelete:
                inner.set(data?.isEmpty == true ? nil : data, forKey: key)
            case .overwriteKeepsTail:
                guard let data, let old = inner.data(forKey: key), old.count > data.count else {
                    inner.set(data, forKey: key)
                    return
                }
                inner.set(data + old.dropFirst(data.count), forKey: key)
            case .ignoresDelete:
                if let data { inner.set(data, forKey: key) }
            case .absentReadsEmpty, .caseInsensitiveKeys:
                inner.set(data, forKey: name(key))
            }
        }

        func removeKeys(withPrefix prefix: String) { inner.removeKeys(withPrefix: prefix) }

        func removeKeys(withPrefixes prefixes: [String], keeping keptKeys: Set<String>) {
            inner.removeKeys(withPrefixes: prefixes, keeping: keptKeys)
        }

        func removeAll(keeping keptKeys: Set<String>) { inner.removeAll(keeping: keptKeys) }
    }

    private func assertViolates(
        _ defect: Defect, _ clause: (KeyValueStoreContract.Setup) throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let store = DefectiveStore(defect)
        XCTAssertThrowsError(try clause(KeyValueStoreContract.Setup { store }), file: file, line: line) {
            error in
            XCTAssertTrue(error is ContractViolation, "应判违约，实际抛出 \(error)", file: file, line: line)
        }
    }

    func testCatchesAbsentKeyReadingAsEmpty() {
        assertViolates(.absentReadsEmpty, KeyValueStoreContract.unknownKeyReadsNil)
    }

    func testCatchesStoringAsString() {
        assertViolates(.storesAsString, KeyValueStoreContract.roundTripsBytesExactly)
    }

    func testCatchesEmptyTreatedAsDelete() {
        assertViolates(.emptyMeansDelete, KeyValueStoreContract.emptyDataIsNotAbsence)
    }

    func testCatchesOverwriteKeepingTail() {
        assertViolates(.overwriteKeepsTail, KeyValueStoreContract.overwriteReplaces)
    }

    func testCatchesIgnoredDelete() {
        assertViolates(.ignoresDelete, KeyValueStoreContract.nilDeletes)
    }

    func testCatchesCaseInsensitiveKeys() {
        assertViolates(.caseInsensitiveKeys, KeyValueStoreContract.keysAreIndependent)
    }

    func testCatchesPerInstanceData() {
        XCTAssertThrowsError(
            try KeyValueStoreContract.survivesReopening(
                KeyValueStoreContract.Setup { InMemoryKeyValueStore() })
        ) { error in
            XCTAssertTrue(error is ContractViolation, "应判违约，实际抛出 \(error)")
        }
    }

    func testCatchesLostUpdatesUnderConcurrency() {
        assertViolates(.lostUpdates, KeyValueStoreContract.toleratesConcurrentUse)
    }
}
