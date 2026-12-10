#if canImport(AVFoundation)
import AVFoundation
import CastLinkPorts
import Foundation

#if os(iOS) && canImport(CallKit)
import CallKit
#endif

/// 一段全零的声音，WAV 格式（16 位、单声道、不压缩）。
enum SilenceWAV {
    static let headerLength = 44

    /// `seconds` 秒静音的整份文件：44 字节的头，后面全是零。
    static func data(seconds: Int = 1, sampleRate: Int = 8000) -> Data {
        let bytesPerSample = 2
        let payload = seconds * sampleRate * bytesPerSample
        var data = Data(capacity: headerLength + payload)
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func word(_ value: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) }
        }
        func half(_ value: Int) {
            withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) }
        }
        text("RIFF")
        word(headerLength - 8 + payload)
        text("WAVE")
        text("fmt ")
        word(16)
        half(1)  // 不压缩
        half(1)  // 单声道
        word(sampleRate)
        word(sampleRate * bytesPerSample)
        half(bytesPerSample)
        half(bytesPerSample * 8)
        text("data")
        word(payload)
        data.append(Data(count: payload))
        return data
    }
}

/// 开播之前声音会话要不要动、怎么动。
///
/// 要的是「播放」这一类（锁屏、退到后台还能接着放）再带上「和别人混着放」。「混着放」是要紧的：不带的话
/// 我们一激活会话，手机上正在放的音乐（也就是要投到车上的那一路）会被我们打断。
enum SilenceSessionRule {
    enum Category: Equatable {
        case playback
        case playAndRecord
        case record
        case other
    }

    enum Change: Equatable {
        /// 类别和选项都不动。
        case leave
        /// 设成「播放」，带「和别人混着放」。
        case usePlaybackMixingWithOthers
        /// 类别还是「播放」，原有的选项留着，补上「和别人混着放」。
        case addMixingWithOthers
    }

    /// 「边播边录」「录音」是别人选的就一点不动：这里只播不录，自己从不设这两类，也不替别人改它的选项
    /// （正录着的会话被换成「播放」，录音就断了）。
    static func change(category: Category, mixesWithOthers: Bool) -> Change {
        switch category {
        case .other: return .usePlaybackMixingWithOthers
        case .playback: return mixesWithOthers ? .leave : .addMixingWithOthers
        case .playAndRecord, .record: return .leave
        }
    }
}

/// 声音去向里一个口的种类。只分保活要认的几种；是哪一个设备、叫什么名字，这里没有。
enum SilencePortKind: Equatable, Sendable {
    /// 蓝牙通话（HFP）。
    case handsFreeBluetooth
    /// 蓝牙放音乐（A2DP）。
    case mediaBluetooth
    /// 听筒。
    case receiver
    case other
}

/// 现在是不是该让着别人、不去激活声音会话——多半正在通话或录音。
enum SilenceYieldRule {
    /// 系统说有通话正在进行（响铃、接通、保留都算）；或者会话的类别是「录音」；或者是「边播边录」而模式不是
    /// 默认的；或者声音正从蓝牙通话、听筒出去。
    ///
    /// 「有通话正在进行」单问一句，是因为免提通话（声音从扬声器出）后面三样都看不出来：这时候去激活声音会话，
    /// 会不会影响通话没验过，没把握就不去试。
    static func shouldYield(
        category: SilenceSessionRule.Category, modeIsDefault: Bool, outputs: [SilencePortKind],
        callInProgress: Bool = false
    ) -> Bool {
        if callInProgress { return true }
        switch category {
        case .record: return true
        case .playAndRecord where !modeIsDefault: return true
        case .playAndRecord, .playback, .other: break
        }
        return outputs.contains(.handsFreeBluetooth) || outputs.contains(.receiver)
    }
}

/// 声音的去向怎么变的，按保活规则认的三种分。
public enum SilenceRouteChange: Sendable, Equatable {
    /// 回到了蓝牙放音乐的那一种：通话结束了。
    case backToMediaBluetooth
    /// 变之前或变之后有一头是蓝牙通话：正在进出通话。
    case involvesHandsFree
    /// 别的（插拔耳机、接上车……）。
    case other

