import BinaryPlist
import CastLinkCore
import CastLinkPorts
import Foundation

/// 关键帧请求的跟进：向手机要了关键帧之后盯着，它没出就再要。
///
/// 记录里没见过手机自己发关键帧（一部手机、32 遍投屏共 10.1 小时），帧很少的段见过（最少约每秒 0.07 帧，之后接着来的是增量帧；
/// 是否因画面不变是推的），整段不发又接着发没见过——所以接收端缺关键帧时通过事件通道的 `forceKeyFrame` 主动向手机要。
/// 一次请求要是没了下文（手机正忙着别的、请求撞上它重建画面那一下），等关键帧的
/// 那一头（刚打开接收页的观众、刚重连上的车机）就一直黑着，手机画面动了也没用——来的还是增量帧。
///
/// **要一次关键帧是件贵的事**：手机不是「补一帧」，是把编码器整个拆了重建、码率控制从头来，其间几十毫秒
/// 不出帧，之后 0.7–2.3 秒画面才清楚回来（读手机系统日志，47 次里量的）。所以谁要
/// 关键帧（浏览器来了观众、亿连清了队、手机上的预览出现）都经这一处，能并的并掉：
/// - 上一次要的还没等来关键帧（有人在追，或者才刚要过）：再来的请求不发，等同一个关键帧——它对后来的人
///   同样管用。
/// - 一个关键帧刚到不到 `minimumSpacing`（1 秒）又有人要：先不发，满 1 秒那一刻补发一次，这期间来的几次并成
///   这一次。不是丢掉：刚连上的观众手里没有前面那个关键帧，不要的话它会一直黑着。等的这一会儿里关键帧
///   自己来了（画面那一路重新起了），就不用发了。
/// - 别的时候：马上发。
/// 每一次请求怎么处置的（发了 / 并进上一次 / 先没发 / 画面还没起来过时要的）、每个关键帧什么时候到、多大，各记头
/// `notedLimit` 笔（`carplay.receiver.keyframe.asked` / `.arrived`），喊停时记一笔总数。谁要的由要的那一头
/// 自己记（亿连 `easyconn.video.cleared`、预览 `cast.preview.keyframe`、浏览器 `browser.keyframe.asked`），
/// 按时刻对得上。
///
/// **画面那一路还一次都没起来过的时候有人要**（开投时车机比手机的车载界面先连上——真手机上平常的每一遍
/// 都是这样）：处置和别的时候一样（命令照发；事件通道还没挂上的话在那边排着，挂上时补发），只是记成
/// `how=early`、不算进「向手机发了几条」：手机那时还没开画面，不会为它重建编码器，开流的第一帧本来就是
/// 关键帧（真手机：这条命令比画面那一路开早 0.47 秒到，整遍没有多出一个关键帧）。随后到的那个关键帧
/// 是开流自己的，不写 `afterMs`——那个数留给「要来的」，读记录的人拿它当「手机多久应」。
///
/// 追的做法照参考实现读到的稳态参数（真机上没验过）：
/// - 要过一次之后，画面那一路连着而一直没来关键帧：每 `retryInterval`（1 秒）再要一次，连头一次一共要
///   `maxRequests`（8）次——参考实现也是一共 8 次，第 8 次发完就不再发；关键帧一到就不追了。
///   8 次都没下文，记一笔 `carplay.receiver.keyframe`，不再要（下一次有人要时重新来）。
/// - 画面那一路连上之后一直没有画面：第 2 秒、第 5 秒各主动要一次。
/// - 画面那一路不在（手机走了、锁屏停了画面）时不追：它再起来，第一帧本来就是关键帧。
///
/// 时间都按注入的时间源走，所以这些秒数在虚拟时钟下几毫秒就能走完。
actor KeyframeChaser {
    static let retryInterval = TimeSpan.seconds(1)
    /// 一个关键帧到了之后这么久之内又有人要：先不发，满这么久那一刻补发一次。
    static let minimumSpacing = TimeSpan.seconds(1)
    /// 「怎么处置的」「关键帧到了」这两种记录各记头这么多笔，多出来的靠喊停时的总数。
    static let notedLimit = 40
    /// 一次「要关键帧」连头一次一共发几次请求。
    static let maxRequests = 8
    /// 画面那一路连上之后隔多久看一眼「有画面了没有」，没有就要一次：第 2 秒、再过 3 秒。
    static let firstPictureChecks: [TimeSpan] = [.seconds(2), .seconds(3)]

    private let clock: any TimeSource
    private let events: EventBox
    private let notes: (any DiagnosticNotes)?

    private var stopped = false
    private var lastSent: Instant?
    /// 上一次要过之后来过关键帧了没有。
    private var answered = true
    /// 画面那一路此刻坐着的连接的号；没有就是 nil。
    private var video: Int?
    /// 报过「坐上了」的画面连接里最晚到的那条的号（接听台给的号，越晚到越大）。
    private var newestVideo = 0
    /// 这条画面连接上来过画面了没有。
    private var sawPicture = false
    private var chase: Task<Void, Never>?
    private var firstPictureWatch: Task<Void, Never>?
    /// 上一个关键帧是什么时候到的。
    private var lastKeyframe: Instant?
    /// 先没发、等满 `minimumSpacing` 再补发的那一次。
    private var postponed: Task<Void, Never>?
    /// 还没等来关键帧的那一次，是不是画面那一路一次都没起来过的时候要的（见类型说明）。
    private var askedBeforeAnyPicture = false
    /// 账：有人要了几次、其中画面还没起来过时要的、并进上一次的和先没发的各几次；一共向手机发了几条（含补发
    /// 的、追着再要的、没画面时主动要的；画面还没起来过时要的不算）；画面那一路起了几回；到了几个关键帧。
    /// 「中途让手机重建了几次编码器」= 关键帧数 − 画面那一路起了几回。
    private var tally = Tally()

    private struct Tally {
        var asks = 0
        var early = 0
        var merged = 0
        var postponed = 0
        var sent = 0
        var retries = 0
        var unprompted = 0
        var streams = 0
        var keyframes = 0
    }

    init(clock: any TimeSource, events: EventBox, notes: (any DiagnosticNotes)?) {
        self.clock = clock
        self.events = events
        self.notes = notes
    }

    /// 上层要一个关键帧。
    func request() async {
        guard !stopped else { return }
        let now = clock.now()
        tally.asks += 1
        let fresh = lastSent.map { now.nanos - $0.nanos < Self.retryInterval.nanos } ?? false
        if !answered, chase != nil || fresh {
            // 上一次要的还没等来关键帧，有人在追、或者才刚要过：并进那一次。还没人在追的话（上一次是画面
            // 不在的时候要的），下面照样追上。
            tally.merged += 1
            noteAsk("merged")
        } else if answered, let arrived = lastKeyframe,
            now.nanos - arrived.nanos < Self.minimumSpacing.nanos
        {
            // 一个关键帧刚到：先不发，满 `minimumSpacing` 那一刻补发一次；这期间再来的并成这一次。
            if postponed == nil {
                tally.postponed += 1
                noteAsk("postponed")
                let wait = TimeSpan(nanos: arrived.nanos + Self.minimumSpacing.nanos - now.nanos)
                postponed = Task { [clock] in
                    await clock.sleep(for: wait)
                    ReceiverInterleaving.at(.keyframePostponedDue)
                    guard !Task.isCancelled else { return }
                    await self.sendPostponed()
                }
            } else {
                tally.merged += 1
                noteAsk("merged")
            }
            return
        } else {
            // 先记后发：发的那一下要进事件通道排队，中间别的请求插得进来，记的号和先后不能跟着乱。
            let early = newestVideo == 0
            noteAsk(early ? "early" : "sent")
            await send(at: now, beforeAnyPicture: early)
        }
        ReceiverInterleaving.at(.keyframeAskQueued)
        startChase()
    }

    /// 先没发的那一次到点了：发，并追上。
    private func sendPostponed() async {
        // 到点之后、走到这里之前被撤了（来了关键帧、画面那一路换了）：不发，也不动后来另挂的那一次。
        guard !Task.isCancelled, !stopped else { return }
        // 发完才把自己从「等着补发的那一次」上摘下来：喊停要等得到正发到一半的这一次。发的这一下里被撤了
        // 的话，那一位已经摘过，之后挂上的是别的一次，不去动它。
        await send(at: clock.now())
        if !Task.isCancelled { postponed = nil }
        ReceiverInterleaving.at(.keyframeAskQueued)
        startChase()
    }

    /// 要过之后有人盯着：画面连着而关键帧没来，到点再要。已经在追、画面不在，都不另起。
    /// 发的那一下（进事件通道排队）还没回来、关键帧已经到了的，也不起：起了的话一秒后白白再要一次，手机为它
    /// 把编码器重建一遍。
    private func startChase() {
        guard !stopped, !answered, video != nil, chase == nil else { return }
        chase = Task { [clock] in
            for _ in 1..<Self.maxRequests {
                await clock.sleep(for: Self.retryInterval)
                ReceiverInterleaving.at(.keyframeRetryDue)
                guard !Task.isCancelled, await self.askAgain() else { return }
            }
            // 最后一次也给它一个间隔的工夫；还是没来，就不追了。
            await clock.sleep(for: Self.retryInterval)
            self.gaveUp()
        }
    }

    /// 画面那一路坐上了一条连接（开流、同一通里重新起、换了一通）。
    ///
    /// 每条画面连接在自己的任务里来报，先后没有保证：被顶掉的那条可能报得比顶掉它的那条还晚。晚到的旧连接
    /// 不算数——让它算数的话，这里记的就成了它，它随后那一声「走了」会把正坐着的那条也清掉：之后那条连接
    /// 一直没画面也不催，有人要关键帧也不追。
    func videoStarted(_ ticket: Int) {
        guard !stopped, ticket > newestVideo else { return }
        newestVideo = ticket
        tally.streams += 1
        dropChase()
        // 新起的这一路第一帧本来就是关键帧：先没发的那一次不用补了。
        dropPostponed()
        video = ticket
        sawPicture = false
        firstPictureWatch?.cancel()
        firstPictureWatch = Task { [clock] in
            for wait in Self.firstPictureChecks {
                await clock.sleep(for: wait)
                guard !Task.isCancelled, await self.askIfStillNoPicture(ticket) else { return }
            }
        }
    }

    /// 那条画面连接走了。已经被后来的连接顶掉的不算。
    func videoStopped(_ ticket: Int) {
        guard video == ticket else { return }
        video = nil
        dropChase()
        // 等着补发的那一次留着、到点照发：画面那一路不在的时候有人要，本来也是发的（事件通道还连着）——「它走了」
        // 这一声和「有人要」哪个先到这里没有保证，不能因为先后不同而一个发、一个不发。它再起来是一条新连接，
        // 那时才撤（`videoStarted`：新起的第一帧本来就是关键帧）。
        firstPictureWatch?.cancel()
        firstPictureWatch = nil
    }

    /// 那条画面连接上来了一帧画面；`keyframe` 是它能不能从这一帧起解，`bytes` 是这一帧多大。
    func pictureArrived(_ ticket: Int, keyframe: Bool, bytes: Int = 0) {
        guard video == ticket else { return }
        sawPicture = true
        firstPictureWatch?.cancel()
        firstPictureWatch = nil
        if keyframe {
            let now = clock.now()
            tally.keyframes += 1
            if tally.keyframes <= Self.notedLimit {
                var note = DiagnosticNote(
                    "carplay.receiver.keyframe.arrived", ["n": "\(tally.keyframes)", "bytes": "\(bytes)"])
                // 是要来的那一个的话：离要的那一刻多久。画面还没起来过时要的不算——这是开流自己的第一帧。
                if !answered, !askedBeforeAnyPicture, let asked = lastSent {
                    note.fields.append(.init("afterMs", "\((now.nanos - asked.nanos) / 1_000_000)"))
                }
                notes?.record(note)
            }
            answered = true
            lastKeyframe = now
            dropChase()
            // 等着补发的那一次也不用发了：要的人已经拿到这个关键帧。
            dropPostponed()
        }
    }

    /// 喊停：不再要、不再追。返回时两个盯着的任务都已经走完，时间源上不留定时器。
    func stop() async {
        let first = !stopped
        stopped = true
        let tasks = [chase, firstPictureWatch, postponed].compactMap { $0 }
        chase = nil
        firstPictureWatch = nil
        postponed = nil
        video = nil
        if first, tally.asks + tally.sent + tally.keyframes > 0 {
            notes?.note(
                "carplay.receiver.keyframe.totals",
                [
                    "asks": "\(tally.asks)", "early": "\(tally.early)", "merged": "\(tally.merged)",
                    "postponed": "\(tally.postponed)", "sent": "\(tally.sent)", "retries": "\(tally.retries)",
                    "unprompted": "\(tally.unprompted)", "streams": "\(tally.streams)",
                    "keyframes": "\(tally.keyframes)",
                ])
        }
        tasks.forEach { $0.cancel() }
        ReceiverInterleaving.at(.chaserStopping)
        for task in tasks { await task.value }
    }

    /// 此刻在不在追（测试用）。
    var isChasing: Bool { chase != nil }

    // MARK: - 私有

    private func dropChase() {
        chase?.cancel()
        chase = nil
    }

    private func dropPostponed() {
        postponed?.cancel()
        postponed = nil
    }

    /// 这一次请求怎么处置的，记一笔（头 `notedLimit` 笔）。
    private func noteAsk(_ how: String) {
        guard tally.asks <= Self.notedLimit else { return }
        notes?.note("carplay.receiver.keyframe.asked", ["n": "\(tally.asks)", "how": how])
    }

    private func send(at now: Instant, beforeAnyPicture: Bool = false) async {
        if beforeAnyPicture { tally.early += 1 } else { tally.sent += 1 }
        askedBeforeAnyPicture = beforeAnyPicture
        lastSent = now
        answered = false
        ReceiverInterleaving.at(.keyframeAskNoted)
        // 幂等：已有一条在排队就不再追加，避免事件通道卡着的时候把关键帧请求刷成一串。
        await events.sendCommand(
            .dict(["type": .string("forceKeyFrame")]), coalescing: .unique("forceKeyFrame"))
    }

    /// 追的那个任务到点了：还在追就再要一次。返回还要不要接着追。
    private func askAgain() async -> Bool {
        guard !stopped, video != nil, chase != nil, !Task.isCancelled else { return false }
        tally.retries += 1
        await send(at: clock.now())
        return true
    }

    private func gaveUp() {
        guard !Task.isCancelled else { return }
        chase = nil
        notes?.note(
            "carplay.receiver.keyframe", ["outcome": "unanswered", "requests": "\(Self.maxRequests)"])
    }

    /// 画面连接连上之后到点了：还是没有画面就要一次。返回还要不要接着看。
    private func askIfStillNoPicture(_ ticket: Int) async -> Bool {
        guard !stopped, video == ticket, !sawPicture, !Task.isCancelled else { return false }
        tally.unprompted += 1
        await send(at: clock.now())
        return true
    }
}
