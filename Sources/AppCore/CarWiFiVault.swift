import CastLinkCore
import CastLinkPorts
import Foundation

/// 存 Wi‑Fi 名称和密码的那一头：一小块字节的读、写、删。
///
/// App 里接钥匙串（仅本机、不同步，组合根接线），用例里接内存里的（用例不碰本机钥匙串）。
/// `read` 只有「没存过」才给 nil；别的读不出来的情况要抛错——给了 nil，「暂时读不到」就会被当成「没存过」。
public struct CarWiFiSecretStorage: Sendable {
    public let read: @Sendable () throws -> Data?
    public let write: @Sendable (Data) throws -> Void
    /// 本来就没有也算成功。
    public let delete: @Sendable () throws -> Void

    public init(
        read: @escaping @Sendable () throws -> Data?,
        write: @escaping @Sendable (Data) throws -> Void,
        delete: @escaping @Sendable () throws -> Void
    ) {
        self.read = read
        self.write = write
        self.delete = delete
    }
}

/// `CarWiFiVault` 自己抛的错。都不带内容：用户填的名称和密码不会跟着错误走到界面或诊断里。
/// 存储那一头抛的错原样往上抛（钥匙串那一个只带系统的状态码）。
public enum CarWiFiVaultError: Error, Sendable, Equatable {
    /// 名称要 1–32 字节，不含 \0。
    case invalidNetworkName
    /// 密码要么为空（开放网络），要么 8–63 字节，不含 \0。
    case invalidPassword
    /// 存着的那一块读出来了，但不是这里写的样子。重新存一遍（带上密码）或者清除就好了。
    case unreadableRecord
    /// 接收端的键是空的（或者长得离谱）：调用方的错。
    case invalidReceiver
}

/// 真正存下来的 `CarWiFiStore`：每台接收端的名称和密码编成一块，交给 `CarWiFiSecretStorage`。
///
/// - 名称、密码和它们归哪一台存在同一项里，都不进 `CastSettings`、快照、诊断和导出。
/// - 存之前按协议层 `IAP2WiFiParameters` 的同一套规则校验，不合的不存：存下来的一定发得出去。
/// - 名称按原样存，不去首尾空格、不改大小写：手机是按字节比的。
/// - 最近存的排前面，最多留 `maxReceivers` 台，多了的忘掉最久没动的。
/// - 方法都是同步的，发请求的那一刻可以直接 `try credentials(for:)`。
public final class CarWiFiVault: CarWiFiStore, @unchecked Sendable {
    /// 最多记这么多台接收端的 Wi‑Fi。
    public static let maxReceivers = RememberedCars.limit

    private let storage: CarWiFiSecretStorage
    private let notes: (any DiagnosticNotes)?
    private let lock = NSLock()

    public init(storage: CarWiFiSecretStorage, notes: (any DiagnosticNotes)? = nil) {
        self.storage = storage
        self.notes = notes
    }

    public func summaries() -> [String: CarWiFiSummary] {
        guard let record = try? loaded() else { return [:] }
        return Dictionary(
            record.receivers.map { ($0.receiver, $0.credentials.summary) },
            uniquingKeysWith: { first, _ in first })
    }

    /// 这一台没存过为 nil。存储读不出来时抛存储的错，存着的不是这里写的样子时抛 `unreadableRecord`。
    public func credentials(for receiver: String) throws -> CarWiFiCredentials? {
        try loaded().receivers.first { $0.receiver == receiver }?.credentials
    }

