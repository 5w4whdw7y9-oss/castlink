import CastLinkPorts
import Foundation
import XCTest

/// 写进记录的字段名不能撞上去敏认的「口令样的名字」。
///
/// 「记一笔」的字段是名字和值分开存的。落盘前按名字问 `ErrorDigest.isSecretKey`：名字里任何一段连着的字母以
/// `key`、`pass`、`pin`、`token`、`ssid` 这类词结尾，值就整个换成 `<redacted>`。新加一个字段正好叫 `hardKey`、
/// `bypass`、`wifi_pin`，它的值在记录里就悄悄没了——不报错，读记录的人只看到「已遮」，要等真出了事才发现。
///
/// 这里把源码里写得出来的字段名扫一遍，撞上的当场红：给字段换个名字；真是有意让它被遮的，登记在 `masked` 里并
/// 写明原因。不为它放松去敏——那一道是兜底，分不出一个值是计数还是口令。
///
/// 扫的是源码文字，认六种写法（见 `Scan`）；名字是拼出来的、经变量传的扫不到。
final class DiagnosticFieldNamesTests: XCTestCase {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// 有意让它被遮的字段：「源码路径 名字」和原因。空挂着的（源码里已经没有了）也算错。
    private static let masked: [String: String] = [
        "Sources/CastLinkPorts/BluetoothProbe.swift ssid": "网名不进文件：源头留着这一项的名字，值在落盘前整个被遮"
    ]

    func testNoRecordedFieldNameIsMistakenForASecret() throws {
        let scan = try Scan()
        var found: [Scan.Found] = []
        var files = 0
        for top in ["Sources", "App"] {
            let base = Self.repository.appendingPathComponent(top)
            let walker = try XCTUnwrap(
                FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
            for case let url as URL in walker where url.pathExtension == "swift" {
                files += 1
                let path = String(url.path.dropFirst(Self.repository.path.count + 1))
                found += scan.fieldNames(in: try String(contentsOf: url, encoding: .utf8), path: path)
            }
        }
        // 扫不到东西不算过：源码没找着、写法全变了，都要当场知道。
        XCTAssertGreaterThan(files, 200, "没找到源码")
        let names = Set(found.map(\.name))
        XCTAssertGreaterThan(names.count, 300, "扫到的字段名太少，写法是不是变了")
        for known in ["peer", "state", "heldMs", "afterMs", "willTerminate"] {
            XCTAssertTrue(names.contains(known), known)
        }

        let secret = found.filter { ErrorDigest.isSecretKey($0.name) }
        let unexpected = secret.filter { Self.masked["\($0.path) \($0.name)"] == nil }
        XCTAssertTrue(
            unexpected.isEmpty,
            """

            这 \(unexpected.count) 个字段名会被落盘前的去敏当成口令样的名字，值在记录里只剩 <redacted>：
            \(unexpected.map { "  \($0.path):\($0.line)  \($0.name)" }.joined(separator: "\n"))
            给字段换个名字（名字里任何一段字母不要以 key、pass、pin、token、secret、ssid 这类词结尾）。
            真是有意让它被遮的，登记在 DiagnosticFieldNamesTests.masked 里并写明原因。
            """)
        let stale = Self.masked.keys.filter { key in !secret.contains { "\($0.path) \($0.name)" == key } }
        XCTAssertEqual(stale.sorted(), [], "登记着有意被遮、源码里已经没有的字段：从 masked 里删掉")
    }

    /// 六种写法各认得出来；注释里的、不是字段的不算。
    func testTheScanSeesEveryWayAFieldIsWritten() throws {
        let sample = """
            notes.note("a.topic", ["hardKey": "1", "n": "\\(number)"])
            runtime.note(Self.topic, [
                "bypass": value, "inner": describe(["notAField": 1]),
            ])
            fields.append(DiagnosticNote.Field("aPin", "x"))
            let one = Note.Field(name: "bToken", value: "x")
            var all: [DiagnosticNote.Field] = [.init("cSecret", "x"), .init("state", "kept")]
            let named: [Note.Field] = [.init(name: "gPasscode", value: number), .init(name: "last", value: number)]
            add("dPass", info.value)
            fields["eSsid"] = "x"
            return [("fKey", "\\(width)"), ("codec", "h264")]
            // notes.note("a.topic", ["commentKey": "不算"])
            let plain = ["password": "不是记录"]
            """
        let found = try Scan().fieldNames(in: sample, path: "sample.swift")
        XCTAssertEqual(
            found.map(\.name).sorted(),
            [
                "aPin", "bToken", "bypass", "cSecret", "codec", "dPass", "eSsid", "fKey", "gPasscode",
                "hardKey",
                "inner", "last", "n", "notAField", "state",
            ])
        XCTAssertEqual(found.first { $0.name == "bypass" }?.line, 3)
        XCTAssertEqual(found.first { $0.name == "eSsid" }?.line, 10)
        XCTAssertEqual(
            found.filter { ErrorDigest.isSecretKey($0.name) }.map(\.name).sorted(),
            ["aPin", "bToken", "bypass", "cSecret", "dPass", "eSsid", "fKey", "gPasscode", "hardKey"])
    }
}

/// 从源码文字里找写进记录的字段名。
private struct Scan {
    struct Found: Hashable {
        let path: String
        let line: Int
        let name: String
    }

