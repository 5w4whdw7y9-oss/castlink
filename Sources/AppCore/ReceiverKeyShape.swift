import Foundation

/// 从外面收进来的接收端的键（`ReceiverInterfaceSize.key` 给的「协议|身份」）像不像样。
///
/// 给调试启动参数 `-CastLinkWiFiFor <键>` 用：键是人在命令行上打的、经脚本一层层传进来的，引号没被剥掉
/// （`'easyconn.reverse|…'` 连着引号一起进来）、少了 `|`、被空格拆成两半，存进去都不报错，可是之后哪一台
/// 接收端也对不上这把键。产品自己造的键不过这里。
public enum ReceiverKeyShape {
    public static let maximumBytes = 256

    /// 第一个 `|` 之前是协议的名字（字母、数字、`.`、`_`、`-`，不空）；整把键里没有引号、空白和控制字符；
    /// 不超过 `maximumBytes` 字节。身份可以空（没有稳定身份的那几种协议，例 `browser.receiver|`）。
    public static func isPlausible(_ key: String) -> Bool {
        guard key.utf8.count <= maximumBytes, let bar = key.firstIndex(of: "|") else { return false }
        let kind = key[..<bar].utf8
        guard !kind.isEmpty, kind.allSatisfy(isKindByte) else { return false }
        return !key.unicodeScalars.contains { scalar in
            scalar == "'" || scalar == "\"" || scalar == "`"
                || scalar.properties.isWhitespace || scalar.properties.generalCategory == .control
        }
    }

    private static func isKindByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"):
            return true
        default:
            return false
        }
    }
}
