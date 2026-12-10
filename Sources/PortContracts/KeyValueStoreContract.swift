import CastLinkPorts
import Foundation

/// 键值存储端口（`KeyValueStore`）的契约。每个函数验一条条款，对任何适配器都能跑。
///
/// 条款只用带随机前缀的键，跑完删干净：对着真实存储跑也不留东西。
/// 跨进程能不能读到不在这里——那要两个进程，由平台侧另测。当初说的两个进程是主 App 和广播扩展；
/// 广播扩展已经随屏幕镜像那条路移除，现在 App 只有一个进程。
public enum KeyValueStoreContract {
    public struct Setup: Sendable {
        /// 打开被测的存储。每次调用返回同一份底层数据上的一个实例；「重新打开后读回」靠再调一次。
        public var open: @Sendable () -> any KeyValueStore

        public init(open: @escaping @Sendable () -> any KeyValueStore) {
            self.open = open
        }
    }

    /// 全部条款，带名字；没有测试框架的运行器可以直接遍历。
    public static let clauses: [(name: String, run: @Sendable (Setup) throws -> Void)] = [
        ("没写过的键读出 nil", unknownKeyReadsNil),
        ("写入的字节原样读回", roundTripsBytesExactly),
        ("空数据读回是空数据而不是 nil", emptyDataIsNotAbsence),
        ("再写覆盖旧值", overwriteReplaces),
        ("写 nil 即删除，删不存在的键无害", nilDeletes),
        ("各键互不影响", keysAreIndependent),
        ("重新打开后读回", survivesReopening),
        ("多线程同时读写不丢不串", toleratesConcurrentUse),
    ]

    // MARK: 条款

    public static func unknownKeyReadsNil(_ setup: Setup) throws {
        let keys = Keys()
        let store = setup.open()
        try require(store.data(forKey: keys.next()) == nil, "没写过的键应读出 nil")
    }

