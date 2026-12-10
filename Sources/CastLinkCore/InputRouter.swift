import CastLinkPorts
import Foundation

/// 手机上的预览送来的一下触摸落到了哪里（`SessionCoordinator.previewTouch(_:)`）。
public enum PreviewTouchOutcome: Sendable, Equatable {
    /// 排进了这一次投屏的回注队列（和接收端来的触摸是同一条队）。
    case delivered
    /// 没送：这一下是按下，而接收端那一头正按着。这一次触摸到抬起为止整段作废（中途接收端放手了也拿不到
    /// 操作权），得抬起再按。只有按下会得到这一种。
    case receiverIsOperating
    /// 没送，也不是接收端此刻正按着：这一下不是按下，它所在的那一次触摸也不在送——按下当时被接收端挡了、
    /// 中途说过「不操作了」、投屏中途重新开始过，或者根本没有按下过；或者它是按下，可预览上一次被挡的
    /// 手指还没全抬起（要全抬起再按）。
    case ignored
    /// 没送：此刻没有在往内容源送东西的投屏（还没出画、已经收场）。不留着以后再发——人点的是当时看到的画面。
    case notCasting
}

/// 一次投屏里，输入事件进回注队列之前过的那一道：谁在操作在这里裁（`TouchArbiter`），放行的当场排进队列。
///
/// 触摸有两个来处：接收端（每条会话的 `inputEvents`）和手机上的预览。两头的手指编号会撞（都从 0 编起），
/// 原样合流的话内容源看到的是同一根手指在两处来回跳——所以先按下的那一头拿到操作权，到它的手指全抬起为止。
///
/// 「问裁决」和「排进队列」在同一把锁里做：裁决看到的先后就是进队列的先后，两头的按下 / 抬起不会在队里交错；
/// 同一头接连送来的几下也照它叫的先后进队。此处持锁向流写入是有意为之（仅用于保序的锁）：没有任何取消回调
/// 会获取该锁——回注队列那条流没有收尾回调，取它的那个任务从不
/// 被取消；叫这里的人（会话的回注任务、界面的触摸回调）都不是在取消回调里叫的。
///
/// 预览那一头的入口不等、哪个线程都能叫：一次加锁、一次入队。
///
/// 记的几笔（都只有次数和固定的词，在锁外面记）：
/// - `session.touch.blocked from=receiver|preview n=…`：一头的按下没放行——另一头正按着，或者这一头上一次
///   被挡的手指还没全抬起。`n` 是这一次投屏里这一头第几回；每头只逐条记头 `blockedNotesPerSide` 回。
///   「车机屏点不动」「预览上点不动」时看得出是不是另一头正按着。
/// - `session.touch.preview state=first`：这一次投屏里预览的按下头一回送进去了（一次投屏一笔）。
/// - `session.touch.summary previewPresses=… previewBlocked=… receiverBlocked=…`：收场时的总数；预览一下没
///   按过、也没有哪一头被挡过的那一次不记。
final class InputRouter: @unchecked Sendable {
    /// 触摸的来处。
    enum Side: Hashable, Sendable {
        case receiver
        case preview
    }

    /// 「按下被挡」一次投屏里每一头逐条记的上限；再多的只进收场那一笔的总数。
    static let blockedNotesPerSide = 8

    private let lock = NSLock()
    private var arbiter = TouchArbiter<Side>()
    /// 这一次投屏的回注队列；没有在往内容源送东西的投屏时为 nil。
    private var injector: InputInjector?
    private var notes: (any DiagnosticNotes)?
    /// 这一次投屏里预览送进去的按下数。
    private var previewPresses = 0
    /// 这一次投屏里各头的按下被挡的回数。
    private var blockedPresses: [Side: Int] = [:]

    /// 这一次投屏的回注队列有了：从这一下起收预览的触摸。（裁决那里不用清：上一次投屏收场时两头按着的都
    /// 放开过了。）
    func castBegan(_ injector: InputInjector, notes: (any DiagnosticNotes)?) {
        lock.withLock {
            self.injector = injector
            self.notes = notes
            previewPresses = 0
            blockedPresses = [:]
        }
    }

