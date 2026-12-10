import CastLinkPorts
import Foundation

/// 虚拟时钟：时间不自动流逝，由测试调用 `advance(by:)` 推进。
/// 让超时/重连/心跳在测试里确定性、瞬时完成。
public final class VirtualClock: TimeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Int64 = 0
    private var seq: Int = 0
    private struct Scheduled {
        let id: Int
        let due: Int64
        /// 仿真设施自己挂的（见 `scheduleForFixture`）：照样到点触发，但不算进 `pendingCount` / `pendingDelays`。
        let fixture: Bool
        /// 它是被测代码挂的第几只（从 1 起，和 `scheduledCount` 一个数法）；仿真设施自己挂的是 0。
        let ordinal: Int
        let work: @Sendable () -> Void
    }
    private var pending: [Scheduled] = []
    private var scheduledTotal = 0
    /// 在等「又有新闹钟挂上」的用例（见 `newTimer(since:lasting:withinSeconds:)`）。
    private struct TimerWaiter {
        let id: Int
        let mark: Int
        let lasting: TimeSpan?
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var timerWaiters: [TimerWaiter] = []
    private var timerWaiterSeq = 0
    /// 拨钟一次只让一处做（见 `advance(by:)`）。可重入：到期的回调里再拨钟不会自己等死自己。
    private let advancing = NSRecursiveLock()
    /// 这只钟在本进程里是第几只（从 1 起），给 `describeLiveClocks` 认钟用。
    private let serial: Int

    public init() {
        serial = LiveClocks.shared.nextSerial()
        LiveClocks.shared.add(self)
    }

    public func now() -> Instant {
        lock.lock()
        defer { lock.unlock() }
        return Instant(nanos: current)
    }

    /// 尚未到期/未取消的定时任务数。测试据此确认被测代码已经挂上定时器，再去推进时间。
    /// 仿真设施自己挂的（`scheduleForFixture`）不算在内。
    public var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.reduce(0) { $1.fixture ? $0 : $0 + 1 }
    }

    /// 仿真设施自己挂着的定时任务数（见 `scheduleForFixture`）。
    public var fixturePendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.reduce(0) { $1.fixture ? $0 + 1 : $0 }
    }

    /// 挂着的每个定时任务还有多久到期，从近到远。
    ///
    /// 光数个数分不清「哪几个」：同一时刻可能有短命的定时器一闪而过（比如一次等应答的时限），个数碰巧
    /// 相同。用例要确认被测代码正停在某一步时，核对这张表才是确定的。
    public var pendingDelays: [TimeSpan] {
        lock.lock()
        defer { lock.unlock() }
        return pending.filter { !$0.fixture }.map { TimeSpan(nanos: $0.due &- current) }.sorted()
    }

    /// 仿真设施自己挂着的每个定时任务（见 `scheduleForFixture`）还有多久到期，从近到远。用例拿它认「对端
    /// 就位了」——比如虚拟车机的心跳闹钟、它发出拉帧请求时挂的静默计时都在。
    public var fixturePendingDelays: [TimeSpan] {
        lock.lock()
        defer { lock.unlock() }
        return pending.filter { $0.fixture }.map { TimeSpan(nanos: $0.due &- current) }.sorted()
    }

    /// 到现在一共挂过多少个定时任务：到没到期、撤没撤都算；仿真设施自己挂的（`scheduleForFixture`）不算。
    ///
    /// 被测代码「撤掉旧闹钟、照新算的时刻重挂一个」之后，`pendingCount` 和之前一样，分不出它挂完了没有。用例要
    /// 等它挂完再拨钟就核对这个数——不等的话，它读了时刻、还没挂上的那一下钟被用例拨走，闹钟就照旧时刻加上
    /// 时长挂到了后面（真的钟不会一下跳几十秒，只有虚拟钟有这回事）。
    public var scheduledCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scheduledTotal
    }

    public func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
        schedule(after: after, fixture: false, work)
    }

    /// 给仿真设施自己用的定时器——用例里的「对端」（虚拟车机的心跳、轮询、等应答的时限之类）。
    ///
    /// 到点和别的定时任务一样，按到期时间的先后在 `advance` 里触发；区别只在不计入 `pendingCount` 和
    /// `pendingDelays`。那两个读数是给用例确认「被测代码挂上了定时器、正停在哪一步」用的，对端自己的
    /// 定时器混进去，用例就分不清是谁挂的了。这一类还挂着几个见 `fixturePendingCount`。
    ///
    /// 仿真设施拿到的是 `any TimeSource` 时，包一层 `FixtureClock` 再用，就不必自己区分是不是虚拟时钟。
    public func scheduleForFixture(
        after: TimeSpan, _ work: @escaping @Sendable () -> Void
    ) -> CancelToken {
        schedule(after: after, fixture: true, work)
    }

    private func schedule(
        after: TimeSpan, fixture: Bool, _ work: @escaping @Sendable () -> Void
    ) -> CancelToken {
        lock.lock()
        let id = seq
        seq += 1
        if !fixture { scheduledTotal += 1 }
        pending.append(
            Scheduled(
                id: id, due: current &+ after.nanos, fixture: fixture, ordinal: fixture ? 0 : scheduledTotal,
                work: work))
        let woken = fixture ? [] : takeSatisfiedTimerWaitersLocked()
        lock.unlock()
        for waiter in woken { waiter.continuation.resume(returning: true) }
        return Handle(clock: self, id: id)
    }

    // MARK: 用例拨钟之前的等法

    /// 等到「从 `mark` 那一刻起，被测代码又挂上了一只新闹钟，而且它此刻还挂着」。用例拨钟之前用它确认被测代码
    /// 已经走到了要等的那一步。
    ///
    /// 为什么不直接看「钟上有没有一只还剩某个时长的闹钟」（`pendingDelays.contains(…)`）：那样等到的不一定是
    /// 自己要等的那一只——被撤掉的任务的闹钟一闪而过、别的闹钟碰巧也剩这么久、同一个周期连着续挂的旧的那只
    /// 还没走——机器一忙，钟就拨在了被测代码把新闹钟挂上之前，那只闹钟于是从拨过的时刻算起，用例等的事晚一拍
    /// 或者永远不来（真的钟不会一下跳几秒，这种事只有虚拟钟有）。认「记号之后新挂的」就没有这个毛病。
    ///
    /// 用法（两种都是先取记号、再做会让它去挂闹钟的那件事）：
    /// ```swift
    /// let mark = clock.scheduledCount            // ① 先取记号
    /// await chaser.request()                     // ② 这一下会让它去挂一只 1 秒的闹钟
    /// let armed = await clock.newTimer(since: mark, lasting: .seconds(1))   // ③ 等它挂上
    /// XCTAssertTrue(armed)
    /// clock.advance(by: .seconds(1))             // ④ 再拨
    /// ```
    /// 循环里一拍一拍拨、每一拍被叫醒的那位都会续挂下一只的，用 `advance(by:thenAwaitTimer:)`。
    ///
    /// 有新闹钟挂上（或者钟走了一步）时当场看条件，不是隔一会儿看一眼。仿真设施自己挂的（`scheduleForFixture`）
    /// 不算。
    /// - Parameters:
    ///   - mark: 之前某一刻读到的 `scheduledCount`。
    ///   - lasting: 给了的话，那只新闹钟此刻还得正好剩这么久（刚挂上、钟还没动的话就是它的时长）。
    ///   - seconds: 最多等这么多秒（真时间）。
    /// - Returns: 等到了是 true；到时限还没等到是 false（用例该当场断言它）。
    public func newTimer(since mark: Int, lasting: TimeSpan? = nil, withinSeconds seconds: Double = 10) async
        -> Bool
    {
        // 等的时候登记着（`StallWatch`）：这一等要靠被测代码走到挂闹钟的那一步，它没走到的话，别处等不到时的
        // 失败信息、整个卡住时的现场里都说得出「用例在等哪只钟上的哪一只闹钟」。
        await StallWatch.shared.waiting(
            "用例等钟 #\(serial) 上新挂一只\(lasting.map { "还剩 " + Self.seconds($0.nanos) + "的" } ?? "")闹钟"
                + "（记号 \(mark) 之后挂的；最多等 \(seconds) 秒）"
        ) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if hasNewTimerLocked(since: mark, lasting: lasting) {
                    lock.unlock()
                    continuation.resume(returning: true)
                    return
                }
                timerWaiterSeq += 1
                let id = timerWaiterSeq
                timerWaiters.append(
                    TimerWaiter(id: id, mark: mark, lasting: lasting, continuation: continuation))
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + max(0, seconds)) { [weak self] in
                    self?.giveUpTimerWaiter(id)?.resume(returning: false)
                }
            }
        }
    }

    /// 拨 `span`，然后等被叫醒的那一位把它的下一只闹钟挂上（给了 `next` 就还得正好剩这么久）。
    ///
    /// 一拍一拍拨钟的循环用它：每一拍等的都是「这一拍之后新挂的那只」，不会把别的还剩同样长的闹钟、或者上一拍
    /// 那只当成它。头一拍之前那只闹钟挂没挂上，先用 `newTimer(since:lasting:withinSeconds:)` 等。
    /// ```swift
    /// for _ in 0..<3 {
    ///     let rearmed = await clock.advance(by: .seconds(1), thenAwaitTimer: .seconds(1))
    ///     XCTAssertTrue(rearmed)
    /// }
    /// ```
    public func advance(by span: TimeSpan, thenAwaitTimer next: TimeSpan?, withinSeconds seconds: Double = 10)
        async -> Bool
    {
        let mark = scheduledCount
        advance(by: span)
        return await newTimer(since: mark, lasting: next, withinSeconds: seconds)
    }

    /// 等 `mark` 之后挂上的那只正好还剩 `span` 的闹钟，等到了就正好拨过它（`newTimer` 加 `advance`）。没等到
    /// 不拨钟——用例该当场断言 `armed`。
    ///
    /// ```swift
    /// let mark = clock.scheduledCount            // ① 先取记号
    /// car.dropSession()                          // ② 这一下之后它会去挂重连前的退避
    /// let passed = await clock.advance(past: backoff, armedSince: mark)   // ③ 等它挂上，正好拨过它
    /// XCTAssertTrue(passed.armed)
    /// ```
    /// - Returns: 等到了没有；拨之前钟上的记号——被这只闹钟叫醒的那一位接着挂下一只的，拿这个记号去等。
    public func advance(past span: TimeSpan, armedSince mark: Int, withinSeconds seconds: Double = 10) async
        -> (armed: Bool, mark: Int)
    {
        guard await newTimer(since: mark, lasting: span, withinSeconds: seconds) else { return (false, mark) }
        let next = scheduledCount
        advance(by: span)
        return (true, next)
    }

    /// `passing(_:since:upTo:withinSeconds:until:)` 的结果。
    public struct Passing: Sendable, Equatable {
        /// 条件成立了没有。到真时间的时限还没成立是 false（用例该当场断言）。
        public let reached: Bool
        /// 这期间拨过的那几只闹钟各是多长，按先后。
        public let passed: [TimeSpan]

        public init(reached: Bool, passed: [TimeSpan]) {
            self.reached = reached
            self.passed = passed
        }
    }

    /// 等 `condition` 成立；这期间被测代码每挂上一只「正好还剩 `spans` 里某个时长」的新闹钟（`mark` 之后挂的），
    /// 就正好拨过它——一次一只，拨之前先看一眼条件。
    ///
    /// 给「要过几只钟说不准、可都是这几种」的等待用：重连前的退避连着几次、邀请没被执行时隔一会儿重发的那一只、
    /// 配成 0 的退避（闹钟照挂，钟不动它不响）……只拨点了名的那几种，只拨到那只闹钟到点为止，所以不会像「等的
    /// 条件里每看一眼拨一拍」那样把钟带过头（`BoundedSteps` 开头的说明）；最多拨 `limit` 只，拨满了就只等不拨。
    /// 知道正好是哪一只的，用 `advance(past:armedSince:)`。
    ///
    /// ```swift
    /// let mark = clock.scheduledCount
    /// await car.dropSession()
    /// let outcome = await clock.passing([backoff, inviteRetry], since: mark, upTo: 4) { log.count("出帧") == 2 }
    /// XCTAssertTrue(outcome.reached, "重连上了；拨过 \(outcome.passed)")
    /// ```
    public func passing(
        _ spans: [TimeSpan], since mark: Int, upTo limit: Int, withinSeconds seconds: Double = 30,
        until condition: @Sendable () async -> Bool
    ) async -> Passing {
        var mark = mark
        var passed: [TimeSpan] = []
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if await condition() { return Passing(reached: true, passed: passed) }
            guard Date() < deadline else { return Passing(reached: false, passed: passed) }
            let armed = passed.count < limit ? spans.first { hasNewTimer(since: mark, lasting: $0) } : nil
            if let span = armed {
                mark = scheduledCount
                advance(by: span)
                passed.append(span)
                continue
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
            if Task.isCancelled { return Passing(reached: await condition(), passed: passed) }
        }
    }

    /// 记号之后挂的、此刻还挂着的闹钟里，有没有正好还剩 `lasting` 的。
    private func hasNewTimer(since mark: Int, lasting: TimeSpan) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasNewTimerLocked(since: mark, lasting: lasting)
    }

    /// 还在等新闹钟的用例有几个（测试用：等到了、到时限了的都不留）。
    var timerWaiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return timerWaiters.count
    }

    /// 调用方须持锁。记号之后挂的、此刻还挂着的闹钟里，有没有（还剩 `lasting` 的）。
    private func hasNewTimerLocked(since mark: Int, lasting: TimeSpan?) -> Bool {
        pending.contains { timer in
            timer.ordinal > mark && (lasting.map { timer.due &- current == $0.nanos } ?? true)
        }
    }

    /// 调用方须持锁。条件成立了的等待者摘下来交回去，由调用方放开锁之后再叫醒。
    private func takeSatisfiedTimerWaitersLocked() -> [TimerWaiter] {
        guard !timerWaiters.isEmpty else { return [] }
        let satisfied = timerWaiters.filter { hasNewTimerLocked(since: $0.mark, lasting: $0.lasting) }
        guard !satisfied.isEmpty else { return [] }
        let ids = Set(satisfied.map(\.id))
        timerWaiters.removeAll { ids.contains($0.id) }
        return satisfied
    }

    /// 到时限了：还在等的话摘下来。已经等到了的回 nil。
    private func giveUpTimerWaiter(_ id: Int) -> CheckedContinuation<Bool, Never>? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = timerWaiters.firstIndex(where: { $0.id == id }) else { return nil }
        return timerWaiters.remove(at: index).continuation
    }

    /// 推进虚拟时间，触发所有到期任务（按到期时间的先后；同一时刻到期的按挂上的先后）。
    ///
    /// 几处同时拨钟是常事（用例边等边拨，被测代码的钩子里也拨）。规矩：
    /// - **一次只让一处拨**：另一个线程来拨，等这一处连同它触发的回调都做完再接着拨。各处拨的时长加起来
    ///   一点不少，回调一个一个按到期的先后跑，不会两个线程各跑各的。
    /// - **到期的回调里可以再拨钟**（同一个线程）：里面那一段走完，外面剩下的接着走，两段加起来。
    /// - **时刻不倒退**：拨 0 或负数不动；到期时间已经在过去的定时器当场触发，时刻留在原处。
    ///
    /// 回调是在拨钟的那个线程上同步跑的，期间别处的拨钟都等着——所以回调里不要同步地等另一个线程去拨钟。
    public func advance(by d: TimeSpan) {
        advancing.lock()
        defer { advancing.unlock() }
        lock.lock()
        // 记「还要走多久」而不是「走到几点」：回调里又拨过钟的话，这一处剩下的时长从新的时刻接着走。
        var remaining = max(0, d.nanos)
        while true {
            let horizon = current &+ remaining
            guard let next = pending.filter({ $0.due <= horizon }).min(by: { $0.due < $1.due }) else {
                break
            }
            if next.due > current {
                remaining -= next.due - current
                current = next.due
            }
            pending.removeAll { $0.id == next.id }
            lock.unlock()
            next.work()
            lock.lock()
        }
        current = current &+ remaining
        // 钟走过了：记号之后挂的闹钟「还剩多久」变了，等着某个时长的用例再看一遍。
        let woken = takeSatisfiedTimerWaitersLocked()
        lock.unlock()
        for waiter in woken { waiter.continuation.resume(returning: true) }
    }

    /// 进程被挂起一段时间、再醒来：读数**先**一口气拨过去，**再**把这时已经过了期的定时器一次触发（按到期的
    /// 先后；同一时刻到期的按挂上的先后）。
    ///
    /// 摆的是真机上的这一种挂起：设备醒着，只是我们的进程被系统冻住（切到别的 App、锁屏接电话）。系统的单调钟
    /// 这段时间照常走，进程醒来的那一刻，期限已过的定时器一起到点。和 `advance(by:)` 走同样长的一段比，差在
    /// 三处，都是被测代码看得见的：
    /// - **每个回调读到的都是醒来的时刻。** `advance` 是走到每只定时器的到期时刻停下来触发它，回调读到的是它
    ///   自己的到期时刻——拿「现在 − 开始」算过了多久的代码，`advance` 下看到 3 秒，真挂起醒来看到的是 60 秒。
    /// - **回调里续挂的定时器从醒来的时刻算起**，不在这一次里触发。「睡 1 秒、醒来做事、再睡 1 秒」的循环挂起
    ///   60 秒，醒来只做一次；`advance(by:)` 一脚走 60 秒的话它做几次没准（看它续挂得多快）。
    /// - **各自独立挂着的几只连着触发**，中间没有时间流过：3、6、9 秒三只挂起 10 秒，醒来三只一起到点。
    ///
    /// 到点的先后：这里按到期的先后一只一只触发。真机上过了期的定时器谁先谁后没有保证（各在各的队列上），
    /// 被测代码不该靠这个先后。
    ///
    /// **仿真设施自己挂的定时器（`scheduleForFixture`，用例里的「对端」）在这里和被测代码的一样处理**：过了期的
    /// 醒来时触发一次。这一点和真的不一样——真的对端没有被冻住，这段时间它照常一拍一拍做事（心跳发了好几个；
    /// 到了它的期限它已经把我们挂断了），只是我们没在读。要摆「对端这段时间做的事醒来时一起涌进来，和我们过期的
    /// 定时器谁先谁后」，光靠这只钟摆不出来：得连假链路一起把这段时间的数据压住、醒来再放。
    ///
    /// 另一种挂起——整机深睡（熄火下车、手机锁屏放兜里）——**不用它**：那时系统的单调钟是停的，定时器醒来还剩
    /// 原来那么久，走的只有墙上的钟。摆那种情形，这只钟一步都不拨，拨的是注入给被测代码的墙钟。
    ///
    /// ```swift
    /// let mark = clock.scheduledCount
    /// clock.suspendAndWake(for: .seconds(60))
    /// // 被叫醒的那位是另一个任务：它续挂的下一只（从醒来的时刻算起）要等它跑到才有
    /// let rearmed = await clock.newTimer(since: mark, lasting: .seconds(1))
    /// ```
    ///
    /// 时长为 0 或负数：读数不动，已经过期的照样触发。回调里再拨钟、别的线程同时拨钟，规矩和 `advance(by:)`
    /// 一样（一次只让一处拨；这一次连同它触发的回调做完，别处的才接着走）。
    public func suspendAndWake(for d: TimeSpan) {
        advancing.lock()
        defer { advancing.unlock() }
        lock.lock()
        current = current &+ max(0, d.nanos)
        lock.unlock()
        // 读数已经在醒来的时刻：过了期的一只一只触发，时刻不再动。回调里新挂的（时长为正）到期在这之后，留着。
        advance(by: TimeSpan(nanos: 0))
    }

    /// 本进程里此刻还活着的每一只虚拟时钟：读数，以及上面还挂着哪些定时器、各自多久之后到期。
    ///
    /// 给用例的等待超时用：等的事情没发生，是因为「慢」还是因为「卡在一个没人去拨的定时器上」，看这个
    /// 就分得清——钟上挂着被测代码的定时器而读数不动，就是后一种。
    ///
    /// 只列最近建的 `describedClocks` 只（按创建的先后编号，编号最大的是最近建的）：这一条用例自己的钟是最后
    /// 建的那一两只；一个测试进程跑到后面，前面的用例没放掉的钟能有几百只（量过：核心那个测试包跑到
    /// 第一千三百来条时活着 655 只），全列出来这一行就没法看了。更早的只说还有几只。
    public static func describeLiveClocks() -> String {
        let clocks = LiveClocks.shared.alive()
        guard !clocks.isEmpty else { return "此刻没有活着的虚拟时钟" }
        let shown = clocks.suffix(describedClocks)
        var text = shown.map { $0.describe() }.joined(separator: "；")
        if clocks.count > shown.count {
            text += "；更早建的还有 \(clocks.count - shown.count) 只活着（前面的用例没放掉的），没列"
        }
        return text
    }

    /// `describeLiveClocks` 列几只。
    static let describedClocks = 6

    private func describe() -> String {
        lock.lock()
        let now = current
        let own = pending.filter { !$0.fixture }.map { $0.due &- now }.sorted()
        let fixtures = pending.filter { $0.fixture }.map { $0.due &- now }.sorted()
        lock.unlock()
        func list(_ delays: [Int64]) -> String {
            let shown = delays.prefix(8).map { Self.seconds($0) + "后" }.joined(separator: "、")
            return delays.count > 8 ? shown + " 等 \(delays.count) 个" : shown
        }
        var text = "虚拟时钟 #\(serial) 读数 \(Self.seconds(now))，"
        text += own.isEmpty ? "被测代码没有挂定时器" : "被测代码挂着 \(own.count) 个定时器（\(list(own))）"
        if !fixtures.isEmpty { text += "，仿真设施挂着 \(fixtures.count) 个（\(list(fixtures))）" }
        return text
    }

    private static func seconds(_ nanos: Int64) -> String {
        let text = String(format: "%.3f", Double(nanos) / 1e9)
        return text + " 秒"
    }

    fileprivate func cancel(id: Int) {
        lock.lock()
        defer { lock.unlock() }
        pending.removeAll { $0.id == id }
    }

    private struct Handle: CancelToken {
        let clock: VirtualClock
        let id: Int
        func cancel() { clock.cancel(id: id) }
    }
}