    /// - Parameter password: nil 表示密码不动（这一台没存过时按开放网络）；空串表示开放网络。「不动」而存着的读不出来时不猜，抛错，什么也不改；给了密码而存着的
    ///   读不出来（不是这里写的样子）时从头存——别的接收端的那几份本来也读不出来了。
    ///
    /// 扫描到的车机的那一把键（`ReceiverInterfaceSize.isKept(key:)`）不存：它认不出是哪一台，存了就会被下一台
    /// 扫描到的拿去用。记一笔 `receiver.not_kept what=wifi why=scanned`，不一声不吭地过去。
    public func save(networkName: String, password: String?, for receiver: String) throws {
        guard ReceiverInterfaceSize.isKept(key: receiver) else {
            notes?.note("receiver.not_kept", ["what": "wifi", "why": "scanned"])
            return
        }
        // 存成了记一笔 `carwifi.saved secured=0|1`（不带名称、密码、是哪一台）：表单里存的原来没有记录，读记录的人
        // 只看得到「上一刻还没有、下一刻有了」。蓝牙拿来的那一份另有 `ble.cast.saved`。
        var secured: Bool?
        defer { if let secured { notes?.note("carwifi.saved", ["secured": secured ? "1" : "0"]) } }
        try lock.withLock {
            var record: Record
            do {
                record = try load()
            } catch CarWiFiVaultError.unreadableRecord where password != nil {
                record = Record()
            }
            let existing = record.receivers.first { $0.receiver == receiver }
            let password = password ?? existing?.password ?? ""
            guard Self.isValid(receiver: receiver) else { throw CarWiFiVaultError.invalidReceiver }
            guard Self.isValid(networkName: networkName) else { throw CarWiFiVaultError.invalidNetworkName }
            guard Self.isValid(password: password) else { throw CarWiFiVaultError.invalidPassword }
            record.receivers.removeAll { $0.receiver == receiver }
            record.receivers.insert(
                Record.Entry(receiver: receiver, networkName: networkName, password: password), at: 0)
            record.receivers = Array(record.receivers.prefix(Self.maxReceivers))
            try storage.write(record.encoded())
            secured = !password.isEmpty
        }
    }

    /// 忘掉这一台的。别的接收端的不动；都没有了就把存着的那一项删掉（不是写成空的）。存着的读不出来（不是
    /// 这里写的样子）时整项删掉。
    ///
    /// 真的删掉了东西记一笔 `carwifi.cleared scope=one`（不带键、名称；这一台本来就没存着的不记）：清除原来不留
    /// 记录，「上一遍还存着、下一遍没存着」只能去翻系统日志猜。
    public func clear(for receiver: String) throws {
        var cleared = false
        defer {
            if cleared { notes?.note("carwifi.cleared", ["scope": "one"]) }
        }
        try lock.withLock {
            var record: Record
            do {
                record = try load()
            } catch CarWiFiVaultError.unreadableRecord {
                try storage.delete()
                cleared = true
                return
            }
            guard record.receivers.contains(where: { $0.receiver == receiver }) else { return }
            record.receivers.removeAll { $0.receiver == receiver }
            if record.isEmpty { try storage.delete() } else { try storage.write(record.encoded()) }
            cleared = true
        }
    }

    /// 全部忘掉。本来就没有也算成功。记一笔 `carwifi.cleared scope=all`。
    public func clearAll() throws {
        try lock.withLock { try storage.delete() }
        notes?.note("carwifi.cleared", ["scope": "all"])
    }

    /// 在锁里读出存着的全部。
    private func loaded() throws -> Record {
        try lock.withLock { try load() }
    }

    /// 存着的全部；没存过是空的。要在锁里叫。
    private func load() throws -> Record {
        guard let data = try storage.read() else { return Record() }
        guard let record = Record(data) else { throw CarWiFiVaultError.unreadableRecord }
        return record
    }

    static func isValid(networkName: String) -> Bool {
        (1...32).contains(networkName.utf8.count) && !networkName.utf8.contains(0)
    }

    static func isValid(password: String) -> Bool {
        password.isEmpty || ((8...63).contains(password.utf8.count) && !password.utf8.contains(0))
    }

    /// 接收端的键：`ReceiverInterfaceSize.key` 给的那种（协议加身份），不空、不长得离谱。
    static func isValid(receiver: String) -> Bool {
        (1...256).contains(receiver.utf8.count)
    }

    /// 存下来的样子。只在这个文件里用，不对外：免得谁顺手把它编进设置或者诊断。
    private struct Record: Codable {
        static let currentVersion = 2

        struct Entry: Codable {
            var receiver: String
            var networkName: String
            var password: String

            var credentials: CarWiFiCredentials {
                CarWiFiCredentials(networkName: networkName, password: password)
            }
        }

        var version = Record.currentVersion
        /// 最近存的排前面。
        var receivers: [Entry] = []

        var isEmpty: Bool { receivers.isEmpty }

