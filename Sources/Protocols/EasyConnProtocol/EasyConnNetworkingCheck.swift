import Foundation

/// 车机问「手机上的应用能不能联网」（C2P `0x10750`，无载荷）。
///
/// 回包命令字 `0x10751`，载荷 JSON `{"status": N}`（整数：1 表示能联网、0 表示不能）。
/// 车机每 2 秒询问一次；不按该格式应答会导致车机持续记录「不支持」告警。
public enum EasyConnNetworkingCheck {
    public static let command: UInt32 = 0x0001_0750
    public static let replyCommand: UInt32 = 0x0001_0751

    public static func reply(canReachNetwork: Bool) -> Data {
        Data(#"{"status":\#(canReachNetwork ? 1 : 0)}"#.utf8)
    }
}
