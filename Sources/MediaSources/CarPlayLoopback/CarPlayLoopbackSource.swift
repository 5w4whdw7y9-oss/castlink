import BinaryPlist
import CarPlayCrypto
import CarPlayPairing
import CarPlayReceiverControl
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage

/// CarPlay 回环内容源：本机起一个 AirPlay 接收端，iPhone（或仿真手机）连上来投 CarPlay，
/// 解出的 Annex-B 视频帧作为统一 `MediaFrame` 进入管线，再由任意 Sink 转发给车机。
///
/// 组合：`CarPlayReceiverControl`（RTSP 控制面 + 配对 + 加密切换）+
/// `CarPlayScreenStream`（投屏数据流解帧解密）。四个口一直接听：控制（RTSP）、事件、媒体（数据流）、音频。
///
/// 连接按「通话」组织（`CallDesk`）：一条控制连接验证通过才成为当前通话；没打通的、来探测的连接不占位置，
/// 手机重拨照样接。手机走了（连接都断了）帧流不结束——车机那头还连着——手机回来接着出画面，从参数集和
/// 关键帧开始；同一通电话里手机只停画面再重新起（锁屏）也一样。帧流只在 `stop()` 时结束。
public final class CarPlayLoopbackSource: ProjectionSource, @unchecked Sendable {
    public let id = SourceID("carplay.loopback")
    public let capabilities: SourceCapabilities

    private let controlEndpoint: TransportEndpoint
    private let mediaEndpoint: TransportEndpoint
    private let eventEndpoint: TransportEndpoint
    private let audioEndpoint: TransportEndpoint
    private let accessoryID: Data
    private let accessoryLTSK: Data
    private let accessoryLTPK: Data
    /// 配过对的手机（controllerID → Ed25519 长期公钥）：构造时给的，加上运行中配上的。
    private let paired: PairedControllers
    private let setupPIN: String
    private let deviceName: String
    /// `GET /info` / Bonjour 的 deviceID（MAC 风格）；由 accessoryID 派生，保证稳定一致。
    private let deviceID: String
    private let authSetup: (@Sendable (Data) throws -> Data)?
    private let media: CarPlayMediaHooks
    private let peerAdmission: PeerAdmission?
    private let display: CarPlayDisplayDeclaration
    private let videoBackpressureEnabled: Bool
    private let videoBackpressureMaxPause: TimeSpan
    private let videoBackpressureCooldown: TimeSpan
    private let yieldsMainAudio: Bool

    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []
    private var handlers: HandlerTasks?
    private var listeners: [any TransportListener] = []
    private var frameContinuation: AsyncStream<MediaFrame>.Continuation?
    private var desk: CallDesk?
    private var board: MediaBoard?
    private var chaser: KeyframeChaser?
    private var backpressureGate: VideoBackpressureGate?
    /// 手机向车要麦克风的声音那本账（见 `MicrophoneDesk`）。跟着接收端一辈子：听「要 / 不要」的人可以在
    /// 启动之前就订上。
    private let microphone = MicrophoneDesk()
    /// 主声音这件事走到哪一步了（见 `setReceiverHoldsAudio`）。
    private enum MainAudioHold {
        /// 没有这回事：主声音照平常归手机。
        case none
        /// 向手机发了「拿走」（或者等它连上来再发），它还没说照办了。
        case asked
        /// 手机说了主声音归配件。之后它再说归它自己，就是用户在车载界面上按了播放。
        case held
    }
    private var mainAudioHold = MainAudioHold.none
    /// 手机是在第几通电话里说「照办了」的。换了一通（它重新打进来），它那头的模式从初始值起、我们也在新的
    /// 事件通道上重新说了「拿走」：要它在这一通里再说一次照办才算数——不然新一通开头那句「主声音归我」
    /// 会被当成它要回去了。
    private var mainAudioHeldInCall: Int?
    private var audioReclaimListeners: [Int: AsyncStream<Void>.Continuation] = [:]
    private var nextAudioReclaimListener = 0
    /// 这一次启动里「手机说主声音归谁」记了几笔（见 `maxMainAudioNotes`）。
    private var mainAudioNotes = 0
    /// 一次启动里「手机说主声音归谁」逐笔最多记这么多：平常一通两三笔，手机要是来回说个不停不让它刷满记录。
    static let maxMainAudioNotes = 40
    /// 这一次启动用的诊断记录（`start` 给的）；没在听时是 nil。
    private var notes: (any DiagnosticNotes)?
    /// 有一次喊停正在进行时是它走完的信号；没有就是 nil。
    private var stopping: OneShotSignal?
    /// 有一次启动正在进行时是它走完（成了或者没成）的信号；没有就是 nil。
    private var starting: OneShotSignal?
    /// 启动成了、还没喊停。
    private var running = false
    private var receiverObserver: (@Sendable (ReceiverEvent) -> Void)?
    private var pairingObserver: (@Sendable (Data, Data) -> Void)?
    private var controlObserver: (@Sendable () -> Void)?
    private var controlDepartureObserver: (@Sendable () -> Void)?
    /// 控制口上此刻有几条连接在：接进来时加一，它的任务走到头时减一。
    private var controlConnections = 0
    private var listening: ListeningPorts?
    /// 事件通道。不标 `private`：整条链路上「哪一通的通道由谁来摘」的接线，用例要直接摆布它才钉得住
    /// （`CarPlayEventChannelCallWiringTests`）。
    let events: EventBox
    private var formatStorage: NegotiatedFormat = .hd1080p30
    private var format: NegotiatedFormat {
        get { lock.withLock { formatStorage } }
        set { lock.withLock { formatStorage = newValue } }
    }

    /// - Parameter authSetup: 配件认证这一步（`POST /auth-setup`，验证前或验证后均支持；我们自己的真机记录里均在验证之后发）交给外面做。给了：把手机
    ///   发来的请求体原样交给它、把它返回的原样回给手机；手机没做完这一步就来 SETUP，或者它抛了错，这条控制
    ///   连接断开（别的连接、下一通电话不受影响）。不给（默认）：没有这一步，手机发来的话回 501。
    ///   这一层不看请求和应答里的内容，也不碰证书。在处理那条控制连接的任务里叫它，别在里面等。
    /// - Parameter media: 声音和时钟同步交给外面去收（见 `CarPlayMediaHooks`）。默认没有：声音口是按字节流
    ///   连接的占位。
    /// - Parameter deviceID: `GET /info` 里报的 deviceID（MAC 地址的写法）。不给就由 `accessoryID` 派生。
    /// - Parameter peerAdmission: 四个口上接进来的连接收不收（见 `PeerAdmission`、现成的几道在
    ///   `PeerAdmissions` 里），给它对端的地址。四个口开着的时候同一个网络里谁都连得进来；光连进来拿不到
    ///   画面（要先过配对验证），但能捣乱——画面口、事件口上「后来的顶掉先来的」，别人连一下，手机那条就被关了；
    ///   没验证的控制连接只留几条，别人多连几条，正在握手的手机被挤出去；配对码又是公开的默认值。
    ///   不收的连接在向接听台登记之前就关掉：不占通话的位置、顶不掉谁、走不到配对、也不算「手机来了」，
    ///   只记一笔 `carplay.receiver.rejected`（有上限）。不给（默认）就都收。
    /// - Parameter display: 报给手机的这块屏里像素和帧率之外的那几样：物理上多宽、带不带安全区、答应启用
    ///   哪些功能（见 `CarPlayDisplayDeclaration`）。手机按物理尺寸定界面画多大、拉不拉伸。
    /// - Parameter yieldsMainAudio: 接收端把声音让给它自己别的音源时，要不要在车载协议这一头把主声音从手机
    ///   拿走（见 `setReceiverHoldsAudio`）。默认要；真手机上没验过。
    public init(
        controlEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7000"),
        mediaEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7100"),
        eventEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7200"),
        audioEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7300"),
        accessoryID: Data, accessoryLTSK: Data, accessoryLTPK: Data,
        knownControllers: [Data: Data], setupPIN: String = "3939",
        deviceName: String = "CastLink",
        deviceID: String? = nil,
        capabilities: SourceCapabilities = SourceCapabilities(
            codecs: [.h264, .h265], maxWidth: CarPlayReceiverInfo.maxDisplaySide,
            maxHeight: CarPlayReceiverInfo.maxDisplaySide, maxFPS: 60, providesAudio: true),
        authSetup: (@Sendable (Data) throws -> Data)? = nil,
        media: CarPlayMediaHooks = CarPlayMediaHooks(),
        peerAdmission: PeerAdmission? = nil,
        display: CarPlayDisplayDeclaration = CarPlayDisplayDeclaration(),
        videoBackpressureEnabled: Bool = false,
        videoBackpressureMaxPause: TimeSpan = .seconds(1),
        videoBackpressureCooldown: TimeSpan = .seconds(1),
        yieldsMainAudio: Bool = true,
        initialNightMode: Bool = false
    ) {
        self.controlEndpoint = controlEndpoint
        self.mediaEndpoint = mediaEndpoint
        self.eventEndpoint = eventEndpoint
        self.audioEndpoint = audioEndpoint
        self.accessoryID = accessoryID
        self.accessoryLTSK = accessoryLTSK
        self.accessoryLTPK = accessoryLTPK
        paired = PairedControllers(knownControllers)
        self.setupPIN = setupPIN
        self.deviceName = deviceName
        self.deviceID = deviceID ?? Self.macStyleID(from: accessoryID)
        // 启动调用返回时只是听上了，画面要等手机连过来（`SourceCapabilities.firstPictureComesLater`）。
        self.capabilities = capabilities.whoseFirstPictureComesLater()
        self.authSetup = authSetup
        self.media = media
        self.peerAdmission = peerAdmission
        self.display = display
        self.videoBackpressureEnabled = videoBackpressureEnabled
        self.videoBackpressureMaxPause = videoBackpressureMaxPause
        self.videoBackpressureCooldown = videoBackpressureCooldown
        self.yieldsMainAudio = yieldsMainAudio
        events = EventBox(initialNightMode: initialNightMode)
    }

    /// 接收端上发生的、上层可能关心的事。每件都同时记一笔（主题 `carplay.receiver`，`event` 是下面的名字）。
    /// `call` 是第几通电话（从 1 起，每换一通加一）。喊停时不报。
    public enum ReceiverEvent: Sendable, Equatable {
        /// 一条控制连接验证通过，成了当前通话。上一通还在的话被它顶掉（不另报结束）。
        case callStarted(call: Int)
        /// 当前通话的控制连接断了：这一通结束。帧流还开着，等手机再打来。
        case callEnded(call: Int)
        /// 画面那一路连上了。同一通电话里可以反复（手机锁屏时只停画面，回来重新起）。
        case videoStarted(call: Int)
        /// 画面那一路断了，通话还在。
        case videoStopped(call: Int)
        /// 手机在这一通里要了一路声音（`SETUP` 里类型 100 / 101 / 102 的流），我们应了。同一通里可以反复。
        /// 真手机在会话一开头、画面那一路之前就要音乐那一路（102）；一路都不要的那一通，手机的声音没进投屏。
        case audioSetUp(call: Int, streamType: Int)
        /// 事件通道连上了。
        case eventChannelOpened(call: Int)
        /// 事件通道断了，通话还在。`videoStillUp`：画面那一路还连着——这时画面照出，但触控、按键、要关键帧
        /// 都送不到手机，直到它把事件通道重新连上。
        case eventChannelClosed(call: Int, videoStillUp: Bool)
        /// 四个监听口之一自己没了（如 App 被系统挂起收回套接字）且在原端口重听多次均失败。
        case listenerLost(name: String, loss: TransportListenerLoss)
    }

    /// 监听口意外结束后在原端口重听的退避时刻表（3 次共 1.9 秒；均失败则立即上报 `listenerLost`）。
    public static let defaultListenerRebindDelays: [TimeSpan] = [
        .milliseconds(300), .milliseconds(600), .seconds(1),
    ]

    /// 接收端上有事时叫一声（在处理那条连接的任务里叫，别在里面等）。再调一次换掉上一个；给 nil 是不要了。
    public func observeReceiver(_ observer: (@Sendable (ReceiverEvent) -> Void)?) {
        lock.withLock { receiverObserver = observer }
    }

    /// 此刻认得的手机（controllerID → Ed25519 长期公钥）：构造时给的，加上运行中配上对的。
    ///
    /// 手机头一次来要先配对（pair-setup，用 PIN），配上之后每次来只做验证（pair-verify）。配上的这一份
    /// 只记在这个对象里；要让下次启动还认得，上层用 `observePairing` 收下来存好，构造时经
    /// `knownControllers` 交回来。是公钥，不是私密材料，但也不往诊断里写。
    public var pairedControllers: [Data: Data] { paired.all }

    /// 有手机新配上对时叫一声（给它的 ID 和长期公钥），上层拿去存。在处理那条控制连接的任务里叫，别在里面等。
    /// 再调一次换掉上一个；给 nil 是不要了。
    public func observePairing(_ observer: (@Sendable (_ controllerID: Data, _ publicKey: Data) -> Void)?) {
        lock.withLock { pairingObserver = observer }
    }

    /// 有控制连接连进来时叫一声——手机到了，还没配对、没验证。每条控制连接叫一次（探测、握到一半就走的也算）。
    ///
    /// 给「手机来了没有」用：比如同机那条路在手机连进来之前会隔几秒再请它来一次，手机一到就该停，
    /// 不必等它验证完（`ReceiverEvent.callStarted` 要等验证通过，中间隔着配对的那几秒）。
    /// 在处理那条连接的任务里叫，别在里面等。再调一次换掉上一个；给 nil 是不要了。
    public func observeControlConnections(_ observer: (@Sendable () -> Void)?) {
        lock.withLock { controlObserver = observer }
    }

