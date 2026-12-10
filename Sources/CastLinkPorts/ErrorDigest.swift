import Foundation

/// 错误写进现场诊断时的样子：哪一类错误，加上能说明问题、又带不出敏感内容的那点细节。
///
/// 诊断记录会被导出、发给别人看，所以错误不能原样 `String(describing:)` 进去：系统的错误对象的说明和
/// 附带信息里可能有路径、对端发来的原文；我们自己的错误类型带的文字里万一拼进了密钥、证书、报文内容，
/// 也会跟着出去。往诊断里写错误的地方都用这个。
///
/// 规则：
/// - 系统的错误（`NSError` 对象，以及 `CocoaError` / `POSIXError` / `URLError` 这类包着它的结构体）：
///   只写 `域#代码`，说明和附带信息都不写。
/// - 解码 / 编码错误（`DecodingError` / `EncodingError`）：只写类型和 case——它们带的说明里可能有原始输入。
/// - 别的类（不是 `NSError`）：只写类型名，不往它里面看。
/// - 我们自己的错误（枚举、结构体）：写类型名（带上它外面的类型，不带模块名）和 case 名。附带的数、布尔值照写；字节只写长度；数组、
///   字典、集合只写项数；文字留着（那是代码里写下的原因，排查靠它），但要过 `text(_:)`。
/// - 错误里带着的错误按同样的规矩写；嵌套只往里看 `maxDepth` 层，再深的只写类型名。
///
/// 不是错误的自由文字（记一笔的值、对端报来的名字）要进诊断，用 `redacting(_:)`。
///
/// 挡不住的：不带键、又不够长的秘密（文字里直接写出来的一个短口令）认不出来；32 到 64 个纯字母、正好
/// 写成驼峰名字样子的串不遮（见 `isCamelCaseName`）。所以源头上仍然不许往错误和诊断里拼密钥、证书、口令、
/// 报文内容；这里是第二道。
public enum ErrorDigest {
    /// 一段文字最多留多少个字符。
    public static let textLimit = 160
    static let maxDepth = 3
    /// 连着这么多个十六进制字符就当成不透明的数据（8 字节以上的十六进制串）。
    static let hexRun = 16
    /// 连着这么多个 Base64 字符集里的字符、其中有数字或 `+ / _ -`，就当成不透明的数据。
    static let base64Run = 24
    /// 连着这么多个纯字母也当成不透明的数据（比它短的多半是个长一点的英文标识符）；写成驼峰名字样子的除外。
    static let letterRun = 32
    /// 被遮掉的值在诊断里的样子。
    public static let redacted = "<redacted>"

    public static func of(_ error: any Error) -> String {
        describe(error, depth: 0)
    }

    /// 错误里带的一段文字：只留第一行，按 `redacting(_:)` 去敏，超长截断。
    public static func text(_ raw: String) -> String {
        let line = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let clean = redacting(line)
        guard clean.count > textLimit else { return clean }
        return String(clean.prefix(textLimit)) + "…"
    }

