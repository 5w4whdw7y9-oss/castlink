import Foundation

/// 系统给 App 的温控档位。只有这几档，没有温度读数；系统自己内部分得更细的档位只在系统日志里有。
public enum DeviceThermalState: String, Sendable, Equatable {
    case nominal, fair, serious, critical
    /// 系统给了一个这里不认识的档位。
    case unknown
}

/// 手机接没接着电。
public enum DevicePowerState: String, Sendable, Equatable {
    case unplugged, charging, full
    /// 读不到（模拟器、没有电池的机器）。
    case unknown
}

/// 某一刻读到的手机状况：热不热、还有多少电、接没接着电。
public struct DeviceCondition: Sendable, Equatable {
    public var thermal: DeviceThermalState
    /// 电量百分比，0...100；读不到是 `nil`。系统给 App 的粒度很粗（真机上只见过 5 一格的数），算不了几分钟的耗电。
    public var batteryPercent: Int?
    public var power: DevicePowerState

    public init(thermal: DeviceThermalState, batteryPercent: Int?, power: DevicePowerState) {
        self.thermal = thermal
        self.batteryPercent = batteryPercent
        self.power = power
    }
}

/// 把手机的温控档位和电量记进现场记录。
///
/// 为什么记：投屏时手机一直在编码，再加上手机上的预览多一路解码，要知道它让手机多热、多耗多少电。拔了线、
/// 没录系统日志的那些遍，记录里的这两笔是唯一的依据。
///
/// 平台那一层在启动时、以及系统说「变了」的时候把读到的现状交进来（`observed`）。头一次两样各记一笔；
/// 之后哪一样和上一笔不同才记哪一样，所以读记录时「某一刻的状况」就是那一刻之前最后的一笔。
///
/// 记录：`device.thermal state=nominal|fair|serious|critical|unknown`；
/// `device.battery level=<0...100|unknown> state=unplugged|charging|full|unknown`。
public final class DeviceConditionLog: @unchecked Sendable {
    public static let thermalTopic = "device.thermal"
    public static let batteryTopic = "device.battery"

    private let notes: any DiagnosticNotes
    /// 比较和记一笔在同一把锁里做：两处同时交进来时，记录里的先后和这里认的先后一致。
    private let lock = NSLock()
    private var noted: DeviceCondition?

    public init(notes: any DiagnosticNotes) {
        self.notes = notes
    }

    public func observed(_ condition: DeviceCondition) {
        lock.withLock {
            let before = noted
            noted = condition
            if before?.thermal != condition.thermal {
                notes.note(Self.thermalTopic, ["state": condition.thermal.rawValue])
            }
            let sameBattery =
                before.map { $0.batteryPercent == condition.batteryPercent && $0.power == condition.power }
                ?? false
            if !sameBattery {
                notes.note(
                    Self.batteryTopic,
                    [
                        "level": condition.batteryPercent.map(String.init) ?? "unknown",
                        "state": condition.power.rawValue,
                    ])
            }
        }
    }
}
