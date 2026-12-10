import CastLinkCore
import CastLinkPorts
import Foundation

/// 接听台：接收端四个口上进来的连接都交给它，它按「通话」把它们归到一起。
///
/// 一通电话 = 一条**验证通过**的控制连接，加上挂在它名下的事件、媒体、音频连接。规矩：
/// - 四个口一直接听。控制连接验证通过（pair-verify 走完）才成为当前通话，并顶掉上一通——上一通名下的连接
///   全部关掉。没验证通过的控制连接（探测、扫端口、握到一半就没了下文的）不占位置，也碰不到当前通话；
///   这种连接同时最多留 `unverifiedLimit` 条，再来就关掉最早的。比当前通话的控制连接来得还早的连接
///   （手机放弃了的那一次）验证得再晚也顶不掉当前通话。
/// - 事件、媒体、音频连接只归到当前通话名下。同一通电话里可以反复建：手机锁屏时只停画面那一路
///   （TEARDOWN），回来在同一条控制连接上重新 SETUP、重新连媒体口。新连进来的顶掉这一路上原来的那条；
///   一路的连接断了只空出这一路的位置，控制连接和通话都留着。
/// - 当前通话还没有、或者这一路的参数（SETUP）还没到时先到的连接，在门厅里等，每一路最多等 `lobbyLimit` 条。
///   新的通话一成立，在它之前就等在门厅里的一律关掉：真手机要先拿到密钥和端口号才会来连，早到的不是它。
/// - 每换一通，代次加一。连接落座时拿到的座位上写着代次和自己的号；旧通话的连接晚到的「我结束了」
///   对不上现在坐着的那条，什么都不动。
/// - 喊停：全部关掉，门厅里等着的都放行（拿到 nil）。
///
/// 关连接要等（`Transport.close()` 是异步的），所以这里只管记账：要关的连接交还给调用方去关。
/// 每条连接最后都由接它进来的那个任务自己关一遍（关两遍无妨）；这里交还的是「得有人替它关、它那个任务才醒得过来」
/// 的那些——正坐着读数据的。门厅里等着的只要放行（拿到 nil），它自己的任务就会去关。
/// 锁里不叫醒等的人、不关连接。
final class CallDesk: @unchecked Sendable {
    /// 没验证通过的控制连接最多同时留几条。
    static let unverifiedLimit = 4
    /// 门厅里每一路最多等几条连接。
    static let lobbyLimit = 2

    /// 挂在通话名下的三路连接。
    enum Path: Hashable, Sendable, CaseIterable {
        case event, media, audio
    }

    /// 一路流的参数（来自 SETUP）。事件通道没有参数。
    struct Stream: Sendable, Equatable {
        var connectionID: UInt64 = 0
        var formatBits: UInt64 = 0
        /// 声音这一路的类型号（100 / 101 / 102）；画面和事件用不着，是 0。
        var streamType: Int64 = 0
        /// 声音这一路手机报的 `audioType`（`media`、`speechRecognition` 之类）；没报、别的路是空的。
        var audioType = ""
    }

    /// 一条事件 / 媒体 / 音频连接落座之后拿到的：归哪一通、自己的号、解它要用的密钥和流参数。
    struct Seat: Sendable, Equatable {
        let call: Int
        let ticket: Int
        let secret: Data
        let stream: Stream
    }

    fileprivate final class Visitor {
        let ticket: Int
        let transport: any Transport
        let signal = OneShotSignal()
        /// 落座了才有；由接听台的锁保护。
        var seat: Seat?

        init(ticket: Int, transport: any Transport) {
            self.ticket = ticket
            self.transport = transport
        }
    }

    private struct Call {
        let id: Int
        let controlTicket: Int
        let control: any Transport
        let secret: Data
        var streams: [Path: Stream] = [.event: Stream()]
        var seated: [Path: (ticket: Int, transport: any Transport)] = [:]
    }

    private let lock = NSLock()
    private var lastTicket = 0
    private var lastCall = 0
    private var unverified: [(ticket: Int, transport: any Transport)] = []
    private var current: Call?
    private var lobby: [Path: [Visitor]] = [:]
    private var stopped = false

    // MARK: 控制连接

