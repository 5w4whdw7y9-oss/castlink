import CastLinkPorts
import Crypto
import Foundation

/// 蓝牙广播里的厂商数据进诊断时的样子：不写原文，写一个加了盐的短摘要。
///
/// 那段数据在一台车上多半是固定的，导出的诊断会发给别人看，所以原文不进记录。读诊断只需要知道「前后几趟是不是
/// 同一段」：同一台手机上同一段数据每次得到同一个摘要，够用了。盐是这台手机上的一份随机串——头一次用到时
/// 生成、存在本机，不进记录、不发给任何一头；没有它，拿到记录的人可以把可能的原文挨个试出来。
///
/// 写法：`salted:` 加「盐接着数据」的 SHA‑256 的前 8 位小写十六进制。记录那一层只认这个样子
/// （`BluetoothSurveyLog.isSaltedDigest`），别的样子写成 `?`。
public enum BluetoothMarkDigest {
    public static let marker = "salted:"
    static let hexDigits = 8
    /// 盐存在本机设置里的这个键下。
    public static let saltKey = "castlink.diagnostics.salt"

    public static func of(_ data: Data, salt: String) -> String {
        let hash = SHA256.hash(data: Data(salt.utf8) + data)
        let hex = hash.prefix(hexDigits / 2).map { byte in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }
        return marker + hex.joined()
    }

    /// 这台手机上的那一份盐：存着就是它；没存着（头一次用到）生成一份、存下来。之后每次取都是同一份，删了
    /// App 才没有。`make` 给出新的一份，不给就是随机的。
    public static func salt(in store: any KeyValueStore, make: () -> String = BluetoothMarkDigest.randomSalt)
        -> String
    {
        if let saved = store.data(forKey: saltKey).flatMap({ String(data: $0, encoding: .utf8) }),
            !saved.isEmpty
        {
            return saved
        }
        let salt = make()
        store.set(Data(salt.utf8), forKey: saltKey)
        return salt
    }

    public static func randomSalt() -> String { UUID().uuidString + UUID().uuidString }

    /// 组合根用的：盐取一次，之后每一段数据都拿它取摘要。
    public static func digester(in store: any KeyValueStore) -> @Sendable (Data) -> String {
        let salt = salt(in: store)
        return { of($0, salt: salt) }
    }
}
