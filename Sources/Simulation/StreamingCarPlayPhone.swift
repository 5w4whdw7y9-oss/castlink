import BinaryPlist
import CastLinkCore
import CastLinkPorts
import Foundation

/// 一帧一帧往外送的虚拟 iPhone（CarPlay 投屏端）。握手和线上格式同 `VirtualCarPlayPhone`（用的是同一段握手），
/// 区别是握手走完之后画面由调用方一帧一帧交来——那一个是一次给全、发完就算。
///
/// 预览工具拿它把现编的码流按 CarPlay 的样子送进产品的接收端：没有真手机的地方，也能把「CarPlay → 车机」
/// 这条路上接收端做的事放到真车机面前。它不是真手机：各步的先后默认照真手机日志里的（见
/// `VirtualCarPlayPhone.Order`），各步里的内容是照参考实现填的，真手机没接过。
public final class StreamingCarPlayPhone: @unchecked Sendable {
    private let controlEndpoint: TransportEndpoint
    private let controllerID: Data
    private let controllerLTSK: Data
    private let accessoryLTPK: Data
    private let streamConnectionID: UInt64
    private let order: VirtualCarPlayPhone.Order
    private let lock = NSLock()
    private var opened: VirtualCarPlayPhone.Opened?
    private var media: (any Transport)?
    private var mediaKey = Data()
    private var counter: UInt64 = 0
    /// 要着麦克风时：那条声音连接、读它的任务。
    private typealias MicrophoneLine = (line: any Transport, reader: Task<Void, Never>)
    private var microphone: MicrophoneLine?
    private var host = ""

    public init(
        controlEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7000"),
        controllerID: Data, controllerLTSK: Data, accessoryLTPK: Data, streamConnectionID: UInt64 = 1,
        order: VirtualCarPlayPhone.Order = .observed
    ) {
        self.controlEndpoint = controlEndpoint
        self.controllerID = controllerID
        self.controllerLTSK = controllerLTSK
        self.accessoryLTPK = accessoryLTPK
        self.streamConnectionID = streamConnectionID
        self.order = order
    }

    /// 打通：验证 → 照 `order` 的先后走完两段 SETUP 和 RECORD → 连画面口、发参数集记录。之后用 `send` 发帧。
    ///
    /// - Parameters:
    ///   - sps, pps: 这条流的参数集（不带起始码）。开流时先单独发一份，头一个关键帧不自带参数集（89/89 读到；按个数推：后来的关键帧自己也不带，不是直接读到的；本虚拟手机仅在开流时发这一份以把下游补齐逻辑测严）。
    ///   - onCommand: 接收端经事件通道发来的每条命令（要关键帧、触控……），按到达的先后给；每条都回 200。
    public func connect(
        env: RuntimeEnv, host: String, sps: Data, pps: Data,
        onCommand: @escaping @Sendable (BinaryPlist.Value) async -> Void
    ) async throws {
        let opened = try await VirtualCarPlayPhone.open(
            env: env, controlEndpoint: controlEndpoint, host: host, controllerID: controllerID,
            controllerLTSK: controllerLTSK, accessoryLTPK: accessoryLTPK,
            streamConnectionID: streamConnectionID, wantsAudio: false, order: order, answersCommands: true,
            onCommand: onCommand)
        let media: any Transport
        do {
            media = try await StallWatch.shared.waiting("假手机在连接收端的画面口（\(opened.dataPort)）") {
                try await env.fabric.connect(to: TransportEndpoint("\(host):\(opened.dataPort)"))
            }
            try await media.send(VirtualCarPlayPhone.configRecord(sps: sps, pps: pps))
        } catch {
            opened.eventTask?.cancel()
            await opened.event?.close()
            await opened.control.close()
            throw error
        }
        let key = VirtualCarPlayPhone.streamKey(secret: opened.secret, connectionID: streamConnectionID)
        lock.withLock {
            self.opened = opened
            self.media = media
            self.host = host
            mediaKey = key
            counter = 0
        }
    }