    /// `note(` 这一下；它括号里字典字面量的键就是字段名。
    private let noteCall: NSRegularExpression
    private let key: NSRegularExpression
    /// 别的五种写法：`Field("名字"` / `Field(name: "名字"`、`.init("名字",` / `.init(name: "名字",`、`add("名字",`、
    /// `fields["名字"] =`、`("名字", "…")`。
    private let patterns: [NSRegularExpression]

    init() throws {
        let name = #""([A-Za-z][A-Za-z0-9_.]*)""#
        noteCall = try NSRegularExpression(pattern: #"\bnote\("#)
        key = try NSRegularExpression(pattern: name + #"\s*:"#)
        patterns = try [
            #"\bField\(\s*(?:name:\s*)?"# + name,
            #"\.init\(\s*(?:name:\s*)?"# + name + #"\s*,"#,
            #"\badd\(\s*"# + name + #"\s*,"#,
            #"\b[fF]ields\["# + name + #"\]\s*="#,
            #"\(\s*"# + name + #"\s*,\s*""#,
        ].map { try NSRegularExpression(pattern: $0) }
    }

    func fieldNames(in text: String, path: String) -> [Found] {
        // 整行的注释不算代码：注释里举的例子不是写进记录的字段。行数不变。
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.drop { $0 == " " || $0 == "\t" }.hasPrefix("//") ? "" : String($0) }
            .joined(separator: "\n")
        let whole = code as NSString
        var found: [Found] = []
        func add(_ match: NSTextCheckingResult) {
            let range = match.range(at: 1)
            let line = whole.substring(to: range.location).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
            let one = Found(path: path, line: line, name: whole.substring(with: range))
            // 同一处可能被两种写法都认到（`.init("名字", "值")` 也是一对带引号的）：只算一次。
            if !found.contains(one) { found.append(one) }
        }
        let everything = NSRange(location: 0, length: whole.length)
        for call in noteCall.matches(in: code, range: everything) {
            let start = call.range.upperBound
            let inside = NSRange(location: start, length: Self.closing(of: whole, from: start))
            key.matches(in: code, range: inside).forEach(add)
        }
        for pattern in patterns { pattern.matches(in: code, range: everything).forEach(add) }
        return found.sorted { ($0.line, $0.name) < ($1.line, $1.name) }
    }

    /// 从左括号后面起到配对的右括号有多长（字符串里的括号不算；找不到配对的最多看 4000 个字符）。
    private static func closing(of text: NSString, from start: Int) -> Int {
        let (quote, backslash, open, close) = (UInt16(0x22), UInt16(0x5C), UInt16(0x28), UInt16(0x29))
        var depth = 1
        var inString = false
        var index = start
        let end = min(text.length, start + 4000)
        while index < end, depth > 0 {
            let unit = text.character(at: index)
            if inString {
                if unit == backslash { index += 1 } else if unit == quote { inString = false }
            } else if unit == quote {
                inString = true
            } else if unit == open {
                depth += 1
            } else if unit == close {
                depth -= 1
            }
            index += 1
        }
        return index - start
    }
}