    /// 此刻控制口上有没有连接在：刚进来还没验证的、正在通话的都算；被新的一通顶掉、还没关完的也算（一转眼就没了）。
    public var hasControlConnection: Bool { lock.withLock { controlConnections > 0 } }

    /// 有控制连接走了的时候叫一声——每条叫一次，在它收完尾之后（这一通结束的事已经报过了）。
    ///
    /// 给「手机来了又走了」用：同机那条路在手机连进来之后就不再请它来，可它要是没等到出画面就走了
    /// （配对到一半断了、被系统那头清掉了），得有人知道该再请一次。想知道是不是一条都不剩了，在里面读
    /// `hasControlConnection`：读到的是**此刻**的，不是它走的那一刻的——紧接着又来了一条的话读到的是「有」，
    /// 这正是要的（有连接在就不该再请）。在处理那条连接的任务里叫，别在里面等。再调一次换掉上一个；给 nil 是不要了。
    public func observeControlDepartures(_ observer: (@Sendable () -> Void)?) {
        lock.withLock { controlDepartureObserver = observer }
    }

    /// 把此刻在的控制连接都挂断：还没验证的，和当前通话的那一条。
    ///
    /// 调试用——在真机上摆出「投着的时候手机走了」（同机那条路出过画面之后控制口一条不剩，会再请手机来
    /// 一次；平时要有人去动手机的网络才摆得出来）。先记一笔 `carplay.receiver.control event=hungUp`
    /// （读记录的人分得出是我们挂的，不是手机自己走的），再关连接；之后每条连接照平时收场：各记各的
    /// `event=ended`，「这一通结束了」「连接走了」那两声照常叫。帧流留着，手机可以再来。
    /// 没在听的时候什么都不做。
    public func hangUpOnPhone() async {
        let (desk, notes) = lock.withLock { (self.desk, self.notes) }
        guard let desk else { return }
        let connections = desk.controlTransports
        notes?.note("carplay.receiver.control", ["event": "hungUp", "connections": "\(connections.count)"])
        for connection in connections { await connection.close() }
    }

    private func controlArrived() {
        lock.withLock { controlConnections += 1 }
    }

    private func controlLeft() {
        let observer = lock.withLock { () -> (@Sendable () -> Void)? in
            controlConnections -= 1
            return controlDepartureObserver
        }
        observer?()
    }

    /// 四个监听口实际开在哪几个端口上。
    public struct ListeningPorts: Sendable, Equatable {
        public let control: UInt16
        public let media: UInt16
        public let event: UInt16
        public let audio: UInt16
        /// 配的端口被别人占着、退到了系统分配的端口上的那几个口（`control` / `media` / `event` / `audio`）。
        public let movedOffConfigured: [String]
    }

    /// 四个口此刻实际的端口；没在听（还没 `start`、已经 `stop`）时是 nil。
    ///
    /// 配的端口被占着时，那个口退到系统分配的端口上（和参考实现一样），所以**告诉手机来连哪个端口的地方要用
    /// 这里的数**（请手机来连的那条报文、广播），不能用配置里写的。事件 / 画面 / 声音口的端口由 SETUP 的应答
    /// 告诉手机，那是这里自己答的。`start` 返回之后就读得到。
    public var listeningPorts: ListeningPorts? { lock.withLock { listening } }

    /// 报事：记一笔，再叫上层。
    ///
    /// 「向接听台记账」和「把这件事报出去」放在同一把锁里做（`ordered`），所以报出去的先后就是发生的先后：
    /// 一通电话的「开始」在它名下任何事之前，「结束」是它的最后一件——哪怕几条连接的任务同时在收尾。
    /// 这把锁只有处理连接的任务拿，取消回调不碰它。
    private final class Reporter: @unchecked Sendable {
        private let order = NSLock()
        private let notes: (any DiagnosticNotes)?
        private let observer: @Sendable () -> (@Sendable (ReceiverEvent) -> Void)?
        private let pairingObserver: @Sendable () -> (@Sendable (Data, Data) -> Void)?
        private let controlObserver: @Sendable () -> (@Sendable () -> Void)?

        init(
            notes: (any DiagnosticNotes)?,
            observer: @escaping @Sendable () -> (@Sendable (ReceiverEvent) -> Void)?,
            pairingObserver: @escaping @Sendable () -> (@Sendable (Data, Data) -> Void)?,
            controlObserver: @escaping @Sendable () -> (@Sendable () -> Void)?
        ) {
            self.notes = notes
            self.observer = observer
            self.pairingObserver = pairingObserver
            self.controlObserver = controlObserver
        }

        /// 有控制连接连进来：叫上层。
        func controlConnected() {
            controlObserver()?()
        }

        /// 有手机新配上对：叫上层去存。
        func paired(controller: Data, publicKey: Data) {
            pairingObserver()?(controller, publicKey)
        }

        /// 只往诊断里记一笔（不叫上层）。
        func note(_ topic: String, _ fields: KeyValuePairs<String, String>) {
            notes?.note(topic, fields)
        }

        /// 同上，字段是现凑出来的一列（有几项要看当时读到了什么）。
        func note(_ topic: String, fields: [(String, String)]) {
            notes?.record(
                DiagnosticNote(topic: topic, fields: fields.map { DiagnosticNote.Field($0.0, $0.1) }))
        }

        /// 在锁里做 `work`；`work` 里用给它的 `emit` 报事。
        func ordered<T>(_ work: (_ emit: (ReceiverEvent) -> Void) -> T) -> T {
            order.withLock { work { self.emit($0) } }
        }

        private func emit(_ event: ReceiverEvent) {
            let fields: [(String, String)]
            switch event {
            case .callStarted(let call): fields = [("event", "callStarted"), ("call", "\(call)")]
            case .callEnded(let call): fields = [("event", "callEnded"), ("call", "\(call)")]
            case .videoStarted(let call): fields = [("event", "videoStarted"), ("call", "\(call)")]
            case .videoStopped(let call): fields = [("event", "videoStopped"), ("call", "\(call)")]
            case .audioSetUp(let call, let streamType):
                fields = [("event", "audioSetUp"), ("call", "\(call)"), ("type", "\(streamType)")]
            case .eventChannelOpened(let call):
                fields = [("event", "eventChannelOpened"), ("call", "\(call)")]
            case .eventChannelClosed(let call, let videoStillUp):
                fields = [
                    ("event", "eventChannelClosed"), ("call", "\(call)"),
                    ("videoStillUp", videoStillUp ? "1" : "0"),
                ]
            case .listenerLost(let name, let loss):
                fields = [("event", "listenerLost"), ("name", name), ("loss", loss.rawValue)]
            }
            notes?.record(
                DiagnosticNote(
                    topic: "carplay.receiver", fields: fields.map { DiagnosticNote.Field($0.0, $0.1) }))
            observer()?(event)
        }
    }

    /// 由 accessoryID 派生稳定的 MAC 风格 deviceID（取前 6 字节，不足补零）。
    static func macStyleID(from id: Data) -> String {
        var bytes = Array(id.prefix(6))
        while bytes.count < 6 { bytes.append(0) }
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    public func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<
        MediaFrame
    > {
        // 先占住「正在启动」，走完（成了或者没成）才放。从开口到把口和任务登记好之间有挂起点，这段时间里：
        // - 来喊停的等这一次启动走完再收。不等的话它看到的是「什么都没登记」，转身就走，留下四个开着的口和
        //   四个接听任务，再也没有人关。
        // - 再来启动的直接报错。以前第二次启动会因为端口被自己占着而失败；端口被占能换之后它会「成功」，
        //   把头一次登记的口和任务盖掉，同样再也没有人关。
        let started = OneShotSignal()
        claiming: while true {
            let (inFlightStop, claimed) = lock.withLock { () -> (OneShotSignal?, Bool) in
                // 上一次喊停还没走完的话先等它：那几个口要等它关了才听得上。
                if let stopping { return (stopping, false) }
                guard starting == nil, !running else { return (nil, false) }
                starting = started
                return (nil, true)
            }
            if let inFlightStop {
                // 等的工夫所在的任务被取消了：不往下启动。
                guard await inFlightStop.wait() else { throw CancellationError() }
                continue claiming
            }
            guard claimed else { throw ContentSourceError.unavailable("already_started") }
            break
        }
        ReceiverInterleaving.at(.startClaimed)
        defer {
            lock.withLock { starting = nil }
            started.fire()
        }
        format = prefer
        var opened: [any TransportListener] = []
        // 配的端口被别人占着的那几个口（退到了系统分配的端口上）。
        var moved: [String] = []
        do {
            for (name, endpoint) in [
                ("control", controlEndpoint), ("media", mediaEndpoint), ("event", eventEndpoint),
                ("audio", audioEndpoint),
            ] {
                do {
                    opened.append(try env.fabric.listen(on: endpoint))
                } catch TransportError.addressInUse {
                    // 这个端口被别人占着（手机上另一个用同样端口的应用还开着）：和参考实现一样退到系统分配的
                    // 端口。告诉手机的地方用的都是监听口实际的端口（`listeningPorts`）。
                    guard let anywhere = Self.systemAssigned(endpoint) else {
                        throw TransportError.addressInUse
                    }
                    opened.append(try env.fabric.listen(on: anywhere))
                    moved.append(name)
                }
            }
        } catch {
            // 有一个口没听上：已经听上的放掉，不留半开着的接收端。
            for listener in opened { await listener.close() }
            throw error
        }
        let (controlListener, mediaListener, eventListener, audioListener) = (
            opened[0], opened[1], opened[2], opened[3]
        )
        let ports = ListeningPorts(
            control: controlListener.port, media: mediaListener.port, event: eventListener.port,
            audio: audioListener.port, movedOffConfigured: moved)
        lock.withLock { listening = ports }
        ReceiverInterleaving.at(.listenersOpened)

        let desk = CallDesk()
        let board = MediaBoard()
        let microphone = self.microphone
        await microphone.begin(notes: env.notes)
        let events = self.events
        // 上一次 `stop()` 关掉的事件通道，这一次启动重新放行。
        await events.open()
        await events.setClock(env.clock)
        let settings = ControlSettings(
            mediaPort: Int(ports.media), eventPort: Int(ports.event), audioPort: Int(ports.audio),
            accessoryID: accessoryID, accessoryLTSK: accessoryLTSK, accessoryLTPK: accessoryLTPK,
            paired: paired, setupPIN: setupPIN, deviceID: deviceID,
            deviceName: deviceName, audioEnabled: capabilities.providesAudio, authSetup: authSetup,
            media: media, display: display, notes: env.notes, clock: env.clock,
            mainAudioSaid: { [weak self] audio, call in await self?.phoneSaid(audio, call: call) })

        let reporter = Reporter(
            notes: env.notes,
            observer: { [weak self] in
                self.flatMap { source in source.lock.withLock { source.receiverObserver } }
            },
            pairingObserver: { [weak self] in
                self.flatMap { source in source.lock.withLock { source.pairingObserver } }
            },
            controlObserver: { [weak self] in
                self.flatMap { source in source.lock.withLock { source.controlObserver } }
            })
        let chaser = KeyframeChaser(clock: env.clock, events: events, notes: env.notes)
        // 接收端起来了：四个口都听上了；带不带配件认证、声音归谁收、认得几部手机（一部也不认得的话，
        // 手机头一次来要先配对）、挑不挑来源。
        env.notes?.note(
            "carplay.receiver.listening",
            [
                "control": "\(ports.control)", "event": "\(settings.eventPort)",
                "media": "\(settings.mediaPort)", "audio": "\(settings.audioPort)",
                "bind": Self.bindScope(of: controlEndpoint),
                "moved": moved.isEmpty ? "none" : moved.joined(separator: ","),
                "authSetup": authSetup == nil ? "0" : "1", "outsideAudio": media.makeAudio == nil ? "0" : "1",
                "outsideTiming": media.makeTiming == nil ? "0" : "1", "pairedPhones": "\(paired.all.count)",
                "peerAdmission": peerAdmission == nil ? "0" : "1",
            ])
        let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
        // 每个口一个接听任务，一直接到喊停；每条连接各有自己的任务，谁也不挡着后来的。
        // 向接听台登记在接听循环里做（按连接到达的先后），其余的在各自的任务里。
        // 这些任务登记在 `handlers` 里（不用系统的「不收结果的任务组」，见 `HandlerTasks`）。
        // 来源不收的连接（`peerAdmission`）在向接听台登记之前就挡下：它不占位置、顶不掉谁，只是被关掉。
        let handlers = HandlerTasks()
        let gate = PeerAdmissionGate(
            topic: "carplay.receiver.rejected", admission: peerAdmission, notes: env.notes)
        lock.withLock {
            running = true
            listeners = opened
        }
        let controlTask = Task {
            await self.runAcceptLoop(
                slot: 0, name: "control", configured: controlEndpoint, initial: controlListener,
                fabric: env.fabric, clock: env.clock, reporter: reporter
            ) { transport in
                guard gate.admits(transport, on: "control") else {
                    handlers.run { await transport.close() }
                    return
                }
                let admitted = desk.admitControl(transport)
                // 在册的才算数（喊停之后来的不在册，下面的任务把它关掉就完）；先记上再起任务，任务走到头时减。
                let counted = admitted.ticket != nil
                if counted { self.controlArrived() }
                handlers.run {
                    await Self.runControl(
                        transport, admitted: admitted, desk: desk, board: board, microphone: microphone,
                        events: events, settings: settings, reporter: reporter, continuation: continuation,
                        currentFormat: { self.format })
                    if counted { self.controlLeft() }
                }
            }
        }
        let eventTask = Task {
            await self.runAcceptLoop(
                slot: 2, name: "event", configured: eventEndpoint, initial: eventListener,
                fabric: env.fabric, clock: env.clock, reporter: reporter
            ) { transport in
                guard gate.admits(transport, on: "event") else {
                    handlers.run { await transport.close() }
                    return
                }
                let arrival = desk.arrive(transport, on: .event)
                handlers.run {
                    await Self.runEvent(
                        transport, arrival: arrival, desk: desk, events: events, reporter: reporter,
                        mainAudioSaid: settings.mainAudioSaid)
                }
            }
        }
        let backpressureGate: VideoBackpressureGate? =
            videoBackpressureEnabled
            ? VideoBackpressureGate(
                clock: env.clock,
                maxPause: videoBackpressureMaxPause,
                cooldown: videoBackpressureCooldown)
            : nil
        let mediaTask = Task {
            await self.runAcceptLoop(
                slot: 1, name: "media", configured: mediaEndpoint, initial: mediaListener,
                fabric: env.fabric, clock: env.clock, reporter: reporter
            ) { transport in
                guard gate.admits(transport, on: "media") else {
                    handlers.run { await transport.close() }
                    return
                }
                let arrival = desk.arrive(transport, on: .media)
                handlers.run {
                    await Self.runMedia(
                        transport, arrival: arrival, desk: desk, reporter: reporter, chaser: chaser,
                        backpressureGate: backpressureGate,
                        continuation: continuation, clock: env.clock, asked: { self.format })
                }
            }
        }
        let audioTask = Task {
            await self.runAcceptLoop(
                slot: 3, name: "audio", configured: audioEndpoint, initial: audioListener,
                fabric: env.fabric, clock: env.clock, reporter: reporter
            ) { transport in
                guard gate.admits(transport, on: "audio") else {
                    handlers.run { await transport.close() }
                    return
                }
                let arrival = desk.arrive(transport, on: .audio)
                handlers.run {
                    await Self.runAudio(
                        transport, arrival: arrival, desk: desk, microphone: microphone,
                        continuation: continuation)
                }
            }
        }
        ReceiverInterleaving.at(.acceptLoopsUp)
        lock.withLock {
            tasks = [controlTask, eventTask, mediaTask, audioTask]
            self.handlers = handlers
            frameContinuation = continuation
            self.desk = desk
            self.board = board
            self.chaser = chaser
            self.backpressureGate = backpressureGate
            notes = env.notes
        }
        return stream
    }

    // MARK: - 麦克风（车 → 手机）

    /// 手机此刻向车要不要麦克风的声音（叫 Siri、打电话时它会要），要的话按什么采样率（`ProjectionSource` 的口子）。
    ///
    /// 每叫一次是一条独立的流：先给当前值，之后每变一次给一次；nil 是不要。启动之前就可以订，喊停再启动接着
    /// 听。手机在流 100 的 SETUP 里要（见 `CarPlayMicrophoneAsk`），TEARDOWN、这一通结束、被新的一通顶掉、喊停
    /// 时不要。手机要的是 PCM 还是 Opus 这里不说——编码是送出去那一头的事，交来的总是 PCM。
    public func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        microphone.demands(as: { format in format.map { MicrophoneRequest(sampleRate: $0.sampleRate) } })
    }