    /// 一段要进诊断的自由文字去敏，不截短（留多长由调用方定）。出来的一定是单行：
    /// - PEM：从 `-----BEGIN` 到对应的 `-----END …-----` 整段不要（可以跨行）；只有开头没有结尾的，
    ///   从开头到末尾都不要。
    /// - 控制字符去掉；行与行之间用一个空格连起来，空行丢掉（导出的文本一行一条记录，值里不能带换行）。
    /// - 网址里夹着的用户名和口令（`协议://用户:口令@主机`）不要，主机留着。
    /// - `pin=…`、`"password": "…"` 这类写法的值不要；`Authorization: …`、`Cookie: …` 整行的值不要；
    ///   `Bearer` 后面跟着的那一个不要。
    /// - 成串的不透明数据换成长度。
    ///
    /// 已经去敏过的文字再过一遍，结果不变。
    public static func redacting(_ raw: String) -> String {
        removingPEMBlocks(from: raw)
            .split(whereSeparator: \.isNewline)
            .map { line in
                var line = String(line)
                line.unicodeScalars.removeAll { $0.value < 0x20 || $0.value == 0x7F }
                return maskingOpaqueRuns(in: redactingSecretValues(in: redactingURLCredentials(in: line)))
            }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: 系统的错误

    /// `NSError` 对象，以及按系统的约定报出域和代码的类型（`CustomNSError`：`CocoaError`、`POSIXError`、
    /// `URLError` 这些包着系统错误的结构体都是）：`域#代码`。别的返回 nil。
    private static func systemError(_ error: any Error) -> String? {
        // 先看类型再转：在苹果平台上任何错误 `as? NSError` 都转得成，那样分不出谁是系统的错误对象。
        let kind = type(of: error as Any)
        if kind is NSError.Type, let object = (error as Any) as? NSError {
            return "\(object.domain)#\(object.code)"
        }
        guard let bridged = error as? any CustomNSError else { return nil }
        return "\(type(of: bridged).errorDomain)#\(bridged.errorCode)"
    }

    // MARK: 文字

    private static func removingPEMBlocks(from raw: String) -> String {
        var rest = Substring(raw)
        var result = ""
        while let begin = rest.range(of: "-----BEGIN") {
            result += rest[..<begin.lowerBound]
            result += redacted
            // 结尾是 `-----END` 之后的下一个 `-----`。
            guard let end = rest.range(of: "-----END", range: begin.upperBound..<rest.endIndex),
                let close = rest.range(of: "-----", range: end.upperBound..<rest.endIndex)
            else { return result }
            rest = rest[close.upperBound...]
        }
        return result + rest
    }

    /// 值不能进诊断的那些键（ASCII 的 `键=值` / `键: 值` 写法，不分大小写）。按词尾认：`setupPIN`、
    /// `btPin`、`sharedSecret`、`privateKey` 都算。认多了只是多遮一个值。
    /// `ssid`：Wi‑Fi 的名称能看出人在哪，和口令一样不进诊断。
    /// `authorization`、`cookie`、`bearer`：请求头里带凭据的那几样。
    private static let secretKeys = [
        "pin", "password", "passwd", "pass", "pwd", "passcode", "passphrase", "psk", "secret", "token", "key",
        "ltsk", "ltpk", "ssid", "authorization", "cookie", "bearer",
    ]
    /// 这几个键的值是整行的（请求头的写法：`Authorization: Bearer abc`、`Cookie: a=b; c=d`）——值里有空格，
    /// 遮到下一个空白会把凭据留在外面，所以一直遮到行尾。
    private static let wholeLineKeys = ["authorization", "cookie"]
    /// 后面不用 `=` / `:`、隔一个空格就是凭据的词（`Bearer abc`）。
    private static let spacedKeys = ["bearer"]

    private static func endsWithSecretKey(_ loweredWord: String) -> Bool {
        secretKeys.contains { loweredWord.hasSuffix($0) }
    }

    /// `ftp://admin:s3cr3t@host/路径` → `ftp://<redacted>@host/路径`。`://` 之后到下一个空白之前只要有 `@`，
    /// 最后一个 `@` 前面的都不要——口令里自己带 `@`、带 `/` 的也遮全；只有用户名没有口令的照遮。`@` 出现在
    /// 路径、查询里的网址（`http://主机/路径?mail=a@b`）也会从 `://` 遮到那个 `@`：宁可多遮。
    private static func redactingURLCredentials(in line: String) -> String {
        let characters = Array(line)
        let marker = Array("://")
        var result = ""
        var index = 0
        while index < characters.count {
            guard characters[index...].starts(with: marker) else {
                result.append(characters[index])
                index += 1
                continue
            }
            result += "://"
            index += marker.count
            var end = index
            var at: Int?
            while end < characters.count, !characters[end].isWhitespace {
                if characters[end] == "@" { at = end }
                end += 1
            }
            if let at {
                result += redacted
                index = at
            }
        }
        return result
    }

    /// 这个名字的字段，值是不是不能进诊断：名字里任何一段连着的 ASCII 字母以上面那些词结尾就算
    /// （`password`、`setupPIN`、`wifi_password_len`）。
    ///
    /// 「记一笔」的字段是名字和值分开存的：只把值拿去 `redacting(_:)`，它看不到名字，`键=值` 那条规则
    /// 用不上，短的口令就漏过去了。存字段的地方按名字先问这里。认多了只是多遮一个值。
    public static func isSecretKey(_ name: String) -> Bool {
        var word = ""
        for character in name {
            if character.isASCII, character.isLetter {
                word.append(character)
            } else {
                if endsWithSecretKey(word.lowercased()) { return true }
                word = ""
            }
        }
        return endsWithSecretKey(word.lowercased())
    }

    /// `pin=3939`、`Password: abc`、`"pin": "3939"` → `pin=<redacted>`、`Password: <redacted>`、
    /// `"pin": <redacted>`。
    private static func redactingSecretValues(in line: String) -> String {
        let characters = Array(line)
        let marker = Array(redacted)
        var result = ""
        var index = 0
        while index < characters.count {
            // 一个词：连着的 ASCII 字母。
            guard characters[index].isASCII, characters[index].isLetter else {
                result.append(characters[index])
                index += 1
                continue
            }
            var end = index
            while end < characters.count, characters[end].isASCII, characters[end].isLetter { end += 1 }
            let word = String(characters[index..<end])
            result += word
            index = end
            let lowered = word.lowercased()
            guard endsWithSecretKey(lowered) else { continue }
            // 词后面：可有收尾的引号（`"pin": …`），可有空格，然后 `=` 或 `:`，可有空格，然后是值。
            var cursor = index
            if cursor < characters.count, characters[cursor] == "\"" || characters[cursor] == "'" {
                cursor += 1
            }
            let afterWord = cursor
            while cursor < characters.count, characters[cursor] == " " { cursor += 1 }
            if cursor < characters.count, characters[cursor] == "=" || characters[cursor] == ":" {
                cursor += 1
                while cursor < characters.count, characters[cursor] == " " { cursor += 1 }
            } else {
                // `Bearer abc`：没有 `=` / `:`，隔着空格就是值。别的键后面不是 `=` / `:` 就不是键值写法。
                guard spacedKeys.contains(where: lowered.hasSuffix), cursor > afterWord else { continue }
            }
            // 已经遮过的值原样留着：同一段文字过两遍，结果不变。整行都是值的那几个键一直遮到行尾（遮过的再过
            // 一遍，行尾还是那个行尾）。
            let alreadyRedacted = characters[cursor...].starts(with: marker)
            let valueEnd: Int
            if wholeLineKeys.contains(where: lowered.hasSuffix) {
                valueEnd = characters.count
            } else if alreadyRedacted {
                valueEnd = cursor + marker.count
            } else {
                valueEnd = endOfValue(characters, from: cursor)
            }
            guard valueEnd > cursor else { continue }
            result += String(characters[index..<cursor]) + redacted
            index = valueEnd
        }
        return result
    }

    /// 值到哪里为止：带引号的到配对的引号（反斜杠后面的那个字符不算；没有配对的到行尾），不带引号的
    /// 到下一个空白。
    ///
    /// 不带引号的值不在 `,` `;` 和括号那里停：口令自己可以带这些字符，停了就会把后半截留在外面。代价是一串
    /// 不带空白的 `键:值,键:值` 里，从头一个口令样的键起后半截都被遮掉——所以要进诊断的单子不这么写，
    /// 写成 `名字(长度)`（见 `BluetoothProbe.replyFields`）。
    private static func endOfValue(_ characters: [Character], from start: Int) -> Int {
        guard start < characters.count else { return start }
        let quote = characters[start]
        guard quote == "\"" || quote == "'" else {
            var end = start
            while end < characters.count, !characters[end].isWhitespace { end += 1 }
            return end
        }
        var end = start + 1
        while end < characters.count {
            if characters[end] == "\\" {
                end += 2
            } else if characters[end] == quote {
                return end + 1
            } else {
                end += 1
            }
        }
        return characters.count
    }

    /// 一串 `letterRun` 个以上的纯字母是不是一个驼峰写的名字（`parameterSetsChangedWithoutKeyframe`）：按大写字母
    /// 分成的每一段都是 2 到 `hexRun` 个字母（所以开头那一段是小写的、段里只有头一个可以大写），总长不超过 64。
    /// 记录里的固定事件名、类型名是这个样子；随机的字母串凑成这样的可能可以不计（连着两个大写、单个字母的段
    /// 都不行；全是小写的一长串过不了「每段最多 `hexRun` 个」这一条）。
    private static func isCamelCaseName(_ run: String) -> Bool {
        guard run.count <= 64 else { return false }
        var length = 0
        for character in run {
            if character.isUppercase {
                guard (2...hexRun).contains(length) else { return false }
                length = 1
            } else {
                length += 1
            }
        }
        return (2...hexRun).contains(length)
    }

    /// 一串连着的字母、数字和 `+ / _ -` 是不是不透明的数据（密钥、证书、签名、报文的样子）。
    private static func isOpaque(_ run: String) -> Bool {
        // 代号不是：小写的词（或一串数字）用下划线连起来，比如 `certificate_key_mismatch`。诊断靠这些代号
        // 认原因，不能因为它长就遮掉。随机数据凑成这个样子的可能可以不计。
        let words = run.split(separator: "_", omittingEmptySubsequences: false)
        let codeName =
            words.count > 1
            && words.allSatisfy { word in
                !word.isEmpty && word.count <= hexRun
                    && (word.allSatisfy(\.isLowercase) || word.allSatisfy(\.isNumber))
            }
        if codeName { return false }
        if run.count >= hexRun, run.allSatisfy(\.isHexDigit) { return true }
        if run.count >= base64Run, !run.allSatisfy(\.isLetter) { return true }
        // 32 个以上的纯字母：是个驼峰写的名字就留着（固定的事件名有这么长的），别的照遮。
        return run.count >= letterRun && !isCamelCaseName(run)
    }

    private static func maskingOpaqueRuns(in line: String) -> String {
        var result = ""
        var run = ""
        func flush() {
            guard !run.isEmpty else { return }
            result += isOpaque(run) ? "…(\(run.count))" : run
            run = ""
        }
        for character in line {
            // `=` 不算在串里：它是 `键=值` 的分隔，算进去会把键和值连成一串（Base64 末尾补的 `=` 留在外面）。
            if character.isASCII, character.isLetter || character.isNumber || "+/_-".contains(character) {
                run.append(character)
            } else {
                flush()
                result.append(character)
            }
        }
        flush()
        return result
    }

    // MARK: 我们自己的错误

    private static func describe(_ value: Any, depth: Int) -> String {
        // 错误（最外面那个，和它里面带着的）先按系统的错误认。
        if let error = value as? any Error {
            if let system = systemError(error) { return system }
            if error is DecodingError || error is EncodingError {
                let name = typeName(type(of: error))
                return "\(name).\(Mirror(reflecting: error).children.first?.label ?? "?")"
            }
        }
        switch value {
        case let number as any BinaryInteger: return "\(number)"
        case let flag as Bool: return "\(flag)"
        case let number as Double: return "\(number)"
        case let number as Float: return "\(number)"
        case let string as String: return text(string)
        case let bytes as Data: return "<\(bytes.count) 字节>"
        default: break
        }
        let name = typeName(type(of: value))
        // 类的实例不往里看（里面可能拿着密钥、缓存）。`NSData` 到不了这里：上面按 `Data` 认走了。
        if type(of: value) is AnyClass { return name }
        guard depth < maxDepth else { return name }
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional:
            guard let wrapped = mirror.children.first?.value else { return "nil" }
            return describe(wrapped, depth: depth)
        case .enum:
            // 不带东西的 case：`String(describing:)` 给的是 case 名（类型自己写了说明的话是那句说明，
            // 照文字的规矩处理）。
            guard let payload = mirror.children.first else { return "\(name).\(text("\(value)"))" }
            let label = payload.label ?? "?"
            return "\(name).\(label)(\(fields(of: payload.value, depth: depth + 1)))"
        case .struct:
            return "\(name)(\(labeled(mirror.children, depth: depth + 1)))"
        case .tuple:
            return labeled(mirror.children, depth: depth)
        case .collection, .set, .dictionary:
            return "<\(mirror.children.count) 项>"
        default:
            return name
        }
    }