/// 仿真设施自己计时用的钟：读数和 `base` 一样；`base` 是虚拟时钟时，经它挂的定时器（含
/// `sleep(for:)`）都是不计数的那一种（`VirtualClock.scheduleForFixture`），别的钟照常。
public struct FixtureClock: TimeSource {
    public let base: any TimeSource

    public init(_ base: any TimeSource) {
        // 已经包过的不再包一层。
        self.base = (base as? FixtureClock)?.base ?? base
    }

    public func now() -> Instant { base.now() }

    public func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
        if let virtual = base as? VirtualClock { return virtual.scheduleForFixture(after: after, work) }
        return base.schedule(after: after, work)
    }
}

/// 本进程里建过的虚拟时钟（弱引用），给 `VirtualClock.describeLiveClocks` 用。
private final class LiveClocks: @unchecked Sendable {
    static let shared = LiveClocks()

    private struct Entry {
        weak var clock: VirtualClock?
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var created = 0

    func nextSerial() -> Int {
        lock.withLock {
            created += 1
            return created
        }
    }

    func add(_ clock: VirtualClock) {
        lock.withLock {
            entries.removeAll { $0.clock == nil }
            entries.append(Entry(clock: clock))
        }
    }

    func alive() -> [VirtualClock] {
        lock.withLock { entries.compactMap(\.clock) }
    }
}