    /// 交一块麦克风的声音给手机：整 20 毫秒、单声道、16 位小端 PCM（`ProjectionSource` 的口子）。
    ///
    /// 不等：排进一个很短的队就返回，由接收端送出去（编码、封包在送的那一头）。此刻没人要、采样率或者块长和
    /// 手机要的对不上，丢掉；排着没送出去的超过 4 块，丢最旧的——麦克风是实时的，不攒。丢了多少记在
    /// `carplay.receiver.microphone` 里（不记声音）。
    public func deliverMicrophoneAudio(_ audio: MicrophoneAudio) {
        microphone.deliver(audio.pcm, sampleRate: audio.sampleRate)
    }

    /// 和 `microphoneRequests()` 是同一件事，多说一样：手机要的是不是 Opus。记录、用例用。
    func microphoneDemands() -> AsyncStream<CarPlayMicrophoneFormat?> {
        microphone.demands()
    }

    /// 此刻在要的那一路到现在的四个数：交出去的、排着被挤掉的、形状对不上没收的、没处送的；没有哪一路在要是
    /// nil。用例拿它等「交来的都处理完了」。
    var microphoneTally: (sent: Int, dropped: Int, refused: Int, lost: Int)? {
        get async { await microphone.tally }
    }

    /// 麦克风那本账的清点：在要的有几路、在听「要 / 不要」的有几个人、是不是开着工。
    var microphoneCensus: (lines: Int, listeners: Int, working: Bool) {
        get async { await microphone.census }
    }

    /// 把「正在播放」元数据注入内容流（当前仅在仿真/测试中由上层驱动，真机上尚未接线）。
    /// 经 MediaFrame 总线到宿侧，按各自协议推给车机屏。
    public func updateNowPlaying(_ info: NowPlayingInfo) {
        let continuation = lock.withLock { frameContinuation }
        continuation?.yield(.meta(StreamMeta(.nowPlaying(info))))
    }

    /// 导航 HUD 注入口：把转向指示发进 MediaFrame 流，经协调器转给宿（EasyConn 推车机仪表 0x20110）。
    /// 当前仅在仿真/测试中由上层驱动，真机上尚未接线。
    public func updateNavHud(_ info: NavHudInfo) {
        let continuation = lock.withLock { frameContinuation }
        continuation?.yield(.meta(StreamMeta(.navigation(info))))
    }

    /// 车机回传输入 → 加密事件通道上的 `POST /command`（hidSendReport 等，对齐真机语义）。
    public func inject(_ event: InputEvent) async {
        switch event {
        case .touch(let touch):
            // 触点状态表在事件通道里维护：每份报告带全两指状态，纯移动在链路卡顿时只留最新。
            // 坐标的满刻度用报给手机的那个尺寸（规整过的；`/info` 里触控设备的描述符写的就是它）。谈成的尺寸是
            // 奇数、或者出了范围时两个不一样：按没规整的算，点到边上会超出描述符说的范围。
            let asked = format
            let size = CarPlayReceiverInfo.sanitizedDisplaySize(width: asked.width, height: asked.height)
            await events.sendTouch(
                touch, uuid: CarPlayHID.touchUUID, width: size.width, height: size.height)
        case .key(let key):
            if let report = CarPlayHID.consumerReport(for: key.key) {
                // 多媒体键（方向盘切歌/播放暂停）→ 消费控制 HID：按下随即释放，成一次离散触发。
                await sendHIDReport(uuid: CarPlayHID.mediaUUID, report: report)
                await sendHIDReport(uuid: CarPlayHID.mediaUUID, report: CarPlayHID.consumerRelease)
            } else if let report = CarPlayHID.knobReport(for: key.key) {
                // 旋钮瞬时键（Home/Back）：按下后必须紧跟中性报告 [0,0,0,0] 释放，否则在真 CarPlay 上保持按下粘连。
                await sendHIDReport(uuid: CarPlayHID.knobUUID, report: report)
                await sendHIDReport(uuid: CarPlayHID.knobUUID, report: CarPlayHID.knobNeutral)
            }
        case .rotary(let rotary):
            // 焦点旋钮：转动=相对滚轮 ±1，按下=select 位；随即回中性，避免粘连/重复。
            await sendHIDReport(
                uuid: CarPlayHID.knobUUID, report: CarPlayHID.knobRotaryReport(rotary.action))
            await sendHIDReport(uuid: CarPlayHID.knobUUID, report: CarPlayHID.knobNeutral)
        case .siri(let siri):
            // 经典 Siri 触发：requestSiri siriAction 2=按下 / 3=松开（不需要 enhancedSiri）。
            switch siri.action {
            case .invoke:
                await sendSiriRequest(2)
                await sendSiriRequest(3)
            case .pushToTalkStart:
                await sendSiriRequest(2)
            case .pushToTalkEnd:
                await sendSiriRequest(3)
            }
        case .nightMode(let night):
            // 昼夜切换透传给 iPhone（CarPlay UI 外观跟随车机）。事件通道记着最新的昼夜：每条通道挂上来
            // 先发一遍，之后每次切换发一条。
            await events.setNightMode(night)
        case .keyframeRequest:
            await requestKeyFrame()
        }
    }

    /// 统一发一条 `hidSendReport`（事件通道 POST /command），按 uuid 寻址对应 HID 元素。
    private func sendHIDReport(uuid: String, report: Data) async {
        await events.sendCommand(
            .dict([
                "type": .string("hidSendReport"),
                "uuid": .string(uuid),
                "hidReport": .data(report),
            ]))
    }

    /// 发一条 `requestSiri`（siriAction：1 预热 / 2 按下 / 3 松开 / 4 语音触发）。`siriAction` 放在 `params` 里
    /// （读参考实现得出；原先放在最外层，手机多半不认）。
    /// 真机还需 `siriTriggerTimestamp`（会话 NTP 时钟），真机联调时补。
    private func sendSiriRequest(_ action: Int64) async {
        await events.sendCommand(
            .dict(["type": .string("requestSiri"), "params": .dict(["siriAction": .integer(action)])]))
    }

    /// 请求 iPhone 立即编一个关键帧（解码端恢复/新观看端加入时用）。
    ///
    /// 所有要关键帧的都经 `KeyframeChaser` 这一个闸口（要一次手机就把编码器拆了重建，能并的并掉）：上一次要的
    /// 还没等来时再要的不发；一个关键帧刚到不到一秒又要的，满一秒那一刻补发一次。要过之后有人盯着：画面
    /// 那一路连着而关键帧一直没来，每秒再要一次，最多 8 次。
    public func requestKeyFrame() async {
        if let chaser = lock.withLock({ chaser }) {
            await chaser.request()
        } else {
            // 还没启动（或者已经喊停）：照旧只排一条。幂等：已有一条在排队就不再追加。
            await events.sendCommand(
                .dict(["type": .string("forceKeyFrame")]), coalescing: .unique("forceKeyFrame"))
        }
    }

    public func setSinkSuspended(_ suspended: Bool) async {
        guard let board = lock.withLock({ board }) else { return }
        let (generation, channels) = board.setDecodingSuspended(suspended)
        for channel in channels {
            await channel.setDecodingSuspended(suspended, generation: generation)
        }
    }

    public func setVideoBackpressure(_ active: Bool) async {
        guard let gate = lock.withLock({ backpressureGate }) else { return }
        await gate.setPressured(active)
    }

    /// 接收端那头的声音归它自己别的音源了（车机切到了收音机、自带的音乐）/ 不归了（`ProjectionSource` 的口子）。
    ///
    /// 归了：向手机发 `changeModes` 把主声音拿走（`CarPlayModes.takeMainAudio`）——实际报文里是这样做的，
    /// 预期手机随之暂停（尚未在真机上验证）。手机用 `modesChanged` 说它照办了（主声音归配件）之后，再说主声音归它自己，
    /// 就是用户在车载界面上按了播放：从 `audioReclaims()` 报出去。**先等它说照办了**——我们发「拿走」的同时
    /// 它正好为别的事发来一条 `modesChanged`（里面主声音还写着归它）的话，不能当成它要回去了。它一直不说
    /// 照办（不认这条命令、正在打电话不肯让），就一直不报「要回去了」，声音照旧等用户在手机上点。
    /// 不归了：手机自己没要回去的话，发「放回去」（`CarPlayModes.untakeMainAudio`）。
    ///
    /// 手机没连着也可以调：拿着的话，它连上来（每条事件通道）会说一遍。这一项关着（`yieldsMainAudio`）什么都不做。
    public func setReceiverHoldsAudio(_ held: Bool) async {
        guard yieldsMainAudio else { return }
        // 和上一次一样的不重复说。手机自己要回去之后再来说「不归了」的也到此为止：那时已经记成没拿着了。
        let changed = lock.withLock { () -> Bool in
            let was = mainAudioHold
            if held {
                guard was == .none else { return false }
                mainAudioHold = .asked
                return true
            }
            mainAudioHold = .none
            return was != .none
        }
        guard changed else { return }
        lock.withLock { notes }?.note("carplay.receiver.modes", ["event": held ? "take" : "untake"])
        await events.setMainAudioTaken(held)
    }

