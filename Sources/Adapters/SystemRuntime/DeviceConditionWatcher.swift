#if canImport(Darwin)
import CastLinkPorts
import Foundation

#if os(iOS)
import UIKit
#endif

/// 看着系统的温控档位和电量：开始时读一次，系统说变了再读，读到的交给 `DeviceConditionLog` 去记
/// （`device.thermal`、`device.battery`，规矩见那里）。
///
/// 系统给 App 的只有温控四档和粗粒度的电量（真机上只见过 35、40 这样 5 一格的数）。
/// Mac 上没有电量这一项，记成读不到。
///
/// 真机上看到的一处：刚打开电量监听时当场读到的供电状态可能还是旧的——有一遍头一笔记的是
/// `unplugged`，0.14 秒后系统的通知来了才改记成 `charging`。读记录时以紧跟着的那一笔为准。
@MainActor
public final class DeviceConditionWatcher {
    private let log: DeviceConditionLog
    private var observers: [any NSObjectProtocol] = []

    public init(notes: any DiagnosticNotes) {
        log = DeviceConditionLog(notes: notes)
    }

    /// 开始看，并当场记下此刻的状况。叫第二次什么都不做；一直看到进程结束。
    public func start() {
        guard observers.isEmpty else { return }
        var names = [ProcessInfo.thermalStateDidChangeNotification]
        #if os(iOS)
        // 不打开这一项，电量一直是 -1、供电状态一直是不知道，变了也没有通知。
        UIDevice.current.isBatteryMonitoringEnabled = true
        names += [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification]
        #endif
        for name in names {
            // 温控的通知是从别的线程发的：都转回主线程再读。
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) {
                [weak self] _ in
                Task { @MainActor in self?.read() }
            }
            observers.append(observer)
        }
        read()
    }

    private func read() {
        log.observed(Self.current())
    }

    /// 此刻读到的状况。
    public static func current() -> DeviceCondition {
        let thermal: DeviceThermalState
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .unknown
        }
        #if os(iOS)
        let level = UIDevice.current.batteryLevel
        let percent = level < 0 ? nil : Int((level * 100).rounded())
        let power: DevicePowerState
        switch UIDevice.current.batteryState {
        case .unplugged: power = .unplugged
        case .charging: power = .charging
        case .full: power = .full
        case .unknown: power = .unknown
        @unknown default: power = .unknown
        }
        return DeviceCondition(thermal: thermal, batteryPercent: percent, power: power)
        #else
        return DeviceCondition(thermal: thermal, batteryPercent: nil, power: .unknown)
        #endif
    }
}
#endif
