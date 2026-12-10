import Foundation

/// 配过对的手机：controllerID → 它的 Ed25519 长期公钥。
///
/// 手机头一次来先配对（pair-setup），配上之后每次来只做验证（pair-verify），验证时要拿它的长期公钥验签。
/// 配对和验证可以在同一条连接上紧挨着，也可以隔着好几次连接，所以这张表是整个接收端共用、会添的——
/// 原先验证用的是构造时给的那张不变的表，头一次来的手机配完对紧接着验证，查无此人，永远连不上。
final class PairedControllers: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [Data: Data]

    init(_ known: [Data: Data]) {
        keys = known
    }

    func key(for controller: Data) -> Data? {
        lock.withLock { keys[controller] }
    }

    /// 记下一部配上对的手机。返回这是不是新的（没记过，或者它的公钥换了）。
    func add(_ controller: Data, key: Data) -> Bool {
        lock.withLock {
            guard keys[controller] != key else { return false }
            keys[controller] = key
            return true
        }
    }

    var all: [Data: Data] { lock.withLock { keys } }
}
