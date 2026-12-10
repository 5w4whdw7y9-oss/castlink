import BrowserReceiver
import CarLifeSink
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation

/// 仿真出来的「一部手机 + 一台车」：跑的是真的 `CastController`，网络、车机、屏幕采集、编码器都是仿真。
/// 给 SwiftUI 预览、App 的演示模式和测试用。
///
/// 时钟由调用方给：预览和测试用 `VirtualClock`——不推它，状态就停在那一刻；演示模式用系统时钟，一切按真实时间走。
public final class DemoWorld: @unchecked Sendable {
    /// 演示里那台车机在仿真网络里的地址。
    public static let carAddress = "192.168.43.77"
    /// 浏览器接收端的端口：只用来拼地址给界面看，仿真里不真的监听。
    public static let browserReceiverPort: UInt16 = 8080
    /// 手动连接里可选的协议。
    public static let manualProtocols = [SinkID("easyconn.reverse")]

    private static let carService = ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp"))
    private static let invite = TransportEndpoint(host: carAddress, port: 10930)

    public let controller: CastController
    private let runtime: RuntimeEnv
    private let clock: any TimeSource
    private let directory: InMemoryServiceDirectory
    private let screens: Screens
    private let browsers: Browsers
    private let lock = NSLock()
    private var car: VirtualEasyConnCar?
    private var silentCar: (any TransportListener)?
    private var screenTimer: (any CancelToken)?
    private var screenChanges: Int64 = 0

