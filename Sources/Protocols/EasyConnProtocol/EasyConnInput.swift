import CastLinkCore
import Foundation

/// 亿连「文字输入 IME」（手机 app 有文本框 → 车机弹输入法 → 回传文本）。
/// 当前仅暴露发送接口并由仿真/测试覆盖，App 运行时尚未调用、未在实车上验证。
///
/// 线格式：
/// - 开始 `0x202C0`（手机→车）：body = UTF-8 JSON，字段为
///   `{"inputType":int,"imeOptions":int,"rawText":str,"minLines":int,"maxLines":int,"maxLength":int}`。
/// - 文本 `0x20300`（手机→车）：body 即裸 UTF-8 文本（无 JSON、无长度前缀）。
/// - 选区 `0x70000030`：JSON `{"start":int,"stop":int}`。
/// - 取消 `0x202D0`（手机→车）：无 body。
public enum EasyConnInput {
    public static let startCommand = EasyConnCommand.P2C.inputStart  // 0x202C0
    public static let cancelCommand = EasyConnCommand.P2C.inputCancel  // 0x202D0
    public static let textCommand = EasyConnCommand.P2C.inputText  // 0x20300
    public static let selectionCommand = EasyConnCommand.Sys.inputSelection  // 0x70000030

    /// 文本框描述。
    public struct FieldInfo: Equatable, Sendable {
        public var inputType: Int
        public var imeOptions: Int
        public var rawText: String
        public var minLines: Int
        public var maxLines: Int
        public var maxLength: Int
        public init(
            inputType: Int = 0, imeOptions: Int = 0, rawText: String = "",
            minLines: Int = 0, maxLines: Int = 0, maxLength: Int = 0
        ) {
            self.inputType = inputType
            self.imeOptions = imeOptions
            self.rawText = rawText
            self.minLines = minLines
            self.maxLines = maxLines
            self.maxLength = maxLength
        }
    }

    // MARK: - inputStart（JSON）

    public static func encodeStart(_ info: FieldInfo) -> Data {
        let object: [String: Any] = [
            "inputType": info.inputType,
            "imeOptions": info.imeOptions,
            "rawText": info.rawText,
            "minLines": info.minLines,
            "maxLines": info.maxLines,
            "maxLength": info.maxLength,
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    public static func decodeStart(_ body: Data) throws -> FieldInfo {
        guard let object = try? JSONSerialization.jsonObject(with: body),
            let root = object as? [String: Any]
        else {
            throw ProtocolError.malformed("inputStart 非合法 JSON 对象")
        }
        return FieldInfo(
            inputType: Self.int(root, "inputType"),
            imeOptions: Self.int(root, "imeOptions"),
            rawText: (root["rawText"] as? String) ?? "",
            minLines: Self.int(root, "minLines"),
            maxLines: Self.int(root, "maxLines"),
            maxLength: Self.int(root, "maxLength"))
    }

    // MARK: - inputText（裸 UTF-8）

    public static func encodeText(_ text: String) -> Data { Data(text.utf8) }

    public static func decodeText(_ body: Data) -> String {
        String(decoding: body, as: UTF8.self)
    }

    // MARK: - 选区（JSON {start, stop}）

    public static func encodeSelection(start: Int, stop: Int) -> Data {
        let object: [String: Any] = ["start": start, "stop": stop]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    public static func decodeSelection(_ body: Data) throws -> (start: Int, stop: Int) {
        guard let object = try? JSONSerialization.jsonObject(with: body),
            let root = object as? [String: Any]
        else {
            throw ProtocolError.malformed("inputSelection 非合法 JSON 对象")
        }
        return (Self.int(root, "start"), Self.int(root, "stop"))
    }

    private static func int(_ root: [String: Any], _ key: String) -> Int {
        switch root[key] {
        case let number as NSNumber: return number.intValue
        case let value as Int: return value
        default: return 0
        }
    }
}