        init() {}

        /// 是这一版写的、里面每一份都合规则才认。
        init?(_ data: Data) {
            guard let record = try? JSONDecoder().decode(Record.self, from: data),
                record.version == Record.currentVersion,
                record.receivers.allSatisfy({
                    CarWiFiVault.isValid(receiver: $0.receiver)
                        && CarWiFiVault.isValid(networkName: $0.networkName)
                        && CarWiFiVault.isValid(password: $0.password)
                })
            else { return nil }
            self = record
        }

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(self)
        }
    }
}

/// 一次投屏开始、造内容源的那一刻：这一次带哪一组 Wi‑Fi。App 的组合根就做这一件（放在这里是为了有用例罩着）。
extension CarWiFiForCast {
    /// 自动连之前问的那一句（`CastEnvironment.autoConnectBlocker`）：这一台现在点「开始投屏」能不能直接投。
    /// 这条路要带 Wi‑Fi（`castsOverWiFi` 照此刻的快照说，和界面决定弹不弹表单用的是同一条规矩）而这一台名下
    /// 没存：答 `no_wifi`；钥匙串读不出来：答 `wifi_unreadable`。调试参数给了覆盖值的算有；没有金库的不拦。
    ///
    /// `probesOnCarNetwork`（新的连接流程；App 的组合根给 true）：名下没存、可手机已经在这台
    /// 车机的网段上的，不拦——控制器不带凭据试着请手机来连一次（`HotspotFlow`），连进来就投。
    public static func autoConnectBlocker(
        vault: CarWiFiVault?, override: CarWiFiCredentials?,
        castsOverWiFi: @escaping @Sendable (CastSnapshot) -> Bool, probesOnCarNetwork: Bool = false
    ) -> @Sendable (DiscoveredPeer, CastSnapshot) -> String? {
        { peer, snapshot in
            guard override == nil, let vault, castsOverWiFi(snapshot) else { return nil }
            do {
                // 新的连接流程里密码空着存的不算存着——和 `hotspotFlow` 的 `hasSavedHotspot` 一个口径；
                // 老流程照旧（没有密码的网络也是存着）。
                let saved = try vault.credentials(for: ReceiverInterfaceSize.key(for: peer))
                let counts = saved.map { !probesOnCarNetwork || $0.countsAsOnRecord } ?? false
                guard !counts else { return nil }
                let probes =
                    probesOnCarNetwork
                    && CastController.phoneIsOnNetwork(of: peer, among: snapshot.localAddresses)
                return probes ? nil : "no_wifi"
            } catch {
                return "wifi_unreadable"
            }
        }
    }

    /// 新的连接流程要问、要叫的那几样（`CastEnvironment.hotspotFlow`）。没有金库、调试参数给了覆盖值（这一个
    /// 进程里投哪一台都带它）的不给：照老样子。
    ///
    /// - castsOverWiFi: 和上面那一句用的是同一条规矩。
    /// - aim: 紧接着要的那一回只连哪一台（`HotspotFlow.aim`）；没接的组合根不给，照老样子不点名。
    /// - askCar: 经蓝牙向车机要热点；没接蓝牙的组合根给 nil。
    /// - stopAsking: 用户点了停止时把正向车机要着的那一回也停掉（`HotspotFlow.stopAsking`）。
    /// - askCarAndWait: 同 `askCar`，等那一回收了场才返回（`HotspotFlow.askCarAndWait`）。
    /// - carIsHeard: 此刻蓝牙里听不听得到车机（`HotspotFlow.carIsHeard`）。
    /// - appIsInFront: 对蓝牙那一头说「App 在前台了」（`HotspotFlow.appIsInFront`）。
    public static func hotspotFlow(
        vault: CarWiFiVault?, override: CarWiFiCredentials?,
        castsOverWiFi: @escaping @Sendable (CastSnapshot) -> Bool,
        aim: (@Sendable (BluetoothCarAim?) -> Void)? = nil,
        askCar: (@Sendable () async -> Void)?, stopAsking: (@Sendable () async -> Void)? = nil,
        askCarAndWait: (@Sendable () async -> BluetoothCarAskOutcome)? = nil,
        carIsHeard: (@Sendable () -> Bool)? = nil,
        appIsInFront: (@Sendable () -> Void)? = nil
    ) -> HotspotFlow? {
        guard let vault, override == nil else { return nil }
        return HotspotFlow(
            applies: castsOverWiFi,
            hasSavedHotspot: { peer in
                do {
                    let saved = try vault.credentials(for: ReceiverInterfaceSize.key(for: peer))
                    // 密码空着存的不算存着：带出去系统不认。
                    return saved.map(\.countsAsOnRecord) ?? false
                } catch {
                    return nil
                }
            },
            askCar: askCar,
            savedHotspot: { peer in
                let saved = try? vault.credentials(for: ReceiverInterfaceSize.key(for: peer))
                return saved.flatMap { $0.countsAsOnRecord ? $0 : nil }
            },
            stopAsking: stopAsking, askCarAndWait: askCarAndWait, carIsHeard: carIsHeard, aim: aim,
            appIsInFront: appIsInFront)
    }
}

