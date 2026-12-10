import CastLinkCore
import Foundation

/// 亿连「语音识别文本」（手机 VR → 车机显示识别结果/应答）：vRText `0x202E0`（手机→车）。
/// 当前仅暴露发送接口并由仿真/测试覆盖，App 运行时尚未调用、未在实车上验证。
///
/// 线格式：body = UTF-8 JSON `{"htmlText":str,"plainText":str,"sequence":int,"type":int}`；
/// 宽松解析，缺键或类型不符时降级为默认值。
public enum EasyConnVRText {
    public static let command = EasyConnCommand.P2C.vRText  // 0x202E0

    /// 识别文本。
    public struct Info: Equatable, Sendable {
        /// 富文本（带高亮标记）与纯文本两份。
        public var htmlText: String
        public var plainText: String
        /// 识别序号（同一轮识别递增）与类型（中间/最终等）。
        public var sequence: Int
        public var type: Int
        public init(htmlText: String = "", plainText: String = "", sequence: Int = 0, type: Int = 0) {
            self.htmlText = htmlText
            self.plainText = plainText
            self.sequence = sequence
            self.type = type
        }
    }

    public static func encode(_ info: Info) -> Data {
        let object: [String: Any] = [
            "htmlText": info.htmlText,
            "plainText": info.plainText,
            "sequence": info.sequence,
            "type": info.type,
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    public static func decode(_ body: Data) throws -> Info {
        guard let object = try? JSONSerialization.jsonObject(with: body),
            let root = object as? [String: Any]
        else {
            throw ProtocolError.malformed("VR 文本非合法 JSON 对象")
        }
        return Info(
            htmlText: (root["htmlText"] as? String) ?? "",
            plainText: (root["plainText"] as? String) ?? "",
            sequence: Self.int(root, "sequence"),
            type: Self.int(root, "type"))
    }

    private static func int(_ root: [String: Any], _ key: String) -> Int {
        switch root[key] {
        case let number as NSNumber: return number.intValue
        case let value as Int: return value
        default: return 0
        }
    }
}