    /// 任意字节都要原样回来：含 0、含不是合法 UTF-8 的序列（存储不得把数据当字符串处理）。
    public static func roundTripsBytesExactly(_ setup: Setup) throws {
        let keys = Keys()
        let store = setup.open()
        defer { keys.removeAll(from: store) }
        let payloads: [Data] = [
            Data([0x00]),
            Data([0x00, 0x00, 0x41, 0x00]),
            Data((0...255).map { UInt8($0) }),
            Data([0xFF, 0xFE, 0xC0, 0x80]),
            Data(#"{"fps":30,"名字":"车机"}"#.utf8),
            Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }),
        ]
        for payload in payloads {
            let key = keys.next()
            store.set(payload, forKey: key)
            let read = store.data(forKey: key)
            try require(
                read == payload, "写入 \(payload.count) 字节，读回 \(read.map { "\($0.count) 字节" } ?? "nil") 且内容不同")
        }
    }

    public static func emptyDataIsNotAbsence(_ setup: Setup) throws {
        let keys = Keys()
        let store = setup.open()
        defer { keys.removeAll(from: store) }
        let key = keys.next()
        store.set(Data(), forKey: key)
        let read = store.data(forKey: key)
        try require(read != nil, "写入空数据后读出了 nil；空数据与「没有这个键」必须分得开")
        try require(read?.isEmpty == true, "写入空数据，读回 \(read?.count ?? -1) 字节")
    }

    public static func overwriteReplaces(_ setup: Setup) throws {
        let keys = Keys()
        let store = setup.open()
        defer { keys.removeAll(from: store) }
        let key = keys.next()
        store.set(Data("旧的、比较长的一段值".utf8), forKey: key)
        store.set(Data("新".utf8), forKey: key)
        try require(store.data(forKey: key) == Data("新".utf8), "再写之后应读到新值，且不残留旧值的尾巴")
    }

    public static func nilDeletes(_ setup: Setup) throws {
        let keys = Keys()
        let store = setup.open()
        defer { keys.removeAll(from: store) }
        let key = keys.next()
        store.set(Data([1, 2, 3]), forKey: key)
        store.set(nil, forKey: key)
        try require(store.data(forKey: key) == nil, "写 nil 之后应读出 nil")
        store.set(nil, forKey: key)
        store.set(nil, forKey: keys.next())
        try require(store.data(forKey: key) == nil, "重复删除之后仍应读出 nil")
        store.set(Data([9]), forKey: key)
        try require(store.data(forKey: key) == Data([9]), "删除之后再写应读到新值")
    }

    /// 键名相近（前缀关系、只差大小写）也各管各的。
    public static func keysAreIndependent(_ setup: Setup) throws {
        let keys = Keys()
        let store = setup.open()
        defer { keys.removeAll(from: store) }
        let base = keys.next()
        let related = [base, keys.adopt(base + ".x"), keys.adopt(base + "X"), keys.adopt(base.uppercased())]
        for (index, key) in related.enumerated() {
            store.set(Data([UInt8(index)]), forKey: key)
        }
        for (index, key) in related.enumerated() {
            try require(store.data(forKey: key) == Data([UInt8(index)]), "键 \(key) 的值被别的键改了")
        }
        store.set(nil, forKey: related[0])
        for (index, key) in related.enumerated().dropFirst() {
            try require(store.data(forKey: key) == Data([UInt8(index)]), "删掉 \(related[0]) 连带动了 \(key)")
        }
    }

    public static func survivesReopening(_ setup: Setup) throws {
        let keys = Keys()
        let first = setup.open()
        defer { keys.removeAll(from: first) }
        let kept = keys.next()
        let removed = keys.next()
        first.set(Data("留着".utf8), forKey: kept)
        first.set(Data("删掉".utf8), forKey: removed)
        first.set(nil, forKey: removed)

        let second = setup.open()
        try require(second.data(forKey: kept) == Data("留着".utf8), "重新打开后读不回写过的值")
        try require(second.data(forKey: removed) == nil, "重新打开后读到了已经删掉的值")
        second.set(Data("改过".utf8), forKey: kept)
        try require(first.data(forKey: kept) == Data("改过".utf8), "一个实例写入，同一份数据上的另一个实例读到的是旧值")
    }

    /// 端口声明了 `Sendable`：8 个线程各写各的键 200 轮、同时抢写一个公共键，最后各键是自己最后写的值，
    /// 公共键是某个线程写过的值。
    public static func toleratesConcurrentUse(_ setup: Setup) throws {
        let keys = Keys()
        let store = setup.open()
        defer { keys.removeAll(from: store) }
        let threads = 8
        let rounds = 200
        let own = (0..<threads).map { _ in keys.next() }
        let shared = keys.next()
        let mismatches = Counter()
        // 自己起线程而不用 concurrentPerform：后者在只给一个核的机器上会退成串行，条款就验不到东西了。
        let done = DispatchGroup()
        for thread in 0..<threads {
            done.enter()
            Thread.detachNewThread {
                for round in 0..<rounds {
                    let value = Data([UInt8(thread), UInt8(truncatingIfNeeded: round), UInt8(round >> 8)])
                    store.set(value, forKey: own[thread])
                    store.set(value, forKey: shared)
                    if store.data(forKey: own[thread]) != value { mismatches.increment() }
                }
                done.leave()
            }
        }
        done.wait()
        try require(mismatches.value == 0, "有 \(mismatches.value) 次刚写完自己的键就读到了别的值")
        for thread in 0..<threads {
            let last = rounds - 1
            let expected = Data([UInt8(thread), UInt8(truncatingIfNeeded: last), UInt8(last >> 8)])
            try require(store.data(forKey: own[thread]) == expected, "线程 \(thread) 的键最后不是它最后写的值")
        }
        guard let final = store.data(forKey: shared), final.count == 3 else {
            throw ContractViolation("公共键最后读不出一个完整的值")
        }
        try require(Int(final[0]) < threads, "公共键最后的值不是任何线程写过的：\([UInt8](final))")
    }

    // MARK: 支撑

    /// 这一次条款用到的键：带随机前缀，记下来以便跑完删掉。
    private final class Keys: @unchecked Sendable {
        private let lock = NSLock()
        private let prefix = "contract.\(UInt64.random(in: 0...UInt64.max))."
        private var issued: [String] = []

        func next() -> String {
            lock.withLock {
                let key = "\(prefix)\(issued.count)"
                issued.append(key)
                return key
            }
        }

        /// 登记一个调用方自己拼出来的键。
        func adopt(_ key: String) -> String {
            lock.withLock { issued.append(key) }
            return key
        }

        func removeAll(from store: any KeyValueStore) {
            for key in lock.withLock({ issued }) { store.set(nil, forKey: key) }
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
}