    /// 手机把主声音要回去了（`setReceiverHoldsAudio(true)` 之后）：每要回去一次出一个值（`ProjectionSource`
    /// 的口子）。喊停时结束。
    public func audioReclaims() async -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = lock.withLock { () -> Int? in
            guard running else { return nil }
            nextAudioReclaimListener += 1
            audioReclaimListeners[nextAudioReclaimListener] = continuation
            return nextAudioReclaimListener
        }
        guard let id else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.audioReclaimListeners[id] = nil }
        }
        return stream
    }

    /// 手机发来一条 `modesChanged`，里面说了主声音归谁（控制口、事件口上来的都到这里）。记一笔；正拿着
    /// 主声音的话照 `setReceiverHoldsAudio` 说的那两步认。
    private func phoneSaid(_ audio: CarPlayModes.MainAudio, call: Int?) async {
        func word(_ entity: CarPlayModes.Entity?) -> String {
            switch entity {
            case .controller: return "phone"
            case .accessory: return "accessory"
            case nil: return "-"
            }
        }
        let (noted, reclaimed, listeners, notes) = lock.withLock {
            () -> (Bool, Bool, [AsyncStream<Void>.Continuation], (any DiagnosticNotes)?) in
            mainAudioNotes += 1
            var reclaimed = false
            if mainAudioHold == .held, mainAudioHeldInCall != call { mainAudioHold = .asked }
            switch (mainAudioHold, audio.owner) {
            case (.asked, .accessory):
                mainAudioHold = .held
                mainAudioHeldInCall = call
            case (.held, .controller):
                mainAudioHold = .none
                reclaimed = true
            default: break
            }
            return (
                mainAudioNotes <= Self.maxMainAudioNotes, reclaimed,
                reclaimed ? Array(audioReclaimListeners.values) : [], self.notes
            )
        }
        if noted {
            notes?.note(
                "carplay.receiver.modes",
                [
                    "event": reclaimed ? "reclaimed" : "said", "call": call.map { "\($0)" } ?? "-",
                    "audio": word(audio.entity), "audioPermanent": word(audio.permanentEntity),
                ])
        }
        guard reclaimed else { return }
        // 它自己要回去的：事件通道那头记成「没拿着」，不用再发「放回去」。
        await events.setMainAudioTaken(false, givingBack: false)
        for listener in listeners { listener.yield(()) }
    }

    public func stop() async {
        // 两处同时喊停是常事（编排器被取消时自己会停内容源，上层随后又停一遍）。后到的那一个等先到的走完
        // 再返回：「喊停返回时什么都不剩」对每一个喊停的人都要成立——不然后到的那个一返回就去重新启动，
        // 几个口还没关完，听不上。
        let (inFlight, done, startInFlight) = lock.withLock {
            () -> (OneShotSignal?, OneShotSignal, OneShotSignal?) in
            if let stopping { return (stopping, stopping, nil) }
            let mine = OneShotSignal()
            stopping = mine
            return (nil, mine, starting)
        }
        if let inFlight {
            await Self.waitThrough(inFlight)
            return
        }
        ReceiverInterleaving.at(.stopClaimed)
        // 启动正走到一半（口开了、还没登记）：等它走完再收，这样下面取到的就是它登记的全部。
        if let startInFlight { await Self.waitThrough(startInFlight) }
        let currentNotes = lock.withLock { notes }
        let (
            currentTasks, currentHandlers, currentListeners, currentDesk, currentBoard, currentChaser,
            currentBackpressure, continuation
        ) =
            lock.withLock {
                () -> (
                    [Task<Void, Never>], HandlerTasks?, [any TransportListener], CallDesk?, MediaBoard?,
                    KeyframeChaser?, VideoBackpressureGate?, AsyncStream<MediaFrame>.Continuation?
                )
                in
                defer {
                    running = false
                    tasks = []
                    handlers = nil
                    listeners = []
                    listening = nil
                    desk = nil
                    board = nil
                    chaser = nil
                    backpressureGate = nil
                    notes = nil
                    frameContinuation = nil
                }
                return (
                    tasks, handlers, listeners, desk, board, chaser, backpressureGate, frameContinuation
                )
            }
        // 听「手机把主声音要回去了」的人到此为止；主声音这件事下一次启动从头来。
        let reclaimListeners = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
            defer {
                audioReclaimListeners = [:]
                mainAudioHold = .none
                mainAudioNotes = 0
            }
            return Array(audioReclaimListeners.values)
        }
        for listener in reclaimListeners { listener.finish() }
        ReceiverInterleaving.at(.stopTookOver)
        // 先让接听台停下（当前通话作废），再取消任务、关连接：这样各条连接的任务醒来时看到的是「已经喊停」，
        // 不会把这次收尾当成「通话结束了」「画面断了」报给上层。
        let seated = currentDesk?.stop() ?? []
        let channels = currentBoard?.stop()
        ReceiverInterleaving.at(.stopDeskStopped)
        currentTasks.forEach { $0.cancel() }
        currentHandlers?.cancelAll()
        ReceiverInterleaving.at(.stopTasksCancelled)
        for listener in currentListeners { await listener.close() }
        ReceiverInterleaving.at(.stopListenersClosed)
        for transport in seated { await transport.close() }
        ReceiverInterleaving.at(.stopSeatedClosed)
        await currentChaser?.stop()
        _ = await currentBackpressure?.detach()
        await events.close()
        // 触控这一次投屏的账：按下过几根手指、其中派到的槽和宿给的编号不一样的几根、同时按着的太多而没处放的
        // 几根；两根同时按着有过几回、那期间来过几下移动（捏合过没有，看这两个数）。一根都没来过就不记。
        // 车机触控屏给手指编的号不从 0 起的话，这里看得见（`reseated` 不是 0）。
        // 事件通道已经关了，不会再有触控进来；读这本账不用等（喊停这条路上不添等待）。
        // 两根同时按着过的话再记：其中两指的远近变了的有几回（捏合、张开）、最近一回从相距多少个像素到多少个。
        let touched = events.touchTallies.current
        if touched.fingers > 0 || touched.turnedAway > 0 {
            var fields: [(String, String)] = [
                ("fingers", "\(touched.fingers)"), ("reseated", "\(touched.reseated)"),
                ("turnedAway", "\(touched.turnedAway)"), ("together", "\(touched.together)"),
                ("togetherMoves", "\(touched.togetherMoves)"),
            ]
            if let span = touched.lastSpan {
                fields.append(("spanChanged", "\(touched.spanChanged)"))
                fields.append(("spanFrom", "\(span.from)"))
                fields.append(("spanTo", "\(span.to)"))
            }
            currentNotes?.record(
                DiagnosticNote(
                    topic: "carplay.receiver.touch.totals",
                    fields: fields.map { DiagnosticNote.Field($0.0, $0.1) }))
        }
        ReceiverInterleaving.at(.stopEventsClosed)
        if let channels { await Self.retire(channels.audio, channels.timing) }
        // 每条连接的任务各自把手里的连接关掉；等它们都走完，喊停返回时什么都不剩。
        // 先等接听循环走完（之后不会再有新连接的任务登记进来），再等各条连接的任务。
        for task in currentTasks { await task.value }
        await currentHandlers?.waitAll()
        // 各条连接的任务都走完了，不会再有人来记：麦克风那本账收掉（听的人收到「不要」）。
        await microphone.stop()
        continuation?.finish()
        lock.withLock { stopping = nil }
        done.fire()
    }

    /// 等信号，不管所在的任务有没有被取消。喊停常常是在已经取消的任务里做的（编排器被取消时去停内容源），
    /// 那时普通的等待立刻就返回，「等它走完」就成了空话；换一个不带着取消的任务去等。
    private static func waitThrough(_ signal: OneShotSignal) async {
        if await signal.wait() { return }
        await Task { _ = await signal.wait() }.value
    }

    // MARK: - 控制面

    /// 控制连接用得到的、整个接收端共用的参数。
    private struct ControlSettings: Sendable {
        let mediaPort: Int
        let eventPort: Int
        let audioPort: Int
        let accessoryID: Data
        let accessoryLTSK: Data
        let accessoryLTPK: Data
        let paired: PairedControllers
        let setupPIN: String
        let deviceID: String
        let deviceName: String
        let audioEnabled: Bool
        let authSetup: (@Sendable (Data) throws -> Data)?
        let media: CarPlayMediaHooks
        let display: CarPlayDisplayDeclaration
        let notes: (any DiagnosticNotes)?
        let clock: any TimeSource
        /// 手机发来的 `modesChanged` 里说了主声音归谁：交给它（第二项是第几通电话）。
        let mainAudioSaid: @Sendable (CarPlayModes.MainAudio, Int?) async -> Void
    }

    /// SETUP / TEARDOWN 的处理是同步回调，里面关不了连接、停不了通道、起不了任务：要做的先记在这里，
    /// 回调返回之后再做。
    private final class Pending: @unchecked Sendable {
        struct Items {
            var closes: [any Transport] = []
            var retiredAudio: [MediaBoard.Retired] = []
            var retiredTiming: [any CarPlayTimingChannel] = []
            var newTiming: [any CarPlayTimingChannel] = []
            /// 新记上的声音通道：在册的号、通道、它出的帧标成哪一路。
            var newAudio: [(id: Int, channel: any CarPlayAudioChannel, lane: AudioFrame.Lane)] = []
            /// 麦克风那本账上要做的：这一通的这几个类型（nil 是全部）不要了；新记上的线；手机要了、送不了的。
            var microphoneCloses: [(call: Int, types: [Int]?, why: String)] = []
            var microphoneOpens: [MicrophoneDesk.Line] = []
            var microphoneUnsupported: [(call: Int, type: Int, why: String)] = []
            /// 手机发来的 `modesChanged` 里说的主声音归谁（按到的先后）。
            var mainAudio: [CarPlayModes.MainAudio] = []
        }

        private let lock = NSLock()
        private var items = Items()

        func change(_ work: (inout Items) -> Void) { lock.withLock { work(&items) } }

        func take() -> Items {
            lock.withLock {
                defer { items = Items() }
                return items
            }
        }
    }

    /// 下一次 `/feedback` 的应答（处理控制口来的数据之前算好，同步的处理回调里直接取）。
    private final class FeedbackBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: BinaryPlist.Value?

        var value: BinaryPlist.Value? { lock.withLock { stored } }
        func set(_ value: BinaryPlist.Value?) { lock.withLock { stored = value } }
    }

    /// 同一个地址、端口交给系统分配的端点（端口写 0）；配的本来就是 0、或者端点里没有端口的，没有退路（nil）。
    static func systemAssigned(_ endpoint: TransportEndpoint) -> TransportEndpoint? {
        guard let colon = endpoint.id.lastIndex(of: ":") else { return nil }
        let port = endpoint.id[endpoint.id.index(after: colon)...]
        guard UInt16(port) != nil, port != "0" else { return nil }
        return TransportEndpoint("\(endpoint.id[..<colon]):0")
    }

    static func endpoint(replacingPortOf endpoint: TransportEndpoint, with port: UInt16)
        -> TransportEndpoint
    {
        guard let colon = endpoint.id.lastIndex(of: ":") else { return endpoint }
        return TransportEndpoint("\(endpoint.id[..<colon]):\(port)")
    }

    private var isCurrentlyRunning: Bool { lock.withLock { running } }

    private func replaceListener(at slot: Int, with fresh: any TransportListener) -> Bool {
        lock.withLock {
            guard running, slot < listeners.count else { return false }
            listeners[slot] = fresh
            return true
        }
    }

    /// 单个端口的接听循环：若监听口自己没了（`listener.lost != nil`），
    /// 按退避表在原端口最多重听 3 次；成功即无缝续接，全败则立即上报 `listenerLost` 让上层收场、不空转 30 秒。
    private func runAcceptLoop(
        slot: Int, name: String, configured: TransportEndpoint, initial: any TransportListener,
        fabric: any TransportFabric, clock: any TimeSource, reporter: Reporter,
        handle: @escaping @Sendable (any Transport) -> Void
    ) async {
        var current = initial
        let boundPort = initial.port
        while !Task.isCancelled {
            for await transport in current.connections {
                if Task.isCancelled {
                    await transport.close()
                    return
                }
                handle(transport)
            }
            if Task.isCancelled || !isCurrentlyRunning { return }
            guard let loss = current.lost else { return }

            let target = Self.endpoint(replacingPortOf: configured, with: boundPort)
            var rebound: (any TransportListener)?
            var lastErrorCode = "unknown"
            for (index, delay) in Self.defaultListenerRebindDelays.enumerated() {
                let attempt = index + 1
                await clock.sleep(for: delay)
                if Task.isCancelled || !isCurrentlyRunning { return }
                do {
                    let fresh = try fabric.listen(on: target)
                    guard replaceListener(at: slot, with: fresh) else {
                        await fresh.close()
                        return
                    }
                    reporter.note(
                        "carplay.receiver.listener",
                        [
                            "name": name, "port": "\(boundPort)", "event": "rebound",
                            "attempt": "\(attempt)", "loss": loss.rawValue,
                        ])
                    rebound = fresh
                    break
                } catch {
                    lastErrorCode = ControlJournal.kind(of: error)
                }
            }
            if let rebound {
                current = rebound
                continue
            }
            reporter.note(
                "carplay.receiver.listener",
                [
                    "name": name, "port": "\(boundPort)", "event": "lost",
                    "attempts": "\(Self.defaultListenerRebindDelays.count)",
                    "loss": loss.rawValue, "error": lastErrorCode,
                ])
            reporter.ordered { emit in
                emit(.listenerLost(name: name, loss: loss))
            }
            return
        }
    }

    /// 监听口开在哪：`all` 是不限本机地址（端点写的是 `0.0.0.0` 或 `::`，所有网卡都听），`one` 是只开在
    /// 端点指定的那一个地址上。只开在一个地址上时，连到本机别的地址的连接由系统直接拒掉，我们看不到——
    /// 读诊断时「一条连接都没来」得结合这一项看。
    static func bindScope(of endpoint: TransportEndpoint) -> String {
        guard let colon = endpoint.id.lastIndex(of: ":") else { return "one" }
        var host = String(endpoint.id[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host == "0.0.0.0" || host == "::" ? "all" : "one"
    }

    /// 流的类型号（SETUP / TEARDOWN 的 `streams[].type`）对应接听台的哪一路。
    private static func path(forStreamType type: Int64) -> CallDesk.Path? {
        if type == 110 { return .media }
        if [100, 101, 102].contains(type) { return .audio }
        return nil
    }

    /// 声音流的类型号对应帧上标的哪一路：100 是主声音，101 是可以和别的叠着响的另一路，102 是高质量的那一路
    /// （读参考实现得出：它按类型号分路，每一路各放各的）。别的类型号不会走到这里；万一来了当主声音。
    ///
    /// 流 100 上要是 Siri 的回答、通话的声音或系统提醒音（`audioType` 是 speechRecognition / telephony / alert），
    /// 标成「另一路」：它是人声或短提醒，该和音乐叠着响、放完把音量还回去，接收端对「另一路」就是这么办的；
    /// 标成主声音的话，亿连那边它会和流 102 的音乐抢同一个播放器。
    static func lane(forStreamType type: Int64, audioType: String = "") -> AudioFrame.Lane {
        switch type {
        case 101: return .alternate
        case 102: return .mainHigh
        default:
            return ["speechrecognition", "telephony", "alert"].contains(audioType.lowercased())
                ? .alternate : .main
        }
    }

    /// 把换下来的声音通道、时钟通道停掉，并等搬声音的任务走完。
    private static func retire(_ audio: [MediaBoard.Retired], _ timing: [any CarPlayTimingChannel]) async {
        for item in audio {
            item.pump?.cancel()
            await item.channel.stop()
            await item.pump?.value
        }
        for channel in timing { await channel.stop() }
    }

    /// 做完处理回调里记下的事。`starting` 为 false（这条控制连接已经到头了）时，新记上的通道不起，直接停。
    private static func settle(
        _ items: Pending.Items, starting: Bool, board: MediaBoard, microphone: MicrophoneDesk,
        continuation: AsyncStream<MediaFrame>.Continuation
    ) async {
        for other in items.closes {
            await other.close()
            // 关掉的要是哪一通坐着的声音连接（内置的那条路上麦克风的声音经它回手机），当场不算了。
            await microphone.outletClosed(other)
        }
        // 麦克风：不要了的先收。同一路马上又记上新的（同一类型再 SETUP 一次）就不单独收——记上的时候会把旧的
        // 换掉，听的人只看到「要的样子变了」，不会先收到一个「不要」。
        for close in items.microphoneCloses {
            let opens = starting ? items.microphoneOpens : []
            let reopened = opens.contains { line in
                line.call == close.call && (close.types?.contains(line.streamType) ?? true)
            }
            if !reopened { await microphone.close(call: close.call, types: close.types, why: close.why) }
        }
        await retire(items.retiredAudio, items.retiredTiming)
        guard starting else {
            await retire(
                items.newAudio.map { MediaBoard.Retired(channel: $0.channel, pump: nil) }, items.newTiming)
            return
        }
        for channel in items.newTiming { await channel.start() }
        let (suspendGeneration, suspendNewAudio) = board.decodingSuspendState
        for (id, channel, lane) in items.newAudio {
            if suspendNewAudio {
                await channel.setDecodingSuspended(true, generation: suspendGeneration)
            }
            // 把这一路解出来的声音搬进帧流；「这一路还在册」和「放进去」在同一把锁里，停掉之后才到的不进帧流。
            // 进帧流之前盖上是哪一路：几路声音各有各的采样率和声道数，在帧流里是穿插着来的，接收端靠这一项
            // 把它们分开放。通道自己标了什么不算，按 SETUP 里这一路的类型号来。
            let pump = Task {
                for await frame in await channel.start() {
                    let stamped = frame.onLane(lane)
                    guard board.ifCurrent(id, { continuation.yield(.audio(stamped)) }) else { break }
                }
            }
            if !board.attach(pump: pump, to: id) {
                // 刚记上就被换掉 / 停掉了（撞上通话结束、喊停）：自己收掉。
                await retire([MediaBoard.Retired(channel: channel, pump: pump)], [])
            }
        }
        // 麦克风：声音通道记上之后再记上要的线（听的人这时才被告诉「要」）。通道的 `start()` 是上面那个任务里
        // 叫的，这时可能还没跑到——通道的口是构造时就绑好的，没起来也发得出去。
        for item in items.microphoneUnsupported {
            await microphone.unsupported(call: item.call, streamType: item.type, why: item.why)
        }
        for line in items.microphoneOpens { await microphone.open(line) }
    }

    /// 这一通的 `/feedback` 应答：各路活着的声音通道各报一项。没有活着的、都不报时为 nil（答空体）。
    private static func feedbackReply(board: MediaBoard, call: Int) async -> BinaryPlist.Value? {
        let (timing, audio) = board.channels(call: call)
        guard !audio.isEmpty else { return nil }
        let now = await timing?.currentNTPTimestamp() ?? 0
        var streams: [BinaryPlist.Value] = []
        for channel in audio {
            if let entry = await channel.feedback(ntpTimestamp: now) { streams.append(entry) }
        }
        return streams.isEmpty ? nil : .dict(["streams": .array(streams)])
    }

    private static func runControl(
        _ transport: any Transport, admitted: (ticket: Int?, toClose: [any Transport]), desk: CallDesk,
        board: MediaBoard, microphone: MicrophoneDesk, events: EventBox, settings: ControlSettings,
        reporter: Reporter, continuation: AsyncStream<MediaFrame>.Continuation,
        currentFormat: @escaping @Sendable () -> NegotiatedFormat
    ) async {
        ReceiverInterleaving.at(.controlAdmitted)
        for other in admitted.toClose { await other.close() }
        guard let ticket = admitted.ticket else { return }
        let journal = ControlJournal(notes: settings.notes, connection: ticket, clock: settings.clock)
        journal.accepted()
        reporter.controlConnected()

        // 验证到查公钥那一步时才去查配过对的手机，所以同一条连接上刚配完对（pair-setup）的，紧接着的验证
        // 就认得：配对最后一步的应答发出去之前，下面的循环已经把它记下了。
        let paired = settings.paired
        let verifyCrypto = CarPlayVerifyCrypto(
            accessoryID: settings.accessoryID, accessoryLTSK: settings.accessoryLTSK,
            controllerKey: { paired.key(for: $0) })
        let setupCrypto = CarPlaySetupCrypto(
            pin: settings.setupPIN, accessoryID: settings.accessoryID, accessoryLTSK: settings.accessoryLTSK,
            accessoryLTPK: settings.accessoryLTPK)
        let pending = Pending()
        let feedback = FeedbackBox()
        let peerHost = transport.peerAddress ?? ""
        // SETUP 的应答：第一段给事件口和对表口，带流的那一段逐路给口。
        let answerSetup: (BinaryPlist.Value) -> BinaryPlist.Value = { request in
            guard case .dict(let dict) = request else { return .dict([:]) }
            guard case .array(let streams)? = dict["streams"] else {
                // 第一段：事件口，和这一通的时钟同步口（外面给了才有）。
                var timingPort: Int64 = 0
                if let makeTiming = settings.media.makeTiming, let call = desk.call(ofControl: ticket) {
                    var peerPort = 0
                    if case .integer(let port)? = dict["timingPort"], (0...65535).contains(port) {
                        peerPort = Int(port)
                    }
                    do {
                        let channel = try makeTiming(
                            .init(call: call.id, peerHost: peerHost, peerTimingPort: peerPort))
                        let placed = board.setTiming(channel, call: call.id)
                        pending.change { items in
                            items.retiredTiming.append(contentsOf: placed.replaced)
                            if placed.accepted {
                                items.newTiming.append(channel)
                            } else {
                                items.retiredTiming.append(channel)
                            }
                        }
                        if placed.accepted { timingPort = Int64(channel.localPort) }
                    } catch {
                        settings.notes?.note(
                            "carplay.receiver.media",
                            [
                                "what": "timing", "call": "\(call.id)",
                                "error": ControlJournal.kind(of: error),
                            ])
                    }
                }
                // 这一通用上的功能：分屏区；谈成 H.265 时再加一项，手机才按 H.265 出画面
                // （读参考实现得出：它答的是 ["viewAreas"]，H.265 时 ["hevc", "viewAreas"]；真机上没验过）；
                // H.264 且超过 1080p（像素数 > 1920×1080）时加答应 h.264Level5.1。
                // 构造时另给了一份的（试别的功能用），原样照答。
                var wanted = ["viewAreas"]
                let activeFormat = currentFormat()
                if activeFormat.videoCodec == .h265 { wanted.insert("hevc", at: 0) }
                if activeFormat.videoCodec == .h264, activeFormat.width * activeFormat.height > 1920 * 1080 {
                    wanted.append("h.264Level5.1")
                }
                if settings.display.cornerMasks {
                    wanted.append("cornerMasks")
                }
                if let given = settings.display.enabledFeatures { wanted = given }
                // 手机在这一段里列了它提议的功能（真手机列十几项）：只答两边都有的。没列就照想答的答。
                if case .array(let proposed)? = dict["features"] {
                    let offered = Set(
                        proposed.compactMap { item -> String? in
                            if case .string(let name) = item { return name }
                            return nil
                        })
                    wanted = wanted.filter { offered.contains($0) }
                }
                let features: [BinaryPlist.Value] = wanted.map { .string($0) }
                return .dict([
                    "eventPort": .integer(Int64(settings.eventPort)), "timingPort": .integer(timingPort),
                    "enabledFeatures": .array(features),
                ])
            }
            var replies: [BinaryPlist.Value] = []
            // 一次 SETUP 至多处理 32 路，防恶意超长数组反复绑定大量 UDP 套接字耗尽描述符。
            for stream in streams.prefix(32) {
                guard case .dict(let fields) = stream,
                    case .integer(let type)? = fields["type"], let path = Self.path(forStreamType: type)
                else { continue }
                var ready = CallDesk.Stream()
                // 流号是随机的 64 位数：最高位是 1 的那一半，手机写成 8 字节的负数还是 16 字节的正数都收，
                // 用的是那 64 位（`bits64`）；收到的值留着（是整数才算），回填的时候原样放回去。
                let sentID = fields["streamConnectionID"].flatMap { $0.bits64 == nil ? nil : $0 }
                if let id = sentID?.bits64 { ready.connectionID = id }
                if path == .audio, let bits = fields["audioFormat"]?.bits64 { ready.formatBits = bits }
                if path == .audio { ready.streamType = type }
                var audioType = ""
                if path == .audio, case .string(let named)? = fields["audioType"] { audioType = named }
                ready.audioType = audioType
                if path == .audio, audioType.lowercased() == "alert" {
                    journal.noteAlertAudioIfFirst(
                        streamType: Int(type), lane: Self.lane(forStreamType: type, audioType: audioType))
                }
                // 手机在这一路上是不是在向车要麦克风的声音。
                let microphoneAsk =
                    path == .audio
                    ? CarPlayMicrophoneAsk(
                        streamType: Int(type), audioType: audioType, formatBits: ready.formatBits,
                        fields: stream) : nil
                if path == .audio, let makeAudio = settings.media.makeAudio {
                    // 声音交给外面收：它的两个口写进应答。同一通里同一个类型再来一次，旧的换下来。
                    guard let call = desk.call(ofControl: ticket) else { continue }
                    do {
                        let channel = try makeAudio(
                            .init(
                                call: call.id, sharedSecret: call.secret, peerHost: peerHost,
                                streamType: Int(type), audioType: audioType,
                                connectionID: ready.connectionID, formatBits: ready.formatBits,
                                fields: stream))
                        let placed = board.install(channel, call: call.id, type: Int(type))
                        pending.change { items in
                            items.retiredAudio.append(contentsOf: placed.replaced)
                            if let id = placed.id {
                                let lane = Self.lane(forStreamType: type, audioType: audioType)
                                items.newAudio.append((id, channel, lane))
                            } else {
                                items.retiredAudio.append(MediaBoard.Retired(channel: channel, pump: nil))
                            }
                        }
                        guard placed.id != nil else { continue }
                        // 麦克风：这一通这一类型原来在要的换掉；新的这一路要、通道也送得了，记上。
                        pending.change { items in
                            items.microphoneCloses.append((call.id, [Int(type)], "replaced"))
                            if let format = channel.microphone {
                                items.microphoneOpens.append(
                                    MicrophoneDesk.Line(
                                        call: call.id, streamType: Int(type), format: format, path: "outside",
                                        send: {
                                            await channel.sendMicrophone($0)
                                            return true
                                        }))
                            } else if microphoneAsk != nil {
                                items.microphoneUnsupported.append((call.id, Int(type), "channel"))
                            }
                        }
                        // 流号原样回填：真手机拿它把应答对回它要的那一路（读参考实现得出）。
                        // 「原样」连写法在内：把收到的那个值放回去，来的时候是 16 字节的正数，回去还是 16 字节；
                        // 来的时候是 8 字节的负数，回去还是 8 字节——参考实现就是把读到的数原样放回去的。
                        // 真手机用哪一种写法没有实测过，所以不替它换写法。没带流号的照旧回 0。
                        replies.append(
                            .dict([
                                "type": .integer(type),
                                "dataPort": .integer(Int64(channel.dataPort)),
                                "controlPort": .integer(Int64(channel.controlPort)),
                                "streamConnectionID": sentID ?? .integer(0),
                            ]))
                        // 报之前在同一把锁里再看一眼这条控制连接还是不是当前通话：被新的一通顶掉了就不报，
                        // 不然这一声会排到新一通的「开始」后面。
                        reporter.ordered { emit in
                            if desk.call(ofControl: ticket)?.id == call.id {
                                emit(.audioSetUp(call: call.id, streamType: Int(type)))
                            }
                        }
                    } catch {
                        settings.notes?.note(
                            "carplay.receiver.media",
                            [
                                "what": "audio", "call": "\(call.id)", "type": "\(type)",
                                "error": ControlJournal.kind(of: error),
                            ])
                    }
                    continue
                }
                // 同一通电话里可以再来一次（手机停了画面又重新起）：这一路换成新的参数。
                // 原来坐着的那条用不了新参数：画面那一路因此停一下，报给上层。
                let toClose = reporter.ordered { emit in
                    let changed = desk.streamReady(path, ready, control: ticket)
                    if changed.unseated, path == .media, let call = desk.currentCall {
                        emit(.videoStopped(call: call))
                    }
                    return changed.toClose
                }
                pending.change { $0.closes.append(contentsOf: toClose) }
                // 麦克风（内置的这条路）：这一通这一类型原来在要的换掉；新的这一路要的是 PCM 就记上——
                // 送的时候经这一通坐着的那条声音连接回手机，所以等手机把那条连接连上来才告诉外面「要」。
                // Opus 这一层编不了，只记一笔。
                if path == .audio, let call = desk.call(ofControl: ticket) {
                    reporter.ordered { emit in
                        if desk.call(ofControl: ticket)?.id == call.id {
                            emit(.audioSetUp(call: call.id, streamType: Int(type)))
                        }
                    }
                    let connectionID = ready.connectionID
                    pending.change { items in
                        items.microphoneCloses.append((call.id, [Int(type)], "replaced"))
                        guard let ask = microphoneAsk else { return }
                        guard !ask.format.opus else {
                            items.microphoneUnsupported.append((call.id, Int(type), "codec"))
                            return
                        }
                        let outlet = BuiltInMicrophone(
                            desk: microphone, call: call.id, sharedSecret: call.secret,
                            connectionID: connectionID, format: ask.format)
                        items.microphoneOpens.append(
                            MicrophoneDesk.Line(
                                call: call.id, streamType: Int(type), format: ask.format, path: "builtin",
                                needsOutlet: true, send: { await outlet.send($0) }))
                    }
                }
                if path == .media {
                    replies.append(
                        .dict([
                            "type": .integer(110), "dataPort": .integer(Int64(settings.mediaPort)),
                        ]))
                } else {
                    replies.append(
                        .dict([
                            "type": .integer(type),
                            "dataPort": .integer(Int64(settings.audioPort)),
                            "controlPort": .integer(0),
                        ]))
                }
            }
            return .dict(["streams": .array(replies)])
        }
        let handlers = CarPlayReceiverControl.Handlers(
            authSetup: settings.authSetup,
            // 完整 /info：按下游（车机）协商出的分辨率/帧率声明屏参，供 iPhone 按协商尺寸规划画布
            // （物理尺寸与缩放换算见 CarPlayDisplayDeclaration）；HID 设备 uuid 与 hidSendReport 对齐。
            info: {
                let format = currentFormat()
                let display = settings.display
                // 开了角上遮罩就不报安全区（两样并存手机会拒绝这一通）。
                let safeArea = display.declaresSafeArea && !display.cornerMasks
                let config = CarPlayReceiverInfo.Config(
                    name: settings.deviceName, deviceID: settings.deviceID,
                    width: format.width, height: format.height, maxFPS: format.fps,
                    audioEnabled: settings.audioEnabled,
                    hevc: format.videoCodec == .h265,
                    widthPhysicalMM: display.widthPhysicalMM, safeArea: safeArea,
                    heightPhysicalMM: display.heightPhysicalMM, cornerMasks: display.cornerMasks,
                    physicalSizeEnabled: display.declaresPhysicalSize)
                // 这一通报给手机的屏是什么样，记一笔：手机按它定界面画多大（像素之外，毫米数最要紧）。
                // 毫米数记真正写进应答的那两个整数（手机只认整数）。给的数和写进去的不是同一个时另记一项：
                // 带小数、被取整了的记 askedMM / askedHeightMM；报不出去（不夹，宽按默认的报、高当没给）的记
                // refusedMM / refusedHeightMM。完全不写物理尺寸时改记 physicalSize=0。
                var fields: [(String, String)] = [
                    ("call", desk.call(ofControl: ticket).map { "\($0.id)" } ?? "-"),
                    ("pixels", "\(format.width)x\(format.height)"), ("fps", "\(format.fps)"),
                ]
                if display.declaresPhysicalSize {
                    let written = CarPlayReceiverInfo.writtenPhysicalSize(config: config)
                    fields.append(("widthMM", "\(written.widthMM)"))
                    fields.append(("heightMM", "\(written.heightMM)"))
                    fields.append(("safeArea", safeArea ? "1" : "0"))
                    if display.cornerMasks { fields.append(("cornerMasks", "1")) }
                    if !settings.audioEnabled { fields.append(("audio", "0")) }
                    let given: [(String, Double?, Int)] = [
                        ("MM", display.widthPhysicalMM, written.widthMM),
                        ("HeightMM", display.heightPhysicalMM, written.heightMM),
                    ]
                    for (name, asked, wrote) in given {
                        guard let asked else { continue }
                        if !CarPlayReceiverInfo.acceptsPhysicalWidthMM(asked) {
                            fields.append(("refused\(name)", CarPlayReceiverInfo.physicalMMText(asked)))
                        } else if asked != Double(wrote) {
                            fields.append(("asked\(name)", CarPlayReceiverInfo.physicalMMText(asked)))
                        }
                    }
                } else {
                    fields.append(("physicalSize", "0"))
                    fields.append(("safeArea", safeArea ? "1" : "0"))
                    if display.cornerMasks { fields.append(("cornerMasks", "1")) }
                    if !settings.audioEnabled { fields.append(("audio", "0")) }
                }
                settings.notes?.record(
                    DiagnosticNote(
                        topic: "carplay.receiver.display",
                        fields: fields.map { DiagnosticNote.Field($0.0, $0.1) }))
                return CarPlayReceiverInfo.infoPlist(config: config)
            },
            setup: { request in
                let reply = answerSetup(request)
                journal.setup(asked: request, answered: reply, call: desk.call(ofControl: ticket)?.id)
                return reply
            },
            // 手机发来的命令一律回空的 200（参考实现也是）。其中 `modesChanged` 说了主声音归谁的记下来，回调
            // 返回之后交出去（`ControlSettings.mainAudioSaid`）；别的命令不看。
            command: { command in
                if let audio = CarPlayModes.mainAudio(in: command) {
                    pending.change { $0.mainAudio.append(audio) }
                }
                return nil
            },
            feedback: { feedback.value },
            // 手机停掉几路流（不带 `streams` 是全部）：只停这几路，控制连接留着——它多半还会再 SETUP。
            teardown: { request in
                var paths: [CallDesk.Path]?
                var audioTypes: [Int]?
                if case .dict(let dict)? = request, case .array(let streams)? = dict["streams"] {
                    let types = streams.compactMap { stream -> Int64? in
                        guard case .dict(let fields) = stream, case .integer(let type)? = fields["type"]
                        else { return nil }
                        return type
                    }
                    paths = types.compactMap { Self.path(forStreamType: $0) }
                    audioTypes = types.filter { Self.path(forStreamType: $0) == .audio }.map { Int($0) }
                }
                let toClose = reporter.ordered { emit in
                    let stopped = desk.streamsStopped(paths, control: ticket)
                    if stopped.unseated.contains(.media), let call = desk.currentCall {
                        emit(.videoStopped(call: call))
                    }
                    return stopped.toClose
                }
                let call = desk.call(ofControl: ticket)
                let retired = call.map { board.remove(call: $0.id, types: audioTypes) }
                pending.change { items in
                    items.closes.append(contentsOf: toClose)
                    items.retiredAudio.append(contentsOf: retired ?? [])
                    // 停掉的这几路里在要麦克风的，不要了（不点名是全部；只停画面的话一路都点不到）。
                    if let call { items.microphoneCloses.append((call.id, audioTypes, "teardown")) }
                }
            },
            onTrace: { journal.served($0) })
        let control = CarPlayReceiverControl(
            pairSetup: PairSetupServer(crypto: setupCrypto),
            pairVerify: PairVerifyServer(crypto: verifyCrypto),
            verifyCrypto: verifyCrypto, handlers: handlers)

        var verified = false
        /// 这条控制连接成了第几通电话（没验证通过就一直是 nil）。
        var myCall: Int?
        /// 这条连接怎么收的场（记进诊断）。对面断开、被新的一通顶掉、喊停，都是读到头：记成「断开」。
        var ending = "disconnected"
        for await chunk in transport.incoming {
            // 手机来问 `/feedback` 的话，应答要用各路声音此刻的数——处理回调是同步的，所以先算好放着。
            if settings.media.makeAudio != nil, let call = desk.call(ofControl: ticket) {
                feedback.set(await Self.feedbackReply(board: board, call: call.id))
            }
            let reply: Data
            do {
                journal.began()
                reply = try control.receive(chunk)
            } catch {
                // 这条请求不该来、或者读不懂：不应答，挂断。为什么，记进诊断（不带请求里的内容）。
                ending = journal.refusal(error)
                break
            }
            ReceiverInterleaving.at(.requestHandled)
            // 这条连接上配对走完了：把这部手机记下来（之后的验证认它），并告诉上层去存。
            for (controller, key) in setupCrypto.pairedControllers where paired.add(controller, key: key) {
                settings.notes?.note("carplay.receiver.pairing", ["step": "paired"])
                reporter.paired(controller: controller, publicKey: key)
            }
            if !verified, let secret = control.mediaSecret {
                // 验证通过：这条连接成为当前通话，上一通名下的连接关掉、事件通道摘掉。
                // 赶在应答发出去之前做完：手机拿到应答才会来连事件口，那时这一通已经在册。
                verified = true
                let promoted = reporter.ordered { emit in
                    let promoted = desk.controlVerified(ticket, secret: secret)
                    if let started = promoted.call { emit(.callStarted(call: started)) }
                    return promoted
                }
                guard let started = promoted.call else {
                    ending = "superseded"
                    break
                }
                myCall = started
                ReceiverInterleaving.at(.callPromoted)
                // 上一通（和更早的）在要麦克风的话，从这一刻起不要了——赶在关它的连接之前说，记下的原因才是
                // 「被顶掉」，不是它自己随后发现连接断了的那个「这一通结束了」。
                await microphone.close(callsBefore: started)
                // 只摘上一通（和更早的）的事件通道。走到这一步之前这条任务可能被挂起过：更新的一通要是已经
                // 顶上来、连事件通道都挂好了，这里不能把它的摘掉。
                await events.callTookOver(started)
                ReceiverInterleaving.at(.previousEventsDropped)
                for other in promoted.toClose { await other.close() }
                ReceiverInterleaving.at(.previousCallClosed)
                // 上一通名下外面给的声音、时钟也停掉：不等它的控制连接自己走到头。
                let stale = board.retire(callsBefore: started)
                await Self.retire(stale.audio, stale.timing)
            }
            let settled = pending.take()
            for audio in settled.mainAudio { await settings.mainAudioSaid(audio, myCall) }
            await Self.settle(
                settled, starting: true, board: board, microphone: microphone,
                continuation: continuation)
            ReceiverInterleaving.at(.requestSettled)
            if !reply.isEmpty {
                guard (try? await transport.send(reply)) != nil else {
                    ending = "sendFailed"
                    break
                }
                ReceiverInterleaving.at(.replySent)
            }
        }
        ReceiverInterleaving.at(.controlReadEnded)
        journal.ended(call: myCall, why: ending)
        await Self.settle(
            pending.take(), starting: false, board: board, microphone: microphone, continuation: continuation)
        let ended = reporter.ordered { emit in
            let call = desk.currentCall
            let ended = desk.controlEnded(ticket)
            if ended.endedCurrentCall, let call { emit(.callEnded(call: call)) }
            return ended
        }
        ReceiverInterleaving.at(.callEndedAtDesk)
        // 只摘这一通的事件通道：从「这一通结束了」到这里之间新的一通可能已经挂上了它的。
        if ended.endedCurrentCall, let myCall { await events.callEnded(myCall) }
        ReceiverInterleaving.at(.callEventsDropped)
        for other in ended.toClose { await other.close() }
        // 这一通名下外面给的声音、时钟都停掉。已经被新的一通顶掉的话，那时就停过了；这里再收一遍，
        // 是为了「被顶掉的那一下它正好在处理一个 SETUP」时刚记上的那一条不漏。
        if let myCall {
            let gone = board.retire(call: myCall)
            await Self.retire(gone.audio, gone.timing)
            await microphone.close(call: myCall, types: nil, why: "callEnded")
        }
        await transport.close()
    }

    // MARK: - 事件通道

    /// 事件连接（手机连进来）：挂到事件通道上发命令；同时把手机发来的读掉——对我们命令的应答看一眼就丢，
    /// 它自己发来的请求（通知）马上回一个 200。不读的话数据一直攒着，不回的话真手机会把事件通道判死。
    private static func runEvent(
        _ transport: any Transport, arrival: CallDesk.Arrival, desk: CallDesk, events: EventBox,
        reporter: Reporter, mainAudioSaid: @Sendable (CarPlayModes.MainAudio, Int?) async -> Void
    ) async {
        guard let seat = await desk.settle(arrival) else {
            await transport.close()
            return
        }
        // 事件通道只依赖配对密钥（pair-verify 后即有），不必等投屏流的 SETUP：
        // 这样它在第一帧画面到达之前就已挂好，开场的输入/关键帧请求不会落空。
        // 接收端发 = Events-Write、收 = Events-Read。
        let cipher = HAPSecureSession(
            sendKey: CarPlayCrypto.hkdfSHA512(
                ikm: seat.secret, salt: Data("Events-Salt".utf8),
                info: Data("Events-Write-Encryption-Key".utf8), count: 32),
            recvKey: CarPlayCrypto.hkdfSHA512(
                ikm: seat.secret, salt: Data("Events-Salt".utf8),
                info: Data("Events-Read-Encryption-Key".utf8), count: 32))
        ReceiverInterleaving.at(.eventSeated)
        // 落座之后、挂上之前这一通要是已经换了（被新的一通顶掉），就不挂：挂上去会把新一通的事件通道顶掉。
        // 「看一眼还坐着」和「挂上」之间还隔着一步，所以挂的时候再带上到达序号：比已经挂上过的还早到的不挂。
        guard desk.isSeated(seat, on: .event),
            let generation = await events.attach(
                transport: transport, cipher: cipher, arrival: seat.ticket, call: seat.call)
        else {
            desk.left(seat, on: .event)
            await transport.close()
            return
        }
        ReceiverInterleaving.at(.eventAttached)
        reporter.ordered { emit in
            if desk.isSeated(seat, on: .event) { emit(.eventChannelOpened(call: seat.call)) }
        }
        var buffer = Data()
        // 记进诊断的数：手机在这条通道上发来过几条请求、答过我们几条命令（其中几条答的不是 200），怎么收的场。
        var (asked, answered, rejected) = (0, 0, 0)
        var ending = "disconnected"
        reading: for await chunk in transport.incoming {
            let plains: [Data]
            do {
                plains = try cipher.pushInbound(chunk)
            } catch {
                ending = "undecodable: \(ControlJournal.kind(of: error))"
                break
            }
            for plain in plains { buffer.append(plain) }
            parsing: while !buffer.isEmpty {
                do {
                    if buffer.starts(with: Data("RTSP/".utf8)) || buffer.starts(with: Data("HTTP/".utf8)) {
                        // 手机对我们某条命令的应答：读掉。答的不是 200 的记下来——车上「点了没反应」时，分得出是
                        // 手机拒了我们的报告还是别的。只记录，不改行为：被拒的命令不重发，通道照常用。
                        guard let (answer, consumed) = try RTSPMessage.parseResponse(buffer) else {
                            break parsing
                        }
                        buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed))
                        answered += 1
                        // 应答带着它答的是第几条（CSeq）：拿它对出那条命令是哪一类。号对不上、没带号的说 unknown。
                        let number = answer.headers["CSeq"].flatMap { Int($0) }
                        let kind = number.flatMap { events.sentCommands.take(cseq: $0) }
                        if answer.statusCode != 200 {
                            rejected += 1
                            // 逐笔只记头几条（手机要是每条都拒，一分钟几百条）；一共拒了几条在收场那一笔里。
                            if rejected <= Self.maxRejectedCommandNotes {
                                reporter.note(
                                    "carplay.receiver.eventChannel",
                                    [
                                        "event": "rejected", "call": "\(seat.call)",
                                        "status": "\(answer.statusCode)", "command": kind ?? "unknown",
                                        "cseq": number.map { "\($0)" } ?? "none",
                                    ])
                            }
                        }
                    } else {
                        // 手机自己发来的请求：回一个空的 200，和控制通道上的空应答是同一种——同样的那几项头部、
                        // 带上它的 CSeq、起始行照它用的协议名（参考实现在两条通道上用的是同一个写法）。
                        guard let (request, consumed) = try RTSPMessage.parseRequest(buffer) else {
                            break parsing
                        }
                        buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed))
                        asked += 1
                        await events.reply(
                            RTSPMessage.encode(CarPlayReceiverControl.emptyOK(to: request)),
                            generation: generation)
                        // 它在这条通道上发来的 `modesChanged`（真手机至今都发在控制口上；参考实现两条通道都看）：
                        // 说了主声音归谁的交出去。别的不看。
                        if let command = try? BinaryPlist.parse(request.body),
                            let audio = CarPlayModes.mainAudio(in: command)
                        {
                            await mainAudioSaid(audio, seat.call)
                        }
                    }
                } catch {
                    // 报文对不上了：这条通道不再往下读。
                    ending = "malformed: \(ControlJournal.reason(for: error))"
                    break reading
                }
            }
            // 一条报文攒了这么多还不完整：不是这条通道该有的东西。
            if buffer.count > Self.maxEventBacklog {
                ending = "backlog"
                break
            }
        }
        // `sent`：这条通道上我们编了号、交给写的那一头的命令有几条（开场的昼夜算 1 条；对手机请求的应答不算）。
        // 和 `replies` 对着看：差得多是发了手机没答。取数走带锁的小账，这里不多一处等待。
        reporter.note(
            "carplay.receiver.eventChannel",
            [
                "event": "ended", "call": "\(seat.call)", "requests": "\(asked)",
                "sent": "\(events.sentCommands.takeCount(channel: generation))", "replies": "\(answered)",
                "rejected": "\(rejected)", "why": ending,
            ])
        ReceiverInterleaving.at(.eventReadEnded)
        await events.channelEnded(generation: generation)
        ReceiverInterleaving.at(.eventDetached)
        // 还坐着的那条断了才算「事件通道断了」：被后来的连接顶掉的、通话已经结束或换了的，不另报。
        reporter.ordered { emit in
            let wasSeated = desk.isSeated(seat, on: .event)
            desk.left(seat, on: .event)
            if wasSeated {
                emit(.eventChannelClosed(call: seat.call, videoStillUp: desk.hasSeat(on: .media)))
            }
        }
        await transport.close()
    }

    /// 事件通道上一条没读完的报文最多攒这么多字节。
    private static let maxEventBacklog = 1 << 20

    /// 一条事件通道上，手机拒收的命令逐笔记进诊断的最多这么多条（`event=rejected`）；再多的只算进收场那一笔的总数。
    static let maxRejectedCommandNotes = 8

    // MARK: - 媒体面

    private static func runMedia(
        _ transport: any Transport, arrival: CallDesk.Arrival, desk: CallDesk, reporter: Reporter,
        chaser: KeyframeChaser, backpressureGate: VideoBackpressureGate?,
        continuation: AsyncStream<MediaFrame>.Continuation,
        clock: any TimeSource, asked: @escaping @Sendable () -> NegotiatedFormat
    ) async {
        guard let seat = await desk.settle(arrival) else {
            await transport.close()
            return
        }
        ReceiverInterleaving.at(.mediaSeated)
        let backpressureAttachment = await backpressureGate?.attach(transport)
        reporter.ordered { emit in
            if desk.isSeated(seat, on: .media) { emit(.videoStarted(call: seat.call)) }
        }
        ReceiverInterleaving.at(.videoStartReported)
        await chaser.videoStarted(seat.ticket)
        let stream = ScreenStream(sharedSecret: seat.secret, connectionID: seat.stream.connectionID)
        // 上一帧交出去时标的时刻（纳秒）。画面的时刻取它到接收端的那一刻（本机的钟，和问候里对表用的是同一个）：
        // CarPlay 画面记录头里手机自己的时刻这里不解。同一纳秒里来了两帧、或者钟没走（用例里的虚拟钟），往后挪
        // 一格，保证只增不减。早先是每帧加 1——单位是纳秒，等于所有帧的时刻都是 0。
        var lastStamp: Int64 = -1
        var sawPicture = false
        // 这条流的参数集（开流时手机单独发来的那一份）。头一个关键帧不自带参数集是真机记录里读到的（89/89），
        // 按个数推：后来的关键帧自己也不带（不是直接读到的）；下游的解码器重建之后（车机切到别的界面再回来、会话重连、
        // 新观众打开接收页）若拿到不带参数集的关键帧，接收端无法初始化解码（亿连首帧会因此拒收、持续黑屏）。
        // 所以这里把记下的参数集补在每个关键帧前面，和本机编码器出的关键帧一个样子。
        //
        // 单独来的参数集本身不往下交：它不是画面。个数是记录里读到的（74 条流里 72 条不带画面的单元数正好是
        // `2 × 关键帧数 − 1`：开流一份，之后每多一个关键帧多两份）；先后怎么排没有记录能证。
        // 把单独来的参数集当一帧「关键帧」交出去，下游等关键帧的地方（重连之后、换尺寸之后、丢过帧之后）就会被它放行，
        // 接着收到的是没处接的增量帧。
        var parameterSets: Data?
        // 中途换了一份参数集、还没跟着哪一帧交出去：下一帧要是关键帧，照常补在前面；不是的话也补上（增量帧
        // 要按新的那一份解），并向手机要一个关键帧。
        var changedSetsOwed = false
        // 记进诊断的数：这条连接上来过多少个单元、多少帧画面、多少个关键帧、一共多少字节，怎么收的场。
        var (units, pictures, keyframes, bytes) = (0, 0, 0, 0)
        // 还没见过参数集就来的画面：丢掉的帧数，其中已经为它们向手机要过关键帧的帧数。
        var (dropped, askedFor) = (0, 0)
        var (notedFirstUnit, notedFirstPicture) = (false, false)
        // 手机实际发来的码流长什么样（只记数）：参数集里的档次 / 级别 / 尺寸、各种单元的个数、最大的单元。
        var tally = PictureStreamTally()
        var ending = "disconnected"
        reading: for await chunk in transport.incoming {
            let decoded: [Data]
            do {
                decoded = try stream.append(chunk)
            } catch {
                // 解不开（密钥、流号对不上，或者不是这个口该来的东西）：这条连接不再读。
                ending = "undecodable: \(ControlJournal.kind(of: error))"
                break
            }
            for var unit in decoded {
                let contents = inspect(unit, codec: stream.codec)
                units += 1
                bytes += unit.count
                if contents.picture { pictures += 1 }
                if contents.keyPicture { keyframes += 1 }
                if tally.count(unit, codec: stream.codec, at: clock.now()) {
                    // 开头这一段数满了：先记一条，不等这条连接结束（App 要是没来得及收尾，结束那一条就没有了）。
                    reporter.note(
                        "carplay.receiver.video",
                        fields: [
                            ("event", "sample"), ("call", "\(seat.call)"), ("units", "\(units)"),
                            ("pictures", "\(pictures)"), ("keyframes", "\(keyframes)"), ("bytes", "\(bytes)"),
                        ] + Self.shape(of: tally))
                }
                if contents.picture, !contents.parameterSets, parameterSets == nil {
                    // 这条连接上还没见过参数集就来了画面（手机该先发参数集记录的）：下游解不了，而且它要是拿自己
                    // 记着的、上一通的参数集去补，出来的画面是花的。不交出去；参数集到了再向手机要关键帧。
                    dropped += 1
                    if dropped == 1 {
                        reporter.note(
                            "carplay.receiver.video",
                            [
                                "event": "pictureBeforeParameterSets", "call": "\(seat.call)",
                                "unit": "\(units)", "kind": Self.kindName(contents),
                            ])
                    }
                    continue
                }
                if !notedFirstUnit || (contents.picture && !notedFirstPicture) {
                    notedFirstUnit = true
                    if contents.picture { notedFirstPicture = true }
                    reporter.note(
                        "carplay.receiver.video",
                        [
                            "event": contents.picture ? "firstPicture" : "firstUnit", "call": "\(seat.call)",
                            "unit": "\(units)", "kind": Self.kindName(contents), "bytes": "\(unit.count)",
                            "codec": "\(stream.codec)",
                        ])
                }
                if contents.parameterSets {
                    // 记下这一份（单独来的整个记下；跟着画面一起来的，记画面之前的那一段）。
                    let sets = contents.pictureStart.map { Data(unit[unit.startIndex..<$0]) } ?? unit
                    if let known = parameterSets, known != sets, !contents.picture { changedSetsOwed = true }
                    parameterSets = sets
                    // 这一份参数集里写的档次 / 级别 / 尺寸，和我们在 `/info` 里要的尺寸放在一起记（换了才再记）。
                    if let described = tally.parameterSetsArrived(sets, codec: stream.codec) {
                        let format = asked()
                        reporter.note(
                            "carplay.receiver.video",
                            fields: [
                                ("event", "parameterSets"), ("call", "\(seat.call)"), ("unit", "\(units)"),
                                ("codec", "\(stream.codec)"),
                            ] + described + [("asked", "\(format.width)x\(format.height)")])
                    }
                    // 之前丢过画面、这一个单元自己又不是关键帧：后面来的增量帧没处接，向手机要一个关键帧。
                    if dropped > askedFor, !contents.keyPicture {
                        askedFor = dropped
                        await chaser.request()
                    }
                    // 没有画面的这一份到此为止：记住了，不往下交。
                    if !contents.picture { continue }
                    changedSetsOwed = false
                } else if contents.keyPicture, let parameterSets {
                    unit = parameterSets + unit
                    changedSetsOwed = false
                } else if contents.picture, changedSetsOwed, let parameterSets {
                    changedSetsOwed = false
                    unit = parameterSets + unit
                    reporter.note(
                        "carplay.receiver.video",
                        [
                            "event": "parameterSetsChangedWithoutKeyframe", "call": "\(seat.call)",
                            "unit": "\(units)",
                        ])
                    await chaser.request()
                }
                // 「关键帧」只标在真有关键帧画面的单元上（见上面记参数集的那一段）。
                let stamp = max(lastStamp &+ 1, clock.now().nanos)
                let frame = VideoFrame(
                    codec: stream.codec, annexB: unit, ptsNanos: stamp, keyframe: contents.keyPicture)
                ReceiverInterleaving.at(.unitDecoded)
                // 先告诉盯关键帧的那一位「来画面了」（只说第一帧和每个关键帧，不是每一帧都说），再交给下游。
                // 次序不能反：下游拿到这个关键帧的时候，那一位必须已经知道它到了。不然——这之后才连上、手里没有
                // 这个关键帧的人来要，那一位还以为「上一次要的还没等来」，把这一次并了进去；而上一次要的正是
                // 这一个、已经到了，这一次要就没了下文，要的人一直黑着（撑开空当跑的时候撞到过）。
                if contents.keyPicture || (contents.picture && !sawPicture) {
                    sawPicture = true
                    await chaser.pictureArrived(seat.ticket, keyframe: contents.keyPicture, bytes: unit.count)
                }
                // 已经被后来的连接顶掉、或者这一通已经换了：它解出来的画面不要了。「还坐着」和「交出去」
                // 在接听台的同一把锁里做，旧连接的帧落不到新连接的画面中间。
                guard desk.ifSeated(seat, on: .media, { continuation.yield(.video(frame)) }) else {
                    // 不再坐着：被后来的连接顶掉了、这一通换了，或者喊停了。
                    ending = "unseated"
                    break reading
                }
                lastStamp = stamp
                ReceiverInterleaving.at(.unitHandedOn)
            }
        }
        ReceiverInterleaving.at(.mediaReadEnded)
        let backpressureStats: VideoBackpressureGate.Stats?
        if let backpressureAttachment {
            backpressureStats = await backpressureGate?.detach(id: backpressureAttachment)
        } else {
            backpressureStats = nil
        }
        await chaser.videoStopped(seat.ticket)
        ReceiverInterleaving.at(.videoStopNoted)
        reporter.note(
            "carplay.receiver.video",
            fields: [
                ("event", "ended"), ("call", "\(seat.call)"), ("units", "\(units)"),
                ("pictures", "\(pictures)"), ("keyframes", "\(keyframes)"), ("dropped", "\(dropped)"),
                ("bytes", "\(bytes)"),
            ] + Self.shape(of: tally) + [("why", ending)])
        if let bp = backpressureStats, bp.pauses > 0 {
            var fields: [(String, String)] = [
                ("call", "\(seat.call)"),
                ("pauses", "\(bp.pauses)"),
                ("capped", "\(bp.capped)"),
                ("pausedMs", "\(bp.pausedNanos / 1_000_000)"),
                ("maxPauseMs", "\(bp.maxPauseNanos / 1_000_000)"),
                ("pictures", "\(pictures)"),
                ("bytes", "\(bytes)"),
            ]
            if let spanMs = tally.spanMs, spanMs > 0 {
                let kbps = (Int64(bytes) * 8) / spanMs
                fields.append(("kbps", "\(kbps)"))
            }
            reporter.note("carplay.receiver.video_backpressure", fields: fields)
        }
        // 这条连接结束只空出这一路：帧流留着，等手机再连（同一通里重新 SETUP，或者下一通）。
        reporter.ordered { emit in
            let wasSeated = desk.isSeated(seat, on: .media)
            desk.left(seat, on: .media)
            if wasSeated { emit(.videoStopped(call: seat.call)) }
        }
        await transport.close()
    }

    /// 这条流的样子那几项（写进 `sample` 和 `ended`）：从第一个单元到最近一个隔了多少毫秒、最大的单元、
    /// 各种单元的个数、一个单元里最多几个片。
    private static func shape(of tally: PictureStreamTally) -> [(String, String)] {
        (tally.spanMs.map { [("spanMs", "\($0)")] } ?? []) + [
            ("largest", "\(tally.largest)"), ("nalTypes", tally.histogram), ("slices", "\(tally.mostSlices)"),
        ]
    }

    // MARK: - 音频面

    private static func runAudio(
        _ transport: any Transport, arrival: CallDesk.Arrival, desk: CallDesk, microphone: MicrophoneDesk,
        continuation: AsyncStream<MediaFrame>.Continuation
    ) async {
        guard let seat = await desk.settle(arrival) else {
            await transport.close()
            return
        }
        ReceiverInterleaving.at(.audioSeated)
        // 这一通要麦克风的话，声音经这条连接送回手机（内置的这条路上，这条连接两个方向都走）。
        await microphone.outletSeated(transport, call: seat.call)
        // 未知格式位时按 48k/双声道 PCM 兜底。
        let parsed = try? CarPlayAudioFormat(bits: seat.stream.formatBits)
        let sampleRate = parsed?.sampleRate ?? 48000
        let channels = parsed?.channels ?? 2
        let encoding: AudioFrame.Encoding
        switch parsed?.codec {
        case .aacLC: encoding = .aac
        case .opus: encoding = .opus
        default: encoding = .pcm
        }
        let lane = Self.lane(forStreamType: seat.stream.streamType, audioType: seat.stream.audioType)
        let stream = CarPlayAudioStream(sharedSecret: seat.secret, connectionID: seat.stream.connectionID)
        // RTP 的时刻只有 32 位（44.1 kHz 下 27 小时绕一圈）：按相邻两包的差往上累，绕回去的那一下不倒退。
        var lastTimestamp: UInt32?
        var unwrapped: Int64 = 0
        let rate = Int64(max(1, sampleRate))
        // 仿真传输按 send 边界交付（真机为 UDP RTP，一包一帧）。
        for await packet in transport.incoming {
            guard let decoded = try? stream.receive(packet) else { continue }
            if let last = lastTimestamp {
                unwrapped &+= Int64(Int32(bitPattern: decoded.timestamp &- last))
            } else {
                unwrapped = Int64(decoded.timestamp)
            }
            lastTimestamp = decoded.timestamp
            let ptsNanos = unwrapped / rate * 1_000_000_000 + unwrapped % rate * 1_000_000_000 / rate
            let frame = AudioFrame(
                encoding: encoding, payload: decoded.samples, ptsNanos: ptsNanos, sampleRate: sampleRate,
                channels: channels, lane: lane)
            guard desk.ifSeated(seat, on: .audio, { continuation.yield(.audio(frame)) }) else { break }
        }
        ReceiverInterleaving.at(.audioReadEnded)
        desk.left(seat, on: .audio)
        await microphone.outletLeft(transport, call: seat.call)
        ReceiverInterleaving.at(.audioLeftNoted)
        await transport.close()
    }

    /// 一个单元里是什么，给诊断用的一个词。
    private static func kindName(
        _ contents: (picture: Bool, keyPicture: Bool, parameterSets: Bool, pictureStart: Data.Index?)
    ) -> String {
        switch (contents.parameterSets, contents.keyPicture, contents.picture) {
        case (true, true, _): return "parameterSets+keyframe"
        case (true, false, true): return "parameterSets+picture"
        case (true, false, false): return "parameterSets"
        case (false, true, _): return "keyframe"
        case (false, false, true): return "picture"
        case (false, false, false): return "other"
        }
    }

    /// 一帧 Annex-B 能不能当起解的地方：里面有关键帧片（H.264: 5；HEVC: 16..21）。光有参数集不算——
    /// 它不是画面，后面跟的可能还是增量帧。
    public static func containsRandomAccess(_ annexB: Data, codec: VideoCodec) -> Bool {
        inspect(annexB, codec: codec).keyPicture
    }

    /// 看一个单元里有什么。`picture`：有画面（片），不只是参数集；`keyPicture`：有关键帧片（下游拿它当
    /// 「可以从这里起解」的记号）；`parameterSets`：带着参数集（H.264 的 SPS；HEVC 的 VPS / SPS / PPS）；
    /// `pictureStart`：第一个片从哪儿开始（它的起始码的位置）。
    static func inspect(
        _ annexB: Data, codec: VideoCodec
    ) -> (picture: Bool, keyPicture: Bool, parameterSets: Bool, pictureStart: Data.Index?) {
        var parameterSets = false
        var picture = false
        var keyPicture = false
        var pictureStart: Data.Index?
        var i = annexB.startIndex
        let end = annexB.endIndex
        while i + 4 <= end {
            if annexB[i] == 0, annexB[i + 1] == 0 {
                var contentIndex: Data.Index?
                if annexB[i + 2] == 1 {
                    contentIndex = i + 3
                } else if i + 4 < end, annexB[i + 2] == 0, annexB[i + 3] == 1 {
                    contentIndex = i + 4
                }
                if let c = contentIndex, c < end {
                    if codec == .h264 {
                        let type = annexB[c] & 0x1F
                        if type == 7 { parameterSets = true }
                        if (1...5).contains(type) { picture = true }
                        if type == 5 { keyPicture = true }
                    } else {
                        let type = (annexB[c] >> 1) & 0x3F
                        if (32...34).contains(type) { parameterSets = true }
                        if type < 32 { picture = true }
                        if (16...21).contains(type) { keyPicture = true }
                    }
                    // 片在一个单元的最后：看到片就不用再往后找了（片的数据里不用逐字节扫）。
                    if picture {
                        pictureStart = i
                        break
                    }
                }
            }
            i += 1
        }
        return (picture, keyPicture, parameterSets, pictureStart)
    }
}

