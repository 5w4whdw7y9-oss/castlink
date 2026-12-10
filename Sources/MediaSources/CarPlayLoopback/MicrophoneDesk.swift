import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation

/// 手机向车要麦克风的声音（叫 Siri、打电话时）这件事的账：此刻哪一路在要、要什么样的；交来的声音往哪送。
///
/// - 一路在要的声音流叫一条「线」，按「第几通电话 + 流的类型号」记。同一通、同一类型再 SETUP 一次，旧的换掉；
///   手机 TEARDOWN、这一通结束、被新的一通顶掉、喊停，都收掉。几条线同时在的话（没见过），最后记上的那条算数。
/// - 谁在听「要 / 不要」（`demands()`），算数的那条线一变就告诉谁；每听一次先给当前值。内置那条路上的线要等
///   这一通的声音连接坐下才算数（坐下之前送不出去）。
/// - 交来的声音（`deliver`）不等、不攒：排进一个很短的队，超过 `backlogLimit` 块丢最旧的，由一个任务一块一块
///   送出去；没有线在要、采样率或者块长对不上的，丢掉。
///
/// 账本是个 actor：记上、收掉、告诉听的人都排着队做，听的人收到的先后就是发生的先后。交声音的入口是同步的，
/// 所以那个短队另用一把锁——锁里只动数组，不等、不叫别的代码。
actor MicrophoneDesk {
    /// 排着没送出去的最多这么多块（80 毫秒）：麦克风是实时的，送慢了宁可丢，不让说话越来越晚。
    static let backlogLimit = 4

    /// 一条线：哪一通、哪一类型在要，要什么样的，怎么送。
    struct Line: Sendable {
        let call: Int
        let streamType: Int
        let format: CarPlayMicrophoneFormat
        /// 记录里写的：`outside` 是外面给的声音通道在送，`builtin` 是内置的那条路。
        let path: String
        /// 要等这一通的声音连接坐下才送得出去（内置的那条路）。坐下之前这条线不算数：不告诉听的人「要」，
        /// 交来的也不往它身上送——不然车那头一开录，头几块没处送。
        var needsOutlet = false
        /// 送一块出去。返回交出去了没有（内置的那条路上，手机还没把声音连接连上来时没处送）。
        let send: @Sendable (Data) async -> Bool
    }

    /// 一条线的四个数：交出去的、排着被挤掉的、对不上（采样率、块长）没收的、没处送的。
    private struct Tally {
        var sent = 0
        var dropped = 0
        var refused = 0
        var lost = 0
    }

    private struct Entry {
        let id: Int
        let line: Line
        var tally = Tally()
    }

    /// 交来的一块，和交的人说的采样率。
    private struct Chunk: Sendable {
        let sampleRate: Int
        let pcm: Data
    }

    /// 等着送的那个短队，和叫醒送声音那个任务的把手。锁里只动数组、换把手——叫醒在锁外做。
    private final class Backlog: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Chunk] = []
        private var overflowed = 0
        private var wake: AsyncStream<Void>.Continuation?

        /// 排进去。返回叫醒用的把手（没开工是 nil：这一块不排，直接丢）。
        func push(_ chunk: Chunk, limit: Int) -> AsyncStream<Void>.Continuation? {
            lock.withLock {
                guard let wake else { return nil }
                chunks.append(chunk)
                if chunks.count > limit {
                    chunks.removeFirst()
                    overflowed += 1
                }
                return wake
            }
        }

        /// 开工：换上新的把手。
        func open(_ wake: AsyncStream<Void>.Continuation) {
            lock.withLock { self.wake = wake }
        }

        /// 收工：排着的丢掉，把手交还（调用方在锁外把它收掉）。
        func close() -> AsyncStream<Void>.Continuation? {
            lock.withLock {
                chunks.removeAll()
                overflowed = 0
                defer { wake = nil }
                return wake
            }
        }

        /// 取最旧的一块，连同上次取过之后被挤掉了几块。
        func take() -> (chunk: Chunk, overflowed: Int)? {
            lock.withLock {
                guard !chunks.isEmpty else { return nil }
                defer { overflowed = 0 }
                return (chunks.removeFirst(), overflowed)
            }
        }

    }

    /// 一个在听的人：把账上的值换成他要的样子再告诉他，换出来和上一次说的一样就不再说一遍（同一路照原样再
    /// SETUP 一次、或者只是 PCM 换成了 Opus 而他只关心采样率，他不该以为要重开）。只在账本里用。
    private final class Hearer: @unchecked Sendable {
        private let say: (CarPlayMicrophoneFormat?) -> Void
        let finish: () -> Void

        init<Value: Sendable & Equatable>(
            _ continuation: AsyncStream<Value>.Continuation,
            convert: @escaping @Sendable (CarPlayMicrophoneFormat?) -> Value
        ) {
            var last: Value?
            say = { format in
                let value = convert(format)
                guard value != last else { return }
                last = value
                continuation.yield(value)
            }
            finish = { continuation.finish() }
        }

        func hear(_ format: CarPlayMicrophoneFormat?) { say(format) }
    }

    private var entries: [Entry] = []
    private var lastID = 0
    private var listeners: [Int: Hearer] = [:]
    private var lastListener = 0
    private var notes: (any DiagnosticNotes)?
    /// 喊停之后到下一次开工之前：来记的不收。
    private var working = false
    /// 比这一通早的通话已经被顶掉了：它们名下再来记的不收（旧通话的控制连接可能还在处理顶掉之前收到的
    /// SETUP）。
    private var oldestLiveCall = 0
    private var pump: Task<Void, Never>?
    /// 内置那条路上，各通电话此刻坐着的声音连接（送回手机用）。
    private var outlets: [Int: any Transport] = [:]

    private nonisolated let backlog = Backlog()

    deinit {
        pump?.cancel()
        backlog.close()?.finish()
        for listener in listeners.values { listener.finish() }
    }

    // MARK: 开工、收工

    /// 接收端起来了：之后来记的线收，交来的声音有人送。
    func begin(notes: (any DiagnosticNotes)?) {
        self.notes = notes
        working = true
        guard pump == nil else { return }
        let (wake, wakeUp) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        backlog.open(wakeUp)
        pump = Task { [weak self] in
            for await _ in wake {
                guard let self else { return }
                await self.drain()
            }
        }
    }

    /// 喊停：线都收掉（听的人收到「不要」），之后来记的不收，排着的声音丢掉，送声音的任务走完。
    func stop() async {
        working = false
        oldestLiveCall = 0
        release(where: { _ in true }, why: "stopped")
        outlets.removeAll()
        backlog.close()?.finish()
        let running = pump
        pump = nil
        await running?.value
    }

    // MARK: 记账

    /// 记上一条线。同一通、同一类型原来的那条换掉。
    func open(_ line: Line) {
        guard working, line.call >= oldestLiveCall else { return }
        let (call, type) = (line.call, line.streamType)
        release(where: { $0.call == call && $0.streamType == type }, why: "replaced", quiet: true)
        lastID += 1
        entries.append(Entry(id: lastID, line: line))
        notes?.note(
            "carplay.receiver.microphone",
            [
                "call": "\(line.call)", "type": "\(line.streamType)", "state": "wanted",
                "rate": "\(line.format.sampleRate)", "codec": line.format.opus ? "opus" : "pcm",
                "path": line.path,
            ])
        announce()
    }

    /// 手机要了、我们送不了：只记一笔为什么。
    func unsupported(call: Int, streamType: Int, why: String) {
        notes?.note(
            "carplay.receiver.microphone",
            ["call": "\(call)", "type": "\(streamType)", "state": "unsupported", "why": why])
    }

    /// 这一通的这几路（`types` 为 nil 是全部）不要了。
    func close(call: Int, types: [Int]?, why: String) {
        release(where: { $0.call == call && (types?.contains($0.streamType) ?? true) }, why: why)
    }

    /// 新的一通成立了：比它早的每一通名下的都收掉。
    func close(callsBefore call: Int) {
        oldestLiveCall = max(oldestLiveCall, call)
        outlets = outlets.filter { $0.key >= call }
        release(where: { $0.call < call }, why: "superseded")
    }

    /// 收掉符合的线，各记一笔；算数的那条变了就告诉听的人。`quiet`：紧接着要记上一条新的，先不告诉。
    private func release(where matches: (Line) -> Bool, why: String, quiet: Bool = false) {
        for entry in entries where matches(entry.line) {
            notes?.note(
                "carplay.receiver.microphone",
                [
                    "call": "\(entry.line.call)", "type": "\(entry.line.streamType)", "state": "released",
                    "why": why, "sent": "\(entry.tally.sent)", "dropped": "\(entry.tally.dropped)",
                    "refused": "\(entry.tally.refused)", "lost": "\(entry.tally.lost)",
                ])
        }
        entries.removeAll { matches($0.line) }
        if !quiet { announce() }
    }

    // MARK: 要 / 不要

    /// 这条线此刻算不算数：送得出去才算（见 `Line.needsOutlet`）。
    private func counts(_ entry: Entry) -> Bool {
        !entry.line.needsOutlet || outlets[entry.line.call] != nil
    }

    /// 此刻算数的那条线要的样子；没有线在要是 nil。
    var demand: CarPlayMicrophoneFormat? { entries.last(where: counts)?.line.format }

    /// 清点：在册的线数、在听的人数、是不是开着工（喊停之后、下一次启动之前是 false）。
    var census: (lines: Int, listeners: Int, working: Bool) { (entries.count, listeners.count, working) }

    /// 算数的那条线到此刻的四个数（清点用）；没有线是 nil。
    var tally: (sent: Int, dropped: Int, refused: Int, lost: Int)? {
        entries.last(where: counts).map { ($0.tally.sent, $0.tally.dropped, $0.tally.refused, $0.tally.lost) }
    }

    /// 听「要 / 不要」：先给当前值，之后每变一次给一次（nil 是不要）。每叫一次是一条独立的流。
    nonisolated func demands() -> AsyncStream<CarPlayMicrophoneFormat?> {
        demands(as: { $0 })
    }

    /// 听「要 / 不要」，听到的是换成 `convert` 给的样子之后的值；换出来和上一次一样的不重复给。
    ///
    /// 登记是另起一个任务排进账本里做的：登记那一刻的值是第一个，之后的变化一个不漏、先后不乱。账本没了
    /// （接收端被丢掉了）流就结束。听的人不听了（不再迭代、任务被取消），登记自己除掉。
    nonisolated func demands<Value: Sendable & Equatable>(
        as convert: @escaping @Sendable (CarPlayMicrophoneFormat?) -> Value
    ) -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream()
        let hearer = Hearer(continuation, convert: convert)
        let registration = Task { [weak self] () -> Int? in
            guard let self else {
                hearer.finish()
                return nil
            }
            return await self.listen(hearer)
        }
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in
                guard let id = await registration.value else { return }
                await self?.forget(id)
            }
        }
        return stream
    }

    private func listen(_ hearer: Hearer) -> Int {
        lastListener += 1
        listeners[lastListener] = hearer
        hearer.hear(demand)
        return lastListener
    }

    private func forget(_ id: Int) {
        listeners[id] = nil
    }

    private func announce() {
        let now = demand
        for listener in listeners.values { listener.hear(now) }
    }

    // MARK: 送声音

    /// 交一块麦克风的声音。不等：排进短队就返回。
    nonisolated func deliver(_ pcm: Data, sampleRate: Int) {
        backlog.push(Chunk(sampleRate: sampleRate, pcm: pcm), limit: Self.backlogLimit)?.yield()
    }

    /// 把排着的送出去。没有线在要的丢掉；采样率、块长和算数的那条线对不上的不收。
    ///
    /// 只由送声音的那个任务叫（一块送完才取下一块，先后才说得准）；用例在「没有线在要」时也直接叫它，
    /// 好等到「排着的都处理完了」。
    func drain() async {
        while let (chunk, overflowed) = backlog.take() {
            guard let index = entries.lastIndex(where: counts) else { continue }
            let (id, line) = (entries[index].id, entries[index].line)
            entries[index].tally.dropped += overflowed
            guard chunk.sampleRate == line.format.sampleRate, chunk.pcm.count == line.format.chunkBytes else {
                entries[index].tally.refused += 1
                continue
            }
            let handed = await line.send(chunk.pcm)
            // 送的工夫里这条线可能已经收掉了：还在才记数。
            guard let still = entries.firstIndex(where: { $0.id == id }) else { continue }
            if handed { entries[still].tally.sent += 1 } else { entries[still].tally.lost += 1 }
        }
    }

    // MARK: 内置的那条路

    /// 内置路上这一通的声音连接坐下了 / 走了。
    func outletSeated(_ transport: any Transport, call: Int) {
        guard working, call >= oldestLiveCall else { return }
        outlets[call] = transport
        announce()
    }

    func outletLeft(_ transport: any Transport, call: Int) {
        guard let seated = outlets[call] else { return }
        let same = ObjectIdentifier(seated as AnyObject) == ObjectIdentifier(transport as AnyObject)
        guard same else { return }
        outlets[call] = nil
        announce()
    }

    /// 接收端自己把这条连接关了（手机停掉这一路、同一路换了参数）：它要是哪一通坐着的声音连接，当场不算了。
    ///
    /// 不等那条连接自己的任务读到头再来说（`outletLeft`）：那是另一个任务，晚一步的话，紧接着的下一次 SETUP
    /// 记上的线会把这条已经关掉的连接当成送得出去，先说一声「要」，等那个任务赶到又说「不要」，新的连接
    /// 坐下再说「要」——上层白开一次车机的麦克风（撑开空当跑的时候撞到的）。
    func outletClosed(_ transport: any Transport) {
        let closed = ObjectIdentifier(transport as AnyObject)
        let calls = outlets.filter { ObjectIdentifier($0.value as AnyObject) == closed }.map(\.key)
        guard !calls.isEmpty else { return }
        for call in calls { outlets[call] = nil }
        announce()
    }

    /// 这一通此刻坐着的声音连接。
    func outlet(call: Int) -> (any Transport)? { outlets[call] }
}

