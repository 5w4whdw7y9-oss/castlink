import CastLinkPorts
import Foundation

/// 捕获未处理的 Objective-C 异常并在进程终止前同步刷入诊断日志。
///
/// 仅用于排查苹果系统私有框架抛出的未捕获异常（例如 `CoreAccessories` 回调触发的
/// `NSInvalidArgumentException`）。不做 POSIX 信号处理，不吞掉异常——写盘完成后原样交还
/// 先前已安装的异常处理函数。
///
/// 隐私边界：
/// - 主题固定为 `app.uncaught_exception`；
/// - `name` 仅保留 ASCII `[A-Za-z0-9_.$]`，上限 48 字符；
/// - `frames` 仅保留前 12 帧的 `模块:符号名`（去除帧号、内存地址、偏移与本地路径），总长上限 1024 字符；
/// - `selector` 仅在 `reason` 严格匹配 `^([+-])\[([A-Za-z0-9_.$]+)\s+([A-Za-z0-9_:]+)\]:\s+unrecognized selector`
///   时提取，其余一切 `reason` 自由文本与 `userInfo` 均不读取、不落盘；
/// - 原子一次性防重入，不持锁调用 `notes` / `flush` / 原处理函数。
public enum UncaughtExceptionRecorder {
    public static let topic = "app.uncaught_exception"
    public static let maxNameLength = 48
    public static let maxSelectorLength = 128
    public static let maxFrameCount = 12
    public static let maxFramesLength = 1024

    /// 用于格式化与跨平台单测的异常快照（不含 `userInfo`）。
    public struct Snapshot: Sendable, Equatable {
        public let name: String
        public let reason: String?
        public let callStackSymbols: [String]
        public let isMainThread: Bool

        public init(
            name: String, reason: String? = nil, callStackSymbols: [String] = [], isMainThread: Bool = false
        ) {
            self.name = name
            self.reason = reason
            self.callStackSymbols = callStackSymbols
            self.isMainThread = isMainThread
        }
    }

    /// 构造去敏后的诊断记录。纯函数，Linux 与苹果平台均可直接测试。
    public static func makeNote(from snapshot: Snapshot) -> DiagnosticNote {
        var fields: [DiagnosticNote.Field] = [
            DiagnosticNote.Field("name", sanitizeName(snapshot.name)),
            DiagnosticNote.Field("main", snapshot.isMainThread ? "1" : "0"),
        ]
        if let selector = extractUnrecognizedSelector(from: snapshot.reason) {
            fields.append(DiagnosticNote.Field("selector", selector))
        }
        fields.append(DiagnosticNote.Field("frames", sanitizeFrames(snapshot.callStackSymbols)))
        return DiagnosticNote(topic: topic, fields: fields)
    }

    /// 过滤异常名：仅保留 ASCII `[A-Za-z0-9_.$]`，最长 48 字符，空则回退 `"unknown"`。
    public static func sanitizeName(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(min(raw.count, maxNameLength))
        for scalar in raw.unicodeScalars {
            if isNameScalar(scalar) {
                result.unicodeScalars.append(scalar)
                if result.count == maxNameLength { break }
            }
        }
        return result.isEmpty ? "unknown" : result
    }

    /// 仅在 `reason` 严格匹配未识别 selector 句式时提取 `±[类名 方法名]`，否则返回 `nil`。
    public static func extractUnrecognizedSelector(from reason: String?) -> String? {
        guard let reason, !reason.isEmpty else { return nil }
        let scalars = Array(reason.unicodeScalars)
        var i = 0

        guard i < scalars.count, scalars[i] == "+" || scalars[i] == "-" else { return nil }
        let sign = scalars[i]
        i += 1

        guard i < scalars.count, scalars[i] == "[" else { return nil }
        i += 1

        let classStart = i
        while i < scalars.count, isNameScalar(scalars[i]) { i += 1 }
        guard i > classStart else { return nil }
        let className = String(String.UnicodeScalarView(scalars[classStart..<i]))

        let spaceStart = i
        while i < scalars.count, isHorizontalSpace(scalars[i]) { i += 1 }
        guard i > spaceStart else { return nil }

        let selStart = i
        while i < scalars.count, isSelectorScalar(scalars[i]) { i += 1 }
        guard i > selStart else { return nil }
        let selectorName = String(String.UnicodeScalarView(scalars[selStart..<i]))

        guard i + 1 < scalars.count, scalars[i] == "]", scalars[i + 1] == ":" else { return nil }
        i += 2

        let gapStart = i
        while i < scalars.count, isHorizontalSpace(scalars[i]) { i += 1 }
        guard i > gapStart else { return nil }

        let tail = String(String.UnicodeScalarView(scalars[i...]))
        guard tail.hasPrefix("unrecognized selector") else { return nil }

        let formatted = "\(sign)[\(className) \(selectorName)]"
        if formatted.count > maxSelectorLength {
            return String(formatted.prefix(maxSelectorLength))
        }
        return formatted
    }

