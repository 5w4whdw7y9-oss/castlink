#if canImport(CoreBluetooth)
import CastLinkPorts
import CoreBluetooth
import Foundation

/// 调试用：听一段低功耗蓝牙的广播，看到的交给 `BluetoothSurveyLog` 去记（记什么、不记什么的规矩在那里）。
///
/// 默认**只听广播，不连任何设备**。`connects` 给 true 时，像车机的最多连两台：连上只列服务和特征，
/// **不读任何特征的值、不往设备写任何东西、不订通知**，列完就断开——车机的投屏应用被连上之后会不会换界面
/// 还没读清楚，读清楚之前不开。
///
/// 头一次用蓝牙时系统会问用户许不许（`NSBluetoothAlwaysUsageDescription`）。蓝牙关着、没许可时记一笔就结束。
/// 全部状态只在自己的串行队列上动；系统的回调也发到这条队列上。
public final class BluetoothSurveyScanner: NSObject, @unchecked Sendable {
    /// 像车机的最多连几台。
    public static let maxVisits = 2
    /// 连一台、列完它的服务，最多等多久。
    public static let visitTimeout: TimeInterval = 8
    /// 蓝牙的状态一直没定下来（既没说开着也没说不行），等多久算了。
    public static let stateTimeout: TimeInterval = 10

    private struct Visit {
        let number: Int
        let peripheral: CBPeripheral
        var pendingServices = 0
        var listedServices = 0
    }

    private let log: BluetoothSurveyLog
    private let seconds: Int
    private let part: Int?
    private let connects: Bool
    private let finished: (@Sendable (_ listened: Bool) -> Void)?
    private let heardCar: (@Sendable (_ name: String?) -> Void)?
    private let sighted: (@Sendable (BluetoothCarHeard) -> Void)?
    /// 系统说了手机的蓝牙此刻用不用得了（能用、关着、没允许这个 App 用）的那一下叫，每一段开头都会来一次；
    /// 状态还没定下来、这台设备没有蓝牙的不叫。在这个扫描器自己的队列上叫。
    private let availability: (@Sendable (BluetoothAvailability) -> Void)?
    /// 广播里的厂商数据怎么取摘要（加了盐的那一种，组合根给；这里只把数据递进去）；不给就不取。
    private let marks: (@Sendable (Data) -> String)?
    private let queue = DispatchQueue(label: "castlink.ble.survey")
    private var central: CBCentralManager?
    private var scanning = false
    private var ended = false
    /// 连过的那几台（正连着的、连完了的都算）：一台只连一次。同一台后来的包会让记录那一头再说一次「记了一笔」
    /// （名字后到补记的那一笔），连完了的不能因此再连一回。
    private var visited: Set<UUID> = []
    private var visits: [UUID: Visit] = [:]

    /// - seconds: 听多久。
    /// - carServices: 除了认得的那几个（`BluetoothSurveyLog.defaultCarAdvertisedServices`），广播了这些服务标识的也算像车机
    ///   （另外按名字前缀认）。
    /// - connects: 要不要连上像车机的那一台去列它的服务和特征。默认不连。
    /// - round / part: 隔一阵听一次的那种：这一段属于哪一轮、是第几段（`BluetoothSurveyRound`——旁人的设备一轮里
    ///   列过的不再列）。单独的一段不给。
    /// - finished: 收场时叫一次（听满了、被 `stop()` 提前收了、蓝牙用不了，都算），带着「听上了没有」——蓝牙关着、
    ///   没许可、状态一直没定下来（用户还在看系统的许可框）是没听上。在这个扫描器自己的队列上叫。
    /// - marks: 广播里的厂商数据怎么取摘要（加了盐的那一种，组合根给）；给了的话像车机的那几笔
    ///   记录里带上它。
    /// - heardCar: 这一段里听到一台像车机的（记了一笔 `ble.seen carLike=1` 的那一下；名字后到的再叫一次），
    ///   带着它广播里的名字。只是听到：不连它。首页「蓝牙听到车机」那一行靠它（`BluetoothCarConnector.heard`）。
    ///   在这个扫描器自己的队列上叫。
    /// - sighted: 和 `heardCar` 同一下，带着这一台的两样摘要（设备的、广播里厂商数据的）和名字：首页那张车机清单
    ///   靠它一台一台地列（`CastController.bluetoothListening`）。摘要的算法和连车机的那一头记的是同一种。
    public init(
        notes: any DiagnosticNotes, seconds: Int, carServices: [String] = [], connects: Bool = false,
        round: BluetoothSurveyRound? = nil, part: Int? = nil,
        marks: (@Sendable (Data) -> String)? = nil,
        availability: (@Sendable (BluetoothAvailability) -> Void)? = nil,
        finished: (@Sendable (_ listened: Bool) -> Void)? = nil,
        heardCar: (@Sendable (_ name: String?) -> Void)? = nil,
        sighted: (@Sendable (BluetoothCarHeard) -> Void)? = nil
    ) {
        self.marks = marks
        self.availability = availability
        log = BluetoothSurveyLog(
            notes: notes, carServices: BluetoothSurveyLog.defaultCarAdvertisedServices + carServices,
            round: round)
        self.seconds = max(1, seconds)
        self.part = round == nil ? nil : part
        self.connects = connects
        self.finished = finished
        self.heardCar = heardCar
        self.sighted = sighted
    }

