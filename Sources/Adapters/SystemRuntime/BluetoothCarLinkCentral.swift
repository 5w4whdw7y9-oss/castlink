#if canImport(CoreBluetooth)
import CastLinkPorts
import CoreBluetooth
import CryptoKit
import Foundation

/// 调试用：和车机的投屏应用之间的一条低功耗蓝牙通道，手机这一头（中心端）。
///
/// 听一段广播，听到像车机的（规矩在 `BluetoothSurveyLog`）就连上去：找点了名的那个服务，在它下面定下
/// 往哪个特征写、订哪个特征的通知（给了 `channels` 就由它定，它说「不做」就当场断开；没给就自己挑一个能订
/// 通知的、一个能写的），订上通知——到这里报 `opened`。之后别人叫它写就写一块（能带应答就带应答），车机推来
/// 一块就报一块。**它自己一个字节都不写**：写什么由拿着它的那一方定（`BluetoothProbeRun`）。
///
/// 对面要求先配对的（订通知、写、连接被拒，系统给的是「要认证 / 要加密」那几种错误）：记一笔、当场收场，
/// 不换下一台、不重试——每连一次，车机屏上都可能弹一次配对码。配对框弹着、没人点的
/// 那一种系统不来回话，认不出，到点按「建立超时」收场。
///
/// **连上了车机、通道没建成的那三种（这种摆法不做、通知订不上、要先配对）不自己断开蓝牙**：报 `failed`，连接
/// 留着，等拿着它的那一方来断（`close()`）——「连上之后至少保持多久」是那一方管的，这里当场断的话那一条就漏了
/// 这几种。连接留着的那一段里对方先断了，再报一条 `closed`；那一方一直不来（不该有），
/// `failedLinger` 之后自己断。
///
/// 像车机的不止一台时先连哪一台，规矩在 `BluetoothCarPicker`：先连广播里直接带着那个服务的；只是名字像的
/// 要让一小段。连不上、或者连上发现没有那个服务的那一台到此为止，**回头接着听下一台**（一轮最多
/// `maximumTries` 台，听的时间一共还是给的那么多）；都不成，报最后那一台是怎么不成的。每一台是在哪一步断的、
/// 系统给的错误编号，记一笔 `ble.gatt n= state= err=`。
///
/// 和 `BluetoothSurveyScanner` 是两件东西：那一个只听、最多列服务，里面没有「写」也没有「订通知」；这一个会
/// 订通知、会替人写。所以它只在预约了探测的时候才建。
///
/// 只往点了名的服务下面的特征写：只是名字像车机、没有那个服务的，连上之后什么都不做就断开。
/// 全部状态只在自己的串行队列上动；系统的回调也发到这条队列上。事件在这条队列上报。
public final class BluetoothCarLinkCentral: NSObject, BluetoothCarLink, @unchecked Sendable {
    /// 蓝牙的状态一直没定下来，等多久算了。
    public static let stateTimeout: TimeInterval = 10
    /// 连接最多等多久。
    public static let connectTimeout: TimeInterval = 8
    /// 连上之后找服务、找特征、订通知，一共最多多久。车机要是要求先配对，系统会弹框、车机屏上出 6 位码，用户得
    /// 看一眼、点一下。系统配对自己的时限是 30 秒，这里取一样长；原来是 15 秒，用户看码慢一点就到点了。
    public static let setupTimeout: TimeInterval = 30
    /// 通道开着最多多久。拿着它的那一方自己有时限（探测是从连上起算 30 秒），这是兜底，要比它长。
    public static let openTimeout: TimeInterval = 35
    /// 一次最多写多少字节。车机那一头是按 20 字节一块收发的；系统肯给更多也不多写。
    public static let chunkLimit = 20
    /// 一轮里最多连几台。
    public static let maximumTries = 3
    /// 连过一台回头接着听，至少再听这么久（广播一般一秒里就来一包）。
    public static let minimumResume: TimeInterval = 3
    /// 像车机的最多记着几台（要连它得一直拿着系统给的那个对象）。
    public static let maximumCandidates = 8
    /// 报了 `failed`（连接留给拿着它的那一方断）之后，那一方最多这么久不来就自己断。兜底用的，比那一方要保的
    /// 那一段（2 秒）长。
    public static let failedLinger: TimeInterval = 5

    private enum Stage {
        case idle
        case waitingForPower
        case listening
        case connecting
        case settingUp
        case open
        /// 通道没建成，已经报了 `failed`；蓝牙连接还在，等 `close()`。
        case failed
        case ended
    }

