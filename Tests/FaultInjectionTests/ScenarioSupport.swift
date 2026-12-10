import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import SystemRuntime
import VideoFraming
import XCTest

// 故障场景共用的器材：能核对内容的测试帧、受用例驱动的内容源、进度记录、带清点的仿真世界。

// MARK: - 测试帧

/// 能读回帧号的测试帧。关键帧 = 真实的 SPS + PPS + 一个 IDR 片；增量帧 = 一个非 IDR 片。
/// 片内容是「帧号 + 由帧号算出的校验字节」，全部非零，不会撞上起始码。
enum ScriptedFrames {
    private static let checkLength = 12

    private static func marker(_ sequence: Int) -> Data {
        var bytes = Data(capacity: 4 + checkLength)
        for shift in [21, 14, 7, 0] { bytes.append(0x80 | UInt8((sequence >> shift) & 0x7F)) }
        for index in 0..<checkLength { bytes.append(0x80 | UInt8((sequence &* 31 &+ index &* 7) & 0x7F)) }
        return bytes
    }

    static func keyframe(_ sequence: Int, width: Int, height: Int) -> Data {
        SyntheticH264.keyframe(displayWidth: width, displayHeight: height, payload: marker(sequence))
    }

    static func delta(_ sequence: Int) -> Data {
        SyntheticH264.startCode + Data([0x41]) + marker(sequence)
    }

    /// 不带参数集的关键帧：只有一个 IDR 片。CarPlay 开流时先单独发参数集、头一个关键帧不自带（89/89 读到；
    /// 按个数推：后来的关键帧自己也不带，不是直接读到的）；遇到不带参数集的关键帧时，得有人把参数集补到它前面（补齐之后 `read(_:)` 才认）。
    static func bareKeyframe(_ sequence: Int) -> Data {
        SyntheticH264.startCode + Data([0x65]) + marker(sequence)
    }

    /// 从收到的访问单元里读回帧号。读不出（结构不对、校验不过）返回 nil——内容被破坏了。
    static func read(_ annexB: Data) -> (sequence: Int, keyframe: Bool)? {
        guard let units = try? AnnexB.units(in: annexB) else { return nil }
        var types: [UInt8] = []
        var picture: Data?
        for unit in units {
            guard let header = unit.first else { return nil }
            let type = header & 0x1F
            types.append(type)
            if type == 5 || type == 1 {
                guard picture == nil else { return nil }
                picture = Data(unit.dropFirst())
            }
        }
        guard let body = picture, body.count == 4 + checkLength else { return nil }
        let bytes = [UInt8](body)
        var sequence = 0
        for byte in bytes.prefix(4) {
            guard byte & 0x80 != 0 else { return nil }
            sequence = (sequence << 7) | Int(byte & 0x7F)
        }
        guard body == marker(sequence) else { return nil }
        let isKey = types.contains(5)
        // 关键帧必须自带参数集；增量帧只能有那一个片。
        guard isKey ? (types == [7, 8, 5]) : (types == [1]) else { return nil }
        return (sequence, isKey)
    }
}

/// 接收端按次序收到的帧，以及「真解码器能不能解」的判断：
/// 第一帧必须是关键帧；增量帧必须紧跟它的前一帧（帧号连续），否则缺参考帧，真解码器会花屏。
struct ReceivedFrames: Sendable {
    private(set) var sequences: [Int] = []
    private(set) var keyflags: [Bool] = []
    /// 内容读不出来的帧数。
    private(set) var corrupted = 0
    /// 解不了的帧数（开头不是关键帧，或增量帧接不上前一帧）。
    private(set) var undecodable = 0
    private var last: Int?

    var count: Int { sequences.count }
    var firstIsKeyframe: Bool { keyflags.first ?? false }
    var isClean: Bool { corrupted == 0 && undecodable == 0 }

    mutating func accept(_ annexB: Data) {
        guard let frame = ScriptedFrames.read(annexB) else {
            corrupted += 1
            return
        }
        sequences.append(frame.sequence)
        keyflags.append(frame.keyframe)
        if frame.keyframe {
            last = frame.sequence
        } else if let previous = last, frame.sequence == previous + 1 {
            last = frame.sequence
        } else {
            undecodable += 1
            last = nil
        }
    }