    /// 向车要麦克风的声音（真手机叫 Siri、打电话时会这样）：SETUP 一路流 100（单声道 PCM，`sampleRate`），
    /// 连上接收端给这一路的声音口；之后车那头送来的每一包拆开、解密，交给 `onPacket`（按到达的先后）。
    /// 拆不开的包（密钥不对、被改过）给 nil。
    ///
    /// 要先 `connect`。和 `releaseMicrophone()`、`close()` 一样，一次只从一个任务里调。已经要着时再调：
    /// 先前那条声音连接关掉，照新的重新要（真手机同一路再 SETUP 一次也是这样）。
    /// - Returns: 接收端接没接这一路。
    @discardableResult
    public func askForMicrophone(
        env: RuntimeEnv, audioType: String = "speechRecognition", sampleRate: Int = 16000,
        onPacket: @escaping @Sendable (PhoneMicrophoneInlet.Packet?) -> Void
    ) async throws -> Bool {
        let (held, host, previous) = lock.withLock { (self.opened, self.host, self.microphone) }
        guard var opened = held else { throw TransportError.closed }
        previous?.reader.cancel()
        await previous?.line.close()
        // 这一路的流号：和画面那一路错开（密钥按流号派生）。
        let connectionID = streamConnectionID &+ 2
        let port = try await opened.askForMicrophone(
            host: host, audioType: audioType, sampleRate: sampleRate, connectionID: connectionID,
            phonePort: Self.microphonePort)
        guard let port else {
            lock.withLock {
                self.opened = opened
                self.microphone = nil
            }
            return false
        }
        let line = try await StallWatch.shared.waiting("假手机在连接收端给麦克风那一路的声音口（\(port)）") {
            try await env.fabric.connect(to: TransportEndpoint("\(host):\(port)"))
        }
        let inlet = PhoneMicrophoneInlet(sharedSecret: opened.secret, connectionID: connectionID)
        let reader = Task {
            for await packet in line.incoming { onPacket(try? inlet.open(packet)) }
        }
        lock.withLock {
            self.opened = opened
            self.microphone = (line, reader)
        }
        return true
    }

    /// 不要麦克风了：TEARDOWN 流 100，关掉那条声音连接。没在要时什么都不做。
    public func releaseMicrophone() async throws {
        let (held, host, current) = lock.withLock {
            () -> (VirtualCarPlayPhone.Opened?, String, MicrophoneLine?) in
            defer { self.microphone = nil }
            return (self.opened, self.host, self.microphone)
        }
        guard let current, var opened = held else { return }
        try await opened.tearDown(host: host, types: [100])
        lock.withLock { self.opened = opened }
        current.reader.cancel()
        await current.line.close()
    }

    /// 手机在 SETUP 里报的、自己收麦克风声音的口。接收端内置的那条路不往这个口发（声音经那条声音连接回来），
    /// 只是「带了口才算要」。
    static let microphonePort = 6002

    /// 发一帧（Annex-B）。码流长什么样由调用方负责：要像 CarPlay，关键帧就别带参数集。
    /// 一次只从一个任务里调（帧的先后就是调用的先后）。
    public func send(_ annexB: Data) async throws {
        // 写法有讲究：闭包里取属性写明 `self.`、局部量不和属性重名。原先外面的局部量也叫 `media`，
        // 苹果那边的编译器（Swift 6.3.3）在这个函数上直接崩（signal 11），Linux 的 6.4 没事。
        let sealed = try lock.withLock { () -> (transport: any Transport, record: Data)? in
            guard let transport = self.media else { return nil }
            defer { counter += 1 }
            return (transport, try VirtualCarPlayPhone.sealedRecord(annexB, counter: counter, key: mediaKey))
        }
        guard let sealed else { throw TransportError.closed }
        try await sealed.transport.send(sealed.record)
    }

    /// 挂断：三条连接都关掉。
    public func close() async {
        let (opened, media, microphone) = lock.withLock {
            () -> (VirtualCarPlayPhone.Opened?, (any Transport)?, MicrophoneLine?) in
            defer {
                self.opened = nil
                self.media = nil
                self.microphone = nil
            }
            return (self.opened, self.media, self.microphone)
        }
        opened?.eventTask?.cancel()
        microphone?.reader.cancel()
        await microphone?.line.close()
        await media?.close()
        await opened?.event?.close()
        await opened?.control.close()
    }
}