    private let log: BluetoothSurveyLog
    private let seconds: Int
    private let services: [CBUUID]
    private let channels: (@Sendable ([BluetoothServiceListing.Characteristic]) -> BluetoothLinkChannels?)?
    private let events: @Sendable (BluetoothCarLinkEvent) -> Void
    private let queue = DispatchQueue(label: "castlink.ble.link")
    private let memory: BluetoothCarPicker.Memory
    /// 广播里的厂商数据怎么取摘要（加盐的那一种）；不给就不取。
    private let marks: (@Sendable (Data) -> String)?
    /// 点了名的：只连记号对得上的那一台，别的像车机的照样记一笔、不连；听的工夫到头没听到它时的那道退路也
    /// 在它里面（`BluetoothNamedCar`）。没点名为 nil。只在 `queue` 上读写。
    private var named: BluetoothNamedCar?
    /// 点了名的那一回听到的、认不出是哪一台的像车机的：退路要连它时用。只在 `queue` 上读写。
    private var strangers: [String: (peripheral: CBPeripheral, advertisesService: Bool, connectable: Bool?)] =
        [:]
    /// 退路只走一回。
    private var stoodIn = false
    /// 听到的每一台广播里厂商数据的摘要：连上哪一台，就把那一台的报出去。只在 `queue` 上读写。
    private var advertisedMarks: [String: String] = [:]
    private var stage = Stage.idle
    /// 每换一步加一：到点的闹钟拿它认自己是不是过期的（「在听」这一步会回来不止一次，光看是哪一步不够）。
    private var epoch = 0
    /// 这条连接留着（`keep()`）：通道开着的兜底时限对它不生效。只在 `queue` 上读写。
    private var kept = false
    private var central: CBCentralManager?
    private var picker = BluetoothCarPicker(listeningSince: Instant(nanos: 0))
    private var candidates: [String: CBPeripheral] = [:]
    private var tries = 0
    private var lastFailure: BluetoothCarLinkEnding?
    /// 还能听多久；连着某一台的时候不算在里面。
    private var listenLeft: TimeInterval = 0
    private var listenBegan = DispatchTime.now()
    /// 手上正连着的那一台。
    private var peripheral: CBPeripheral?
    private var key: String?
    private var number = 0
    private var notifying: CBCharacteristic?
    private var writing: CBCharacteristic?
    private var pendingWrite: (@Sendable (Bool) -> Void)?
    /// 不带应答的那种写，系统说现在写不了时先放着的那一块。
    private var heldChunk: Data?

    /// - seconds: 听多久；这么久没有像车机的就收场。
    /// - carServices: 除了认得的那几个，广播了这些服务标识的也算像车机；连上之后要找的服务除了认得的那一个
    ///   （`BluetoothSurveyLog.defaultCarServices`）也算上它们，用头一个找得到的。车机广播里带的那个服务号
    ///   （`defaultCarAdvertisedServices` 里的 `6967`）只拿来认，连上之后不找它。
    /// - hints: 额外的认法（`BluetoothCarHint`）：广播对得上的也当成像车机去连。**只管认**——连上之后找的还是
    ///   上面那几个服务，没有就断开（那一台记成「没有那个服务」，回头听下一台），一个字节都不写。
    /// - channels: 那个服务下面发现了这些特征，写哪一个、订哪一个的通知；返回 nil 是「这种摆法不做」
    ///   （`unsupported`，什么都不写）。不给就自己挑。
    /// - only: 只连这一台（它的两样记号：设备的摘要、广播里那一串的摘要，对上一样就是它）。给了的话别的像车机的
    ///   听到了也不连——旁边另有一台车机在广播时不会连错；到点没听到它，照没听到车机收场（`noCar`）。不给是
    ///   听到像车机的就连。
    /// - notThese: 点了名才有用：别的记着的车机的记号。点名的那一台这一回没听到（多半是它的记号变了）、恰好
    ///   听到一台像车机的、它又不在这里面——听的工夫到头时照没点名那样连它（`BluetoothNamedCar.standIn`）。
    /// - mayStandIn: 许不许走上面那道退路。控制器自己去要的那几回不许（认不出是哪一台的不自动去碰）。
    /// - memory: 这个进程里已经知道不用再连的那几台（上一轮连上发现没有那个服务的、总连不上的）。几轮探测
    ///   共用一份，不然每一轮都先去连同一台不对的。
    /// - marks: 广播里的厂商数据怎么取摘要（加了盐的那一种，组合根给；这里只把数据递进去）。给了的话，像车机的那几笔
    ///   记录里带上它，连上哪一台就把那一台的两样记号报出去（`BluetoothCarLinkEvent.identified`）。
    /// - events: 走到哪一步了。在这个通道自己的队列上叫。每连一台报一次 `connecting`。
    public init(
        notes: any DiagnosticNotes, seconds: Int, carServices: [String] = [],
        hints: [BluetoothCarHint] = [],
        channels: (@Sendable ([BluetoothServiceListing.Characteristic]) -> BluetoothLinkChannels?)? = nil,
        only: BluetoothCarMarks? = nil, notThese: [BluetoothCarMarks] = [], mayStandIn: Bool = true,
        memory: BluetoothCarPicker.Memory = BluetoothCarPicker.Memory(),
        marks: (@Sendable (Data) -> String)? = nil,
        events: @escaping @Sendable (BluetoothCarLinkEvent) -> Void
    ) {
        self.marks = marks
        named = only.flatMap {
            $0.namesACar ? BluetoothNamedCar(only: $0, notThese: notThese, mayStandIn: mayStandIn) : nil
        }
        // 写错的标识不要：交给系统去造会让 App 当场退出（启动参数给的可能写错）。
        let extra = carServices.filter(BluetoothSurveyLog.isServiceIdentifier)
        log = BluetoothSurveyLog(
            notes: notes, carServices: BluetoothSurveyLog.defaultCarAdvertisedServices + extra, hints: hints)
        services = (BluetoothSurveyLog.defaultCarServices + extra).map { CBUUID(string: $0) }
        self.seconds = max(1, seconds)
        self.channels = channels
        self.memory = memory
        self.events = events
    }

