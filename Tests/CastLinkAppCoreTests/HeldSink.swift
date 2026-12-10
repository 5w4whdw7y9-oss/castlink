import CastLinkCore
import CastLinkPorts
import Foundation

/// 连接可以卡住、要什么画面格式由用例定、收到的画面帧都记下来的接收端。只有一台，带稳定身份
/// （所以会被记成「上次用的接收端」，谈成的格式也会被记下）。
final class HeldSink: ProjectionSink, @unchecked Sendable {
    static let sinkID = SinkID("held")
    static let peer = DiscoveredPeer(id: "held-1", name: "卡得住的接收端", sinkID: sinkID, identity: "HELD-0001")
    static let standard = NegotiatedFormat(
        width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)

    let id: SinkID
    let capabilities: SinkCapabilities
    /// 手机的网络要断一下之前要不要先收场（亿连车机那样的要，车机浏览器那样的不要）。
    let wantsGoodbyeBeforeLinkLoss: Bool

    /// 发现里报的是哪一台：平常是 `HeldSink.peer`；要它有个网络地址（看手机和它在不在一个网段上）的用例自己给。
    let announced: DiscoveredPeer

    /// - Parameter wantsAudio: 这台接收端收不收声音（收的话声音被它别的音源占了之后编排器恢复声音时会来叫它恢复）。
    init(
        wantsGoodbyeBeforeLinkLoss: Bool = false, wantsAudio: Bool = false,
        announcing peer: DiscoveredPeer = HeldSink.peer
    ) {
        id = peer.sinkID
        announced = peer
        self.wantsGoodbyeBeforeLinkLoss = wantsGoodbyeBeforeLinkLoss
        capabilities = SinkCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, wantsAudio: wantsAudio,
            sendsInput: false)
    }

    private var audioResumesHeld = false
    private var parkedAudioResumes: [Int: CheckedContinuation<Void, Never>] = [:]
    private var audioResumeTickets = 0
    private var audioResumesAbandoned: Set<Int> = []
    private var audioOutputs: [AsyncStream<SinkAudioOutput>.Continuation] = []

    /// 现在这条会话报「声音被接收端别的音源占了」（用户在车机上切到了收音机）。
    func displaceAudio() { lock.withLock { audioOutputs.last }?.yield(.displaced) }

    /// 链路卡着：之后叫会话「恢复声音」的都停在半路（往接收端写不动），直到叫它的那个任务被取消（真连接上，
    /// 被取消的任务里卡住的写很快放手）。
    func hangAudioResumes() { lock.withLock { audioResumesHeld = true } }
    /// 正卡在「恢复声音」上的有几个。
    var audioResumesInFlight: Int { lock.withLock { parkedAudioResumes.count } }

    fileprivate func resumeAudio() async {
        let ticket = lock.withLock { () -> Int in
            audioResumeTickets += 1
            return audioResumeTickets
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let proceed = lock.withLock { () -> Bool in
                    guard audioResumesHeld, !audioResumesAbandoned.contains(ticket) else { return true }
                    parkedAudioResumes[ticket] = continuation
                    return false
                }
                if proceed { continuation.resume() }
            }
        } onCancel: {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                audioResumesAbandoned.insert(ticket)
                return parkedAudioResumes.removeValue(forKey: ticket)
            }
            waiting?.resume()
        }
    }

    private let lock = NSLock()
    private var wanted = HeldSink.standard
    private var holding = false
    private var parked: [Int: CheckedContinuation<Void, Never>] = [:]
    private var cancelled: Set<Int> = []
    private var begun = 0
    private var done = 0
    private var failure: (any Error)?
    private var standingFailure: (any Error)?
    private var microphone: Bool?
    private var frames: [[VideoFrame]] = []
    private var tornDown = 0
    private var listeners: [AsyncThrowingStream<PeerEvent, any Error>.Continuation] = []
    private var lifelines: [AsyncStream<Never>.Continuation] = []

    /// 之后谈成的画面格式。
    func setFormat(_ format: NegotiatedFormat) { lock.withLock { wanted = format } }
    /// 之后的连接都卡住，直到 `releaseConnects()`。
    func holdConnects() { lock.withLock { holding = true } }
    /// 下一次连接（放行之后）以这个错误失败。
    func failNextConnect(_ error: any Error) { lock.withLock { failure = error } }
    /// 之后的每一次连接都以这个错误失败；nil 是恢复正常。
    func failEveryConnect(_ error: (any Error)?) { lock.withLock { standingFailure = error } }
    /// 之后建好的会话上，接收端说自己有没有麦克风；nil 是不说。
    func sayMicrophone(_ has: Bool?) { lock.withLock { microphone = has } }

    func releaseConnects() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            defer { parked = [:] }
            return Array(parked.values)
        }
        waiting.forEach { $0.resume() }
    }

    /// 开始过几次连接（卡着的也算）。
    var connectsBegun: Int { lock.withLock { begun } }
    /// 连成过几次。
    var connects: Int { lock.withLock { done } }
    /// 被叫去找过几遍（每重新开始找一次算一遍）。
    var discoveriesBegun: Int { lock.withLock { listeners.count } }
    private var stopped = 0
    /// 拆过几条会话。
    var teardowns: Int { lock.withLock { tornDown } }
    /// 第 `session` 条会话（从 1 数）收到的画面帧。
    func videoFrames(inSession session: Int) -> [VideoFrame] {
        lock.withLock { frames.indices.contains(session - 1) ? frames[session - 1] : [] }
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        AsyncThrowingStream { continuation in
            lock.withLock { listeners.append(continuation) }
            continuation.onTermination = { [weak self] _ in self?.lock.withLock { self?.stopped += 1 } }
            continuation.yield(.appeared(announced))
        }
    }

    /// 找接收端的那几回里已经被停掉（不再听）的有几回。
    var discoveriesEnded: Int { lock.withLock { stopped } }

    /// 这台接收端从发现里下线了。
    func goOffline() {
        for listener in lock.withLock({ listeners }) { listener.yield(.disappeared(id: announced.id)) }
    }

    /// 这台接收端又在发现里出现了。
    func comeOnline() {
        for listener in lock.withLock({ listeners }) { listener.yield(.appeared(announced)) }
    }

    /// 现在这条会话的对端没了（会话自己判了掉线：`closed()` 返回）。
    func dropSession() { lock.withLock { lifelines.last }?.finish() }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let ticket = lock.withLock { () -> Int in
            begun += 1
            return begun
        }
        await waitAtTheGate(ticket)
        try Task.checkCancellation()
        let (format, failure, session) = lock.withLock { () -> (NegotiatedFormat, (any Error)?, Int) in
            defer { self.failure = nil }
            let failure = self.failure ?? standingFailure
            if failure == nil {
                done += 1
                frames.append([])
            }
            return (wanted, failure, done)
        }
        if let failure { throw failure }
        let (alive, lifeline) = AsyncStream<Never>.makeStream()
        let (audioOutputChanges, audioOutput) = AsyncStream<SinkAudioOutput>.makeStream()
        let microphone = lock.withLock { () -> Bool? in
            lifelines.append(lifeline)
            audioOutputs.append(audioOutput)
            return self.microphone
        }
        return Session(
            owner: self, number: session, negotiated: format, alive: alive, receiverHasMicrophone: microphone,
            audioOutputChanges: audioOutputChanges)
    }

    /// 卡着的时候等放行；等的那个任务被取消也放它走。
    private func waitAtTheGate(_ ticket: Int) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let proceed = lock.withLock { () -> Bool in
                    if !holding || cancelled.contains(ticket) { return true }
                    parked[ticket] = continuation
                    return false
                }
                if proceed { continuation.resume() }
            }
        } onCancel: {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                cancelled.insert(ticket)
                return parked.removeValue(forKey: ticket)
            }
            waiting?.resume()
        }
    }

    fileprivate func received(_ frame: VideoFrame, in session: Int) {
        lock.withLock { frames[session - 1].append(frame) }
    }

    fileprivate func sessionTornDown() {
        lock.withLock { tornDown += 1 }
    }

    private var teardownsHeld = false

    /// 之后会话的收尾都停住（那一次的收尾一直「在途」），直到 `releaseTeardowns()`。
    func holdTeardowns() { lock.withLock { teardownsHeld = true } }

    func releaseTeardowns() { lock.withLock { teardownsHeld = false } }

    /// 停住的时候隔一毫秒看一眼，没人放开最多停 10 秒。收尾那一步所在的任务这时多半已经被取消了（投屏收场先
    /// 取消它），在它里面睡是一取消就不睡的——睡的那一下另起一个任务去睡。
    fileprivate func waitWhileTeardownsAreHeld() async {
        for _ in 0..<10_000 where lock.withLock({ teardownsHeld }) {
            await Task { try? await Task.sleep(nanoseconds: 1_000_000) }.value
        }
    }

    private struct Session: SinkSession {
        let owner: HeldSink
        let number: Int
        let negotiated: NegotiatedFormat
        let alive: AsyncStream<Never>
        let receiverHasMicrophone: Bool?
        let audioOutputChanges: AsyncStream<SinkAudioOutput>
        let inputEvents = AsyncStream<InputEvent> { _ in }

        func send(_ frame: MediaFrame) async throws {
            if case .video(let video) = frame { owner.received(video, in: number) }
        }

        /// 用例说对端没了、或者所在任务被取消时返回。
        func closed() async { for await _ in alive {} }

        func teardown() async {
            await owner.waitWhileTeardownsAreHeld()
            owner.sessionTornDown()
        }

        func resumeAudio() async { await owner.resumeAudio() }
    }
}
