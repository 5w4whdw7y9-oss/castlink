import CastLinkCore
import Foundation

/// 亿连「蓝牙电话」动作（手机→车，把来/去电状态推到车机）：命令 `0x20080`。
/// 当前仅暴露发送接口并由仿真/测试覆盖，App 运行时尚未调用、未在实车上验证。
///
/// 线格式：body = UTF-8 JSON `{"callType":int,"number":str,"name":str}`。
public enum EasyConnPhoneCall {
    public static let command = EasyConnCommand.P2C.callOutByBluetooth  // 0x20080

    /// 电话动作类型。
    public enum CallType: Int, Sendable {
        case dial = 0  // 拨出/接听
        case hangUp = 1  // 挂断
    }

    /// 电话信息（动作类型 + 号码 + 联系人名）。
    public struct CallInfo: Equatable, Sendable {
        public var callType: Int
        public var number: String
        public var name: String
        public init(callType: Int, number: String = "", name: String = "") {
            self.callType = callType
            self.number = number
            self.name = name
        }
        public init(callType: CallType, number: String = "", name: String = "") {
            self.init(callType: callType.rawValue, number: number, name: name)
        }
    }

    public static func encode(_ info: CallInfo) -> Data {
        let object: [String: Any] = [
            "callType": info.callType,
            "number": info.number,
            "name": info.name,
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    public static func decode(_ body: Data) throws -> CallInfo {
        guard let object = try? JSONSerialization.jsonObject(with: body),
            let root = object as? [String: Any]
        else {
            throw ProtocolError.malformed("蓝牙电话非合法 JSON 对象")
        }
        return CallInfo(
            callType: Self.int(root, "callType"),
            number: (root["number"] as? String) ?? "",
            name: (root["name"] as? String) ?? "")
    }

    private static func int(_ root: [String: Any], _ key: String) -> Int {
        switch root[key] {
        case let number as NSNumber: return number.intValue
        case let value as Int: return value
        default: return 0
        }
    }
}