    /// 开始听。叫第二次什么都不做。
    public func start() {
        queue.async { [self] in
            guard stage == .idle else { return }
            enter(.waitingForPower)
            central = CBCentralManager(
                delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            expire(after: Self.stateTimeout) { [weak self] in
                self?.log.unavailable(.unknown)
                self?.end(.unavailable)
            }
        }
    }

    public func write(_ chunk: Data, done: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard stage == .open, let peripheral, let writing, pendingWrite == nil,
                !chunk.isEmpty, chunk.count <= Self.chunkLimit
            else { return done(false) }
            if writing.properties.contains(.write) {
                pendingWrite = done
                peripheral.writeValue(chunk, for: writing, type: .withResponse)
            } else if peripheral.canSendWriteWithoutResponse {
                peripheral.writeValue(chunk, for: writing, type: .withoutResponse)
                done(true)
            } else {
                pendingWrite = done
                heldChunk = chunk
            }
        }
    }

    public func close() {
        queue.async { [self] in end(.closed, tells: false) }
    }

    /// 这条连接从现在起留着（要到了热点之后，`BluetoothCarLink.keep()`）：`openTimeout` 那只兜底的闹钟不再管它，
    /// 不退订、不断开，直到有人叫 `close()` 或者对方先断。
    public func keep() {
        queue.async { [self] in kept = true }
    }

    private func enter(_ next: Stage) {
        stage = next
        epoch += 1
    }

    private func now() -> Instant { Instant(nanos: Int64(DispatchTime.now().uptimeNanoseconds)) }

