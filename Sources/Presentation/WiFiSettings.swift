import CastLinkAppCore
import CastLinkCore

/// 车机热点与浏览器投屏 Wi‑Fi 表单正在填的内容。
public struct WiFiForm: Equatable, Sendable {
    public var networkName: String
    /// 打开时带着存着的密码（遮着，点眼睛能看、能改）；存着的那一份这一刻读不出来时是空的。
    public var password: String

    public init(networkName: String = "", password: String = "") {
        self.networkName = networkName
        self.password = password
    }

    /// 打开表单时：名称填上存着的；密码填上存着的那一个（默认遮掩，点眼睛可查看）。`password` 给 nil 是没读出来（钥匙串这一刻读不了）或者没存过：密码栏空着。
    public init(_ saved: CarWiFiSummary?, password: String? = nil) {
        self.init(networkName: saved?.networkName ?? "", password: saved == nil ? "" : password ?? "")
    }
}

/// 填的哪里不对。和协议层 `IAP2WiFiParameters` 的校验一致（名称 1–32 字节，密码为空或 8–63 字节，都不含 \0），
/// 这里先拦下，不等发请求时才失败。
public enum WiFiProblem: Equatable, Sendable {
    case nameTooLong
    case passwordTooShort
    case passwordTooLong
    case invalidCharacter
    case saveFailed
    /// 名称里有弯引号或长破折号：系统的「智能标点」会把打的直引号、两个减号换成它们（关自动纠错管不到），
    /// 名称差一个字符手机就不来连。只提醒、照样能存：苹果设备默认的热点名里本来就是弯引号。
    case smartPunctuation
    /// 名称的开头或末尾有空白：点键盘上的联想词时系统会在后面补一个空格，看不出来；手机是按字节比名称的，
    /// 多这一个空格就不来连，样子和没填一样，事后从诊断里也查不出（名称不进诊断）。只提醒、照样能存：
    /// 名称真以空格结尾的网络是有的。
    case edgeWhitespace
    /// 要存的这个网络没有密码：换了名称或头一次填、密码栏空着。若误将有密码的车机热点存成开放网络，
    /// 系统按「无密码」去连会连不回来。只提醒、照样能存：没有密码的网络是有的。
    case noPassword
}

public struct WiFiSection: Equatable, Sendable {
    /// 交给 `CarWiFiStore.save(networkName:password:)` 的两个参数。
    public struct Save: Equatable, Sendable {
        public let networkName: String
        /// nil：密码不动（名称没改、密码栏空着）。
        public let password: String?

        public init(networkName: String, password: String?) {
            self.networkName = networkName
            self.password = password
        }
    }

    public let title: String
    public let nameLabel: String
    public let namePlaceholder: String
    public let passwordLabel: String
    public let passwordPlaceholder: String
    public let problem: String?
    /// 能保存时是要存的那一组；没改、没填名称或填的不对时为 nil。
    public let save: Save?
    public let saveTitle: String
    /// 存过时才有。
    public let clearTitle: String?
    public let clearMessage: String
    public let footer: String
}

/// 「添加车机」的表单（`CastPresentation.addCarSection`）：手填一台没用过的车机的热点名称和密码，点「开始投屏」
/// 由控制器带着去连、在那张网上找到车机就投（`CastController.castToANewCar`）。两栏的样子和校验照热点那张
/// 表单；这里什么都不存——找到车机之后由控制器记到它名下。
public struct AddCarSection: Equatable, Sendable {
    public let title: String
    public let nameLabel: String
    public let namePlaceholder: String
    public let passwordLabel: String
    public let passwordPlaceholder: String
    /// 填的哪里不对（太长、太短、带不认的字符），或者只是提醒（名称首尾有空白、带弯引号）。
    public let problem: String?
    public let footer: String
    public let submitTitle: String
    /// 点得了时是要交给控制器的那一组；没填齐、填的不对时为 nil。
    public let submit: WiFiForm?
}

/// 「添加车机」交给控制器的那一组（`CastPresentation.newCarRequest`）。
public struct NewCarRequest: Equatable, Sendable {
    /// 找到车机之前，清单里那一行先叫什么。不用填的热点名称：接收端的名字会写进诊断记录和投屏记录，Wi‑Fi 的
    /// 名称不进那两处。
    public let name: String
    /// 带着去连的那个热点。
    public let wifi: CarWiFiCredentials
}