    var summary: String {
        "\(count) 帧（首帧\(firstIsKeyframe ? "是" : "不是")关键帧，读不出 \(corrupted)，解不了 \(undecodable)）"
    }

    /// 从第一个关键帧起一帧不坏（它之前的增量帧不算：解码器本来就要等到关键帧才开始）。
    /// 不自己拦增量帧的接收端在重连之后会先收到几帧这样的画面；一个关键帧都没有时为 false。
    var isCleanFromFirstKeyframe: Bool {
        guard corrupted == 0, let start = keyflags.firstIndex(of: true) else { return false }
        var last = sequences[start]
        for index in (start + 1)..<sequences.count {
            if keyflags[index] {
                last = sequences[index]
            } else if sequences[index] == last + 1 {
                last = sequences[index]
            } else {
                return false
            }
        }
        return true
    }
}

// MARK: - 内容源

/// 内容源手里还没交出去的帧。帧流按需来取（中间没有另一层看不见的缓冲），所以换格式时
/// 「还没交出去的旧画面」丢得掉——`ProjectionSource.reformat(to:)` 的约定要的就是这个。
final class PendingFrames: @unchecked Sendable {
    private typealias Taker = CheckedContinuation<MediaFrame?, Never>
    private let lock = NSLock()
    private var queued: [MediaFrame] = []
    private var taker: (id: Int, continuation: Taker)?
    private var cancelledBeforeParking: Set<Int> = []
    private var nextID = 0
    private var finished = false

    /// 按需来取的帧流：结束（`finish()`）之前排着的帧照常取完，之后是 nil。
    var stream: AsyncStream<MediaFrame> {
        AsyncStream(unfolding: { [self] in await next() })
    }

    /// 排进一帧。有人正等着就直接交给他：返回的闭包由调用方在放开自己的锁之后调（叫醒等的人）。
    func push(_ frame: MediaFrame) -> (@Sendable () -> Void)? {
        let waiting = lock.withLock { () -> Taker? in
            guard !finished else { return nil }
            if let taker {
                self.taker = nil
                return taker.continuation
            }
            queued.append(frame)
            return nil
        }
        guard let waiting else { return nil }
        return { waiting.resume(returning: frame) }
    }

    /// 还没交出去的画面帧全部丢掉（声音和元数据留着）。返回丢了几帧。
    @discardableResult
    func dropVideo() -> Int {
        lock.withLock {
            let before = queued.count
            queued.removeAll { if case .video = $0 { return true } else { return false } }
            return before - queued.count
        }
    }

    var count: Int { lock.withLock { queued.count } }

    /// 排着的都取走了，取的那一位又回来等下一帧了。只看「排着 0 帧」不够：最后一帧刚到取的人手里、他还没
    /// 处置的那一小段也是 0。他回来等下一帧，才说明手上那一帧处置完了。
    var takenAndAwaited: Bool { lock.withLock { queued.isEmpty && taker != nil } }

    func finish() {
        let waiting = lock.withLock { () -> Taker? in
            finished = true
            defer { taker = nil }
            return taker?.continuation
        }
        waiting?.resume(returning: nil)
    }

    private func next() async -> MediaFrame? {
        let id = lock.withLock { () -> Int in
            nextID += 1
            return nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: Taker) in
                let ready = lock.withLock { () -> MediaFrame?? in
                    if cancelledBeforeParking.remove(id) != nil { return .some(nil) }
                    if !queued.isEmpty { return .some(queued.removeFirst()) }
                    if finished { return .some(nil) }
                    taker = (id, continuation)
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            let parked = lock.withLock { () -> Taker? in
                if let waiting = taker, waiting.id == id {
                    taker = nil
                    return waiting.continuation
                }
                cancelledBeforeParking.insert(id)
                return nil
            }
            parked?.resume(returning: nil)
        }
    }
}