    /// 到时候还停在现在这一步（中间没换过步），就做 `work`。
    private func expire(after seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        let epoch = epoch
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.epoch == epoch else { return }
            work()
        }
    }

    private func listen(_ central: CBCentralManager) {
        guard stage == .waitingForPower else { return }
        log.began(seconds: seconds)
        listenLeft = TimeInterval(seconds)
        picker = BluetoothCarPicker(memory: memory, listeningSince: now())
        resumeListening(central)
    }

    /// 开始听，或者连过一台之后回头接着听。
    private func resumeListening(_ central: CBCentralManager) {
        enter(.listening)
        listenBegan = .now()
        // 名字、服务标识、能不能连可能在后来的包里：重复的也要。
        central.scanForPeripherals(
            withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        expire(after: listenLeft) { [weak self] in
            guard let self else { return }
            if self.standsInForTheNamedCar() { return }
            self.end(self.lastFailure ?? .noCar)
        }
        // 只凭名字像车机的要让一小段（先给广播里带着那个服务的机会）：到点再问一次该连谁。
        let grace = Double(BluetoothCarPicker.nameOnlyGrace.nanos) / 1_000_000_000
        expire(after: grace + 0.05) { [weak self] in self?.connectIfPicked() }
    }

    /// 点了名的那一台这一回听的工夫里没听到，可恰好听到一台像车机的、它又不是另一台记着的车：照没点名时那样
    /// 连它——记号变了的那一台自己就是这个样子，只认记号的话它在旁边也永远连不上。只退一回；连上了它的记号
    /// 照常报出去（`identified`），连接器看出和点名的对不上，记一笔 `ble.connect state=stood_in`。
    private func standsInForTheNamedCar() -> Bool {
        guard !stoodIn, tries == 0, let key = named?.standIn, let stranger = strangers[key] else {
            return false
        }
        stoodIn = true
        candidates[key] = stranger.peripheral
        picker.saw(
            key: key, looksLikeCar: true, advertisesService: stranger.advertisesService,
            connectable: stranger.connectable)
        connectIfPicked()
        return stage == .connecting
    }

    /// 该连哪一台了就去连。
    private func connectIfPicked() {
        guard stage == .listening, let central, let key = picker.pick(at: now()),
            let peripheral = candidates[key]
        else { return }
        let listened = Double(DispatchTime.now().uptimeNanoseconds &- listenBegan.uptimeNanoseconds)
        listenLeft -= listened / 1_000_000_000
        enter(.connecting)
        central.stopScan()
        self.peripheral = peripheral
        self.key = key
        number = log.number(of: key) ?? 0
        tries += 1
        peripheral.delegate = self
        events(.connecting)
        central.connect(peripheral, options: nil)
        expire(after: Self.connectTimeout) { [weak self] in self?.fail(.connectTimedOut) }
    }

    /// 手上这一台到此为止，记一笔它是在哪一步断的。连不上、连上发现没有那个服务的——还没进到那个服务里——
    /// 有次数、有时间就回头接着听下一台；别的（订不上、建立超时、对方断了、这种摆法不做）整件事收场。
    /// 系统给的错误是「要配对」那几种的，不管在哪一步，一律按「要配对」收场。
    private func fail(_ given: BluetoothCarLinkEnding, error: (any Error)? = nil) {
        guard stage != .ended else { return }
        // 已经报过 `failed`、连接留着等人来断的那一段里对方先断了：告诉拿着它的那一方一声（它就不用等满
        // 「至少保持」的那一段再来断一条已经没有的连接），到此为止。
        guard stage != .failed else { return end(.peerClosed) }
        let ending = Self.asksForPairing(error) ? .pairingRequired : given
        if peripheral != nil {
            log.linkEnded(number: number, ending: ending.rawValue, error: Self.word(error))
        }
        if let key {
            switch ending {
            case .serviceMissing: memory.lacksService(key)
            case .connectFailed, .connectTimedOut: memory.connectFailed(key)
            default: break
            }
        }
        let wrongOne = ending == .serviceMissing || ending == .connectFailed || ending == .connectTimedOut
        guard wrongOne, stage == .connecting || stage == .settingUp, tries < Self.maximumTries, let central
        else { return end(ending) }
        lastFailure = ending
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        notifying = nil
        writing = nil
        peripheral = nil
        key = nil
        listenLeft = max(listenLeft, Self.minimumResume)
        picker.resumed(at: now())
        resumeListening(central)
    }

    private static func asksForPairing(_ error: (any Error)?) -> Bool {
        guard let error = error as NSError? else { return false }
        return BluetoothSurveyLog.asksForPairing(domain: error.domain, code: error.code)
    }

    /// 系统的错误写成 `<哪一类>:<编号>`（`BluetoothSurveyLog.errorWord`）。
    private static func word(_ error: (any Error)?) -> String? {
        guard let error = error as NSError? else { return nil }
        return BluetoothSurveyLog.errorWord(domain: error.domain, code: error.code)
    }

    private func end(_ ending: BluetoothCarLinkEnding, tells: Bool = true) {
        guard stage != .ended else { return }
        let was = stage
        // 连着车机、通道没建成的那三种：蓝牙连接先不断，报 `failed`，等拿着它的那一方来断。
        if tells, peripheral != nil, was == .settingUp || was == .open, ending.leavesTheConnectionUp {
            enter(.failed)
            let waiting = pendingWrite
            pendingWrite = nil
            heldChunk = nil
            events(.failed(ending))
            waiting?(false)
            expire(after: Self.failedLinger) { [weak self] in self?.end(.closed, tells: false) }
            return
        }
        // 报过 `failed` 的只再报一种：连接留着的那一段里对方先断了。
        let tells = tells && (was != .failed || ending == .peerClosed)
        enter(.ended)
        if was == .listening { central?.stopScan() }
        if let peripheral {
            if let notifying, notifying.isNotifying { peripheral.setNotifyValue(false, for: notifying) }
            central?.cancelPeripheralConnection(peripheral)
        }
        if was != .idle, was != .waitingForPower { log.finished() }
        let waiting = pendingWrite
        pendingWrite = nil
        heldChunk = nil
        notifying = nil
        writing = nil
        peripheral = nil
        key = nil
        candidates = [:]
        central = nil
        if tells { events(.closed(ending)) }
        waiting?(false)
    }

    private var writeType: CBCharacteristicWriteType {
        writing?.properties.contains(.write) == true ? .withResponse : .withoutResponse
    }
}