/// CarPlay HID 设备与上报（对齐 CarWithin/PlayPort 的真机描述符语义）。
public enum CarPlayHID {
    // hidSendReport 的 uuid 必须与 `GET /info` 里 hidDevices 声明的 uuid 完全一致，
    // 否则 iPhone 找不到对应 HID 设备、上报被丢。统一取 CarPlayReceiverInfo 的单一真相。
    public static let touchUUID = CarPlayReceiverInfo.HIDDevice.touch
    public static let knobUUID = CarPlayReceiverInfo.HIDDevice.knob
    public static let mediaUUID = CarPlayReceiverInfo.HIDDevice.media
    /// 触控数字化仪槽位数（真机描述符声明 2 指）。
    public static let touchContacts = CarPlayReceiverInfo.touchContacts

    public typealias TouchContact = CarPlayReceiverInfo.TouchContact

    /// 归一化坐标（0…1）→ HID 逻辑坐标（0…`extent`；描述符的 Logical Maximum 就是画面宽 / 高）。
    ///
    /// 取最近的整数，不截尾：宿把像素坐标除以宽得到归一化值，这里再乘回去，浮点结果可能是
    /// `449.99999999999994`，截尾就少了一个像素（1904 宽里有 24 个横坐标、672 高里有 30 个纵坐标会这样）。
    public static func coordinate(_ normalized: Double, extent: Int) -> UInt16 {
        UInt16(max(0, min(Double(extent), (normalized * Double(extent)).rounded())))
    }

