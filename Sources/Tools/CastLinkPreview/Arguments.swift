import Foundation

/// 工具层错误：直接把给人看的说明打到 stderr。
struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// 极简命令行解析：`--name value` / `--flag` / 位置参数。不引第三方依赖。
struct Arguments {
    private(set) var positional: [String] = []
    private var values: [String: String] = [:]
    private var flags: Set<String> = []

    /// - Parameters:
    ///   - valueOptions: 带值的选项名（不含 `--`）。
    ///   - flagOptions: 布尔开关名（不含 `--`）。
    init(_ raw: [String], valueOptions: Set<String>, flagOptions: Set<String>) throws {
        var index = 0
        while index < raw.count {
            let token = raw[index]
            index += 1
            // 单独的 "-" 是「标准输入」这个位置参数/取值，不是选项。
            guard token.hasPrefix("--") else {
                positional.append(token)
                continue
            }
            let name = String(token.dropFirst(2))
            if flagOptions.contains(name) {
                flags.insert(name)
            } else if valueOptions.contains(name) {
                guard index < raw.count else { throw ToolError("选项 --\(name) 缺少取值") }
                values[name] = raw[index]
                index += 1
            } else {
                throw ToolError("未知选项：--\(name)")
            }
        }
    }

    func string(_ name: String) -> String? { values[name] }

    func flag(_ name: String) -> Bool { flags.contains(name) }

    func int(_ name: String, default fallback: Int, in range: ClosedRange<Int>) throws -> Int {
        guard let raw = values[name] else { return fallback }
        guard let value = Int(raw), range.contains(value) else {
            throw ToolError("选项 --\(name) 取值非法：\(raw)（应在 \(range.lowerBound)…\(range.upperBound)）")
        }
        return value
    }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
