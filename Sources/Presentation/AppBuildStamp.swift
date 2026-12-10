import Foundation

/// 这个安装包是哪一笔提交、什么时候编的：设置页「版本」那一行和诊断记录开头显示它，不显示 `0.1.0` 这种
/// 版本号——测试期间一天装好几版，版本号一直不变，说不清手机上是哪一版。
///
/// 两样都是构建时写进 Info.plist 的（`Tools/xcode/build-stamp.sh` 给 `xcodebuild` 的两项构建设置）。
/// 没人给的时候（直接在 Xcode 里点运行）退回原来的「版本号 (构建号)」。
public struct AppBuildStamp: Sendable, Equatable {
    /// Info.plist 里的键。
    public static let commitKey = "CastLinkGitCommit"
    public static let buildTimeKey = "CastLinkBuildTime"

    /// 提交短号；工作区里有没提交的改动时后面带 `+`。没给为 nil。
    public let commit: String?
    /// 编译那台机器的当地时间，「2027-01-15 08:00」。没给为 nil。
    public let builtAt: String?
    /// 原来的「版本号 (构建号)」，如「0.1.0 (1)」。
    public let version: String

    /// - Parameter info: 安装包的 Info.plist（`Bundle.main.infoDictionary`）。
    public init(info: [String: Any]) {
        commit = Self.text(info[Self.commitKey])
        // 构建脚本给的是不带空格的「2027-01-15T08:00」（好在命令行上传），显示时换回空格。
        builtAt = Self.text(info[Self.buildTimeKey])?.replacingOccurrences(of: "T", with: " ")
        let short = Self.text(info["CFBundleShortVersionString"]) ?? "?"
        let build = Self.text(info["CFBundleVersion"]) ?? "?"
        version = "\(short) (\(build))"
    }

    /// 完整的那一行，诊断记录开头用：「a1b2c3d · 2027-01-15 08:00」。只有其中一样时只写那一样；都没有时是版本号。
    public var display: String {
        let parts = [commit, builtAt].compactMap { $0 }
        return parts.isEmpty ? version : parts.joined(separator: " · ")
    }

    /// 设置页「版本」那一行用的短写法：编译时间不带年份，「a1b2c3d · 01-15 08:00」——带年份在那一行里放不下、
    /// 会折成两行（原型里量过）。别的和 `display` 一样。
    public var shortDisplay: String {
        let parts = [commit, builtAt.map(Self.withoutYear)].compactMap { $0 }
        return parts.isEmpty ? version : parts.joined(separator: " · ")
    }

    /// 「2027-01-15 08:00」→「01-15 08:00」。不是「四位数字加一横」开头的原样留着。
    private static func withoutYear(_ time: String) -> String {
        let year = time.prefix(5)
        guard year.count == 5, year.last == "-", year.dropLast().allSatisfy(\.isNumber) else { return time }
        return String(time.dropFirst(5))
    }

    /// 空的、只有空白的、构建设置没被替换掉的（还是 `$(…)` 原样）都当没给。
    private static func text(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }
}