/// 受用例驱动的内容源：出帧由用例掌握（逐帧或定时），应关键帧请求，记下回注的全部输入。
/// 接收端要的格式变了它跟得上（`reformat(to:)`）：还没交出去的旧画面丢掉，下一帧是新尺寸的关键帧。
final class ScriptedSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("scripted")
    let capabilities: SourceCapabilities

    private let lock = NSLock()
    private var pending: PendingFrames?
    private var format: NegotiatedFormat?
    private var nextSequence = 0
    private var wantsKeyframe = true
    private var recorded: [InputEvent] = []
    private var starts = 0
    private var stops = 0
    private var ticker: Task<Void, Never>?
    /// 定时出帧开着的时候记着它的节拍：源被停掉又重新启动（接收端换了格式）之后接着按这个节拍出。
    private var ticking: (interval: UInt64, audio: Bool)?
    private var formats: [NegotiatedFormat] = []
    private var reformats: [NegotiatedFormat] = []
    private var reformatRefused = false
    private var reformatBlocked = false
    private var reformatting = 0
    private var mostReformatsAtOnce = 0
    private var droppedOnReformat = 0
    private var audioPackets = 0
    private var injectDelay: UInt64 = 0
    private var injectionBlocked = false
    private var stuckInjections: [UnsafeContinuation<Void, Never>] = []
    private var activityListener: (@Sendable (SourceActivity) -> Void)?

    init(audio: Bool = false) {
        capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: audio)
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let pending = PendingFrames()
        let stream = pending.stream
        let resume = lock.withLock { () -> (interval: UInt64, audio: Bool)? in
            self.pending = pending
            format = prefer
            formats.append(prefer)
            starts += 1
            // 每次启动出的第一帧都是关键帧（带着这次的尺寸）。
            wantsKeyframe = true
            return ticker == nil ? ticking : nil
        }
        if let resume { startTicking(everyNanos: resume.interval, audio: resume.audio) }
        return stream
    }

    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        lock.withLock { activityListener = onChange }
    }

    /// 用例指挥：像车载界面的源那样报一次「自己在忙什么」。没人登记就没人听。
    func report(_ activity: SourceActivity) {
        lock.withLock { activityListener }?(activity)
    }

    func inject(_ event: InputEvent) async {
        if lock.withLock({ injectionBlocked }) {
            // 回注接口再也不返回（也不响应取消）：把续体攥着不放。
            await withUnsafeContinuation { (stuck: UnsafeContinuation<Void, Never>) in
                lock.withLock { stuckInjections.append(stuck) }
            }
        }
        // 回注可以很慢（真源要过一条加密通道）：先睡，再记账。
        let delay = lock.withLock { injectDelay }
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        lock.withLock {
            recorded.append(event)
            if event == .keyframeRequest { wantsKeyframe = true }
        }
    }

    /// 让之后的每次回注都不再返回，也不响应取消（最不配合的内容源）。
    func blockInjection() {
        lock.withLock { injectionBlocked = true }
    }

    /// 正卡在回注接口里的调用数。
    var stuckInjectionCount: Int { lock.withLock { stuckInjections.count } }

    /// 让之后的每次回注都慢这么久。
    func slowInjection(nanos: UInt64) {
        lock.withLock { injectDelay = nanos }
    }

    /// 接收端要的格式变了：还没交出去的旧画面丢掉，从现在起按新格式出，下一帧是关键帧。
    /// `refuseReformat()` 之后换不了（返回 false，照旧按原格式出）；`blockReformat()` 之后卡住，直到所在任务被取消。
    func reformat(to format: NegotiatedFormat) async -> Bool {
        let (refused, blocked) = lock.withLock { () -> (Bool, Bool) in
            reformatting += 1
            mostReformatsAtOnce = max(mostReformatsAtOnce, reformatting)
            return (reformatRefused, reformatBlocked)
        }
        defer { lock.withLock { reformatting -= 1 } }
        if refused { return false }
        if blocked {
            // 换得很慢的源：一直换不完，直到编排器不等了（取消）。约定是被取消要尽快返回，没换成返回 false。
            _ = await OneShotSignal().wait()
            return false
        }
        lock.withLock {
            self.format = format
            reformats.append(format)
            wantsKeyframe = true
            droppedOnReformat += pending?.dropVideo() ?? 0
        }
        return true
    }

    /// 让之后的 `reformat(to:)` 都返回 false（中途换不了格式的源）。
    func refuseReformat() {
        lock.withLock { reformatRefused = true }
    }

    /// 让之后的 `reformat(to:)` 卡住不返回，直到所在任务被取消；`false` 恢复成马上换好。
    func blockReformat(_ blocked: Bool = true) {
        lock.withLock { reformatBlocked = blocked }
    }

    func stop() async {
        let (task, pending) = lock.withLock { () -> (Task<Void, Never>?, PendingFrames?) in
            stops += 1
            defer {
                ticker = nil
                self.pending = nil
            }
            return (ticker, self.pending)
        }
        task?.cancel()
        pending?.finish()
    }

    // MARK: 驱动

    /// 出一帧画面：第一帧、以及被要过关键帧之后的那一帧是关键帧。返回帧号；还没启动返回 nil。
    @discardableResult
    func emitVideo() -> Int? {
        // 排队在锁里做（帧号的次序就是交出去的次序），叫醒等帧的人在放开锁之后。
        let (sequence, wake) = lock.withLock { () -> (Int?, (@Sendable () -> Void)?) in
            guard let pending, let format else { return (nil, nil) }
            let sequence = nextSequence
            nextSequence += 1
            let key = wantsKeyframe
            wantsKeyframe = false
            let annexB =
                key
                ? ScriptedFrames.keyframe(sequence, width: format.width, height: format.height)
                : ScriptedFrames.delta(sequence)
            let wake = pending.push(
                .video(
                    VideoFrame(
                        codec: .h264, annexB: annexB, ptsNanos: Int64(sequence) * 33_000_000, keyframe: key)))
            return (sequence, wake)
        }
        wake?()
        return sequence
    }

    /// 出一包声音：内容是包序号（接收端据此核对次序与内容）。
    func emitAudio() {
        lock.withLock { () -> (@Sendable () -> Void)? in
            guard let pending else { return nil }
            let index = audioPackets
            audioPackets += 1
            return pending.push(
                .audio(
                    AudioFrame(
                        encoding: .pcm, payload: Self.audioPayload(index),
                        ptsNanos: Int64(index) * 20_000_000,
                        sampleRate: 48000, channels: 2)))
        }?()
    }

    static func audioPayload(_ index: Int) -> Data {
        Data((0..<16).map { UInt8(truncatingIfNeeded: index &* 3 &+ $0) })
    }

    /// 出一包另一路的声音（和 `emitAudio()` 那一路穿插着来），采样率和声道数自己定；内容是 `mark` 重复填满。
    func emitAudio(on lane: AudioFrame.Lane, sampleRate: Int, channels: Int, mark: UInt8) {
        lock.withLock { () -> (@Sendable () -> Void)? in
            guard let pending else { return nil }
            return pending.push(
                .audio(
                    AudioFrame(
                        encoding: .pcm, payload: Data(repeating: mark, count: 2 * channels * 8), ptsNanos: 0,
                        sampleRate: sampleRate, channels: channels, lane: lane)))
        }?()
    }

    /// 每隔一段时间自己出一帧，直到 `stopTicking()` 或 `stop()`。
    func startTicking(everyNanos interval: UInt64 = 3_000_000, audio: Bool = false) {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                self?.emitVideo()
                if audio { self?.emitAudio() }
                try? await Task.sleep(nanoseconds: interval)
            }
        }
        // 已经有一路在出帧（比如重新启动时自己接上的）：换成这一路，不能两路一起出。
        lock.withLock { () -> Task<Void, Never>? in
            defer {
                ticker = task
                ticking = (interval, audio)
            }
            return ticker
        }?.cancel()
    }

    func stopTicking() {
        lock.withLock { () -> Task<Void, Never>? in
            defer {
                ticker = nil
                ticking = nil
            }
            return ticker
        }?.cancel()
    }

    /// 源自己播完了：流结束。
    func finishStream() {
        lock.withLock { pending }?.finish()
    }

    // MARK: 观测

    var inputs: [InputEvent] { lock.withLock { recorded } }
    var keyframeRequests: Int { inputs.filter { $0 == .keyframeRequest }.count }
    var emittedFrames: Int { lock.withLock { nextSequence } }
    var startCount: Int { lock.withLock { starts } }
    var stopCount: Int { lock.withLock { stops } }
    var negotiated: NegotiatedFormat? { lock.withLock { format } }
    /// 每次启动时拿到的格式，按先后。
    var formatsStarted: [NegotiatedFormat] { lock.withLock { formats } }
    /// 中途换成功的格式，按先后。
    var formatsReformattedTo: [NegotiatedFormat] { lock.withLock { reformats } }
    /// 正卡在 `reformat(to:)` 里的调用数。
    var reformatsInFlight: Int { lock.withLock { reformatting } }
    /// 同一时刻最多有几个 `reformat(to:)` 在跑（编排器保证不交错：应当是 1）。
    var mostConcurrentReformats: Int { lock.withLock { mostReformatsAtOnce } }
    /// 换格式时丢掉的、还没交出去的旧画面帧数。
    var framesDroppedOnReformat: Int { lock.withLock { droppedOnReformat } }
    /// 排着、还没被取走的帧数。
    var pendingFrames: Int { lock.withLock { pending }?.count ?? 0 }
    /// 排着的帧都被取走了，取的那一位（编排器）又回来等下一帧了——最后取走的那一帧它已经处置完。
    var framesTakenAndAwaited: Bool { lock.withLock { pending }?.takenAndAwaited ?? false }

    /// 回注的触控，带位置：`began:0@0.25,0.50`。
    var touchTrace: [String] {
        inputs.compactMap { event -> String? in
            guard case .touch(let touch) = event else { return nil }
            return String(
                format: "%@:%d@%.2f,%.2f", "\(touch.phase)", touch.pointerID, touch.point.x, touch.point.y)
        }
    }

    /// 回注的触控，写成 `began:0`、`moved:0`、`ended:0`。
    var touchPhases: [String] {
        inputs.compactMap { event -> String? in
            guard case .touch(let touch) = event else { return nil }
            return "\(touch.phase):\(touch.pointerID)"
        }
    }

    /// 按回注的触控推算，此刻内容源认为还按着的槽位。会话结束后应为空——否则就是卡键。
    var heldSlots: [Int] {
        var held = Set<Int>()
        for event in inputs {
            guard case .touch(let touch) = event else { continue }
            switch touch.phase {
            case .began, .moved: held.insert(touch.pointerID)
            case .ended, .cancelled: held.remove(touch.pointerID)
            }
        }
        return held.sorted()
    }
}