extension BluetoothCarLinkCentral: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            listen(central)
        case .poweredOff:
            if stage == .waitingForPower { log.unavailable(.poweredOff) }
            end(.unavailable)
        case .unauthorized:
            if stage == .waitingForPower { log.unavailable(.unauthorized) }
            end(.unavailable)
        case .unsupported:
            if stage == .waitingForPower { log.unavailable(.unsupported) }
            end(.unavailable)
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
        guard stage == .listening else { return }
        let advertised = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        let manufacturer = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let mark = manufacturer.flatMap { data in marks?(data) }
        let sighting = BluetoothSighting(
            name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
            services: advertised.map(\.uuidString), connectable: connectable, rssi: signal.intValue,
            manufacturerBytes: manufacturer?.count ?? 0, manufacturerDigest: mark)
        let key = peripheral.identifier.uuidString
        if let mark { advertisedMarks[key] = mark }
        log.saw(key: key, sighting)
        // 记不记这一笔（上面）和连不连它（下面）是两回事：同一台后来的包照样看——头一包说不可连、名字和服务
        // 标识晚到的，后面都接得上。
        let judged = log.judge(sighting)
        // 点了名的：不是那一台的到此为止（上面那一笔照记）。广播里那一串可能在后来的包里才有，所以每一包都拿
        // 这一台到现在为止见过的那一份来对。认不出的像车机的先记着：听的工夫到头、点名的那一台没听到时，恰好
        // 一台的话退到它（`standsInForTheNamedCar`）。
        if named != nil {
            let heard = named?.heard(
                key: key, device: Self.digest(of: peripheral.identifier),
                advertisement: advertisedMarks[key], looksLikeCar: judged.looksLikeCar)
            if heard != .theOne {
                // 像不像车机见过一次就算（名字、服务标识不是每一包都带）：记着的那一台不因为这一包不像就拿掉；
                // 后来对上是另一台记着的车的才拿掉。
                if heard == .anotherCarWeKnow {
                    strangers[key] = nil
                } else if judged.looksLikeCar || strangers[key] != nil {
                    let before = strangers[key]
                    strangers[key] = (
                        peripheral, judged.advertisesCarService || before?.advertisesService == true,
                        connectable ?? before?.connectable
                    )
                }
                return
            }
        }
        if judged.looksLikeCar, candidates[key] == nil, candidates.count < Self.maximumCandidates {
            candidates[key] = peripheral
        }
        guard candidates[key] != nil else { return }
        picker.saw(
            key: key, looksLikeCar: judged.looksLikeCar, advertisesService: judged.advertisesCarService,
            connectable: connectable)
        connectIfPicked()
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard stage == .connecting, peripheral === self.peripheral else { return }
        enter(.settingUp)
        log.connected(number: number, deviceDigest: Self.digest(of: peripheral.identifier))
        let mark = key.flatMap { advertisedMarks[$0] }
        events(
            .identified(
                BluetoothCarMarks(advertisement: mark, device: Self.digest(of: peripheral.identifier))))
        events(.connected)
        peripheral.discoverServices(services)
        expire(after: Self.setupTimeout) { [weak self] in self?.fail(.setupTimedOut) }
    }

    /// 系统给这台设备的标识的短摘要：`sha256:` 加 SHA‑256 的前 8 位小写十六进制。只为看这个标识前后几趟变没变；
    /// 标识的原文不出这个文件、不进记录。
    static func digest(of identifier: UUID) -> String {
        let hash = SHA256.hash(data: Data(identifier.uuidString.utf8))
        return "sha256:" + hash.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    public func centralManager(
        _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?
    ) {
        guard peripheral === self.peripheral else { return }
        fail(.connectFailed, error: error)
    }

    public func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?
    ) {
        // 我们自己断开的那一次（收场了，或者这一台到此为止、回头听下一台了），手上已经不是它，不理；
        // 手上还是它的，是对方先断的。
        guard peripheral === self.peripheral else { return }
        fail(stage == .connecting ? .connectFailed : .peerClosed, error: error)
    }
}

