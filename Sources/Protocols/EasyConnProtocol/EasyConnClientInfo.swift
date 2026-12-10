import CastLinkCore
import Crypto
import Foundation

/// 车机能力信息（`0x10010` 的 JSON body）。全部字段可缺省，未知字段忽略——
/// 不同车机/版本差异很大，解析必须宽容。
public struct EasyConnClientInfo: Equatable, Sendable {
    public var huid: String?
    public var huName: String?
    public var uuid: String?
    public var carBrand: String?
    public var carModel: String?
    public var btName: String?
    public var btAddress: String?
    public var btPin: String?
    public var screenType: Int?
    public var dpi: Int?
    public var sdkVersion: String?
    /// 判活超时基准（单位以真机为准，原样透传）。
    public var socketTimeoutPeriod: Int?
    public var socketTimeoutPeriodWifi: Int?
    public var supportHID: Bool?
    public var supportScreenTouch: Bool?
    public var supportMic: Bool?
    /// 车机投屏应用的包名、版本名、版本号（`package_name` / `version_name` / `version_code`）。
    /// 版本号有的版本写成数字、有的写成文字，一律当文字留着。
    public var appPackage: String?
    public var appVersion: String?
    public var appBuild: String?
    /// 渠道与变体（`channel` / `flavor`）：同一个应用给不同车厂出的版本靠它们区分。
    public var channel: String?
    public var flavor: String?
    public var pxcVersion: String?
    public var productType: String?
    /// 车机说它支不支持「画面的口断了只重建画面」（`supportMirrorReconnect`）。
    public var supportMirrorReconnect: Bool?
    /// 车机说它要不要手机帮它对时（`supportSyncCorrectTime`）。我们不响应时间同步请求（`0x10450`），
    /// 这一项仅记录供诊断观测。
    public var supportSyncCorrectTime: Bool?

    public init() {}

    /// 宽容解析：非 JSON/非字典抛错；字段类型不符按缺省处理。
    public static func parse(_ body: Data) throws -> EasyConnClientInfo {
        guard let object = try? JSONSerialization.jsonObject(with: body),
            let dict = object as? [String: Any]
        else {
            throw ProtocolError.malformed("clientInfo 非法 JSON")
        }
        func string(_ key: String) -> String? {
            if let value = dict[key] as? String, !value.isEmpty { return value }
            return nil
        }
        func int(_ key: String) -> Int? {
            (dict[key] as? NSNumber)?.intValue
        }
        /// 文字或数字都收，数字转成文字。
        func text(_ key: String) -> String? {
            if let value = string(key) { return value }
            if let number = dict[key] as? NSNumber { return number.stringValue }
            return nil
        }
        func bool(_ key: String) -> Bool? {
            if let number = dict[key] as? NSNumber { return number.boolValue }
            return nil
        }
        var info = EasyConnClientInfo()
        info.huid = string("HUID")
        info.huName = string("HUName")
        info.uuid = string("uuid")
        info.carBrand = string("carBrand")
        info.carModel = string("carModel")
        info.btName = string("btName")
        info.btAddress = string("btAddress")
        info.btPin = string("btPin")
        info.screenType = int("screenType")
        info.dpi = int("dpi")
        info.sdkVersion = string("sdkVersion")
        info.socketTimeoutPeriod = int("socketTimeoutPeriod")
        info.socketTimeoutPeriodWifi = int("socketTimeoutPeriodWifi")
        info.supportHID = bool("supportHID")
        info.supportScreenTouch = bool("supportScreenTouch")
        info.supportMic = bool("supportMic")
        info.appPackage = string("package_name")
        info.appVersion = text("version_name")
        info.appBuild = text("version_code")
        info.channel = text("channel")
        info.flavor = text("flavor")
        info.pxcVersion = text("pxcVersion")
        info.productType = text("productType")
        info.supportMirrorReconnect = bool("supportMirrorReconnect")
        info.supportSyncCorrectTime = bool("supportSyncCorrectTime")
        return info
    }

    /// 车机在会话里报的编号，和它在局域网上宣告的那个编号放在一起看的结果。只有结果——两头的原文、算出来的
    /// 摘要都不带出去。
    public struct IdentityCheck: Equatable, Sendable {
        public enum Verdict: String, Sendable {
            /// 报的编号算出的摘要，和宣告的那个一字不差。
            case same
            case different
            /// 这台车机在局域网上没宣告编号（手填地址连的、扫描到的也是）。
            case notAnnounced = "not_announced"
            /// 会话里没报编号（没有这一项，或者是空的）。
            case notReported = "not_reported"
        }

        public var verdict: Verdict
        /// 会话里报的那个编号有多少个字节；没报为 nil。
        public var reportedBytes: Int?
        /// 对不上时多看的三样：报的原文和宣告的相等吗、不分大小写相等吗、摘要和宣告的不分大小写相等吗。
        /// 对得上、缺一头的时候为 nil。
        public var rawEqual: Bool?
        public var rawEqualIgnoringCase: Bool?
        public var digestEqualIgnoringCase: Bool?

        public init(
            verdict: Verdict, reportedBytes: Int? = nil, rawEqual: Bool? = nil,
            rawEqualIgnoringCase: Bool? = nil, digestEqualIgnoringCase: Bool? = nil
        ) {
            self.verdict = verdict
            self.reportedBytes = reportedBytes
            self.rawEqual = rawEqual
            self.rawEqualIgnoringCase = rawEqualIgnoringCase
            self.digestEqualIgnoringCase = digestEqualIgnoringCase
        }
    }

    /// 会话里报的编号（`huid`）照它在局域网上宣告的那个样子：编号的小写十六进制摘要。没报为 nil。
    ///
    /// 实车上对过（同一台车 3 回都是 `identity=same`）：车机宣告里带的那一串就是它。所以车机
    /// 没宣告、是试连到的那一回，握手里报的编号照这样算出来就是它在网络上的身份（`SinkSession.receiverIdentity`）。
    public var identityAsAnnounced: String? {
        guard let reported = huid, !reported.isEmpty else { return nil }
        return Insecure.MD5.hash(data: Data(reported.utf8)).map { byte -> String in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }.joined()
    }

    /// 会话里报的编号（`huid`）对着局域网上宣告的那个（`announced`）看一遍：把报的编号算成小写十六进制的
    /// 摘要，看和宣告的是不是同一串。**只是记下来好核对**——两头是不是这层关系还没有在车上对过，不拿结果做
    /// 任何事。
    public func identityCheck(against announced: String?) -> IdentityCheck {
        guard let reported = huid, !reported.isEmpty, let digest = identityAsAnnounced else {
            return IdentityCheck(verdict: .notReported)
        }
        let bytes = reported.utf8.count
        guard let announced, !announced.isEmpty else {
            return IdentityCheck(verdict: .notAnnounced, reportedBytes: bytes)
        }
        if digest == announced { return IdentityCheck(verdict: .same, reportedBytes: bytes) }
        return IdentityCheck(
            verdict: .different, reportedBytes: bytes, rawEqual: reported == announced,
            rawEqualIgnoringCase: reported.lowercased() == announced.lowercased(),
            digestEqualIgnoringCase: digest == announced.lowercased())
    }
}