/// 「Wi‑Fi」那一行：右边是这一台记着的名称，没记时「未设置」；点开是填写的表单（`wifiSection`）。
/// 每台接收端各记一份，在各自详情页里查看与修改。
public struct WiFiRow: Equatable, Sendable {
    public let title: String
    public let value: String
    /// 管的是哪一台，也是表单的标题（`CastCopy.wifiTitle(for:)`）。
    public let receiver: String
    /// 存、清的时候交给 `CarWiFiStore` 的键（`CastPresentation.wifiKey(for:)`）。
    public let receiverKey: String
    /// 这一行点不点得开表单（`CastPresentation.keepsSettings(of:)`）：这一台名下什么都不记时置灰——填了也存不下。
    public let isEditable: Bool
}

/// 浏览器那一项详情里的独立「投屏 Wi‑Fi」分组（`CastPresentation.browserWiFiDetail`）：
/// 名称一行（点开 `WiFiEditorSheet`）、密码一行（已保存密码时默认遮掩，右侧眼睛只在当前页原地显隐，
/// 明文不进快照与诊断）；已保存时另带独立红色的「清除投屏 Wi‑Fi 信息」按钮与确认框。
/// 注：来源 / 时间那行小字暂未画（`CarWiFiSummary` 尚无来源与时间戳字段，待存储层补齐后接入）。
public struct BrowserWiFiDetail: Equatable, Sendable {
    public enum PasswordState: Equatable, Sendable {
        /// 尚未保存投屏 Wi‑Fi（名称、密码两行均显示「未设置」，点击打开表单）。
        case notSet
        /// 已保存为无密码的开放网络（密码行显示「无」，点击打开表单可补填密码）。
        case openNetwork
        /// 已保存密码（默认遮掩，点眼睛只在当前页原地显隐，离开页面即复原）。
        case saved
    }

    public static let maskedPasswordDots = "••••••••••••"

    public let header: String
    public let nameLabel: String
    public let nameValue: String
    public let passwordLabel: String
    public let passwordState: PasswordState
    public let maskedPasswordValue: String
    /// 存、清与读密码时交给 `CarWiFiStore` 的键（浏览器为 `"browser.receiver|"`，与老版本一致）。
    public let receiverKey: String
    public let receiverName: String
    /// 已保存时为「清除投屏 Wi‑Fi 信息」；未保存时为 nil。
    public let clearTitle: String?
    public let clearMessage: String
    public let isEditable: Bool
}

/// 带着网络名称：打印、`dump`、调试器里都不出名称（名称与密码均不进诊断）。
extension BrowserWiFiDetail: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "BrowserWiFiDetail(password: \(passwordState))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// 那一行带着名称：打印、`dump`、调试器里都不出名称（名称也不进诊断）。
extension WiFiRow: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "WiFiRow" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// 正在填的和要存的都带着密码：打印、`dump`、调试器里都不出名称和密码。
extension WiFiForm: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "WiFiForm(password: \(password.isEmpty ? "none" : "typed"))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

extension WiFiSection.Save: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "WiFiSection.Save(password: \(password.map { $0.isEmpty ? "none" : "set" } ?? "unchanged"))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

extension CastPresentation {
    /// 详情「车载界面」那一组里这一台的那一行；内容源不是车载界面时没有（不带 Wi‑Fi）。
    /// 车机浏览器的「投屏 Wi‑Fi」单独成组展示（见 `browserWiFiDetail`），不再混在「车载界面」这一组里。
    public func receiverWiFi(
        of peer: DiscoveredPeer, in snapshot: CastSnapshot, savedWiFi: [String: CarWiFiSummary]
    ) -> WiFiRow? {
        guard snapshot.selectedSource?.isInCarInterface == true else { return nil }
        guard ReceiverStyle.of(peer.sinkID).group != .web else { return nil }
        // 蓝牙那一组暂定的那一台（还没认出是哪台车）没有这一行：它没有身份，存进去只会落到没有身份的那几种
        // 接收端共用的那一把键上，这台车用不上（它下次还是经蓝牙向车机要），等于白填。认得出它背后是哪一台的，
        // 界面拿来问的是那一台（`settingsCar(about:in:)`），照常给。
        guard !(peer.origin == .bluetooth && peer.identity == nil) else { return nil }
        return wifiRow(of: peer, in: snapshot, savedWiFi: savedWiFi)
    }