    /// 过滤调用栈：取前 12 帧，每帧缩为 `模块:符号名`（去地址、偏移、路径），总长上限 1024 字符。
    public static func sanitizeFrames(_ symbols: [String]) -> String {
        var entries: [String] = []
        entries.reserveCapacity(min(symbols.count, maxFrameCount))
        for line in symbols.prefix(maxFrameCount) {
            if let entry = sanitizeFrame(line) {
                entries.append(entry)
            }
        }
        guard !entries.isEmpty else { return "none" }
        let joined = entries.joined(separator: "; ")
        if joined.count > maxFramesLength {
            return String(joined.prefix(maxFramesLength))
        }
        return joined
    }

    static func sanitizeFrame(_ rawLine: String) -> String? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard !tokens.isEmpty else { return nil }

        // 跳过开头的帧号（纯数字），定位 `0x...` 地址段。
        var startIndex = 0
        if tokens[0].allSatisfy({ $0.isASCII && $0.isNumber }) {
            startIndex = 1
        }
        let addrIndex = tokens[startIndex...].firstIndex(where: isHexAddressToken)

        let rawModule: String
        let rawSymbol: String
        if let addrIndex {
            rawModule = tokens[startIndex..<addrIndex].joined(separator: " ")
            var symTokens = Array(tokens[(addrIndex + 1)...])
            // 去掉末尾的 `+ <偏移>`。
            if symTokens.count >= 2, symTokens[symTokens.count - 2] == "+",
                symTokens[symTokens.count - 1].allSatisfy({ $0.isASCII && $0.isNumber })
            {
                symTokens.removeLast(2)
            }
            rawSymbol = symTokens.joined(separator: " ")
        } else {
            rawModule = ""
            rawSymbol = tokens[startIndex...].joined(separator: " ")
        }

