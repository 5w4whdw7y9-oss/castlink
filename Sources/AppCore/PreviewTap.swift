import CastLinkCore
import CastLinkPorts
import Foundation
import VideoFraming

/// 手机上的投屏预览看到的东西（`CastController.previewEvents()`）。
public enum PreviewEvent: Sendable, Equatable {
    /// 一帧画面。只送带画面的视频单元（只有参数集的不送）；订上之后头一个一定是关键帧，而且关键帧的
    /// `annexB` 带齐参数集——码流里没内联的（如车载界面开流先单独发参数集、头一个关键帧不自带，按个数推后来的关键帧自己也不带、不是直接读到的）由这一层补在前面。
    case frame(VideoFrame)
    /// 这一次投屏结束了：把画面清掉。下一次投屏开始之后从它的头一个关键帧起。
    /// （投着的时候接收端断了重连、为换画面尺寸重新开始的那一趟都不给它：停在最后一帧，新的关键帧来了接着画。）
    case cleared
}

/// 预览那一头为什么收起（界面在要退订的时候说一声，见 `CastController.previewWillHide(_:)`）。
public enum PreviewHideReason: String, Sendable, CaseIterable {
    /// App 退到后台了（含熄屏）。
    case background
    /// 场景不活动了：拉出了控制中心 / 通知、上滑到多任务、系统弹窗盖着。
    case inactive
    /// 那一块不在屏幕上了：切到别的标签、进了别的页面、滚出去了。
    case offscreen
    /// 设置里把「首页显示投屏画面」关了。
    case switchedOff
    /// 用户自己点了一下预览，暂停了（画面停在最后一帧）。
    case paused
}

/// 给预览的取帧口：内容源交出的每一帧画面经过这里（`MeteredSource` 拿着这条码流的 `Inlet` 叫 `offer`），
/// 有人订着就给他一份。
///
/// 规矩：
/// - **不拖慢投屏**：`offer` 不等任何人。每位订的人最多排 `backlog` 帧，排满时新来的这一帧不进，而且从它起
///   到下一个关键帧之前的都不进——宁可预览自己卡住，也不给解码器一段缺了帧的码流。这样停住的一位，这里
///   只是告诉上面一声（`whenStalled`）：要不要替它要关键帧、隔多久要，是控制器的事。
/// - **没人订时不动画面**：每帧只看一眼开头是不是参数集（是就记下那几十个字节），画面的字节一个不拷。
/// - **订上就是看得见，不订了就是看不见**：流被丢弃、取它的任务被取消，这一位就走了。
/// - 发给接收端的那一路一个字节不动：这里只是多拿一份引用；只有给关键帧补参数集时才新拼一块。
/// - **只收现在这一条码流的**：每条码流有自己的口子（`beginStream()` 给的）。换了码流、或者一次投屏结束清了
///   屏之后，旧口子交来的一律不要——收尾的那一会儿旧内容源还会吐几帧，放进来的话清掉的画面又被画出来、
///   之后再没有第二次「清屏」，旧码流的参数集也会混进新码流。
final class PreviewTap: @unchecked Sendable {
    /// 一条码流往这里交帧的口子。它那条码流不再是现在这一条之后，交来的不要。
    struct Inlet: Sendable {
        fileprivate let tap: PreviewTap
        fileprivate let stream: Int
        /// 内容源交出了一帧画面。不等人；没人订时只看开头是不是参数集。
        func offer(_ frame: VideoFrame) { tap.offer(frame, from: stream) }
    }

    /// 每位订的人最多排着这么多帧没取走（每秒 60 幅时是半秒）。排着的只是帧的引用，画面不另拷。
    ///
    /// 起先是 4：界面的主线程卡一下超过四帧（60 幅时 67 毫秒）预览就被丢到下一个关键帧，而车载界面的码流
    /// 除非有人要、否则不出关键帧——预览就那样停着。改大之后要卡半秒才会丢。
    static let backlog = 30

    /// 一位订的人。字段都由 `PreviewTap.lock` 护着。
    private final class Viewer: @unchecked Sendable {
        var queue: [PreviewEvent] = []
        var waiter: CheckedContinuation<PreviewEvent?, Never>?
        /// 在等关键帧：刚订上、排满丢过、清过屏之后都是。
        var awaitingKeyframe = true
        /// 它是码流走到一半时订上的，还没等到关键帧：要有人替它向内容源要一个（见
        /// `hasViewerWaitingForARequestedKeyframe`）。排满丢过之后的等不算——那是它自己跟不上。
        var needsRequestedKeyframe = false
        /// 它跟不上、被丢到下一个关键帧的时刻；那个关键帧等到了（或者换了码流、清了屏）就是 nil。不是 nil 的
        /// 时候预览停在丢之前的最后一帧上。
        var stalledAt: Instant?
        /// 它那头现在是空的——还没给过画面，或者上一个给它的就是「清屏」：这时再清不用再说。
        var cleared = true
        var left = false
        var frames = 0
        var drops = 0
    }