    /// 控制口上进来一条连接。返回它的号（喊停之后来的为 nil——连接在要关的那一列里）和因此要关掉的连接。
    func admitControl(_ transport: any Transport) -> (ticket: Int?, toClose: [any Transport]) {
        lock.withLock {
            guard !stopped else { return (nil, [transport]) }
            lastTicket += 1
            unverified.append((lastTicket, transport))
            var evicted: [any Transport] = []
            while unverified.count > Self.unverifiedLimit {
                evicted.append(unverified.removeFirst().transport)
            }
            return (lastTicket, evicted)
        }
    }

    /// 这条控制连接验证通过了：它成为当前通话，顶掉上一通。
    /// 返回这一通的代次（为 nil 是没当上：它已经不在册——被挤掉了、喊停了——或者它比当前通话的控制连接
    /// 来得还早）和要关掉的连接：上一通名下的全部。在这之前就等在门厅里的一律放行（拿到 nil，各自去关）。
    ///
    /// 「顶掉」按连接到达的先后算，不按验证通过的先后：手机一次没打通、放弃了重拨，先前那条连接上它发过的
    /// 验证消息可能迟到（网络压了一会儿、接收端正忙），等处理到的时候新的一通已经在出画面——那条早到的连接
    /// 是手机不要了的，让它当上就把正在通的这一通拆了。所以比当前通话的控制连接早到的，验证通过也不算数。
    func controlVerified(_ ticket: Int, secret: Data) -> (call: Int?, toClose: [any Transport]) {
        let (call, toClose, dismissed) = lock.withLock { () -> (Int?, [any Transport], [Visitor]) in
            guard !stopped, let index = unverified.firstIndex(where: { $0.ticket == ticket }) else {
                return (nil, [], [])
            }
            if let live = current, live.controlTicket > ticket {
                unverified.remove(at: index)
                return (nil, [], [])
            }
            let control = unverified.remove(at: index).transport
            var toClose: [any Transport] = []
            if let old = current {
                toClose.append(old.control)
                toClose.append(contentsOf: old.seated.values.map(\.transport))
            }
            let dismissed = lobby.values.flatMap { $0 }
            lobby.removeAll()
            lastCall += 1
            current = Call(id: lastCall, controlTicket: ticket, control: control, secret: secret)
            return (lastCall, toClose, dismissed)
        }
        ReceiverInterleaving.at(.deskCallPromoted)
        dismissed.forEach { $0.signal.fire() }
        return (call, toClose)
    }

    /// 这条控制连接上来了一路流的参数（SETUP）。不是当前通话的不理。
    /// 这一路上原来坐着的连接（上一次 SETUP 的）用不了新参数，要关掉（返回它，`unseated` 为 true）；
    /// 在门厅里等这一路的，最新的那条落座，其余放行（拿到 nil）。
    func streamReady(
        _ path: Path, _ stream: Stream, control ticket: Int
    ) -> (toClose: [any Transport], unseated: Bool) {
        let (toClose, unseated, answered) = lock.withLock { () -> ([any Transport], Bool, [Visitor]) in
            guard var call = current, call.controlTicket == ticket else { return ([], false, []) }
            var toClose: [any Transport] = []
            var unseated = false
            if let seated = call.seated[path], call.streams[path] != stream {
                toClose.append(seated.transport)
                call.seated[path] = nil
                unseated = true
            }
            call.streams[path] = stream
            let waiting = lobby.removeValue(forKey: path) ?? []
            if let newest = waiting.last {
                if let seated = call.seated[path] { toClose.append(seated.transport) }
                call.seated[path] = (newest.ticket, newest.transport)
                newest.seat = Seat(call: call.id, ticket: newest.ticket, secret: call.secret, stream: stream)
            }
            current = call
            return (toClose, unseated, waiting)
        }
        ReceiverInterleaving.at(.deskStreamSeated)
        answered.forEach { $0.signal.fire() }
        return (toClose, unseated)
    }