        let module = sanitizeModule(rawModule)
        let symbol = sanitizeSymbol(rawSymbol)
        return "\(module):\(symbol)"
    }

    private static func sanitizeModule(_ raw: String) -> String {
        let base = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? raw
        var out = ""
        out.reserveCapacity(min(base.count, 48))
        for scalar in base.unicodeScalars {
            if isModuleScalar(scalar) {
                out.unicodeScalars.append(scalar)
                if out.count == 48 { break }
            }
        }
        return out.isEmpty ? "unknown" : out
    }

    private static func sanitizeSymbol(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "<stripped>" }
        if isHexAddressToken(trimmed[...]) { return "<stripped>" }

        // 逐词剔除任何残留的 0x 地址或路径片段，只保留安全符号字符。
        var cleanedTokens: [String] = []
        for token in trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            if isHexAddressToken(token) { continue }
            if token.contains("/") || token.contains("\\") { continue }
            var word = ""
            for scalar in token.unicodeScalars where isSymbolScalar(scalar) {
                word.unicodeScalars.append(scalar)
            }
            if !word.isEmpty { cleanedTokens.append(word) }
        }
        let joined = cleanedTokens.joined(separator: " ")
        guard !joined.isEmpty else { return "<stripped>" }
        return joined.count > 96 ? String(joined.prefix(96)) : joined
    }

    private static func isHexAddressToken(_ token: Substring) -> Bool {
        guard token.hasPrefix("0x") || token.hasPrefix("0X") else { return false }
        let hex = token.dropFirst(2)
        guard !hex.isEmpty else { return false }
        return hex.allSatisfy { ch in
            ch.isASCII && (ch.isNumber || ("a"..."f").contains(ch) || ("A"..."F").contains(ch))
        }
    }

    private static func isNameScalar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
            || v == 0x5F || v == 0x2E || v == 0x24
    }

    private static func isSelectorScalar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
            || v == 0x5F || v == 0x3A
    }

    private static func isModuleScalar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
            || v == 0x5F || v == 0x2E || v == 0x2D
    }

    private static func isSymbolScalar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
            || v == 0x5F || v == 0x2E || v == 0x24 || v == 0x3A || v == 0x2B || v == 0x2D || v == 0x5B
            || v == 0x5D || v == 0x3C || v == 0x3E || v == 0x28 || v == 0x29 || v == 0x2C
    }

    private static func isHorizontalSpace(_ s: UnicodeScalar) -> Bool {
        s.value == 0x20 || s.value == 0x09
    }

    /// 一次性防重入调度器（可脱离全局 `NSSetUncaughtExceptionHandler` 独立单测）。
    final class Dispatcher<Previous: Sendable>: @unchecked Sendable {
        struct Binding {
            let notes: any DiagnosticNotes
            let flush: @Sendable () -> Void
            let previous: Previous?
        }

        private let lock = NSLock()
        private var binding: Binding?
        private var installed = false
        private var handled = false

        /// 登记记录出口。重复调用仅更新 `notes`/`flush`，不会把原 `previous` 覆盖成自己。
        func register(
            notes: any DiagnosticNotes, flush: @escaping @Sendable () -> Void,
            capturePrevious: () -> Previous?, attachSystemHandler: () -> Void
        ) {
            let needsAttach: Bool = lock.withLock {
                if installed {
                    binding = Binding(notes: notes, flush: flush, previous: binding?.previous)
                    return false
                }
                return true
            }
            guard needsAttach else { return }
            let captured = capturePrevious()
            let shouldAttach: Bool = lock.withLock {
                if installed {
                    binding = Binding(notes: notes, flush: flush, previous: binding?.previous)
                    return false
                }
                binding = Binding(notes: notes, flush: flush, previous: captured)
                installed = true
                return true
            }
            if shouldAttach { attachSystemHandler() }
        }

        /// 处理一次未捕获异常：仅首次写入并同步刷盘，随后转发给先前处理函数。
        /// 锁内只做状态切换，绝不持锁调用任何外部回调。
        func handle(_ snapshot: Snapshot, forward: (Previous) -> Void) {
            let active: Binding? = lock.withLock {
                guard !handled, let binding else { return nil }
                handled = true
                return binding
            }
            guard let active else { return }
            active.notes.record(UncaughtExceptionRecorder.makeNote(from: snapshot))
            active.flush()
            if let previous = active.previous {
                forward(previous)
            }
        }
    }

    #if canImport(ObjectiveC)
    private struct PreviousHandlerBox: @unchecked Sendable {
        let handler: NSUncaughtExceptionHandler
    }

    private static let shared = Dispatcher<PreviousHandlerBox>()

    /// 安装全局未捕获 Objective-C 异常处理函数。启动时在组合根调一次即可；重复调用幂等。
    public static func install(
        notes: any DiagnosticNotes, flush: @escaping @Sendable () -> Void
    ) {
        shared.register(
            notes: notes, flush: flush,
            capturePrevious: {
                guard let handler = NSGetUncaughtExceptionHandler() else { return nil }
                return PreviousHandlerBox(handler: handler)
            },
            attachSystemHandler: {
                NSSetUncaughtExceptionHandler { exception in
                    UncaughtExceptionRecorder.handleObjectiveCException(exception)
                }
            })
    }

    private static func handleObjectiveCException(_ exception: NSException) {
        // 绝不读取 `exception.userInfo`，`reason` 仅交由严格白名单匹配 selector。
        let snapshot = Snapshot(
            name: exception.name.rawValue, reason: exception.reason,
            callStackSymbols: exception.callStackSymbols, isMainThread: Thread.isMainThread)
        shared.handle(snapshot) { box in
            box.handler(exception)
        }
    }
    #endif
}