/// 内置的那条路上一条线怎么送：16 位小端 PCM 换成大端，照上行的规矩封包（`MicrophonePacketizer`），经这一通
/// 坐着的那条声音连接送回手机。真机上声音走 UDP、由外面的通道送（`CarPlayAudioChannel.sendMicrophone`），
/// 走不到这里；这里是仿真、预览工具里那台接收端用的，只做 PCM。
final class BuiltInMicrophone: @unchecked Sendable {
    private let lock = NSLock()
    private let packetizer: MicrophonePacketizer
    private let frames: UInt32
    private let call: Int
    /// 账本攥着线、线攥着这个对象：这里不再攥回去。只在构造时写一次。
    private weak var desk: MicrophoneDesk?

    init(
        desk: MicrophoneDesk, call: Int, sharedSecret: Data, connectionID: UInt64,
        format: CarPlayMicrophoneFormat
    ) {
        self.desk = desk
        self.call = call
        packetizer = MicrophonePacketizer(sharedSecret: sharedSecret, connectionID: connectionID)
        frames = UInt32(format.sampleRate / 50)
    }

    /// 返回交出去了没有：这一通此刻没有坐着的声音连接、或者发不出去，是 false。
    func send(_ pcm: Data) async -> Bool {
        guard let transport = await desk?.outlet(call: call) else { return false }
        var bigEndian = Data(capacity: pcm.count)
        var index = pcm.startIndex
        while index + 1 < pcm.endIndex {
            bigEndian.append(pcm[index + 1])
            bigEndian.append(pcm[index])
            index += 2
        }
        guard let packet = lock.withLock({ try? packetizer.seal(bigEndian, frames: frames) }) else {
            return false
        }
        return (try? await transport.send(packet)) != nil
    }
}
