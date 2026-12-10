import Foundation

/// 邀请（business 0x70000010）里手机对自己的声明，以及车机据此判定的传输类型。
///
/// 邀请 JSON 中的 `phoneType` 决定车机按哪条传输类型接入：
/// - 长度须正好为 3 字节且等于 `"IOS"` 或 `"iOS"`，对应 iOS Wi-Fi 反连；
/// - 其余长度或取值均按安卓 Wi-Fi 路径处理。
///
/// 该分类决定车机播放器是否按 iOS Wi-Fi 反连分支运行（包括首帧 SPS 尺寸校验、触控与控制面分支）。
/// 因此手机必须将 `phoneType` 声明为正好 3 字符的 `"iOS"`（或 `"IOS"`）；发 `"iPhone"`（6 字符）会被误判为安卓。
/// CarWithin 发的就是 `"iOS"`；DashCast 发 `"iPhone"`，本仓库早期从它抄了过来。
public enum EasyConnInvite {
    /// 车机对手机的传输类型判定（只区分本场景关心的两类）。
    public enum TransportClass: Equatable, Sendable {
        /// iOS Wi-Fi App 反向连接，CastLink 的目标路径。
        case iosWifiApp
        /// 安卓 Wi-Fi 路径：其余一切非 "IOS"/"iOS" 的 phoneType 落到这里。
        case androidWifi
    }

    /// 手机应声明的 `phoneType`：正好 3 字符的 `"iOS"`，车机据此判为 iOS WiFi App 反连。
    public static let phoneType = "iOS"

    /// 按车机邀请分类规则判定：长度须为 3 且精确等于 `"IOS"`/`"iOS"`，否则判安卓。
    public static func classify(phoneType: String) -> TransportClass {
        guard phoneType.utf8.count == 3, phoneType == "iOS" || phoneType == "IOS" else {
            return .androidWifi
        }
        return .iosWifiApp
    }

    /// 从邀请 JSON 体里取出 `phoneType` 并分类；解不出有效字符串时按安卓处理。
    public static func classify(inviteBody: Data) -> TransportClass {
        guard
            let object = try? JSONSerialization.jsonObject(with: inviteBody) as? [String: Any],
            let phoneType = object["phoneType"] as? String
        else { return .androidWifi }
        return classify(phoneType: phoneType)
    }
}
