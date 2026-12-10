import CastLinkPorts
import Foundation

/// 仿真里的那片蓝牙：跟前有哪几台车机在广播、手机的蓝牙此刻用不用得了，由用例摆。
///
/// 它自己不听也不报——听的是 `VirtualBluetoothListening`（照规矩一段一段听的那一圈），它只管「此刻空中有什么」。
public final class VirtualBluetoothAir: @unchecked Sendable {
    /// 手机的蓝牙此刻的情形。
    public enum Availability: Sendable, Equatable {
        case usable
        /// 蓝牙关着。
        case off
        /// 没允许这个 App 用蓝牙。
        case notAllowed
        /// 系统还没说（用户还在看那个许可框）。
        case undetermined
    }

    enum Change: Sendable {
        case advertised(BluetoothCarHeard)
        case availability(Availability)
    }

    private let lock = NSLock()
    private var cars: [BluetoothCarHeard] = []
    private var availability = Availability.usable
    private var listener: (@Sendable (Change) -> Void)?

    public init() {}

    /// 此刻正在广播的那几台，照开始广播的先后。
    public var advertising: [BluetoothCarHeard] { lock.withLock { cars } }

    public var bluetooth: Availability { lock.withLock { availability } }

    /// 一台车机开始广播（上了电、它的投屏应用在前台、没在投）。正听着的那一段当场听到它。同一台设备再叫
    /// 一次是广播里的内容换了（名字、厂商数据）。
    public func advertise(_ car: BluetoothCarHeard) {
        let listener = lock.withLock { () -> (@Sendable (Change) -> Void)? in
            if let index = cars.firstIndex(where: { $0.device == car.device }) {
                cars[index] = car
            } else {
                cars.append(car)
            }
            return self.listener
        }
        listener?(.advertised(car))
    }

    /// 那台车机不广播了（开投了、关了投屏应用、走远了）。
    public func silence(device: String) {
        lock.withLock { cars.removeAll { $0.device == device } }
    }

    /// 手机的蓝牙换了情形（关了、不许这个 App 用了、用户点了允许）。
    public func bluetoothIs(_ now: Availability) {
        let listener = lock.withLock { () -> (@Sendable (Change) -> Void)? in
            availability = now
            return self.listener
        }
        listener?(.availability(now))
    }

    func observe(_ listener: @escaping @Sendable (Change) -> Void) {
        lock.withLock { self.listener = listener }
    }
}