    /// - Parameters:
    ///   - handshakeTimeout: 亿连握手的时限（真实时间）。定格在「正在连接」的预览把它拉长。
    ///   - notes: 插件与编排器「记一笔」记到哪里（现场诊断记录），没给就不记。
    ///   - accessoryIdentity: MFi 证书此刻是什么情形，控制器来问时答什么（`CastEnvironment.accessoryIdentity`）；
    ///     不给就和产品里没接这件事的组合根一样，快照里那一项是空的。
    ///   - bluetoothCastSavingInto: 给了它，控制器接「蓝牙听到的车机」那一种开投
    ///     （`CastController.castToCarHeardOverBluetooth`），车机给的热点记进这个库。用例拿它看界面那一头跟不跟
    ///     着库变；平常不给。
    public init(
        clock: any TimeSource, store: any KeyValueStore = InMemoryKeyValueStore(),
        handshakeTimeout: TimeSpan = .seconds(10),
        notes: (any DiagnosticNotes)? = nil,
        accessoryIdentity: (@Sendable () -> AccessoryIdentityStatus)? = nil,
        bluetoothCastSavingInto carWiFi: (any CarWiFiStore)? = nil,
        askingCarOverBluetooth askCar: (@Sendable () async -> Void)? = nil
    ) {
        let directory = InMemoryServiceDirectory()
        let addresses = VirtualLocalAddresses([
            LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28),
            LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24),
        ])
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
            serviceBrowser: directory, videoEncoders: SyntheticVideoEncoderFactory(),
            localAddresses: addresses, notes: notes)
        let screens = Screens()
        let browsers = Browsers()
        // 三种投屏协议，次序和 App 的组合根一样（设置里的下拉照这个次序列）：EasyConn、CL、车机浏览器。
        // 演示里没有 CL 的车机在听：选了它，列表里是它固定报的那一行，点了连不上。
        let sinks: [any ProjectionSink] = [
            EasyConnReverseSink(handshakeTimeoutNanos: UInt64(handshakeTimeout.nanos)),
            CarLifeSink(),
            BrowserReceiverSink(preferred: .hd1080p30) { _ in browsers.makeListener() },
        ]
        let sources: [SourceOption] = [SourceOption(id: DemoContentSource.sourceID) { screens.makeSource() }]
        var environment = CastEnvironment(
            runtime: runtime, sinks: sinks, sources: sources, store: store, localAddresses: addresses)
        environment.accessoryIdentity = accessoryIdentity
        // 和 App 的组合根一样：首页那张车机清单只列 EC 的车机。
        environment.carListProtocols = [sinks[0].id]
        if let carWiFi {
            environment.carWiFi = carWiFi
            environment.allowsBluetoothCast = true
        }
        // 用例要看「控制器经蓝牙向车机要」的那一声：接上那个口子（名下都算没存着热点）。
        if let askCar {
            environment.allowsBluetoothCast = true
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in false }, askCar: askCar)
        }
        controller = CastController(environment)
        self.runtime = runtime
        self.clock = clock
        self.directory = directory
        self.screens = screens
        self.browsers = browsers
    }

    // MARK: 车机

    /// 车机打开了投屏应用：在邀请口上等手机连，连上就一直拉帧。
    public func startCar() {
        let car = VirtualEasyConnCar(
            inviteEndpoint: Self.invite, width: 1908, height: 672, pullCount: 10_000_000,
            enforceFirstFrameCheck: true, reconnectable: true)
        car.start(env: runtime)
        lock.withLock { self.car = car }
    }

    /// 车机在邀请口上听着、却不应答：握手停在半路，直到握手时限到。
    public func startSilentCar() throws {
        let listener = try runtime.fabric.listen(on: Self.invite)
        lock.withLock { silentCar = listener }
    }

    /// 车机出现在网络上（服务广播）。只广播不代表有车在听：要出画面还得 `startCar()`。
    public func announceCar(name: String = "我的车") {
        directory.publish(
            ServiceInstance(
                id: Self.carService, addresses: [Self.carAddress], port: 49850,
                txt: ["ec_name": name, "port": "10930", "huid": "HU-0001"]))
    }

    public func withdrawCar() {
        directory.withdraw(Self.carService)
    }

    /// 车机屏幕上有一根手指按下（`down`）或者抬起，在镜像视图的左上角一带。返回这一下发没发出去：车机没起、
    /// 没连着时是 false。
    @discardableResult
    public func touchCarScreen(down: Bool) async -> Bool {
        guard let car = lock.withLock({ self.car }) else { return false }
        return await car.touch(down ? .down : .up, viewX: 120, viewY: 120)
    }

    public func denyLocalNetwork() {
        directory.denyPermission()
    }

    public func grantLocalNetwork() {
        directory.grantPermission()
    }

    /// 一个车机浏览器打开了接收页。没在投车机浏览器时返回 false。
    @discardableResult
    public func openBrowserViewer() -> Bool {
        browsers.connectViewer()
    }

    // MARK: 屏幕

    /// 送进内容源的触摸，按先后（最近那一次投屏的；一次都没投过是空的）。
    public var touches: [TouchEvent] { screens.currentSource?.touches ?? [] }

    /// 从现在起每一次投屏的内容源一开始就起不来，说的是这一种原因（比如没有 MFi 证书、手机没接受它）；给 nil 恢复正常。
    /// 正在投的那一次不受影响。
    public func refuseCasts(because ending: ContentSourceEnding?) {
        screens.refuse(because: ending)
    }

    /// 画面变了一次：给正在投的那一路送一帧。没在投时返回 false。
    @discardableResult
    public func changeScreen() -> Bool {
        guard let capture = screens.current else { return false }
        let index = lock.withLock { () -> Int64 in
            screenChanges += 1
            return screenChanges
        }
        _ = capture.emit(ptsNanos: index * 33_333_333)
        return true
    }

    /// 屏幕一直在动：按给定的时钟每 33 毫秒变一次。演示模式用；预览和测试按需调 `changeScreen()`。
    public func keepScreenMoving() {
        let token = clock.schedule(after: .milliseconds(33)) { [weak self] in
            guard let self else { return }
            self.changeScreen()
            self.keepScreenMoving()
        }
        replaceScreenTimer(with: token)
    }

    public func stopScreen() {
        replaceScreenTimer(with: nil)
    }

    /// 换下旧的定时器：持锁期间仅替换引用，释放锁后再取消旧定时器，避免与取消回调互锁。
    private func replaceScreenTimer(with token: (any CancelToken)?) {
        let old = lock.withLock { () -> (any CancelToken)? in
            defer { screenTimer = token }
            return screenTimer
        }
        old?.cancel()
    }

    // MARK: 等待

    public struct TimedOut: Error, CustomStringConvertible {
        public let description: String
    }

    /// 等控制器的快照满足条件。轮询，最多等 `seconds` 秒真实时间；虚拟时钟不会因此往前走。
    public func waitUntil(
        _ what: String, seconds: Double = 10, _ condition: @Sendable (CastSnapshot) -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(await controller.snapshot) {
            guard Date() < deadline else { throw TimedOut(description: "等不到：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

/// 每次投屏新建一路屏幕采集（源只能启动一次），留着最新那一路好往里送画面。
private final class Screens: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: SyntheticScreenCapture?
    private var latestSource: DemoContentSource?
    private var refusal: ContentSourceEnding?

    func makeSource() -> DemoContentSource {
        let capture = SyntheticScreenCapture()
        let source = DemoContentSource(capture: capture, refusal: lock.withLock { refusal })
        lock.withLock {
            latest = capture
            latestSource = source
        }
        return source
    }

    func refuse(because ending: ContentSourceEnding?) {
        lock.withLock { refusal = ending }
    }

    var current: SyntheticScreenCapture? { lock.withLock { latest } }
    var currentSource: DemoContentSource? { lock.withLock { latestSource } }
}

/// 每次投到车机浏览器新建一个内存监听口，留着最新那个好让「车机浏览器」连上来。
private final class Browsers: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: InMemoryBrowserListener?
    private var openPages: [InMemoryBrowserChannel] = []

    func makeListener() -> InMemoryBrowserListener {
        let listener = InMemoryBrowserListener()
        lock.withLock { latest = listener }
        return listener
    }

    func connectViewer() -> Bool {
        guard let listener = lock.withLock({ latest }) else { return false }
        let page = listener.connectViewer()
        lock.withLock { openPages.append(page) }
        return true
    }
}
