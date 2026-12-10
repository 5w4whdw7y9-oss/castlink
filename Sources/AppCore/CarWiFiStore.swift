/// 车载界面请手机来连时要带上的 Wi‑Fi 名称和密码：不带手机就不来连（真机上验出来的）。**每台接收端
/// 各记各的**：在家投测试台用的是家里的 Wi‑Fi，上车用的是车机热点，只有一份的时候
/// 换个地方就得改一遍，改错了手机会被带离现在的网络（实车上出过）。
///
/// - 按 `ReceiverInterfaceSize.key` 查（协议加稳定身份；没有稳定身份的同一种协议共用一份），和画面尺寸、帧率
///   那两样同一个键。
/// - **这一台没记过就是没有**：不拿别的接收端的去试。发请求的那一刻读 `credentials(for:)`，读到 nil 就不带。
/// - 名称和密码都只存在这台手机上（钥匙串，仅本机、不同步），不进 `CastSettings`、快照、诊断和导出；
///   键跟它们存在一起，也不出钥匙串。界面平常只读 `summaries()`：名称和「有没有密码」。
///   **只有一处把密码读出来**：用户打开这一台的热点表单时，表单把存着的密码放进密码栏（遮着，点眼睛能看、能改
///   ——热点密码对用户自己不算机密），读的是 `credentials(for:)`。读出来的只在
///   表单里，表单收起就没了；照旧不进快照、诊断和导出。
public protocol CarWiFiStore: Sendable {
    /// 每台接收端存着的名称和「有没有密码」；一台都没存过、或读不出来时为空。
    func summaries() async -> [String: CarWiFiSummary]
    /// 这台接收端发请求时带的那一组；这一台没存过为 nil。
    func credentials(for receiver: String) async throws -> CarWiFiCredentials?
    /// - Parameter password: nil 表示密码不动（这一台没存过时按开放网络）；空串表示开放网络，删掉存着的密码。
    func save(networkName: String, password: String?, for receiver: String) async throws
    /// 忘掉这一台的。本来就没有也算成功。
    func clear(for receiver: String) async throws
}

public struct CarWiFiSummary: Sendable, Equatable {
    public let networkName: String
    public let hasPassword: Bool

    public init(networkName: String, hasPassword: Bool) {
        self.networkName = networkName
        self.hasPassword = hasPassword
    }
}

public struct CarWiFiCredentials: Sendable, Equatable {
    public let networkName: String
    /// 开放网络为空串。
    public let password: String

    public init(networkName: String, password: String) {
        self.networkName = networkName
        self.password = password
    }

    var summary: CarWiFiSummary { CarWiFiSummary(networkName: networkName, hasPassword: !password.isEmpty) }

    /// 新的连接流程里算不算「这台车机名下存着热点」：带着密码才算。密码空着存的带出去系统不认，控制器照「没存」
    /// 办——每次点了都经蓝牙向车机要。控制器（`CarWiFiForCast.hotspotFlow`）和界面（`CarWiFiSummary.countsAsOnRecord`）
    /// 问的是同一句。
    public var countsAsOnRecord: Bool { summary.countsAsOnRecord }
}

extension CarWiFiSummary {
    /// 见 `CarWiFiCredentials.countsAsOnRecord`：带着密码才算存着。界面拿它定「填写热点名称和密码」给不给——
    /// 只存了名称的，控制器每次都去蓝牙要，要不到时手填正是出路，那个按钮不能拿掉。
    public var countsAsOnRecord: Bool { hasPassword }
}

/// 打印、`dump`、调试器里都不出名称和密码，只说有没有密码。
extension CarWiFiCredentials: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "CarWiFiCredentials(password: \(password.isEmpty ? "none" : "set"))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// 只在内存里：演示世界、预览和用例用（用例不碰本机钥匙串）。
public actor InMemoryCarWiFiStore: CarWiFiStore {
    private var stored: [String: CarWiFiCredentials]

    /// - Parameter stored: 一开始每台接收端名下存着的。
    public init(_ stored: [String: CarWiFiCredentials] = [:]) {
        self.stored = stored
    }

    public func summaries() -> [String: CarWiFiSummary] {
        stored.mapValues(\.summary)
    }

    public func credentials(for receiver: String) -> CarWiFiCredentials? {
        stored[receiver]
    }

    public func save(networkName: String, password: String?, for receiver: String) {
        let kept = stored[receiver]?.password
        stored[receiver] = CarWiFiCredentials(networkName: networkName, password: password ?? kept ?? "")
    }

    public func clear(for receiver: String) {
        stored[receiver] = nil
    }
}