    /// 流的取用闭包握着它；流被丢弃（没有人再取）时它跟着没了，这一位就算走了。
    private final class Seat: Sendable {
        let leave: @Sendable () -> Void
        init(leave: @escaping @Sendable () -> Void) { self.leave = leave }
        deinit { leave() }
    }

    private let lock = NSLock()
    private var viewers: [Viewer] = []
    private var parameterSets = ParameterSetCache()
    /// 现在这条码流已经出过画面了（`beginStream()` / `clear()` 之后的头一帧画面起）。
    private var pictureSeen = false
    /// 现在收的是第几条码流（`beginStream()` 加一）。
    private var stream = 0
    /// 一次投屏结束（`clear()`）之后、下一条码流开始之前：哪一条的都不收。
    private var accepting = false
    private let notes: (any DiagnosticNotes)?
    private let now: @Sendable () -> Instant
    private var stallHandler: (@Sendable () -> Void)?
    /// 显示那一头自己说它丢了帧、在等关键帧（`viewerFellBehind()`）的时刻；之后有关键帧给出去了、换了码流、
    /// 清了屏、订的人都走了，就是 nil。
    private var reportedStallAt: Instant?

    /// - Parameter now: 现在几点（记预览是什么时候停住的）。停住的时刻和「还停不停着」都在这里、同一把锁里
    ///   管：分开放的话，上一回停住留下的旧时刻会被当成这一回的。
    init(notes: (any DiagnosticNotes)? = nil, now: @escaping @Sendable () -> Instant = { Instant(nanos: 0) })
    {
        self.notes = notes
        self.now = now
    }

    /// 有预览停住、或者停着的预览情况变了的时候叫 `handler`（不在锁里叫，叫的那一头不许等）：一位订的人刚刚
    /// 跟不上被丢到下一个关键帧了；一位这样停着的人把排着的都取完了、在干等（它那头的画面从这一刻起真的
    /// 不动了）；显示那一头自己说丢了帧（`viewerFellBehind()`）。停了多久问 `earliestStallThatCouldResume`。
    /// 只留最后设的那一个。
    func whenStalled(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { stallHandler = handler }
    }

    /// 显示那一头自己丢了帧、在等关键帧（它来不及画的时候当场丢——这种丢法这里看不出来，在这里看它一直在
    /// 取）。只在收着码流、有人订着的时候算数；已经记着一回的不重复记（时刻不往后挪）。
    func viewerFellBehind() {
        let handler = lock.withLock { () -> (@Sendable () -> Void)? in
            guard accepting, !viewers.isEmpty, reportedStallAt == nil else { return nil }
            reportedStallAt = now()
            return stallHandler
        }
        handler?()
    }

    /// 此刻有几位订着。
    var viewerCount: Int { lock.withLock { viewers.count } }

    /// 有没有哪一位是码流走到一半时订上的、到现在还没等到关键帧。控制器据此决定要不要（再）向内容源要一个：
    /// 要来的那个关键帧到了它们就都接上了；到了而有人没赶上（订上得比它晚），这里还是 true。
    var hasViewerWaitingForARequestedKeyframe: Bool {
        lock.withLock { viewers.contains { $0.needsRequestedKeyframe } }
    }

    /// 停着的预览里，现在来一个关键帧接得住的那些，最早是什么时候停住的；没有这样的为 nil。
    ///
    /// 「接得住」：它那头排着的有空位，或者正干等着。排着的还是满的那种不算——它根本没在取，要来关键帧也
    /// 进不去。显示那一头自己说丢了帧的（`viewerFellBehind()`）也算在内：它是一直在取的。
    var earliestStallThatCouldResume: Instant? {
        lock.withLock {
            var earliest = reportedStallAt
            for viewer in viewers {
                guard let at = viewer.stalledAt, viewer.waiter != nil || viewer.queue.count < Self.backlog
                else { continue }
                earliest = min(earliest ?? at, at)
            }
            return earliest
        }
    }