// MARK: - 进度记录

/// 记下编排器报的进度，写成 `connecting(0)`、`connected`、`streaming`、`interrupted`、`waitingForLink`。
final class SessionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ event: SessionEvent) {
        let text: String
        switch event {
        case .connecting(_, let attempt): text = "connecting(\(attempt))"
        case .connected: text = "connected"
        case .streaming: text = "streaming"
        case .interrupted: text = "interrupted"
        case .waitingForLink: text = "waitingForLink"
        }
        lock.withLock { entries.append(text) }
    }

    var events: [String] { lock.withLock { entries } }
    func count(_ name: String) -> Int { events.filter { $0 == name }.count }
}

/// 在后台跑一段可能抛错的异步操作，记下结局；用例轮询它，不被它挂住。
final class Outcome<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var task: Task<Void, Never>?

    init(_ work: @escaping @Sendable () async throws -> Value) {
        let task = Task {
            do {
                let value = try await work()
                self.lock.withLock { self.result = .success(value) }
            } catch {
                self.lock.withLock { self.result = .failure(error) }
            }
        }
        lock.withLock { self.task = task }
    }

    private var taken = false

    var isDone: Bool { lock.withLock { result != nil || taken } }
    var value: Value? { lock.withLock { try? result?.get() } }

    /// 把结果取走，这里不再留着它。清点「对象有没有释放」之前，用例自己手里的那份得先放掉。
    func take() -> Value? {
        lock.withLock {
            guard case .success(let value) = result else { return nil }
            result = nil
            taken = true
            return value
        }
    }
    var error: (any Error)? {
        lock.withLock {
            if case .failure(let error) = result { return error }
            return nil
        }
    }
    func cancel() { lock.withLock { task }?.cancel() }
}

