import Crypto
import Foundation

/// 设备的编号（亿连车机的 `huid` 这一类）进诊断时的样子：不写原文，写一个短摘要。
///
/// 编号是一台车固定不变的标识，导出的诊断会发给别人看，所以原文不进记录。读诊断只需要知道「前后两遍是不是
/// 同一台」「这份记录里有几台」：同一个编号每次得到同一个摘要，够用了。
///
/// 写法：`sha256:` 加 SHA‑256 的前 8 位小写十六进制。前面的记号用来认出「这已经是摘要」——去敏要能做两遍
/// 结果不变（落盘时一遍、导出时又一遍），没有记号的话，一个原文恰好是 8 位十六进制的编号会被当成摘要放过去。
///
/// 只管诊断。「记住上次的车机」存在设置里的那一份用的是原文（要靠它认回同一台车），不经过这里。
enum IdentityDigest {
    static let marker = "sha256:"
    static let hexDigits = 8

    /// 原文换成摘要；已经是摘要的原样返回；空的还是空的（没有编号，不造一个出来）。
    static func of(_ identity: String) -> String {
        guard !identity.isEmpty, !isDigest(identity) else { return identity }
        let hash = SHA256.hash(data: Data(identity.utf8))
        let hex = hash.prefix(hexDigits / 2).map { byte in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }
        return marker + hex.joined()
    }

    static func isDigest(_ text: String) -> Bool {
        guard text.hasPrefix(marker) else { return false }
        let rest = text.dropFirst(marker.count)
        return rest.count == hexDigits
            && rest.allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }
    }
}