    /// 新的去向里有蓝牙放音乐的算第一种；否则新的或旧的里有蓝牙通话的算第二种；其余第三种。
    static func classify(previous: [SilencePortKind], current: [SilencePortKind]) -> SilenceRouteChange {
        if current.contains(.mediaBluetooth) { return .backToMediaBluetooth }
        if current.contains(.handsFreeBluetooth) || previous.contains(.handsFreeBluetooth) {
            return .involvesHandsFree
        }
        return .other
    }
}

/// 循环播放器要会的那一点。`AVAudioPlayer` 本来就会；用例里换成假的。
protocol SilenceLoop: AnyObject {
    var isPlaying: Bool { get }
    func play() -> Bool
    func stop()
}

extension AVAudioPlayer: SilenceLoop {}

/// 循环播一段听不见的静音：投屏期间靠它不让系统把 App 挂起（声明了音频后台模式的 App 只要一直在放声音
/// 就不会被挂起）。什么时候开、什么时候关、被停了怎么办、什么时候让着通话不归这里管，归 AppCore 里保活的
/// 规则；四个方法的名字和含义就是规则那边 `SilentPlayback` 要的，组合根里把两头对上。
///
/// - 用播放器循环播，不另起声音引擎：引擎在声音配置变化时会重启，能把声音流的建立卡住好几秒。
/// - 播的是 1 秒 8 kHz 单声道的全零数据，音量 0。
/// - 只播不录：不设「边播边录」，不碰麦克风权限。
/// - 声音的去向只看口的种类（是不是蓝牙通话、听筒），不读、不记耳机、车机、手机的名字。没播起来时只记
///   是哪一步、系统给的错误编号。
/// - 播、停、问在不在播三个方法互相排队、不等别的事。`play` 里激活会话是同步的系统调用，通常几十毫秒。
///   `shouldYield` 不排队：前一个 `play` 还没回来时它照样答。
/// - 停的时候不关会话：带着「混着放」本来就没打断谁，关了反而可能连带停掉同一个会话上别人的声音。
///
/// 记的是 `app.keepalive.audio step=… [code=…]`：`step` 是 `category`（设会话类别）、`activate`（激活会话）、
/// `player`（建播放器）、`play`（开始播）之一。连着没成、而且是同一步同一个编号的，只记头一次。
public final class SilenceLoopPlayer: @unchecked Sendable {
    public static let topic = "app.keepalive.audio"

    /// 开播路上没成的那一步。
    struct Failure: Equatable, Sendable {
        enum Step: String, Sendable {
            case category
            case activate
            case player
            case play
        }

        var step: Step
        /// 系统给的错误编号；这一步不带编号的没有。
        var code: Int?
    }

    private let prepareSession: @Sendable () -> Failure?
    private let makeLoop: @Sendable () -> (any SilenceLoop)?
    private let yieldNow: @Sendable () -> Bool
    private let notes: (any DiagnosticNotes)?

    private let lock = NSLock()
    private var loop: (any SilenceLoop)?
    private var lastNoted: Failure?

    public convenience init(notes: (any DiagnosticNotes)? = nil) {
        #if os(iOS)
        // 通话观察口早点建好：它建好之后要过一小会儿才知道现有的通话，等到要问的时候才建，头一问可能答「没有」。
        SystemCalls.prepare()
        #endif
        self.init(
            prepareSession: { SilenceLoopPlayer.prepareSystemSession() },
            makeLoop: { SilenceLoopPlayer.makeSystemLoop() },
            shouldYield: { SilenceLoopPlayer.systemShouldYield() },
            notes: notes)
    }

    init(
        prepareSession: @escaping @Sendable () -> Failure?,
        makeLoop: @escaping @Sendable () -> (any SilenceLoop)?,
        shouldYield: @escaping @Sendable () -> Bool,
        notes: (any DiagnosticNotes)?
    ) {
        self.prepareSession = prepareSession
        self.makeLoop = makeLoop
        yieldNow = shouldYield
        self.notes = notes
    }

    /// 配好声音会话并开始循环播；已经在播也算成（这时不再动会话）。`rebuild` 为真时先丢掉旧的播放器
    /// （系统的媒体服务重置之后，旧的播放器作废了）。起来了返回 true。
    public func play(rebuild: Bool) -> Bool {
        let outcome: (failure: Failure?, isNews: Bool) = lock.withLock {
            let failure = startLocked(rebuild: rebuild)
            let isNews = failure != nil && failure != lastNoted
            lastNoted = failure
            return (failure, isNews)
        }
        guard let failure = outcome.failure else { return true }
        if outcome.isNews {
            if let code = failure.code {
                notes?.note(Self.topic, ["step": failure.step.rawValue, "code": "\(code)"])
            } else {
                notes?.note(Self.topic, ["step": failure.step.rawValue])
            }
        }
        return false
    }