extension BluetoothCarLinkCentral: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard stage == .settingUp, peripheral === self.peripheral else { return }
        let found = (peripheral.services ?? []).first { services.contains($0.uuid) }
        guard error == nil, let found else { return fail(.serviceMissing, error: error) }
        peripheral.discoverCharacteristics(nil, for: found)
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?
    ) {
        guard stage == .settingUp, peripheral === self.peripheral, notifying == nil else { return }
        let all = service.characteristics ?? []
        guard error == nil, !all.isEmpty else { return fail(.serviceMissing, error: error) }
        func notifies(_ characteristic: CBCharacteristic) -> Bool {
            !characteristic.properties.isDisjoint(with: [.notify, .indicate])
        }
        func writable(_ characteristic: CBCharacteristic) -> Bool {
            !characteristic.properties.isDisjoint(with: [.write, .writeWithoutResponse])
        }
        let listing = all.map {
            BluetoothServiceListing.Characteristic(
                id: $0.uuid.uuidString, readable: $0.properties.contains(.read), writable: writable($0),
                notifies: notifies($0))
        }
        log.listed(
            number: number, BluetoothServiceListing(id: service.uuid.uuidString, characteristics: listing))
        let listens: CBCharacteristic
        let writes: CBCharacteristic
        if let channels {
            // 由脚本定：它说不做的摆法当场收场；它点的那两个要真在、真能订 / 能写。
            guard let chosen = channels(listing) else { return fail(.unsupported) }
            func named(_ id: String) -> CBCharacteristic? {
                all.first { $0.uuid.uuidString.caseInsensitiveCompare(id) == .orderedSame }
            }
            guard let toListen = named(chosen.notifies), notifies(toListen),
                let toWrite = named(chosen.writes),
                writable(toWrite)
            else { return fail(.serviceMissing) }
            listens = toListen
            writes = toWrite
        } else {
            // 一个订通知、一个写。两样分在两个特征上的先挑不是同一个的；只有一个特征两样都行的就都用它。
            guard let toListen = all.first(where: notifies),
                let toWrite = all.first(where: { writable($0) && $0 !== toListen })
                    ?? all.first(where: writable)
            else { return fail(.serviceMissing) }
            listens = toListen
            writes = toWrite
        }
        notifying = listens
        writing = writes
        peripheral.setNotifyValue(true, for: listens)
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard stage == .settingUp, peripheral === self.peripheral, characteristic === notifying else {
            return
        }
        guard error == nil, characteristic.isNotifying else { return fail(.subscribeFailed, error: error) }
        enter(.open)
        let most = min(Self.chunkLimit, peripheral.maximumWriteValueLength(for: writeType))
        events(.opened(maximumChunk: max(1, most)))
        expire(after: Self.openTimeout) { [weak self] in
            // 留着的那一条（`keep()`）不照这只兜底的闹钟断。
            guard let self, !self.kept else { return }
            self.end(.closed)
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?
    ) {
        guard stage == .open, characteristic === notifying, error == nil, let value = characteristic.value,
            !value.isEmpty
        else { return }
        events(.received(value))
    }

    public func peripheral(
        _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?
    ) {
        guard characteristic === writing, heldChunk == nil, let done = pendingWrite else { return }
        // 写被拒是因为对面要求先配对：整条通道按「要配对」收场（收场时那一块照样回「没写成」）。
        if Self.asksForPairing(error) { return fail(.pairingRequired, error: error) }
        pendingWrite = nil
        if let error { log.linkEnded(number: number, ending: "writeRefused", error: Self.word(error)) }
        done(error == nil)
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard stage == .open, let writing, let chunk = heldChunk, let done = pendingWrite else { return }
        heldChunk = nil
        pendingWrite = nil
        peripheral.writeValue(chunk, for: writing, type: .withoutResponse)
        done(true)
    }
}
#endif
