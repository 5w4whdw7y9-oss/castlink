import Foundation

/// 蓝牙里听到的一台像车机的设备。只有广播里带的东西；原值不出扫描的那一层，这里两样都是摘要：设备那一样
/// 是系统给它的标识的截短摘要（没加盐，和连车机的那一头记的是同一个，`BluetoothSurveyLog.isDeviceDigest`
/// 的样子）；广播那一样是加了盐的（`isSaltedDigest` 的样子）。
public struct BluetoothCarHeard: Sendable, Equatable {
    /// 这台外设的摘要（系统给它的标识算出来的）：这一次运行里拿它认「是同一台」。
    public var device: String
    /// 广播里厂商数据的摘要；广播里没带厂商数据的为 nil。和网络上的哪一台对号用它。
    public var advertisement: String?
    /// 广播里的名字，没带为 nil。
    public var name: String?

    public init(device: String, advertisement: String? = nil, name: String?) {
        self.device = device
        self.advertisement = advertisement
        self.name = name
    }
}

/// 听车机的那一圈（规矩在 `BluetoothSurveyPlanner`）往控制器报的几声，照发生的先后报。控制器照它记每台车
/// 「听到着没有」、蓝牙这一路此刻说得了什么（`CastController.bluetoothListening(_:)`）。
public enum BluetoothListeningEvent: Sendable, Equatable {
    /// 一段真的听上了（蓝牙用得了、扫描起来了）。听着的时候一段接一段，下一段起头再报一次。
    case partBegan
    /// 这一段里听到了一台。同一台一段里可以报不止一次。还没报「听上了」就报来的不认。
    case heard(BluetoothCarHeard)
    /// 这一段收场了。`whole`：听满了；被当场停掉的（开投、退到后台）不算一段，不拿它数「没听到」。
    case partEnded(whole: Bool)
    /// 这一轮到此为止，我们自己不听了：为什么。
    case stopped(Stopped)
    /// 蓝牙用不了（关着、没许可、这台设备没有；`unknown` 是系统还没说——用户还在看许可框）。
    case unavailable(BluetoothSurveyUnavailable)

    public enum Stopped: Sendable, Equatable {
        /// 开投了（经蓝牙向车机要热点也算）。
        case casting
        /// App 不在前台。
        case notInFront
        /// 选的投屏协议蓝牙帮不上。
        case otherProtocol
    }
}
