import Foundation

/// 听到好几台「像车机」的设备时，先连哪一台。
///
/// 规矩：
/// - **先连广播里直接带着那个服务的。** 只是名字像车机的（车上另有一台同名的普通蓝牙、车机的免提那一路）
///   要等 `nameOnlyGrace` 过了才轮到——先让带着服务的那一台有机会被听到。
/// - **「记没记过这一台」和「要不要去连」是两回事。** 同一台的广播会来很多次，名字、服务标识、能不能连都可能
///   在后来的包里才定：头一包说不可连、后面可连了，照样能连上；每一台各样都记最新的一次。
/// - 这一轮里连过的不再连；连上发现没有那个服务的，这个进程里之后几轮也不再连（`Memory`）；连不上的最多再试
///   `connectFailuresAllowed` 次。
///
/// 里面认设备用的 `key` 是扫描的人给的标识，只在内存里，不落盘、不进记录。
public struct BluetoothCarPicker: Sendable {
    /// 只凭名字像车机的，从开始听起要先让这么久。
    public static let nameOnlyGrace = TimeSpan.seconds(2)
    /// 同一台连不上，这个进程里一共最多连这么多次。
    public static let connectFailuresAllowed = 2

    /// 这个进程里连过之后「不用再连」的那几台，跨几轮探测留着：预约没用掉（一个字节都没写）会再听一轮，
    /// 不记着的话每一轮都会先去连同一台不对的设备。
    public final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var lacking: Set<String> = []
        private var failures: [String: Int] = [:]

        public init() {}

        /// 连上了，下面没有那个服务。
        public func lacksService(_ key: String) {
            lock.withLock { _ = lacking.insert(key) }
        }

        /// 没连上（连接失败、超时）。
        public func connectFailed(_ key: String) {
            lock.withLock { failures[key, default: 0] += 1 }
        }

        public func skips(_ key: String) -> Bool {
            lock.withLock {
                lacking.contains(key)
                    || failures[key, default: 0] >= BluetoothCarPicker.connectFailuresAllowed
            }
        }
    }

    private struct Seen {
        var order: Int
        var looksLikeCar = false
        var advertisesService = false
        var connectable: Bool?
    }

    private let memory: Memory
    private var seen: [String: Seen] = [:]
    private var tried: Set<String> = []
    private var listeningSince: Instant

    public init(memory: Memory = Memory(), listeningSince: Instant) {
        self.memory = memory
        self.listeningSince = listeningSince
    }

    /// 连过一台之后回头接着听：让先的那一段重新起算。
    public mutating func resumed(at now: Instant) {
        listeningSince = now
    }

    /// 只凭名字像车机的什么时候可以连。
    public var graceEnds: Instant { listeningSince.adding(Self.nameOnlyGrace) }

    /// 又听到这一台的一包。「像车机」「带着那个服务」见过一次就算；「能不能连」记最新说了的那一次
    /// （这一包没说就留着上一次的）。
    public mutating func saw(key: String, looksLikeCar: Bool, advertisesService: Bool, connectable: Bool?) {
        var entry = seen[key] ?? Seen(order: seen.count)
        entry.looksLikeCar = entry.looksLikeCar || looksLikeCar || advertisesService
        entry.advertisesService = entry.advertisesService || advertisesService
        if let connectable { entry.connectable = connectable }
        seen[key] = entry
    }

    /// 现在该连哪一台；没有就是 nil。点了的那一台这一轮不会再点。
    public mutating func pick(at now: Instant) -> String? {
        let open = seen.filter { key, entry in
            entry.looksLikeCar && entry.connectable != false && !tried.contains(key) && !memory.skips(key)
        }
        let first: ((String, Seen), (String, Seen)) -> Bool = { $0.1.order < $1.1.order }
        let chosen =
            open.filter { $0.value.advertisesService }.min(by: first)
            ?? (now >= graceEnds ? open.min(by: first) : nil)
        guard let key = chosen?.key else { return nil }
        tried.insert(key)
        return key
    }

    /// 有没有只凭名字像车机、还在让着的（要等 `graceEnds` 再问一次 `pick`）。
    public func hasNameOnlyWaiting(at now: Instant) -> Bool {
        guard now < graceEnds else { return false }
        return seen.contains { key, entry in
            entry.looksLikeCar && !entry.advertisesService && entry.connectable != false
                && !tried.contains(key) && !memory.skips(key)
        }
    }
}