    /// 现在是不是真的在播。
    public func isPlaying() -> Bool {
        lock.withLock { loop?.isPlaying ?? false }
    }

    public func stop() {
        lock.withLock {
            loop?.stop()
            loop = nil
        }
    }

    /// 现在是不是该让着别人（`SilenceYieldRule`）。只读系统说有没有通话正在进行、会话的类别和模式、声音去向里
    /// 各个口的种类。
    public func shouldYield() -> Bool {
        yieldNow()
    }

    private func startLocked(rebuild: Bool) -> Failure? {
        if rebuild {
            loop?.stop()
            loop = nil
        }
        if let loop, loop.isPlaying { return nil }
        if let failure = prepareSession() { return failure }
        if let loop, loop.play() { return nil }
        // 手上没有播放器，或者旧的那个播不起来了：新建一个再播一次。
        loop = nil
        guard let fresh = makeLoop() else { return Failure(step: .player, code: nil) }
        guard fresh.play() else { return Failure(step: .play, code: nil) }
        loop = fresh
        return nil
    }

    private static let silence = SilenceWAV.data()

    /// 系统的播放器：无限循环、音量 0。
    static func makeSystemLoop() -> AVAudioPlayer? {
        guard let player = try? AVAudioPlayer(data: silence, fileTypeHint: AVFileType.wav.rawValue) else {
            return nil
        }
        player.numberOfLoops = -1
        player.volume = 0
        return player
    }

    #if os(iOS)
    private static func category(of session: AVAudioSession) -> SilenceSessionRule.Category {
        switch session.category {
        case .playback: return .playback
        case .playAndRecord: return .playAndRecord
        case .record: return .record
        default: return .other
        }
    }

    /// 一段声音去向里各个口的种类。只取种类这一个常量，名字和编号不碰。
    static func kinds(of ports: [AVAudioSessionPortDescription]) -> [SilencePortKind] {
        ports.map { port in
            switch port.portType {
            case .bluetoothHFP: return .handsFreeBluetooth
            case .bluetoothA2DP: return .mediaBluetooth
            case .builtInReceiver: return .receiver
            default: return .other
            }
        }
    }

    private static func systemShouldYield() -> Bool {
        let session = AVAudioSession.sharedInstance()
        return SilenceYieldRule.shouldYield(
            category: category(of: session), modeIsDefault: session.mode == .default,
            outputs: kinds(of: session.currentRoute.outputs), callInProgress: SystemCalls.anyInProgress())
    }

    private static func prepareSystemSession() -> Failure? {
        let session = AVAudioSession.sharedInstance()
        let category = category(of: session)
        let options = session.categoryOptions
        let change = SilenceSessionRule.change(
            category: category, mixesWithOthers: options.contains(.mixWithOthers))
        do {
            switch change {
            case .leave:
                break
            case .usePlaybackMixingWithOthers:
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            case .addMixingWithOthers:
                try session.setCategory(.playback, mode: session.mode, options: options.union(.mixWithOthers))
            }
        } catch {
            return Failure(step: .category, code: (error as NSError).code)
        }
        do {
            try session.setActive(true)
        } catch {
            return Failure(step: .activate, code: (error as NSError).code)
        }
        return nil
    }
    #else
    /// macOS 上没有声音会话要配，也没有通话要让。
    private static func prepareSystemSession() -> Failure? { nil }
    private static func systemShouldYield() -> Bool { false }
    #endif
}

#if os(iOS)
/// 系统说现在有没有通话正在进行。只问「有没有」：响铃、接通、保留着的都算有，结束了的不算。对方是谁、号码
/// 是多少，这个口子本来就不给，这里也不记任何东西。
///
/// 用的是系统的通话观察口（CallKit）。要是哪天上架到不许用这个框架的地区的商店，这一项要整个拿掉
/// （拿掉之后免提通话就看不出来了，判法退回只看会话和声音去向）。
enum SystemCalls {
    #if canImport(CallKit)
    /// 系统的这个类没有标成可以跨线程用；这里只建一次、之后只读它的 `calls`（它自己在内部的队列上维护）。
    nonisolated(unsafe) private static let observer = CXCallObserver()

