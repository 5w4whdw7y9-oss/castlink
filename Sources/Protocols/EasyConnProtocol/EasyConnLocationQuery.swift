import Foundation

/// 车机问手机在哪（`0x10430`）。
///
/// 本端不请求定位权限，统一应答「无位置」(`0x10431`)，避免车机把「不支持」记成错误日志。
/// 车机未拿到位置时会每隔 2 秒重问、共 3 次，不影响连接建立速度。
///
/// 应答必须同时包含 `status`（布尔）、`longitude`、`latitude`（浮点数）三项，且不能回空体
/// （我们见过的一版车机三项都要，回空体它处理不了）。`status` 为假时经纬度写 `0.0`。
public enum EasyConnLocationQuery {
    public static let command: UInt32 = 0x0001_0430
    public static let replyCommand: UInt32 = 0x0001_0431

    /// 「没有位置」。字节写死：`0.0` 不能被哪个 JSON 库写成 `0`。
    public static let noFix = Data(#"{"status":false,"longitude":0.0,"latitude":0.0}"#.utf8)
}