/// 组合根里后接上的一个口子：控制器建的时候就要「经蓝牙向车机要热点」那一句（`HotspotFlow.askCar`），可它背后的
/// 蓝牙连接器要拿到控制器才建得出来。先给控制器这一个，连接器建好了再 `bind`；没接上之前叫它什么都不做。
///
/// 「照平常那样开投了，蓝牙让开」（`CastEnvironment.castBegan`）、「用户点了停止，向车机要着的也停」
/// （`HotspotFlow.stopAsking`）、「这一次投屏收场了」（`CastEnvironment.castEnded`：和车机的蓝牙连接留不留看它）
/// 那几声走的是同一个口子：都从控制器按先后发出，经这里到连接器，先后不会倒。
public final class HotspotAsker: @unchecked Sendable {
    private let lock = NSLock()
    private var bound: (@Sendable () async -> Void)?
    private var yields: (@Sendable () -> Void)?
    private var stops: (@Sendable () async -> Void)?
    private var ends: (@Sendable () -> Void)?
    private var waits: (@Sendable () async -> BluetoothCarAskOutcome)?
    private var hears: (@Sendable () -> Bool)?
    private var locates: (@Sendable (String) -> Void)?
    private var aims: (@Sendable (BluetoothCarAim?) -> Void)?
    private var fronts: (@Sendable () -> Void)?

    public init() {}

    /// - Parameters:
    ///   - castBegan: 一次投屏真的开始了的那一声往哪送（`BluetoothCarConnector.castBegan`）。
    ///   - stop: 用户点了停止的那一声往哪送（`BluetoothCarConnector.cancel`）。
    ///   - castEnded: 一次投屏真的收场了的那一声往哪送（`BluetoothCarConnector.castEnded`）。
    ///   - askAndWait: 「向车机要，等这一回收了场才回来」往哪送
    ///     （`BluetoothCarConnector.connectEvenIfNotHeardAndWait`）。
    ///   - heard: 「此刻蓝牙里听不听得到车机」问谁（`BluetoothCarConnector.hearsACar`）。
    ///   - aim: 「紧接着要的那一回只连这一台」往哪送（`BluetoothCarConnector.aim(at:)`）。
    ///   - located: 「经蓝牙要到热点的那一次，在那个网络上找到了这台车机」往哪送
    ///     （`BluetoothCarConnector.carLocated(as:)`）。
    ///   - inFront: 「App 在前台了」往哪送（`BluetoothCarConnector.cameToForeground`）。
    public func bind(
        _ ask: @escaping @Sendable () async -> Void, castBegan: (@Sendable () -> Void)? = nil,
        stop: (@Sendable () async -> Void)? = nil, castEnded: (@Sendable () -> Void)? = nil,
        askAndWait: (@Sendable () async -> BluetoothCarAskOutcome)? = nil,
        aim: (@Sendable (BluetoothCarAim?) -> Void)? = nil,
        heard: (@Sendable () -> Bool)? = nil, located: (@Sendable (String) -> Void)? = nil,
        inFront: (@Sendable () -> Void)? = nil
    ) {
        lock.withLock {
            fronts = inFront
            bound = ask
            yields = castBegan
            stops = stop
            ends = castEnded
            waits = askAndWait
            aims = aim
            hears = heard
            locates = located
        }
    }