/// 听车机的那一圈在仿真里的那一份：照同一份规矩（`BluetoothSurveyPlanner`）一段一段听 `VirtualBluetoothAir`，
/// 听到了谁、每一段怎么收的场，照先后报出去（`BluetoothListeningEvent`，控制器收它的那个入口）。
///
/// 真手机上那一圈在 App 的入口里，只在苹果平台上编。这里和它的分工一样：**什么时候听、听到哪里为止只问
/// `BluetoothSurveyPlanner`**，自己只管三样——到了起头的时候去问、把扫描器换成 `VirtualBluetoothAir`、把系统
/// 的钟换成注入的那一只。往外报的先后也照真手机那一圈：
/// - 一段听上了报「听上了」，接着把此刻正在广播的那几台各报一次；听着的时候新开始广播的当场报。
/// - 听满 `BluetoothSurveyPlanner.seconds` 报「这一段听满了」，紧接着问下一段，不歇。
/// - 开投了、App 离开前台了：正听着的那一段当场收掉，先报「我们不听了」（为什么），再报「这一段收场了、没
///   听满」；正好在两段之间的只报前一句。
/// - 蓝牙关着、没许可：报「用不了」（哪一种），这一轮到此为止，不紧接着再试——下一次起头再问。系统一直没说
///   能不能用的（许可框还开着）等满一段，照「还没说」报。
///
/// 起头的那几下由用例叫：`cameToFront()`（App 到了前台）、`castingChanged(to: false)`（投屏结束了；连接器正
/// 连着车机问热点也算在投，那一件由 `connectorIsWorking(_:)` 另说）、
/// `protocolChanged(useful: true)`（选的投屏协议换成了蓝牙帮得上的那一种）。给了连接器的话，真手机那一圈顺带
/// 告诉连接器的那几句（在听了、听到了一台、听满一段没听到、蓝牙能不能用）这里也照说，先后和往外报的一样是
/// 在锁里排定的。
///
/// 报出去的那几声由 `deliver(to:)` 一条一条交：它是一个一直不回来的调用，用例另起任务去等它。拨钟之前等
/// `isCaughtUp`——不等的话，钟一拨，这一段可能在「听到一台」被办完之前就算听满了。
public final class VirtualBluetoothListening: @unchecked Sendable {
    private struct Part {
        var ticket: Int
        var timer: any CancelToken
        /// 真的听上了（蓝牙用得了）；系统还没说能不能用的那一段是假。
        var listening: Bool
        var heardAny: Bool
    }

    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var queued = 0
        private var handled = 0
        func oneQueued() { lock.withLock { queued += 1 } }
        func oneHandled() { lock.withLock { handled += 1 } }
        var isEven: Bool { lock.withLock { queued == handled } }
    }

    private typealias ToConnector = @Sendable (BluetoothCarConnector) -> Void

    private let air: VirtualBluetoothAir
    private let clock: any TimeSource
    private let reports: AsyncStream<BluetoothListeningEvent>
    private let outbox: OrderedOutbox<BluetoothListeningEvent>
    private let toConnector: OrderedOutbox<ToConnector>?
    private let tally = Tally()
    private let lock = NSLock()
    private var planner: BluetoothSurveyPlanner
    /// 合起来算不算在投：有一次投屏，或者连接器正连着车机问热点。
    private var casting: Bool
    private var hasSession: Bool
    private var connectorWorks = false
    private var inFront = false
    private var useful = true
    private var part: Part?
    private var begun = 0

    /// - Parameters:
    ///   - casting: 起来的时候是不是已经在投。
    ///   - connector: 给了就照真手机那一圈顺带告诉它（见上）。
    public init(
        air: VirtualBluetoothAir, clock: any TimeSource, casting: Bool = false,
        connector: BluetoothCarConnector? = nil
    ) {
        self.air = air
        self.clock = clock
        self.casting = casting
        hasSession = casting
        planner = BluetoothSurveyPlanner(casting: casting)
        let (reports, continuation) = AsyncStream<BluetoothListeningEvent>.makeStream()
        self.reports = reports
        outbox = OrderedOutbox { continuation.yield($0) }
        toConnector = connector.map { connector in OrderedOutbox { say in say(connector) } }
        air.observe { [weak self] change in self?.airChanged(change) }
    }

    /// 把报出去的那几声照先后一条一条交给 `report`，办完一条才交下一条。一直不回来（到所在的任务被取消）。
    public func deliver(to report: @Sendable (BluetoothListeningEvent) async -> Void) async {
        for await event in reports {
            await report(event)
            tally.oneHandled()
        }
    }

    /// 报出去的那几声，`deliver(to:)` 那一头都办完了。
    public var isCaughtUp: Bool { tally.isEven }

    /// 起听过几段（没听上的也算）。
    public var partsBegun: Int { lock.withLock { begun } }

    /// 此刻是不是正听着一段。
    public var isListening: Bool { lock.withLock { part?.listening == true } }

    // MARK: 用例叫的那几下

    /// App 到了前台：一次起头。
    public func cameToFront() {
        act {
            inFront = true
            ask(opens: true)
        }
    }

    /// App 离开前台了：正听着的当场收掉，这一轮到此为止。
    public func leftFront() {
        act {
            inFront = false
            switch planner.leftForeground() {
            case .stop: cutShort(.notInFront)
            case .roundOver: queue(.stopped(.notInFront))
            case .none, .listenAgain: break
            }
        }
    }

    /// 有没有一次投屏变了（连接中也算）。开投了当场停；投屏结束了、连接器也没在办，是一次起头。
    ///
    /// 「在投」是两件事合起来的：有一次投屏（这里说），连接器正连着车机问热点（`connectorIsWorking(_:)` 说）。
    /// 两件事各有各的来处、各说各的，合起来算在这里面——在外面合好了再来说的话，两处同时变的那一下，后到的
    /// 那一句带的可能是合得早的旧数。
    public func castingChanged(to now: Bool) {
        act {
            hasSession = now
            busyChanged()
        }
    }

    /// 连接器是不是正连着车机问热点（`BluetoothCarConnection.isWorking`）：算在投，见 `castingChanged(to:)`。
    public func connectorIsWorking(_ now: Bool) {
        act {
            connectorWorks = now
            busyChanged()
        }
    }

    /// 选的投屏协议蓝牙帮不帮得上变了。换成帮得上的是一次起头；换成帮不上的，正听着的那一段听满了就到此为止。
    public func protocolChanged(useful now: Bool) {
        act {
            useful = now
            if now { ask(opens: true) }
        }
    }

    // MARK: 里面

    /// 握着锁办一件事：往外报的、告诉连接器的都只排先后；放开锁之后先说给连接器，再把往外报的交出去。
    private func act(_ work: () -> Void) {
        lock.withLock(work)
        toConnector?.flush()
        outbox.flush()
    }

    /// 两件事里有一件变了：合起来的「在投」跟着变的话，照规矩停或者再起头。
    private func busyChanged() {
        let now = hasSession || connectorWorks
        guard casting != now else { return }
        casting = now
        switch planner.castingChanged(to: now) {
        case .stop: cutShort(.casting)
        case .roundOver: queue(.stopped(.casting))
        case .listenAgain: ask(opens: true)
        case .none: break
        }
    }

    private func queue(_ event: BluetoothListeningEvent) {
        tally.oneQueued()
        outbox.queue(event)
    }

    private func tell(_ say: @escaping ToConnector) {
        toConnector?.queue(say)
    }

    private func ask(opens: Bool) {
        if opens, !useful {
            queue(.stopped(.otherProtocol))
            return
        }
        switch planner.mayListen(opens: opens, casting: casting, inFront: inFront, useful: useful || opens) {
        case .no:
            return
        case .over(let ending):
            switch ending {
            case .cast, .carFound:
                queue(.stopped(.casting))
            case .notInFront:
                tell { $0.stoppedListening() }
                queue(.stopped(.notInFront))
            case .introducing:
                queue(.stopped(.notInFront))
            case .notUseful:
                queue(.stopped(.otherProtocol))
            }
        case .listen(let ticket, _):
            begin(ticket)
        }
    }

    private func begin(_ ticket: Int) {
        begun += 1
        tell { $0.listening() }
        let seconds = TimeSpan.seconds(Int64(BluetoothSurveyPlanner.seconds))
        switch air.bluetooth {
        case .usable:
            let timer = clock.schedule(after: seconds) { [weak self] in self?.partIsUp(ticket) }
            part = Part(ticket: ticket, timer: timer, listening: true, heardAny: false)
            listenedIn()
        case .undetermined:
            // 系统还没说能不能用：这一段干等着，等满了照「还没说」报。
            let timer = clock.schedule(after: seconds) { [weak self] in self?.partIsUp(ticket) }
            part = Part(ticket: ticket, timer: timer, listening: false, heardAny: false)
        case .off, .notAllowed:
            cannotListen(air.bluetooth, ticket: ticket)
        }
    }

    /// 这一段真的听上了：报「听上了」，把此刻正在广播的那几台各报一次。
    private func listenedIn() {
        tell { $0.bluetoothIs(.usable) }
        queue(.partBegan)
        for car in air.advertising { hear(car) }
    }

    private func hear(_ car: BluetoothCarHeard) {
        part?.heardAny = true
        queue(.heard(car))
        tell { $0.heard(name: car.name) }
    }

    /// 蓝牙关着、没许可：报是哪一种，这一段算没听上，这一轮到此为止。
    private func cannotListen(_ why: VirtualBluetoothAir.Availability, ticket: Int) {
        part?.timer.cancel()
        part = nil
        if why == .off {
            tell { $0.bluetoothIs(.off) }
            queue(.unavailable(.poweredOff))
        } else {
            tell { $0.bluetoothIs(.notAllowed) }
            queue(.unavailable(.unauthorized))
        }
        planner.finished(ticket, listened: false)
    }

    /// 正听着的那一段被我们自己收掉：先说为什么不听了，再说这一段没听满。
    private func cutShort(_ why: BluetoothListeningEvent.Stopped) {
        let was = part
        was?.timer.cancel()
        part = nil
        queue(.stopped(why))
        if was?.listening == true { queue(.partEnded(whole: false)) }
    }

    /// 一段的时候到了。
    private func partIsUp(_ ticket: Int) {
        act {
            guard let was = part, was.ticket == ticket else { return }
            part = nil
            guard was.listening else {
                queue(.unavailable(.unknown))
                planner.finished(ticket, listened: false)
                return
            }
            queue(.partEnded(whole: true))
            if !was.heardAny {
                tell { $0.noLongerHeard(afterListening: BluetoothSurveyPlanner.seconds) }
            }
            if planner.finished(ticket, listened: true) == .again { ask(opens: false) }
        }
    }

    private func airChanged(_ change: VirtualBluetoothAir.Change) {
        act {
            guard let now = part else { return }
            switch change {
            case .advertised(let car):
                if now.listening { hear(car) }
            case .availability(.usable):
                // 用户点了允许：干等着的那一段从这一下听上（时候还照原来那一只闹钟算）。
                if !now.listening {
                    part?.listening = true
                    listenedIn()
                }
            case .availability(.undetermined):
                break
            case .availability(let why):
                cannotListen(why, ticket: now.ticket)
            }
        }
    }
}