    /// 每槽 6 字节：[slot, 按没按, xL, xH, yL, yH]；未触的槽上报抬起。报告的样子和描述符写在一处
    /// （`CarPlayReceiverInfo.touchReport`）。
    public static func touchReport(_ contacts: [TouchContact]) -> Data {
        CarPlayReceiverInfo.touchReport(contacts)
    }

    /// 旋钮报告 `[select | home<<1 | back<<2, x, y, wheel]`；仅映射支持的键。
    public static func knobReport(for key: KeyEvent.Key) -> Data? {
        switch key {
        case .home: return Data([2, 0, 0, 0])
        case .back: return Data([4, 0, 0, 0])
        default: return nil
        }
    }

    /// 多媒体消费控制报告：单字节索引，对齐 `CarPlayReceiverInfo.mediaDescriptor` 的 usage 顺序
    /// （0 无 / 1 播放 / 2 暂停 / 3 播放暂停 / 4 下一曲 / 5 上一曲 / 6 搜索）。
    /// 方向盘「切歌」即走此处；音量不在该描述符内，返回 nil。
    public static func consumerReport(for key: KeyEvent.Key) -> Data? {
        switch key {
        case .play: return Data([0x01])
        // 描述符未单列停止键，按暂停停播当前音频。
        case .pause, .stop: return Data([0x02])
        case .playPause: return Data([0x03])
        case .next: return Data([0x04])
        case .previous: return Data([0x05])
        default: return nil
        }
    }