    /// 开始。叫第二次什么都不做。
    public func start() {
        queue.async { [self] in
            guard central == nil, !ended else { return }
            central = CBCentralManager(
                delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            queue.asyncAfter(deadline: .now() + Self.stateTimeout) { [weak self] in
                guard let self, !self.scanning, !self.ended else { return }
                self.log.unavailable(.unknown)
                self.end()
            }
        }
    }

    /// 提前收场（比如要开投了）：停止听，连着的断开。没开始过、已经结束了都没事。
    public func stop() {
        queue.async { [self] in end() }
    }

    private func begin(_ central: CBCentralManager) {
        guard !scanning, !ended else { return }
        scanning = true
        log.began(seconds: seconds, part: part)
        // 同一台设备的广播包和应答包是分开到的，名字、服务标识可能在后来的包里：要重复的也报上来，
        // 去重在 `BluetoothSurveyLog` 里做。
        central.scanForPeripherals(
            withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        queue.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in self?.end() }
    }

    private func end() {
        guard !ended else { return }
        ended = true
        if scanning { central?.stopScan() }
        for visit in visits.values {
            log.connection(number: visit.number, .timedOut, services: visit.listedServices)
            central?.cancelPeripheralConnection(visit.peripheral)
        }
        visits.removeAll()
        if scanning { log.finished() }
        central = nil
        finished?(scanning)
    }

    private func finish(_ peripheral: CBPeripheral, _ outcome: BluetoothSurveyConnection) {
        guard let visit = visits.removeValue(forKey: peripheral.identifier) else { return }
        log.connection(number: visit.number, outcome, services: visit.listedServices)
        central?.cancelPeripheralConnection(peripheral)
    }
}

extension BluetoothSurveyScanner: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            availability?(.usable)
            begin(central)
        case .poweredOff:
            availability?(.off)
            guard !scanning else { return end() }
            log.unavailable(.poweredOff)
            end()
        case .unauthorized:
            availability?(.notAllowed)
            guard !scanning else { return end() }
            log.unavailable(.unauthorized)
            end()
        case .unsupported:
            guard !scanning else { return end() }
            log.unavailable(.unsupported)
            end()
        case .unknown, .resetting:
            break
        @unknown default:
            break
        }
    }

    public func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any],
        rssi signal: NSNumber
    ) {
        guard !ended else { return }
        let advertised = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        let manufacturer = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let sighting = BluetoothSighting(
            name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
            services: advertised.map(\.uuidString), connectable: connectable, rssi: signal.intValue,
            manufacturerBytes: manufacturer?.count ?? 0,
            manufacturerDigest: manufacturer.flatMap { data in marks?(data) })
        let key = peripheral.identifier
        let seen = log.saw(key: key.uuidString, sighting)
        if let seen, seen.looksLikeCar {
            heardCar?(sighting.name)
            sighted?(
                BluetoothCarHeard(
                    device: BluetoothCarLinkCentral.digest(of: key),
                    advertisement: sighting.manufacturerDigest, name: sighting.name))
        }
        guard let seen, connects, seen.looksLikeCar,
            connectable != false, visited.count < Self.maxVisits, !visited.contains(key)
        else { return }
        visited.insert(key)
        visits[key] = Visit(number: seen.number, peripheral: peripheral)
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        queue.asyncAfter(deadline: .now() + Self.visitTimeout) { [weak self] in
            guard let self, let visit = self.visits[key] else { return }
            self.finish(visit.peripheral, .timedOut)
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard visits[peripheral.identifier] != nil else { return }
        peripheral.discoverServices(nil)
    }

    public func centralManager(
        _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?
    ) {
        finish(peripheral, .failed)
    }

    public func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?
    ) {
        // 我们自己列完断开的那一次，这里已经没有它了；还在的是对方先断的。
        finish(peripheral, .failed)
    }
}

extension BluetoothSurveyScanner: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard var visit = visits[peripheral.identifier] else { return }
        let services = peripheral.services ?? []
        guard error == nil, !services.isEmpty else {
            return finish(peripheral, error == nil ? .listed : .failed)
        }
        visit.pendingServices = services.count
        visits[peripheral.identifier] = visit
        for service in services { peripheral.discoverCharacteristics(nil, for: service) }
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?
    ) {
        guard var visit = visits[peripheral.identifier] else { return }
        visit.pendingServices -= 1
        if error == nil {
            let characteristics = (service.characteristics ?? []).map { characteristic in
                BluetoothServiceListing.Characteristic(
                    id: characteristic.uuid.uuidString, readable: characteristic.properties.contains(.read),
                    writable: !characteristic.properties.isDisjoint(with: [.write, .writeWithoutResponse]),
                    notifies: !characteristic.properties.isDisjoint(with: [.notify, .indicate]))
            }
            log.listed(
                number: visit.number,
                BluetoothServiceListing(id: service.uuid.uuidString, characteristics: characteristics))
            visit.listedServices += 1
        }
        visits[peripheral.identifier] = visit
        guard visit.pendingServices <= 0 else { return }
        // 每个服务都问过了：列出过至少一个算列完，一个都没列出来算没成。
        finish(peripheral, visit.listedServices > 0 ? .listed : .failed)
    }
}
#endif
