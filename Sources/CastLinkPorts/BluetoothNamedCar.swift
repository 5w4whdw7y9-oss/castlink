import Foundation

/// 点了名的那一回（`BluetoothProbeScript.only`），通道听到的每一台怎么算，听的工夫到头时退不退、退到哪一台。
///
/// 点名靠的是上一次连成时记下的两样记号。记号会变（手机给这台设备换了标识、车机换了广播里的内容）——变了
/// 之后它在蓝牙里就是一台「认不出的」，只认记号的话永远说「没听到车机」，而它明明在旁边。所以留一道退路：
///
/// - 这一回从头到尾没听到点名的那一台，
/// - 听到的像车机的**恰好一台**，
/// - 它**不是另一台记着的车**（记号对不上 `notThese` 里的哪一份）
///
/// → 照没点名时那样连它（`standIn`）。连成了，它的记号会记到在网络上找到的那台车机名下，下一回就认得。
/// 听到的是另一台记着的车：不连——「点乙不连到甲」不破。像车机的听到不止一台：不连，由用户自己挑。
///
/// 广播里那一串可能在后来的包里才有：每一包都拿这一台到现在为止见过的那一份再判一遍，先当成认不出、后来
/// 对上了的会改过来。
public struct BluetoothNamedCar: Sendable {
    public enum Heard: Sendable, Equatable {
        /// 就是点名的那一台。
        case theOne
        /// 另一台记着的车机：这一回不连它。
        case anotherCarWeKnow
        /// 认不出是哪一台。
        case stranger
    }

    private let only: BluetoothCarMarks
    private let others: [BluetoothCarMarks]
    /// 像车机的、认不出的那几台，照头一回听到的先后。
    private var strangers: [String] = []
    private var known: Set<String> = []
    private let mayStandIn: Bool
    /// 这一回听到过点名的那一台没有。
    public private(set) var heardTheOne = false

    /// - Parameter mayStandIn: 许不许退。用户点的那一回许；控制器自己去的那几回（蓝牙里听到就自己投、试投到点
    ///   自己去要、自己再要）不许——认不出是哪一台的不自动去碰。
    public init(only: BluetoothCarMarks, notThese others: [BluetoothCarMarks] = [], mayStandIn: Bool = true) {
        self.only = only
        self.others = others.filter { $0 != only && $0.namesACar }
        self.mayStandIn = mayStandIn
    }

    /// 听到这一台的一包。`key` 是通道认这台设备用的那个号；`looksLikeCar` 是这一包看下来它像不像车机（见过
    /// 一次就算）。
    public mutating func heard(key: String, device: String?, advertisement: String?, looksLikeCar: Bool)
        -> Heard
    {
        if only.matches(device: device, advertisement: advertisement) {
            heardTheOne = true
            strangers.removeAll { $0 == key }
            return .theOne
        }
        if others.contains(where: { $0.matches(device: device, advertisement: advertisement) }) {
            known.insert(key)
            strangers.removeAll { $0 == key }
            return .anotherCarWeKnow
        }
        if looksLikeCar, !known.contains(key), !strangers.contains(key) { strangers.append(key) }
        return .stranger
    }

    /// 听的工夫到头了：该退到哪一台（它的 `key`）。点名的那一台听到过、另一台记着的车在旁边、像车机的认不出的
    /// 不是恰好一台，都是 nil。
    public var standIn: String? {
        guard mayStandIn, !heardTheOne, known.isEmpty, strangers.count == 1 else { return nil }
        return strangers[0]
    }
}

/// 紧接着的那一回经蓝牙去要，连哪一台（`BluetoothCarConnector.aim(_:)`；控制器经 `HotspotFlow.aim` 说）。
public struct BluetoothCarAim: Sendable, Equatable {
    /// 只连这一台（它的两样蓝牙记号）。
    public var only: BluetoothCarMarks
    /// 别的记着的车机的记号：这几台不是它。
    public var notThese: [BluetoothCarMarks]
    /// 点名的那一台这一回没听到时，许不许退到恰好听到的另一台认不出的（`BluetoothNamedCar`）。
    public var mayStandIn: Bool

    public init(only: BluetoothCarMarks, notThese: [BluetoothCarMarks] = [], mayStandIn: Bool = true) {
        self.only = only
        self.notThese = notThese
        self.mayStandIn = mayStandIn
    }
}