    /// 消费控制「松开」报告（索引 0）。
    public static let consumerRelease = Data([0x00])

    /// 焦点旋钮报告 `[select|home<<1|back<<2, x, y, wheel]`：转动=相对滚轮字节
    /// （CW +1 / CCW -1，int8），按下=select 位（byte0 bit0）。
    public static func knobRotaryReport(_ action: RotaryEvent.Action) -> Data {
        switch action {
        case .stepCW: return Data([0, 0, 0, 0x01])
        case .stepCCW: return Data([0, 0, 0, 0xFF])
        case .press: return Data([0x01, 0, 0, 0])
        }
    }

    /// 旋钮中性报告（无按键、滚轮归零）。
    public static let knobNeutral = Data([0, 0, 0, 0])
}

/// 试验性回环视频停读背压门控（默认关闭）：仅作用于活跃画面连接，带单次停读上限与冷静期，
/// 避免触发系统未知写超时拆流；零新增锁。
private actor VideoBackpressureGate {
    struct Stats: Sendable, Equatable {
        var pauses = 0
        var capped = 0
        var pausedNanos: Int64 = 0
        var maxPauseNanos: Int64 = 0
    }

    private let clock: any TimeSource
    private let maxPause: TimeSpan
    private let cooldown: TimeSpan
    private var nextID: UInt64 = 0
    private var currentID: UInt64?
    private var nextPause: UInt64 = 0
    private var activePause: UInt64?
    private var transport: (any Transport)?
    private var pausedAt: Instant?
    private var capTimer: (any CancelToken)?
    private var cooldownUntil: Instant?
    private var stats = Stats()

    init(clock: any TimeSource, maxPause: TimeSpan, cooldown: TimeSpan) {
        self.clock = clock
        self.maxPause = maxPause
        self.cooldown = cooldown
    }

    func attach(_ transport: any Transport) -> UInt64 {
        releaseIfPaused(capped: false)
        nextID &+= 1
        currentID = nextID
        self.transport = transport
        cooldownUntil = nil
        stats = Stats()
        return nextID
    }

    func detach(id: UInt64? = nil) -> Stats {
        if let id, id != currentID { return Stats() }
        releaseIfPaused(capped: false)
        currentID = nil
        transport = nil
        cooldownUntil = nil
        let summary = stats
        stats = Stats()
        return summary
    }

    func setPressured(_ active: Bool) {
        guard let transport else { return }
        if active {
            guard pausedAt == nil else { return }
            let now = clock.now()
            if let until = cooldownUntil, now.nanos < until.nanos { return }
            pausedAt = now
            nextPause &+= 1
            let pauseToken = nextPause
            activePause = pauseToken
            stats.pauses += 1
            transport.setReadingPaused(true)
            capTimer?.cancel()
            let attachedID = currentID
            capTimer = clock.schedule(after: maxPause) { [weak self] in
                guard let self else { return }
                Task { await self.capExpired(expectedID: attachedID, expectedPause: pauseToken) }
            }
        } else {
            releaseIfPaused(capped: false)
        }
    }

    private func capExpired(expectedID: UInt64?, expectedPause: UInt64) {
        guard currentID == expectedID, activePause == expectedPause, pausedAt != nil else { return }
        releaseIfPaused(capped: true)
        cooldownUntil = Instant(nanos: clock.now().nanos &+ cooldown.nanos)
    }

    private func releaseIfPaused(capped: Bool) {
        capTimer?.cancel()
        capTimer = nil
        activePause = nil
        guard let began = pausedAt else { return }
        pausedAt = nil
        let elapsed = max(clock.now().nanos &- began.nanos, 0)
        stats.pausedNanos &+= elapsed
        if elapsed > stats.maxPauseNanos { stats.maxPauseNanos = elapsed }
        if capped { stats.capped += 1 }
        transport?.setReadingPaused(false)
    }
}