    /// 类型的名字：带上它外面的类型，不带模块名——好几个类型里都有叫 `Failure` 的错误，光写 `Failure`
    /// 分不出是谁的。泛型和认不出形状的照短名写。
    static func typeName(_ type: Any.Type) -> String {
        let short = String(describing: type)
        var full = String(reflecting: type)
        guard !full.contains("<") else { return short }
        // 扩展里声明的类型：`(extension in 模块):模块.外面.里面`。
        if full.hasPrefix("("), let colon = full.range(of: "):") { full = String(full[colon.upperBound...]) }
        // 私有的、写在函数里的类型，名字中间夹着 `(unknown context at $…)` 这样的段：去掉。
        let parts = full.split(separator: ".").filter { !$0.hasPrefix("(") }
        let identifiers = parts.allSatisfy { part in
            part.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
        }
        guard parts.count > 1, identifiers else { return short }
        return parts.dropFirst().joined(separator: ".")
    }

    /// 一个 case 带的东西：带了几样（元组）就逐样写，只带一样就直接写它。
    private static func fields(of value: Any, depth: Int) -> String {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .tuple else { return describe(value, depth: depth) }
        return labeled(mirror.children, depth: depth)
    }

    /// `名字: 值, …`；没有名字的（元组里不带标签的那几样）只写值。
    private static func labeled(_ children: Mirror.Children, depth: Int) -> String {
        children.map { child in
            let rendered = describe(child.value, depth: depth)
            guard let label = child.label, !label.hasPrefix(".") else { return rendered }
            return "\(label): \(rendered)"
        }.joined(separator: ", ")
    }
}