    /// 紧接着要的那一回只连这一台、这几台不是它、许不许退（`HotspotFlow.aim`）。连接器没接上：没有可说的。
    public func aim(_ aim: BluetoothCarAim?) {
        lock.withLock { aims }?(aim)
    }

    /// 经蓝牙要到热点的那一次，在那个网络上找到了这台车机（`CastEnvironment.bluetoothCarLocated`）。
    public func carLocated(_ receiver: String) {
        lock.withLock { locates }?(receiver)
    }

    /// App 在前台了（`HotspotFlow.appIsInFront`）。连接器没接上：没有可说的。
    public func appIsInFront() {
        lock.withLock { fronts }?()
    }

    /// 此刻蓝牙里听不听得到车机。连接器没接上：听不到。
    public func hearsACar() -> Bool {
        lock.withLock { hears }?() ?? false
    }

    public func ask() async {
        await lock.withLock { bound }?()
    }

    /// 向车机要，等这一回收了场才回来。连接器没接上（根本没建出来）：没有可要的，照「没起来」答。
    public func askAndWait() async -> BluetoothCarAskOutcome {
        await lock.withLock { waits }?() ?? .calledOff
    }

    public func castBegan() {
        lock.withLock { yields }?()
    }

    public func castEnded() {
        lock.withLock { ends }?()
    }

    public func stop() async {
        await lock.withLock { stops }?()
    }
}

public enum CarWiFiForCast {
    /// 这一次是不是照「不带凭据、只请手机来连」的试投办（`SourceRequest.probesWithoutCredentials`）：是的话不查
    /// 存着的，记一笔 `carplay.wifi_credentials status=probe`，App 的组合根给内容源带试投那一组。蓝牙里车机刚给了
    /// 一组的（`wifiForThisCast`）、调试参数给了覆盖值的不试投——那两样是真的，照 `credentials` 走。
    public static func probes(
        _ request: SourceRequest, override: CarWiFiCredentials? = nil, notes: (any DiagnosticNotes)?
    ) -> Bool {
        guard request.probesWithoutCredentials, request.wifiForThisCast == nil, override == nil else {
            return false
        }
        notes?.note("carplay.wifi_credentials", ["status": "probe"])
        return true
    }

    /// 这台接收端名下存着的那一组；没存过、读不出来为 nil（这一次不带——**不拿别的接收端的去试**）。给了
    /// `override`（调试启动参数给的、不落盘的那一份）就用它，不读存着的。`forThisCast` 是只给这一次投屏的那一组
    /// （蓝牙里车机刚给的，`SourceRequest.wifiForThisCast`）：有它就用它，排在最前——这一次要连的就是它，调试
    /// 参数给的、存着的都不是。
    ///
    /// 每次记一笔 `carplay.wifi_credentials status=saved|none|override|bluetooth|unreadable`（试投的那一次是
    /// `status=probe`，见 `probes`）：`saved` 这一台名下
    /// 存着；`none` 没存过；`override` 用的是调试参数给的；`bluetooth` 用的是蓝牙里车机刚给的；`unreadable`
    /// 钥匙串读不出来（按没存过走）。只有这一个词，不带键、名称和密码。用处之一：同一台车上一趟是 `saved`、
    /// 下一趟成了 `none`，说明它报的身份变了。没有金库也没有
    /// 那两样给的时候不记。
    public static func credentials(
        for receiver: String, in vault: CarWiFiVault?, forThisCast: CarWiFiCredentials? = nil,
        override: CarWiFiCredentials? = nil, notes: (any DiagnosticNotes)?
    ) -> CarWiFiCredentials? {
        if let forThisCast {
            notes?.note("carplay.wifi_credentials", ["status": "bluetooth"])
            return forThisCast
        }
        if let override {
            notes?.note("carplay.wifi_credentials", ["status": "override"])
            return override
        }
        guard let vault else { return nil }
        do {
            let saved = try vault.credentials(for: receiver)
            notes?.note("carplay.wifi_credentials", ["status": saved == nil ? "none" : "saved"])
            return saved
        } catch {
            notes?.note("carplay.wifi_credentials", ["status": "unreadable"])
            return nil
        }
    }
}