    /// 把观察口建起来（只建一次，之后一直留着）。
    static func prepare() {
        _ = observer
    }

    static func anyInProgress() -> Bool {
        observer.calls.contains { !$0.hasEnded }
    }
    #else
    static func prepare() {}
    static func anyInProgress() -> Bool { false }
    #endif
}
#endif

/// 声音会话那边出的事，和保活规则认的四种一一对应。
public enum SilenceDisturbance: Sendable, Equatable {
    /// 声音被打断了（来电、闹钟……）：系统已经把播放器停了，打断结束之前不该再去激活会话。
    case interruptionBegan
    /// 打断结束了。系统说不说「可以恢复」都报。
    case interruptionEnded
    /// 系统的媒体服务重置了：所有播放器都作废。
    case mediaServicesReset
    /// 声音的去向变了。
    case routeChanged(SilenceRouteChange)
}

/// 一条打断通知里另带的两样。只为记录：保活的规则不拿它们做判断。别的几种通知两样都是 nil。
public struct SilenceInterruptionDetail: Sendable, Equatable {
    /// 「开始」是因为什么：系统给的原因翻成的词（见 `word(forReason:)`）。通知里没带是 nil。
    public var why: String?
    /// 「结束」时系统说没说「可以恢复」。通知里没带是 nil。
    public var resume: Bool?

    public init(why: String? = nil, resume: Bool? = nil) {
        self.why = why
        self.resume = resume
    }

    /// 系统给的打断原因（一个数）翻成记录里的词：0 `default`（别的声音把它打断了）、1 `suspended`（App 被挂起
    /// 过；系统 16 起不该再有）、2 `mic`（内置麦克风被静音）、3 `scene`（界面被放到后台，头显上才有）、4 `route`
    /// （声音的去向断了）。不认识的原样写那个数。
    static func word(forReason reason: UInt) -> String {
        switch reason {
        case 0: return "default"
        case 1: return "suspended"
        case 2: return "mic"
        case 3: return "scene"
        case 4: return "route"
        default: return "\(reason)"
        }
    }
}

/// 听声音会话的三种系统通知（打断、媒体服务重置、去向变化），转成 `SilenceDisturbance` 交给 `onDisturbance`。
///
/// - 只看通知是哪一种、打断是开始还是结束、去向变化前后各个口的种类；设备的名字不读。
/// - 打断通知里另读两样只为记录的（`SilenceInterruptionDetail`）：「开始」的原因、「结束」时系统说没说可以
///   恢复。要这两样的用 `onDisturbanceWithDetail` 那一个构造。
/// - 回调在自己的一条串行队列上，不占主线程（系统有的通知是在主线程上发的，而回调里要去重新播）。
/// - `stop()` 之后已经排上队的那一两下可能还会到；规则那边没在保活时本来就不理。
public final class SilenceDisturbanceWatcher: @unchecked Sendable {
    /// 三种通知叫什么、打断通知里「开始还是结束」放在哪、开始和结束各是哪个值。
    struct Names: Sendable {
        var interruption: Notification.Name
        var interruptionTypeKey: String
        var interruptionBegan: UInt
        var interruptionEnded: UInt
        var mediaServicesReset: Notification.Name
        var routeChange: Notification.Name
        /// 打断通知里另带的两样放在哪（只为记录，见 `SilenceInterruptionDetail`）：「开始」的原因、「结束」时的
        /// 选项；选项里哪一位是「可以恢复」。不给键就不读那一样。
        var interruptionReasonKey: String? = nil
        var interruptionOptionKey: String? = nil
        var interruptionShouldResume: UInt = 1
    }

    /// 从一条「去向变了」的通知里读出变之前和现在各个口的种类。
    typealias RouteKinds =
        @Sendable (Notification) -> (previous: [SilencePortKind], current: [SilencePortKind])

    private let center: NotificationCenter
    private let names: Names
    private let routeKinds: RouteKinds
    private let onDisturbance: @Sendable (SilenceDisturbance, SilenceInterruptionDetail) -> Void
    private let queue: OperationQueue

    private let lock = NSLock()
    private var observers: [any NSObjectProtocol] = []

    #if os(iOS)
    public convenience init(onDisturbance: @escaping @Sendable (SilenceDisturbance) -> Void) {
        self.init(onDisturbanceWithDetail: { disturbance, _ in onDisturbance(disturbance) })
    }

