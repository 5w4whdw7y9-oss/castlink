import CastLinkPorts
import Foundation

/// 一台仿真车机在各处露出来的那几样身份，拴成一份。摆「蓝牙里听到的、蓝牙连上的、局域网上宣告的、会话里握手
/// 的是同一台车」时，各处照同一份给，不各写各的——各写各的，两处对不上了用例也看不出来。
///
/// - 出厂编号（`serial`）：车机在会话握手里报的（`VirtualEasyConnCar` 的 `reportedHUID`），蓝牙连上之后报的
///   也是它（`VirtualEasyConnBluetoothCar.Behavior.serial`）。
/// - 局域网宣告里的编号（`announcedHUID`）：出厂编号取一次 MD5 的小写十六进制。**这里是另拿工具算好写死的
///   字面量，不在这里现算**：和产品共用一段算法的话，两头一起错的地方用例看不出来。
/// - 蓝牙里的两样摘要：系统给这台外设编的号（`bluetoothDevice`）、广播里厂商数据（`bluetoothAdvertisement`）。
///   原值只在真手机的扫描那一层出现，仿真里直接给摘要的样子（`BluetoothSurveyLog.isDeviceDigest` /
///   `isSaltedDigest` 认的那两种）。
public struct VirtualCarIdentity: Sendable, Equatable {
    /// 局域网宣告里的名字，蓝牙广播里也是它。
    public var name: String
    public var serial: String
    public var announcedHUID: String
    public var bluetoothDevice: String
    public var bluetoothAdvertisement: String

    public init(
        name: String, serial: String, announcedHUID: String, bluetoothDevice: String,
        bluetoothAdvertisement: String
    ) {
        self.name = name
        self.serial = serial
        self.announcedHUID = announcedHUID
        self.bluetoothDevice = bluetoothDevice
        self.bluetoothAdvertisement = bluetoothAdvertisement
    }

    /// 成套的三台，各样都不相同。`announcedHUID` 是拿 Python 的 hashlib 对 `serial` 另算的。
    public static let wagon = VirtualCarIdentity(
        name: "宽屏车机", serial: "SIM00001", announcedHUID: "b8f08315ee6aa0f057f96c59bdcab81b",
        bluetoothDevice: "sha256:0a1b2c3d", bluetoothAdvertisement: "salted:1a2b3c4d")
    public static let camper = VirtualCarIdentity(
        name: "旅行车", serial: "SIM00002", announcedHUID: "56e671e909a410490a58e2229a03c8ac",
        bluetoothDevice: "sha256:4e5f6a7b", bluetoothAdvertisement: "salted:5e6f7a8b")
    public static let pickup = VirtualCarIdentity(
        name: "皮卡", serial: "SIM00003", announcedHUID: "fc9f75a1b3c669a0857e85afa3f36c2f",
        bluetoothDevice: "sha256:8c9d0e1f", bluetoothAdvertisement: "salted:9c0d1e2f")

    /// 蓝牙里听到它的那一声。
    public var heard: BluetoothCarHeard {
        BluetoothCarHeard(device: bluetoothDevice, advertisement: bluetoothAdvertisement, name: name)
    }

    /// 连上它的蓝牙时通道报的两样记号。
    public var marks: BluetoothCarMarks {
        BluetoothCarMarks(advertisement: bluetoothAdvertisement, device: bluetoothDevice)
    }

    /// 它在局域网上宣告自己时带的那几项。
    public func announcement(port: Int = 10930) -> [String: String] {
        ["ec_name": name, "port": "\(port)", "huid": announcedHUID]
    }
}