    /// 这一次投屏收场了：预览那一头还按着的替它放开（排在它送过的最后一下后面），从这一下起不收。
    /// 接收端那一头的不用管：每条会话收尾时放开过了（`receiverSessionEnded()`）。
    func castEnded() {
        let say = lock.withLock { () -> (@Sendable () -> Void)? in
            guard let injector else { return nil }
            for touch in arbiter.releaseAll(from: .preview) { injector.send(.touch(touch)) }
            self.injector = nil
            let (pressed, notes) = (previewPresses, self.notes)
            let (mine, theirs) = (blockedPresses[.preview] ?? 0, blockedPresses[.receiver] ?? 0)
            guard let notes, pressed + mine + theirs > 0 else { return nil }
            return {
                notes.note(
                    "session.touch.summary",
                    [
                        "previewPresses": "\(pressed)", "previewBlocked": "\(mine)",
                        "receiverBlocked": "\(theirs)",
                    ])
            }
        }
        say?()
    }

    /// 接收端的一条会话送来一个输入事件。没轮到它操作的触摸不转；别的事件照转。
    func fromReceiver(_ event: InputEvent) {
        let say = lock.withLock { () -> (@Sendable () -> Void)? in
            guard let injector else { return nil }
            guard arbiter.admit(event, from: .receiver) else {
                return blockedPressLocked(event, from: .receiver)
            }
            injector.send(event)
            return nil
        }
        say?()
    }

    /// 一个没放行的事件：是按下的话数一回「被挡」，头几回各记一笔——返回的就是那一笔，放开锁之后再记。
    private func blockedPressLocked(_ event: InputEvent, from side: Side) -> (@Sendable () -> Void)? {
        guard case .touch(let touch) = event, touch.phase == .began else { return nil }
        let count = (blockedPresses[side] ?? 0) + 1
        blockedPresses[side] = count
        guard count <= Self.blockedNotesPerSide, let notes else { return nil }
        let from = side == .receiver ? "receiver" : "preview"
        return { notes.note("session.touch.blocked", ["from": from, "n": "\(count)"]) }
    }

    /// 接收端的一条会话没了，它那头再也发不来「抬起」：还按着的手指在这里放开。
    ///
    /// 只放开**送进了内容源**的那些：接收端的触摸要是被预览挡掉了，内容源没见过它的按下，替它补「取消」会
    /// 取消到预览正按着的那一根上（两头的槽位都从 0 起）。它握没握着操作权都要叫：被挡着还没抬起的那几根
    /// 也是在这里作废的。
    func receiverSessionEnded() {
        lock.withLock {
            guard let injector else { return }
            for touch in arbiter.releaseAll(from: .receiver) { injector.send(.touch(touch)) }
        }
    }

    /// 预览送来一下触摸。
    func fromPreview(_ touch: TouchEvent) -> PreviewTouchOutcome {
        var say: (@Sendable () -> Void)?
        let outcome = lock.withLock { () -> PreviewTouchOutcome in
            guard let injector else { return .notCasting }
            guard arbiter.admit(.touch(touch), from: .preview) else {
                guard touch.phase == .began else { return .ignored }
                say = blockedPressLocked(.touch(touch), from: .preview)
                // 按下没放行：接收端正握着操作权；或者它已经放手，是预览上一次被挡的手指还没全抬起（整次作废）。
                return arbiter.owner == .receiver ? .receiverIsOperating : .ignored
            }
            if touch.phase == .began {
                previewPresses += 1
                if previewPresses == 1, let notes {
                    say = { notes.note("session.touch.preview", ["state": "first"]) }
                }
            }
            injector.send(.touch(touch))
            return .delivered
        }
        say?()
        return outcome
    }

    /// 预览那一头不操作了：它还按着的手指各补一个「取消」，操作权让出来。没按着什么都不做。
    func previewStopped() {
        lock.withLock {
            guard let injector else { return }
            for touch in arbiter.releaseAll(from: .preview) { injector.send(.touch(touch)) }
        }
    }
}