    /// 同上，另把打断通知里只为记录的那两样一起交出来。
    public convenience init(
        onDisturbanceWithDetail: @escaping @Sendable (SilenceDisturbance, SilenceInterruptionDetail) -> Void
    ) {
        self.init(
            center: .default,
            names: Names(
                interruption: AVAudioSession.interruptionNotification,
                interruptionTypeKey: AVAudioSessionInterruptionTypeKey,
                interruptionBegan: AVAudioSession.InterruptionType.began.rawValue,
                interruptionEnded: AVAudioSession.InterruptionType.ended.rawValue,
                mediaServicesReset: AVAudioSession.mediaServicesWereResetNotification,
                routeChange: AVAudioSession.routeChangeNotification,
                interruptionReasonKey: AVAudioSessionInterruptionReasonKey,
                interruptionOptionKey: AVAudioSessionInterruptionOptionKey,
                interruptionShouldResume: AVAudioSession.InterruptionOptions.shouldResume.rawValue),
            routeKinds: { note in
                // 变之前的去向在通知里，现在的问会话。两头都只取口的种类。
                let previousRoute = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
                let before = previousRoute as? AVAudioSessionRouteDescription
                let now = AVAudioSession.sharedInstance().currentRoute
                return (
                    SilenceLoopPlayer.kinds(of: (before?.inputs ?? []) + (before?.outputs ?? [])),
                    SilenceLoopPlayer.kinds(of: now.inputs + now.outputs)
                )
            },
            onDisturbanceWithDetail: onDisturbanceWithDetail)
    }
    #endif

    convenience init(
        center: NotificationCenter, names: Names, routeKinds: @escaping RouteKinds,
        onDisturbance: @escaping @Sendable (SilenceDisturbance) -> Void
    ) {
        self.init(
            center: center, names: names, routeKinds: routeKinds,
            onDisturbanceWithDetail: { disturbance, _ in onDisturbance(disturbance) })
    }

    init(
        center: NotificationCenter, names: Names, routeKinds: @escaping RouteKinds,
        onDisturbanceWithDetail: @escaping @Sendable (SilenceDisturbance, SilenceInterruptionDetail) -> Void
    ) {
        self.center = center
        self.names = names
        self.routeKinds = routeKinds
        onDisturbance = onDisturbanceWithDetail
        queue = OperationQueue()
        queue.name = "castlink.keepalive.audio"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
    }

    deinit {
        for observer in observers { center.removeObserver(observer) }
    }

    /// 开始听。已经在听时什么都不做。
    public func start() {
        lock.withLock {
            guard observers.isEmpty else { return }
            let typeKey = names.interruptionTypeKey
            let began = names.interruptionBegan
            let ended = names.interruptionEnded
            let reasonKey = names.interruptionReasonKey
            let optionKey = names.interruptionOptionKey
            let shouldResume = names.interruptionShouldResume
            let report = onDisturbance
            let routeKinds = routeKinds
            observers = [
                center.addObserver(forName: names.interruption, object: nil, queue: queue) { note in
                    guard let type = (note.userInfo?[typeKey] as? NSNumber)?.uintValue else { return }
                    if type == began {
                        let reason = reasonKey.flatMap { (note.userInfo?[$0] as? NSNumber)?.uintValue }
                        let why = reason.map { SilenceInterruptionDetail.word(forReason: $0) }
                        report(.interruptionBegan, SilenceInterruptionDetail(why: why))
                    }
                    if type == ended {
                        let options = optionKey.flatMap { (note.userInfo?[$0] as? NSNumber)?.uintValue }
                        let resume = options.map { ($0 & shouldResume) != 0 }
                        report(.interruptionEnded, SilenceInterruptionDetail(resume: resume))
                    }
                },
                center.addObserver(forName: names.mediaServicesReset, object: nil, queue: queue) { _ in
                    report(.mediaServicesReset, SilenceInterruptionDetail())
                },
                center.addObserver(forName: names.routeChange, object: nil, queue: queue) { note in
                    let kinds = routeKinds(note)
                    report(
                        .routeChanged(.classify(previous: kinds.previous, current: kinds.current)),
                        SilenceInterruptionDetail())
                },
            ]
        }
    }

    /// 不听了。没在听时什么都不做。
    public func stop() {
        let old = lock.withLock {
            let old = observers
            observers = []
            return old
        }
        for observer in old { center.removeObserver(observer) }
    }
}
#endif