    /// 订一条。`onAppear` 在订上之后叫一次，告诉它订上的那一刻码流是不是已经出过画面了——出过的话这一位要
    /// 等到下一个关键帧才看得到东西（控制器据此向内容源要一个）；还没出过的不用，头一帧本来就是关键帧。
    /// 「出没出过」是订上的那一下在这里当场看的，不是之后再去问：晚一步问，头一帧可能正好刚过去。
    func subscribe(onAppear: @Sendable (_ midStream: Bool) -> Void = { _ in }) -> AsyncStream<PreviewEvent> {
        let viewer = Viewer()
        let (count, midStream) = lock.withLock { () -> (Int, Bool) in
            viewer.needsRequestedKeyframe = pictureSeen
            viewers.append(viewer)
            return (viewers.count, pictureSeen)
        }
        notes?.note("cast.preview", ["state": "shown", "viewers": "\(count)"])
        onAppear(midStream)
        let seat = Seat { [weak self] in self?.leave(viewer) }
        return AsyncStream(
            unfolding: { [weak self] in
                _ = seat
                return await self?.next(for: viewer)
            },
            onCancel: { [weak self] in self?.leave(viewer) })
    }

    private func offer(_ frame: VideoFrame, from stream: Int) {
        let lead = Self.lead(of: frame.annexB, codec: frame.codec)
        var wake: [(CheckedContinuation<PreviewEvent?, Never>, PreviewEvent)] = []
        var stalledNow: (@Sendable () -> Void)?
        lock.withLock {
            guard accepting, stream == self.stream else { return }
            if !lead.parameterSets.isEmpty { parameterSets.observe(lead.parameterSets, codec: frame.codec) }
            guard lead.hasPicture else { return }
            pictureSeen = true
            guard !viewers.isEmpty else { return }
            // 关键帧给刚订上的人之前要带齐参数集：自己带齐了的原样用，没带齐的拿记着的补在前面。
            var startable: VideoFrame?
            if frame.keyframe {
                if ParameterSetCache.isComplete(lead.parameterSets, codec: frame.codec) {
                    startable = frame
                } else if parameterSets.isComplete, parameterSets.codec == frame.codec {
                    startable = VideoFrame(
                        codec: frame.codec, annexB: NALInspector.annexB(parameterSets.units) + frame.annexB,
                        ptsNanos: frame.ptsNanos, keyframe: true)
                }
            }
            for viewer in viewers {
                // 在等关键帧的：只收起得了解码的关键帧。
                if viewer.awaitingKeyframe, startable == nil { continue }
                if viewer.waiter == nil, viewer.queue.count >= Self.backlog {
                    viewer.awaitingKeyframe = true
                    viewer.drops += 1
                    if viewer.stalledAt == nil {
                        viewer.stalledAt = now()
                        stalledNow = stallHandler
                    }
                    continue
                }
                let event = PreviewEvent.frame(startable ?? frame)
                // 一个起得了解码的关键帧给出去了：显示那一头自己说丢了帧的那一回到此为止（它一直在取，这一个
                // 它拿得到）。
                if startable != nil { reportedStallAt = nil }
                viewer.awaitingKeyframe = false
                viewer.needsRequestedKeyframe = false
                viewer.stalledAt = nil
                viewer.cleared = false
                viewer.frames += 1
                if let waiter = viewer.waiter {
                    viewer.waiter = nil
                    wake.append((waiter, event))
                } else {
                    viewer.queue.append(event)
                }
            }
        }
        for (waiter, event) in wake { waiter.resume(returning: event) }
        stalledNow?()
    }

    /// 内容源要重新起一条码流了（新的一次投屏、为换画面尺寸重新开始的那一趟）：记着的参数集是上一条码流的，
    /// 不要了；每位订的人都重新从关键帧起——上一条码流排着没取走的画面照常给完，新码流在它的关键帧之前的不给。
    /// 画面不清（清不清是 `clear()` 的事）。返回这条码流的口子；上一条码流的口子从这一下起作废。
    func beginStream() -> Inlet {
        lock.withLock {
            stream += 1
            accepting = true
            parameterSets = ParameterSetCache()
            pictureSeen = false
            for viewer in viewers {
                viewer.awaitingKeyframe = true
                // 新码流的头一帧就是关键帧：不用替谁去要。
                viewer.needsRequestedKeyframe = false
                viewer.stalledAt = nil
            }
            reportedStallAt = nil
            return Inlet(tap: self, stream: stream)
        }
    }

