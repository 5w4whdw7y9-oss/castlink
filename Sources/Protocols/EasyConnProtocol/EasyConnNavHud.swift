import CastLinkCore
import Foundation

/// 亿连「导航 HUD」下行（手机→车机）：appHud `0x20110`，把转向指示推到车机仪表/屏。
/// 当前仅接至协议与仿真/测试，App 运行时尚未接入数据源、未在实车上验证。
///
/// 线格式：
/// - 车机先发 `0x10040`（启用导航 HUD 下发，载荷 `{"supportFunction", "maxNaviIcon": 80}`）表示要收 HUD；
///   手机随后发 `0x20110`；车机停收时发 `0x10050`（停止导航 HUD 下发）。
/// - `0x20110` 载荷为 UTF-8 JSON，键包括 `status/naviIcon/carDirection/currentRoad/nextRoad/`
///   `roadRemainingDistance/roadRemainingTime/destinationRemainingDistance/destinationRemainingTime/`
///   `arriveTime/arriveTimeZone/cameraType/cameraDistance/cameraSpeed`
///   （其中 `currentRoad/nextRoad/arriveTimeZone` 为字符串，`arriveTime` 为 64 位整数，其余为整数）。
public enum EasyConnNavHud {
    /// 导航 HUD（手机→车）。
    public static let hudCommand = EasyConnCommand.P2C.appHud  // 0x20110
    /// 车机请求开始下发 HUD（车→手机，可带间隔参数）。
    public static let enableDownloadCommand = EasyConnCommand.C2P.enableDownloadPhoneHud  // 0x10040
    /// 车机请求停止下发 HUD（车→手机）。
    public static let disableDownloadCommand = EasyConnCommand.C2P.disableDownloadPhoneHud  // 0x10050

    /// 编码 `0x20110` body（JSON）。键序用 `.sortedKeys` 产出确定字节。
    public static func encode(_ info: NavHudInfo) -> Data {
        let object: [String: Any] = [
            "status": info.status,
            "naviIcon": info.naviIcon,
            "carDirection": info.carDirection,
            "currentRoad": info.currentRoad,
            "nextRoad": info.nextRoad,
            "roadRemainingDistance": info.roadRemainingDistance,
            "roadRemainingTime": info.roadRemainingTime,
            "destinationRemainingDistance": info.destinationRemainingDistance,
            "destinationRemainingTime": info.destinationRemainingTime,
            "arriveTime": info.arriveTime,
            "arriveTimeZone": info.arriveTimeZone,
            "cameraType": info.cameraType,
            "cameraDistance": info.cameraDistance,
            "cameraSpeed": info.cameraSpeed,
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    /// 宽松解析：逐键类型校验，缺失/类型不符时降级（字符串→""、数值→0）。
    public static func decode(_ body: Data) throws -> NavHudInfo {
        guard let object = try? JSONSerialization.jsonObject(with: body),
            let root = object as? [String: Any]
        else {
            throw ProtocolError.malformed("导航 HUD 非合法 JSON 对象")
        }
        return NavHudInfo(
            status: Self.int(root, "status"),
            naviIcon: Self.int(root, "naviIcon"),
            carDirection: Self.int(root, "carDirection"),
            currentRoad: Self.string(root, "currentRoad"),
            nextRoad: Self.string(root, "nextRoad"),
            roadRemainingDistance: Self.int(root, "roadRemainingDistance"),
            roadRemainingTime: Self.int(root, "roadRemainingTime"),
            destinationRemainingDistance: Self.int(root, "destinationRemainingDistance"),
            destinationRemainingTime: Self.int(root, "destinationRemainingTime"),
            arriveTime: Self.int(root, "arriveTime"),
            arriveTimeZone: Self.string(root, "arriveTimeZone"),
            cameraType: Self.int(root, "cameraType"),
            cameraDistance: Self.int(root, "cameraDistance"),
            cameraSpeed: Self.int(root, "cameraSpeed"))
    }

    private static func string(_ root: [String: Any], _ key: String) -> String {
        (root[key] as? String) ?? ""
    }

    private static func int(_ root: [String: Any], _ key: String) -> Int {
        switch root[key] {
        case let number as NSNumber: return number.intValue
        case let value as Int: return value
        default: return 0
        }
    }
}