// MARK: - 仿真世界

/// 查用例用：让对端发给产品的数据晚一会儿才到（真时间）；产品发出去的照常。平时不开。
///
/// 内存网络上对端一发、这一头立刻就收到，用例因此容易把「对端发了」当成「产品读到了」——机器一忙，那块
/// 数据还在路上，后面的步骤（挂断、关连接、读记录）先到了，结果就和平时不一样。开着它跑，这种用例当场红：
///
///     CASTLINK_SLOW_DELIVERY_MS=30 CASTLINK_SLOW_DELIVERY_ENDPOINT=carplay-receiver:7200 \
///         .build/out/Products/Debug-linux-x86_64/FaultInjectionTests-test-runner
///
/// `CASTLINK_SLOW_DELIVERY_ENDPOINT` 是要垫的端点（逗号隔开可以给几个）；不给就是产品这一侧的每条连接。
/// 一次垫一个端点才摆得出「这条通道上的还没到、别的通道上的事已经发生了」，全垫的时候各条一起慢、先后没变。
/// 实现上复用故障装饰器的单向时延（`LinkFaults.inboundLatency`）；若用例自身已为某条连接配置故障，
/// 则保留用例原有配置。常用 30 毫秒（见上例）；此模式下若出现断言失败，可能暴露用例隐含了「对端发出即已消化」的时序假设（若仅超时则需核查时延是否过大）。
enum SlowDelivery {
    typealias Rule = (selector: LinkSelector, faults: LinkFaults)