    /// 这条控制连接上手机停掉了几路流（TEARDOWN；`paths` 为 nil 是全部的流）。事件通道不是流，不受影响。
    /// 这几路的参数作废、坐着的连接关掉；控制连接和通话都留着，等它再 SETUP。
    /// 返回要关掉的连接，和因此空出来的是哪几路。
    func streamsStopped(
        _ paths: [Path]?, control ticket: Int
    ) -> (toClose: [any Transport], unseated: [Path]) {
        lock.withLock {
            guard var call = current, call.controlTicket == ticket else { return ([], []) }
            var toClose: [any Transport] = []
            var unseated: [Path] = []
            for path in paths ?? [.media, .audio] where path != .event {
                call.streams[path] = nil
                if let seated = call.seated.removeValue(forKey: path) {
                    toClose.append(seated.transport)
                    unseated.append(path)
                }
            }
            current = call
            return (toClose, unseated)
        }
    }

    /// 控制连接结束了。没验证的：除名。是当前通话的：这一通结束，名下的连接都要关（返回它们），
    /// `endedCurrentCall` 为 true。已经被顶掉的旧通话的：什么都不动。
    func controlEnded(_ ticket: Int) -> (toClose: [any Transport], endedCurrentCall: Bool) {
        lock.withLock {
            unverified.removeAll { $0.ticket == ticket }
            guard let call = current, call.controlTicket == ticket else { return ([], false) }
            current = nil
            return (call.seated.values.map(\.transport), true)
        }
    }

    // MARK: 事件 / 媒体 / 音频连接

    /// 一条事件 / 媒体 / 音频连接登记之后的去向：当场坐下了、在门厅里等、还是没收。交给 `settle(_:)` 去等结果。
    ///
    /// 在接听循环里登记、交给那条连接自己的任务去等，所以要能跨任务传：里面那个等候的人（`Visitor`）
    /// 可变的只有「座位」，由接听台的锁保护。
    struct Arrival: @unchecked Sendable {
        fileprivate enum Step {
            case refused
            case seated(Seat, replaced: (any Transport)?)
            case waiting(Visitor, evicted: [Visitor])
        }
        fileprivate let step: Step
        fileprivate let path: Path
    }

    /// 事件 / 媒体 / 音频口上进来一条连接，先登记：当前通话的这一路准备好了就落座（顶掉这一路上原来的那条），
    /// 否则进门厅等。同步的——接听循环按连接到达的先后一条一条调它，「后来的顶掉先来的」才说得准。
    func arrive(_ transport: any Transport, on path: Path) -> Arrival {
        let step = lock.withLock { () -> Arrival.Step in
            guard !stopped else { return .refused }
            lastTicket += 1
            let ticket = lastTicket
            if var call = current, let stream = call.streams[path] {
                let replaced = call.seated[path]?.transport
                call.seated[path] = (ticket, transport)
                current = call
                return .seated(
                    Seat(call: call.id, ticket: ticket, secret: call.secret, stream: stream),
                    replaced: replaced)
            }
            let visitor = Visitor(ticket: ticket, transport: transport)
            var waiting = lobby[path] ?? []
            waiting.append(visitor)
            var evicted: [Visitor] = []
            while waiting.count > Self.lobbyLimit { evicted.append(waiting.removeFirst()) }
            lobby[path] = waiting
            return .waiting(visitor, evicted: evicted)
        }
        return Arrival(step: step, path: path)
    }

    /// 等登记过的连接的结果。返回 nil 是没坐上——被后来的挤掉、被新通话清掉、喊停、所在任务被取消——
    /// 这时连接由调用方关掉。
    func settle(_ arrival: Arrival) async -> Seat? {
        let path = arrival.path
        switch arrival.step {
        case .refused:
            return nil
        case .seated(let seat, let replaced):
            await replaced?.close()
            return seat
        case .waiting(let visitor, let evicted):
            evicted.forEach { $0.signal.fire() }
            let answered = await visitor.signal.wait()
            ReceiverInterleaving.at(.deskWaitWoke)
            return lock.withLock { () -> Seat? in
                if answered { return visitor.seat }
                // 等的任务被取消了：从门厅除名；要是恰好同时落了座，把位置让出来。
                lobby[path]?.removeAll { $0 === visitor }
                if let seat = visitor.seat, var call = current, call.id == seat.call,
                    call.seated[path]?.ticket == seat.ticket
                {
                    call.seated[path] = nil
                    current = call
                }
                return nil
            }
        }
    }

