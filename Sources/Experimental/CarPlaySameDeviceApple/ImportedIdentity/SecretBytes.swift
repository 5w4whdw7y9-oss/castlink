import Foundation

/// 一段用完要清零的字节（配件私钥、带着私钥的那一整份记录）。
///
/// 做成引用类型、自己管一块内存，为的是「清零」清的一定是那唯一的一份：`Data` 和数组是写时拷贝的值，
/// 对着一个变量清零时，别处还握着同一块存储的话，清掉的是新拷出来的那一份，原来那份原样留在内存里。
/// 这里的内容只能经 `withBytes` 借出去看；放掉最后一个引用时自己清零，也可以早一步调 `wipe()`。
///
/// `@unchecked Sendable`：那块内存只在锁里读、在锁里清。
public final class SecretBytes: @unchecked Sendable {
    private let storage: UnsafeMutableRawBufferPointer
    private let lock = NSLock()

    public var count: Int { storage.count }

    public init(copying bytes: UnsafeRawBufferPointer) {
        storage = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 1)
        storage.copyMemory(from: bytes)
    }

    /// 先要一块全 0 的内存，再由 `body` 往里填（拼带私钥的记录时用：不经过任何中间的 `Data`）。
    public init(count: Int, filling body: (UnsafeMutableRawBufferPointer) -> Void) {
        storage = UnsafeMutableRawBufferPointer.allocate(byteCount: max(0, count), alignment: 1)
        storage.initializeMemory(as: UInt8.self, repeating: 0)
        body(storage)
    }

    deinit {
        Self.zero(storage)
        storage.deallocate()
    }

    public func withBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(UnsafeRawBufferPointer(storage))
    }

    /// 清零。长度不变，之后借出去看到的全是 0。
    public func wipe() {
        lock.lock()
        defer { lock.unlock() }
        Self.zero(storage)
    }

    /// 两份内容一样不一样。
    ///
    /// 要拿两把锁：按对象的标识定先后，两头同时互相比也不会一个等着一个（原来是各拿各的
    /// 再拿对方的，两个线程互相比会死锁）。逐字节异或、不提前退出，比得快慢不带出「从第几个字节起不一样」。
    public func hasSameBytes(as other: SecretBytes) -> Bool {
        if self === other { return true }
        let ordered = ObjectIdentifier(self) < ObjectIdentifier(other) ? (self, other) : (other, self)
        ordered.0.lock.lock()
        defer { ordered.0.lock.unlock() }
        ordered.1.lock.lock()
        defer { ordered.1.lock.unlock() }
        guard storage.count == other.storage.count else { return false }
        var difference: UInt8 = 0
        for index in 0..<storage.count {
            difference |= storage[index] ^ other.storage[index]
        }
        return difference == 0
    }

    /// 把一份 `Data` 就地清零再放掉。**只有这个变量独占那块存储时清的才是原件**——调用的人不能另留着一份拷贝；
    /// 系统还回来的不可变对象（钥匙串读出来的那一份）清不到，只能尽快放掉。
    public static func wipe(_ data: inout Data) {
        if !data.isEmpty {
            // 和 `wipe()` 走同一个清法：`resetBytes` 是普通的写入，优化过的构建里编译器看得出「写完就放掉」。
            data.withUnsafeMutableBytes { zero($0) }
        }
        data = Data()
    }

    /// 不让编译器把「马上要放掉的内存先清零」当成没用的写入省掉。
    private static func zero(_ buffer: UnsafeMutableRawBufferPointer) {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return }
        #if canImport(Darwin)
        _ = memset_s(base, buffer.count, 0, buffer.count)
        #else
        explicit_bzero(base, buffer.count)
        #endif
    }
}