    /// 照环境变量给出要下的故障。没设、或者毫秒数不是正整数：一条都没有。
    static func rules(from environment: [String: String]) -> [Rule] {
        guard let text = environment["CASTLINK_SLOW_DELIVERY_MS"], let millis = Int64(text), millis > 0 else {
            return []
        }
        var faults = LinkFaults()
        faults.inboundLatency = .milliseconds(millis)
        let endpoints = (environment["CASTLINK_SLOW_DELIVERY_ENDPOINT"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if endpoints.isEmpty { return [(.all, faults)] }
        return endpoints.map { (LinkSelector(endpoint: $0), faults) }
    }

    /// 这个进程的环境变量给出的那一份。
    static let fromProcess: [Rule] = rules(from: ProcessInfo.processInfo.environment)
}

/// 一次场景用的整套环境：内存网络 + 包在产品这一侧的故障装饰器 + 带清点的真实时钟 + 连通性监听。
/// 产品代码用 `env`（连接都过装饰器）；虚拟车机、虚拟手机、虚拟浏览器用 `peerEnv`（直连内存网络）。
struct FaultWorld {
    let wire: InMemoryFabric
    let faults: FaultInjectingFabric
    let clock: TimerCensusClock
    /// 热点 / Wi‑Fi 的通断，一开始是通的。App 里总有一个连通性监听，所以每个场景都带着它：
    /// 编排器「看链路」的那一路每次都在跑，收尾时它的订阅也在清点之列。
    let link: VirtualConnectivityMonitor
    /// 产品这一侧「记一笔」记下的东西。
    let notes = RecordingNotes()
    let env: RuntimeEnv
    let peerEnv: RuntimeEnv

    init(seed: UInt64 = 1, slowDelivery: [SlowDelivery.Rule] = SlowDelivery.fromProcess) {
        let system = SystemClock()
        let wire = InMemoryFabric(clock: system)
        let clock = TimerCensusClock(system)
        let faults = FaultInjectingFabric(wire, clock: system, seed: seed)
        for rule in slowDelivery { faults.inject(rule.faults, on: rule.selector) }
        let link = VirtualConnectivityMonitor()
        self.wire = wire
        self.faults = faults
        self.clock = clock
        self.link = link
        env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(seed: seed | 1), fabric: faults, connectivity: link,
            notes: notes)
        peerEnv = RuntimeEnv(clock: system, random: DeterministicRandom(seed: seed &+ 99), fabric: wire)
    }

    /// 场景收尾之后产品这一侧应当什么都不剩：监听口都关了、每条连接都 close 过并且放了手、
    /// 没有挂着的 send、时间源上没有遗留的定时器、没有人还订阅着连通性。有剩的就把是哪些列出来。
    func assertNothingLeftBehind(
        _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let census = await faults.settledCensus()
        if !census.isQuiet {
            XCTFail(
                "\(what)：收尾后还剩 \(census)；\(faults.leftovers().joined(separator: "；"))", file: file,
                line: line)
        }
        let deadline = Date().addingTimeInterval(2)
        while clock.pendingTimers != 0 || link.subscriberCount != 0, Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(
            clock.pendingTimers, 0, "\(what)：时间源上还挂着定时器：\(clock.pendingDescription)", file: file, line: line)
        XCTAssertEqual(link.subscriberCount, 0, "\(what)：还有人订阅着连通性", file: file, line: line)
        faults.forgetFinishedLinks()
    }
}

extension TimerCensusClock {
    /// 收场返回的这一刻，产品挂在时间源上的定时器必须都已经撤掉、或者正在被撤——不是「留着，到点自己没」：
    /// 留到点才消失的定时器这期间一直攥着会话对象，真机上判活、握手的时限是几秒到十秒。
    ///
    /// 返回的那一刻还挂着的几只先盯上，再给 0.2 秒（真时间）让「刚挂上、挂它的人回头一看会话收了、当场撤」的那种
    /// 撤完（见 `watchPending()`）：之后还挂着的、或者这中间是到点才没的，都算没撤干净。原来是返回那一刻当场数
    /// 「还挂着几只」，CarLife 宿保活的那几微秒会被数到（开快等单独连跑 1200 遍红 3 遍，三遍都是「定了 1 秒的、
    /// 挂了 0.001 秒」）。
    func assertNothingIsLeftToExpire(
        _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let watched = watchPending()
        let deadline = Date().addingTimeInterval(0.2)
        while !stillPending(among: watched).isEmpty, expired(among: watched).isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000)
        }
        func seconds(_ spans: [TimeSpan]) -> String {
            spans.map { String(format: "%.3f 秒", Double($0.nanos) / 1_000_000_000) }.joined(separator: "、")
        }
        let left = stillPending(among: watched)
        let ranOut = expired(among: watched)
        XCTAssertTrue(left.isEmpty, "\(what)，时间源上还挂着没人撤的定时器（定的是 \(seconds(left))）", file: file, line: line)
        XCTAssertTrue(
            ranOut.isEmpty, "\(what)，那一刻挂着的定时器是留到点才没的、没有人撤它（定的是 \(seconds(ranOut))）", file: file,
            line: line)
    }
}

/// 记住一批对象的弱引用，之后核对它们是否都被释放了。会话、Sink 之类收尾后还活着，
/// 说明有任务或闭包攥着它不放。
final class ReleaseWatch: @unchecked Sendable {
    private struct Entry {
        weak var object: AnyObject?
        let name: String
    }
    private let lock = NSLock()
    private var entries: [Entry] = []

    func watch(_ object: AnyObject, _ name: String) {
        lock.withLock { entries.append(Entry(object: object, name: name)) }
    }

    var stillAlive: [String] { lock.withLock { entries.filter { $0.object != nil }.map(\.name) } }

    func assertAllReleased(
        _ what: String, seconds: Double = 2, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !stillAlive.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(stillAlive, [], "\(what)：这些对象收尾后仍未释放", file: file, line: line)
    }
}