    /// 登记并等结果（`arrive` + `settle`）。
    func admit(_ transport: any Transport, on path: Path) async -> Seat? {
        await settle(arrive(transport, on: path))
    }

    /// 落座的连接自己结束了（对端关了、解不开）：空出位置。已经被顶掉的不动现在坐着的那条。
    func left(_ seat: Seat, on path: Path) {
        lock.withLock {
            guard var call = current, call.id == seat.call, call.seated[path]?.ticket == seat.ticket else {
                return
            }
            call.seated[path] = nil
            current = call
        }
    }

    /// 这条连接此刻还坐在当前通话的这一路上吗。被顶掉、通话换了之后为 false：它解出来的东西不要了。
    func isSeated(_ seat: Seat, on path: Path) -> Bool {
        lock.withLock { current?.id == seat.call && current?.seated[path]?.ticket == seat.ticket }
    }

    /// 这条连接此刻还坐着就做 `work`，在锁里做——做的时候这个座位换不了人。返回做了没有。
    ///
    /// 给「把解出来的一帧交出去」用。「看一眼还坐着」和「交出去」要是分成两步，中间换了人的话，旧连接的一帧会
    /// 落在新连接的画面中间：车机拿它去参考新的关键帧，花屏到下一个关键帧为止。放在一把锁里，帧流里就一定是
    /// 「旧连接的全部在前、新连接的全部在后」。
    ///
    /// `work` 里不等、不回头调接听台。这把锁不会被取消回调拿到（`settle` 被取消时是回到自己的任务里才拿锁），
    /// 所以在里面往帧流里放一帧不违反并发约定。
    func ifSeated(_ seat: Seat, on path: Path, _ work: () -> Void) -> Bool {
        lock.withLock {
            guard current?.id == seat.call, current?.seated[path]?.ticket == seat.ticket else { return false }
            work()
            return true
        }
    }

    // MARK: 收尾与观测

    /// 喊停：之后来的连接一概不收。返回要关掉的连接（控制连接和坐着的）；门厅里等着的都放行（拿到 nil）。
    func stop() -> [any Transport] {
        let (toClose, dismissed) = lock.withLock { () -> ([any Transport], [Visitor]) in
            stopped = true
            var toClose = unverified.map(\.transport)
            unverified.removeAll()
            if let call = current {
                toClose.append(call.control)
                toClose.append(contentsOf: call.seated.values.map(\.transport))
            }
            current = nil
            let dismissed = lobby.values.flatMap { $0 }
            lobby.removeAll()
            return (toClose, dismissed)
        }
        ReceiverInterleaving.at(.deskStopped)
        dismissed.forEach { $0.signal.fire() }
        return toClose
    }

    /// 此刻在册的控制连接：还没验证的，和当前通话的那一条。只是列出来，册子不动——把它们关掉之后，
    /// 各条连接的任务照平时收场，自己来销账。
    var controlTransports: [any Transport] {
        lock.withLock { unverified.map(\.transport) + (current.map { [$0.control] } ?? []) }
    }

    /// 当前通话的这一路上此刻有没有连接坐着。
    func hasSeat(on path: Path) -> Bool {
        lock.withLock { current?.seated[path] != nil }
    }

    /// 当前通话的代次；没有通话时为 nil。
    var currentCall: Int? { lock.withLock { current?.id } }

    /// 这条控制连接此刻是当前通话的话，给出这一通的代次和密钥；不是（没验证、已经被顶掉、通话结束了）为 nil。
    func call(ofControl ticket: Int) -> (id: Int, secret: Data)? {
        lock.withLock {
            guard let call = current, call.controlTicket == ticket else { return nil }
            return (call.id, call.secret)
        }
    }

    /// 记着的连接数：没验证的控制连接、当前通话名下的（含控制连接）、门厅里等着的。
    var census: (unverified: Int, inCall: Int, waiting: Int) {
        lock.withLock {
            (
                unverified.count, current.map { 1 + $0.seated.count } ?? 0,
                lobby.values.reduce(0) { $0 + $1.count }
            )
        }
    }
}