    /// 浏览器那一项详情里的独立「投屏 Wi‑Fi」分组；非浏览器接收端或内容源不是车载界面时为 nil。
    /// 存储键沿用 `Self.wifiKey(for: peer)`（`"browser.receiver|"`），升级后老版本已保存的名称与密码仍在。
    public func browserWiFiDetail(
        of peer: DiscoveredPeer, in snapshot: CastSnapshot, savedWiFi: [String: CarWiFiSummary]
    ) -> BrowserWiFiDetail? {
        guard snapshot.selectedSource?.isInCarInterface == true,
            ReceiverStyle.of(peer.sinkID).group == .web
        else { return nil }
        let key = Self.wifiKey(for: peer)
        let saved = savedWiFi[key]
        let passwordState: BrowserWiFiDetail.PasswordState
        let maskedValue: String
        if let saved {
            if saved.hasPassword {
                passwordState = .saved
                maskedValue = BrowserWiFiDetail.maskedPasswordDots
            } else {
                passwordState = .openNetwork
                maskedValue = copy.noneYet
            }
        } else {
            passwordState = .notSet
            maskedValue = copy.wifiNotSet
        }
        return BrowserWiFiDetail(
            header: copy.browserWiFi,
            nameLabel: copy.wifiName,
            nameValue: saved?.networkName ?? copy.wifiNotSet,
            passwordLabel: copy.wifiPassword,
            passwordState: passwordState,
            maskedPasswordValue: maskedValue,
            receiverKey: key,
            receiverName: displayName(of: peer),
            clearTitle: saved == nil ? nil : copy.browserWiFiClear,
            clearMessage: copy.browserWiFiClearMessage,
            isEditable: Self.keepsSettings(of: peer))
    }

    /// 浏览器详情页密码行当前显示的文字：默认遮掩，仅在用户于当前页点眼睛且成功读到密码时显示明文；
    /// 离开页面、关闭眼睛或读不到密码时一律回退到遮掩文字。
    public static func displayedBrowserWiFiPassword(
        _ detail: BrowserWiFiDetail, revealed: Bool, loadedPassword: String?
    ) -> String {
        guard detail.passwordState == .saved, revealed, let loadedPassword, !loadedPassword.isEmpty else {
            return detail.maskedPasswordValue
        }
        return loadedPassword
    }

    private func wifiRow(
        of peer: DiscoveredPeer, in snapshot: CastSnapshot, savedWiFi: [String: CarWiFiSummary]
    ) -> WiFiRow {
        let key = Self.wifiKey(for: peer)
        let forBrowser = ReceiverStyle.of(peer.sinkID).group == .web
        // 没存着的两种说法：没用过的车机「未设置」；用过的（投成过）说没存、手机自己会连——它是手机自己连着
        // 那张网时投成的，App 没拿到过名称和密码。
        let used =
            Self.keepsSettings(of: peer)
            && ((snapshot.lastReceiver?.matches(peer) ?? false)
                || snapshot.cars.contains { $0.remembered && $0.settingsKey == key })
        let missing = used && !forBrowser ? copy.wifiNotSavedPhoneJoins : copy.wifiNotSet
        return WiFiRow(
            title: forBrowser ? copy.browserWiFi : copy.wifi,
            value: savedWiFi[key]?.networkName ?? missing,
            receiver: displayName(of: peer), receiverKey: key, isEditable: Self.keepsSettings(of: peer))
    }