    /// 一次投屏结束了：排着的画面扔掉，每位订的人收到一次「清屏」，之后从关键帧起。记着的参数集也不要了。
    /// 从这一下起到下一条码流开始，交来的帧都不收（内容源还在收尾，会再吐几帧）。
    func clear() {
        var wake: [CheckedContinuation<PreviewEvent?, Never>] = []
        lock.withLock {
            accepting = false
            parameterSets = ParameterSetCache()
            pictureSeen = false
            reportedStallAt = nil
            for viewer in viewers {
                viewer.awaitingKeyframe = true
                viewer.needsRequestedKeyframe = false
                viewer.stalledAt = nil
                guard !viewer.cleared else { continue }
                viewer.cleared = true
                if let waiter = viewer.waiter {
                    viewer.waiter = nil
                    viewer.queue = []
                    wake.append(waiter)
                } else {
                    viewer.queue = [.cleared]
                }
            }
        }
        for waiter in wake { waiter.resume(returning: .cleared) }
    }

    private func next(for viewer: Viewer) async -> PreviewEvent? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<PreviewEvent?, Never>) in
                var starved: (@Sendable () -> Void)?
                let ready = lock.withLock { () -> PreviewEvent?? in
                    if viewer.left { return .some(nil) }
                    if !viewer.queue.isEmpty { return .some(viewer.queue.removeFirst()) }
                    viewer.waiter = waiter
                    // 停着的这一位把排着的取完了：它那头的画面从这一刻起真的不动了。
                    if viewer.stalledAt != nil { starved = stallHandler }
                    return nil
                }
                if let ready { waiter.resume(returning: ready) }
                starved?()
            }
        } onCancel: {
            leave(viewer)
        }
    }

    /// 这一位走了（流被丢弃、取它的任务被取消）。重复叫只算一次。
    private func leave(_ viewer: Viewer) {
        let gone = lock.withLock { () -> (CheckedContinuation<PreviewEvent?, Never>?, Int, Int, Int)? in
            guard !viewer.left else { return nil }
            viewer.left = true
            viewers.removeAll { $0 === viewer }
            if viewers.isEmpty { reportedStallAt = nil }
            defer { viewer.waiter = nil }
            return (viewer.waiter, viewer.frames, viewer.drops, viewers.count)
        }
        guard let (waiter, frames, drops, remaining) = gone else { return }
        waiter?.resume(returning: nil)
        notes?.note(
            "cast.preview",
            ["state": "hidden", "frames": "\(frames)", "drops": "\(drops)", "viewers": "\(remaining)"])
    }

    // MARK: 看一眼开头

    /// 一个视频单元开头的那几个参数集（不含起始码），和它里面有没有画面。
    ///
    /// 只看到第一个带画面的 NAL 为止，它的内容不碰——平常的一帧（开头就是片）只读开头几个字节。
    /// 参数集前面、之间夹着的别的小单元（分隔符、附加信息）跳过去。读不出起始码的当作有画面、没有参数集。
    static func lead(of annexB: Data, codec: VideoCodec) -> (parameterSets: [Data], hasPicture: Bool) {
        var sets: [Data] = []
        guard var content = startCodeEnd(in: annexB, at: annexB.startIndex) else {
            return ([], !annexB.isEmpty)
        }
        while content < annexB.endIndex {
            let header = annexB[content..<(content + 1)]
            if NALInspector.isVCL(header, codec: codec) { return (sets, true) }
            // 不是片：找到它的结尾（下一个起始码）。
            let next = nextStartCode(in: annexB, from: content)
            let end = next?.codeStart ?? annexB.endIndex
            if NALInspector.parameterSetRank(header, codec: codec) != nil, end > content {
                sets.append(Data(annexB[content..<end]))
            }
            guard let next else { break }
            content = next.contentStart
        }
        return (sets, false)
    }

    /// `index` 处正好是一个起始码（`00 00 01` 或 `00 00 00 01`）的话，返回它后面第一个字节的位置。
    private static func startCodeEnd(in data: Data, at index: Data.Index) -> Data.Index? {
        let end = data.endIndex
        if index + 3 <= end, data[index] == 0, data[index + 1] == 0, data[index + 2] == 1 { return index + 3 }
        if index + 4 <= end, data[index] == 0, data[index + 1] == 0, data[index + 2] == 0,
            data[index + 3] == 1
        {
            return index + 4
        }
        return nil
    }

    /// 从 `from` 往后找下一个起始码：`codeStart` 是它的第一个字节（四字节的那种连前面那个 0 算上），
    /// `contentStart` 是它后面第一个字节。
    private static func nextStartCode(
        in data: Data, from: Data.Index
    ) -> (codeStart: Data.Index, contentStart: Data.Index)? {
        let end = data.endIndex
        var index = from
        while index + 3 <= end {
            if data[index] == 0, data[index + 1] == 0, data[index + 2] == 1 {
                let codeStart = index > from && data[index - 1] == 0 ? index - 1 : index
                return (codeStart, index + 3)
            }
            index += 1
        }
        return nil
    }
}