    /// - Parameters:
    ///   - saved: 存着的名称和「有没有密码」。
    ///   - savedPassword: 打开表单时读出来、放进了密码栏的那个密码（没有密码的网络是空串）。给了的话密码栏里
    ///     是什么就存什么：没动过不算改了，清空就是按没有密码的网络存。nil 是没读出来（或者没存过）：照老规矩，
    ///     名称没改、密码栏空着算「密码不动」，占位写「已保存」。
    ///   - saveFailed: 上一次保存没成功（改了内容之后这一句就不再说）。
    ///   - receiver: 填的是哪一台（写在标题上）；不知道时标题就是「车机热点」。
    ///   - thenCasts: 存好就接着投这一台（从首页、详情的「设置车机热点」「修改车机热点」点进来的）：右上角的按钮写
    ///     「保存并投屏」；从详情里「车机热点」或「投屏 Wi‑Fi」行点进来的只是保存。
    public func wifiSection(
        _ form: WiFiForm, saved: CarWiFiSummary?, savedPassword: String? = nil, saveFailed: Bool = false,
        receiver: String? = nil, thenCasts: Bool = false, forBrowser: Bool = false
    ) -> WiFiSection {
        let sameNetwork = saved?.networkName == form.networkName
        // 存着的密码已经在密码栏里了：栏里空着就是用户把它删了，不是「不动」
        let loaded = saved != nil && savedPassword != nil
        let keepsPassword = !loaded && sameNetwork && saved?.hasPassword == true && form.password.isEmpty
        let invalid = Self.wifiProblem(form)
        let smartPunctuation = form.networkName.contains { "‘’“”–—".contains($0) }
        let edgeWhitespace =
            form.networkName.first?.isWhitespace == true || form.networkName.last?.isWhitespace == true
        let noPassword = !keepsPassword && form.password.isEmpty && !form.networkName.isEmpty
        let warning: WiFiProblem? =
            edgeWhitespace
            ? .edgeWhitespace : smartPunctuation ? .smartPunctuation : noPassword ? .noPassword : nil
        let problem = invalid ?? (saveFailed ? .saveFailed : nil) ?? warning
        let changed = !sameNetwork || (loaded ? form.password != savedPassword : !form.password.isEmpty)
        let save =
            invalid == nil && !form.networkName.isEmpty && changed
            ? WiFiSection.Save(networkName: form.networkName, password: keepsPassword ? nil : form.password)
            : nil
        let title: String
        if forBrowser {
            title = copy.browserWiFi
        } else {
            title = receiver.map(copy.wifiTitle(for:)) ?? copy.wifi
        }
        return WiFiSection(
            title: title, nameLabel: copy.wifiName,
            namePlaceholder: copy.wifiNameRequired,
            passwordLabel: copy.wifiPassword,
            passwordPlaceholder: keepsPassword
                ? copy.wifiPasswordSaved
                : (forBrowser ? copy.browserWiFiPasswordPlaceholder : copy.wifiPasswordPlaceholder),
            problem: problem.map { forBrowser ? copy.browserWiFiProblem($0) : copy.wifiProblem($0) },
            save: save,
            saveTitle: thenCasts ? copy.wifiSaveAndCast : copy.wifiSave,
            clearTitle: saved == nil ? nil : (forBrowser ? copy.browserWiFiClear : copy.wifiClear),
            clearMessage: forBrowser ? copy.browserWiFiClearMessage : copy.wifiClearMessage,
            footer: forBrowser ? copy.browserWiFiFooter : copy.wifiFooter)
    }

    /// 「添加车机」的表单。**两样都填了才点得了**：没有密码的车机热点这条路不办（控制器不接），所以密码空着时
    /// 按钮不亮、也不提醒「没有密码」——还没填完而已。别的校验和提醒照热点那张表单。
    public func addCarSection(_ form: WiFiForm) -> AddCarSection {
        let invalid = Self.wifiProblem(form)
        let smartPunctuation = form.networkName.contains { "‘’“”–—".contains($0) }
        let edgeWhitespace =
            form.networkName.first?.isWhitespace == true || form.networkName.last?.isWhitespace == true
        let warning: WiFiProblem? =
            edgeWhitespace ? .edgeWhitespace : smartPunctuation ? .smartPunctuation : nil
        let filled = !form.networkName.isEmpty && !form.password.isEmpty
        return AddCarSection(
            title: copy.addCar, nameLabel: copy.wifiName, namePlaceholder: copy.wifiNameRequired,
            passwordLabel: copy.wifiPassword, passwordPlaceholder: copy.wifiPasswordPlaceholder,
            problem: (invalid ?? warning).map(copy.wifiProblem), footer: copy.addCarFooter,
            submitTitle: copy.startCasting, submit: invalid == nil && filled ? form : nil)
    }

    /// 「添加车机」表单里填的那一组，交给控制器时的样子：找到车机之前那一行叫「车机」（和蓝牙里没带名字的
    /// 那一台一个叫法），找到之后换成车机自己的名字。
    public func newCarRequest(_ form: WiFiForm) -> NewCarRequest {
        NewCarRequest(
            name: copy.bluetoothCarUnnamed,
            wifi: CarWiFiCredentials(networkName: form.networkName, password: form.password))
    }

    static func wifiProblem(_ form: WiFiForm) -> WiFiProblem? {
        if form.networkName.contains("\0") || form.password.contains("\0") { return .invalidCharacter }
        if form.networkName.utf8.count > 32 { return .nameTooLong }
        let password = form.password.utf8.count
        if password > 63 { return .passwordTooLong }
        if password > 0 && password < 8 { return .passwordTooShort }
        return nil
    }
}
