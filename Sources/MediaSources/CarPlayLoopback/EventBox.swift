import BinaryPlist
import CarPlayCrypto
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation

/// 触点状态表（纯值类型）。
///
/// HID 数字化仪的每份报告都携带**全部槽位**的当前状态，所以必须记住每根手指最近的位置与按下状态；
/// 如果只上报当前事件那一根，另一根会被报成抬起，双指手势（地图捏合缩放/旋转）就断了。
///
/// **手指的编号不等于槽位**：宿给每根手指一个编号（车机触控屏的跟踪号、浏览器里第几个触点），描述符只声明了
/// `CarPlayHID.touchContacts` 个槽。编号不一定从 0 起、也不一定挨着——多指按下的先后乱了、硬件自己编的号，都会
/// 让唯一按着的那根手指带着 2 以上的编号来。所以这里按「此刻按着的是哪几根」给手指派槽：编号正好是个空槽就用它
/// （0、1 号手指照旧落在 0、1 号槽），不然用最小的空槽；抬起就把槽让出来。同时按着的超过槽数时，后来的那一根
/// 没处放，到它抬起为止都不理——半路有了空槽也不接它进来，那样手机看到的是凭空按下的一指。
struct TouchContactTable {
    struct Update: Equatable {
        /// 全槽位的 HID 报告。
        let report: Data
        /// 按下中的槽位位图（bit n = 槽 n）。
        let downMask: UInt8
        /// 本次只是已按下的手指在移动（没有任何按下/抬起跳变）。
        let pureMove: Bool
    }

    /// 至今的账（只有数）：按下过几根手指；其中编号和派到的槽不一样的几根；没处放、被晾在一边的几根。
    ///
    /// 另记两根手指**同时按着**的事：有过几回（从「按着的不到两根」变成「按着两根」算一回——先后点两下是 0，
    /// 捏合一次是 1），和两根都按着的时候来过几下移动（捏合、双指拖是几十上百；两指碰巧重叠一下是 0 或
    /// 个位数）。实车两指缩放没效果，记录里只有「按下过几根」，分不出是捏合过还是先后点了几下。
    /// 数的是进了这张表的触控事件，不是发给手机的报告份数：事件通道忙的时候排着的纯移动只留最新一份。
    ///
    /// 再记两指**相距多远**：两根同时按着的每一回，量刚都按着时和最后都还按着时两指的距离（报给手机的
    /// 像素）。差出两成以上（至少 `spanSlack` 个像素）的那一回算「远近变了」——捏合、张开是这样，双指一起
    /// 拖不是。实车两指还是不缩放，记录里有「同时按着 20 回、移动 489 下」，可说不出那是捏还是拖；
    /// 有了这两样，「手机收到的确实是一次捏合」就不用猜。`lastSpan` 是最近一回的那两个数。
    struct Tally: Equatable, Sendable {
        var fingers = 0
        var reseated = 0
        var turnedAway = 0
        var together = 0
        var togetherMoves = 0
        var spanChanged = 0
        var lastSpan: Span?
    }

    /// 两指同时按着的一回里，两指相距多远：刚都按着时、最后都还按着时。
    struct Span: Equatable, Sendable {
        var from: Int
        var to: Int

        /// 远近变了没有：差出起头那个距离的两成以上，且至少 `spanSlack` 个像素。
        var changed: Bool { abs(to - from) >= max(from / 5, TouchContactTable.spanSlack) }
    }

    /// 两指的距离差在这么多像素以内的不算变了：手指按着不动时触控屏报的坐标也会抖几个像素。
    static let spanSlack = 8

    private var contacts: [CarPlayHID.TouchContact?]
    /// 哪根手指（宿给的编号）此刻占着哪个槽。
    private var seats: [Int: Int] = [:]
    /// 按下的时候槽都占着、没处放的手指：到它抬起为止都不理。
    private var turnedAway: Set<Int> = []
    /// 正同时按着的这一回两指相距多远；没有两根同时按着时是 nil。
    private var span: Span?
    private(set) var tally = Tally()

    init(slots: Int = CarPlayHID.touchContacts) {
        contacts = Array(repeating: nil, count: slots)
    }

    /// 应用一次触控事件；`finger` 是宿给这根手指的编号。没东西可报时返回 nil：编号是负的；这根手指没处放
    /// （同时按着的已经占满了槽），包括它之后的移动和抬起。
    mutating func apply(finger: Int, x: UInt16, y: UInt16, phase: TouchEvent.Phase) -> Update? {
        guard finger >= 0 else { return nil }
        let down = phase == .began || phase == .moved
        var wasDown = false
        let wereTogether = downCount >= 2
        if let slot = seats[finger] {
            wasDown = contacts[slot]?.down ?? false
            contacts[slot] = CarPlayHID.TouchContact(slot: slot, x: x, y: y, down: down)
            if !down { seats[finger] = nil }
        } else if down {
            // 被晾着的那根在移动：照旧不理。它重新按下（上一次的抬起没传到）才再排一次。
            if phase == .moved, turnedAway.contains(finger) { return nil }
            guard let slot = freeSlot(preferring: finger) else {
                if turnedAway.insert(finger).inserted { tally.turnedAway += 1 }
                return nil
            }
            turnedAway.remove(finger)
            seats[finger] = slot
            tally.fingers += 1
            if slot != finger { tally.reseated += 1 }
            contacts[slot] = CarPlayHID.TouchContact(slot: slot, x: x, y: y, down: true)
        } else if turnedAway.remove(finger) != nil {
            // 被晾着的那根抬起了：手机从没见过它，没东西可报。
            return nil
        }
        let together = downCount >= 2
        if together, !wereTogether { tally.together += 1 }
        if together, wereTogether, phase == .moved, wasDown { tally.togetherMoves += 1 }
        if together, let apart = distanceBetweenTheTwoDown {
            span = Span(from: span?.from ?? apart, to: apart)
        } else {
            closeSpan()
        }
        // 走到这里还没占着槽的，是「没见过按下就抬起」的手指（按下发生在换通道之前）：照样报一份各槽此刻的
        // 状态——手机那头万一还当它按着，这一份让它松开。
        return Update(
            report: CarPlayHID.touchReport(contacts.compactMap { $0 }),
            downMask: downMask, pureMove: phase == .moved && wasDown)
    }

    /// 此刻按着几根。
    private var downCount: Int {
        var count = 0
        for contact in contacts where contact?.down == true { count += 1 }
        return count
    }

    /// 按着的头两根手指相距多少个像素（四舍五入）；按着的不到两根是 nil。
    private var distanceBetweenTheTwoDown: Int? {
        let down = contacts.compactMap { $0 }.filter(\.down)
        guard down.count >= 2 else { return nil }
        let dx = Double(down[0].x) - Double(down[1].x)
        let dy = Double(down[0].y) - Double(down[1].y)
        return Int((dx * dx + dy * dy).squareRoot().rounded())
    }

    /// 两根同时按着的这一回完了（抬起了一根、通道换了、喊停了）：把它两指的远近记进账里。
    private mutating func closeSpan() {
        guard let finished = span else { return }
        span = nil
        tally.lastSpan = finished
        if finished.changed { tally.spanChanged += 1 }
    }

    /// 按下中的槽位位图（bit n = 槽 n）。
    private var downMask: UInt8 {
        var mask: UInt8 = 0
        for (index, contact) in contacts.enumerated() where contact?.down == true {
            mask |= UInt8(1) << UInt8(index)
        }
        return mask
    }

    /// 给新按下的手指找个槽：编号正好是个空槽就用它，不然最小的空槽；都占着是 nil。
    private func freeSlot(preferring finger: Int) -> Int? {
        let taken = Set(seats.values)
        if contacts.indices.contains(finger), !taken.contains(finger) { return finger }
        return contacts.indices.first { !taken.contains($0) }
    }

    /// 通道换了、喊停了：手指都当没按着。账不清（它是这一次投屏的，见 `takeTally`）；两根正同时按着的
    /// 那一回到此为止，照样记进账里。
    mutating func reset() {
        closeSpan()
        contacts = Array(repeating: nil, count: contacts.count)
        seats = [:]
        turnedAway = []
    }

    /// 取走至今的账，从头再记。
    mutating func takeTally() -> Tally {
        defer { tally = Tally() }
        return tally
    }
}

/// 触控的账，放在不用进事件通道也读得到的地方：喊停的那条路上读它不必再等一次事件通道——那条路上多一处
/// 等待，先后就多一种（`ReceiverInterleaving`）。事件通道每应用一次触控就把最新的账抄一份到这里。
final class TouchTallyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tally = TouchContactTable.Tally()

    var current: TouchContactTable.Tally { lock.withLock { tally } }
    func set(_ tally: TouchContactTable.Tally) { lock.withLock { self.tally = tally } }
}

/// 发出去的每条命令是哪一类，按 CSeq 记着，等手机的应答来对：读事件通道的那一头看到一条不是 200 的应答时，
/// 说得出被拒的是哪一类命令（`carplay.receiver.eventChannel event=rejected`）。和 `TouchTallyBox` 一样放在
/// 不用进事件通道也读得到的地方——读应答的那条路上不多一处等待。只留最近发的 `capacity` 条：手机一直不答的话
/// 老的自己挤掉。CSeq 是整只 `EventBox` 一路往上数的，换了通道也不重号，所以对类别不用分是哪条通道上发的。
///
/// 另记一样：每条通道（按挂上的代次）上一共发了几条——收场那一笔的 `sent=`。这个数要分通道：旧通道的读循环
/// 走到收场时，新通道可能已经挂上、在发了。
final class SentCommandLedger: @unchecked Sendable {
    static let capacity = 64

    private let lock = NSLock()
    private var kinds: [Int: String] = [:]
    /// 第几次挂上的通道上发了几条。读循环收场时取走；没人来取的（用例里直接挂通道、不经读循环的）只留最近
    /// `capacity` 条通道的。
    private var counts: [Int: Int] = [:]

    /// 第 `cseq` 条命令编好了号、交给了第 `channel` 次挂上的那条通道去写。
    func sent(cseq: Int, kind: String, channel: Int) {
        lock.withLock {
            kinds[cseq] = kind
            kinds[cseq - Self.capacity] = nil
            counts[channel, default: 0] += 1
            if counts.count > Self.capacity, let oldest = counts.keys.min() { counts[oldest] = nil }
        }
    }

    /// 手机答了第 `cseq` 条：取出它是哪一类（取一次就没了）。不认得的号是 nil。
    func take(cseq: Int) -> String? { lock.withLock { kinds.removeValue(forKey: cseq) } }

    /// 第 `channel` 次挂上的那条通道上到这一刻一共发了几条（取一次就没了）。一条没发过是 0。
    ///
    /// 「发了」= 编了号、交给了写的那一头：写到一半断了的、发出去手机没来得及答的都算。所以它减去手机答的
    /// 条数，是到这一刻手机还没答的，不等于「手机没收到」。
    func takeCount(channel: Int) -> Int { lock.withLock { counts.removeValue(forKey: channel) ?? 0 } }

    /// 记进诊断的类别词：命令的 `type`；HID 报告再分是哪一个设备的。只出这几个固定的词，命令的内容不出去。
    static func kind(of plist: BinaryPlist.Value) -> String {
        guard case .dict(let command) = plist, case .string(let type)? = command["type"] else {
            return "other"
        }
        switch type {
        case "hidSendReport":
            guard case .string(let device)? = command["uuid"] else { return "hid.other" }
            switch device {
            case CarPlayHID.touchUUID: return "hid.touch"
            case CarPlayHID.knobUUID: return "hid.knob"
            case CarPlayHID.mediaUUID: return "hid.media"
            default: return "hid.other"
            }
        case "setNightMode": return "nightMode"
        case "forceKeyFrame": return "keyframe"
        case "requestSiri": return "siri"
        case "changeModes": return "modes"
        default: return "other"
        }
    }
}

/// 加密事件通道：接收端主动给 iPhone 发 `POST /command`（HID 上报/关键帧请求/夜间模式）。
///
/// **保序**：HAP 帧的 nonce 是逐帧递增的计数器，对端按到达次序解密，所以「加密次序」必须等于
/// 「上线次序」；一旦两帧颠倒，对端解密失败，通道从此作废（表现为触控/按键失灵直到重连）。
/// 因此命令先进一条保序队列，由唯一的写任务逐条「加密 → 发完 → 下一条」；
/// 不能为每条命令各起一个任务去发——并发任务之间的发送次序没有保证。
///
/// **低延迟**：链路卡顿时写任务阻塞在发送上，新命令在队列里等。此时只是手指移动的触控报告
/// 只保留最新一份（每份报告都是全量状态，中间位置没有价值），按下/抬起等跳变一条不丢；
/// 链路恢复后手机直接拿到当前位置，而不是把过期轨迹重放一遍。
/// 高频流量（滑动、关键帧请求）都会被合并，队列里能累积的只有人手速率的离散操作，
/// 所以不设条数上限；对端彻底不读的情况由会话级的判活去处理，而不是在这里按条数猜。
///
/// **换通道那一下丢得掉的**：手机把旧的事件连接关了、这边还没读到「到头了」的那一小段里送来的命令，是往
/// 旧连接上发的——发出去不报错，但没人收，这里看不出来。昼夜不怕（新通道的开场会再说一遍），要关键帧不怕
/// （没等来会接着要）；一下触控、一次按键就丢了，和手指按在一块正在换画面的屏幕上一样，得再按一次。
/// 不为这个攒一份「没收到应答的命令」等新通道来了重放：迟到的触控落在已经换了的画面上，比丢了更糟。
/// 随机场景用例撞到过这个窗口（`CarPlayRandomScenarioTests`），所以它换完通道等到新开场才接着送。
actor EventBox {
    enum Coalescing: Equatable {
        case none
        /// 队尾恰是同 key 的命令时原地替换，只留最新（纯移动的触控报告、昼夜状态）。
        case replaceLast(String)
        /// 队列里已有同 key 的命令时丢弃本条（幂等请求，如要关键帧）。
        case unique(String)
    }

    private struct Pending {
        var body: Data
        var key: String?
        /// 入队时刻（有注入时钟时）；用于通道就绪时丢弃过期命令。
        var queuedAt: Instant?
        /// 整条报文已经写好（对手机请求的应答）：原样加密发出，不套 `POST /command`、不占我们的 CSeq。
        var raw = false
        /// 这条命令是哪一类（`SentCommandLedger.kind(of:)`）：发出去时连同 CSeq 记一笔，手机拒了的话说得出是哪一类。
        var kind = "other"
        /// 这一条说的是昼夜。换通道时没发完的不带过去：新通道的开场说的就是最新的昼夜，带过去手机会连着
        /// 收到两条。
        var saysNightMode = false
    }

    /// 通道建好前排队的命令最多保留这么久、这么多条：只为跨过「画面已走、通道差几十毫秒才建好」
    /// 的短窗口，很久以前的操作不该在连上那一刻被回放。
    static let pendingLifetime = TimeSpan.seconds(3)
    static let maxPending = 64

    private var pending: [Pending] = []
    private var wake: AsyncStream<Void>.Continuation?
    private var writer: Task<Void, Never>?
    private var transport: (any Transport)?
    private var generation = 0
    private var cseq = 0
    private var touches = TouchContactTable()
    /// 这一次投屏触控的账（见 `TouchContactTable.Tally`）：喊停时记一笔用，读它不用等。
    nonisolated let touchTallies = TouchTallyBox()
    /// 发出去的命令各是哪一类（见 `SentCommandLedger`）：读应答的那一头拿 CSeq 来对，读它不用等。
    nonisolated let sentCommands = SentCommandLedger()
    /// 可选单调钟：给排队命令打时间戳以判过期；不注入则不按时间过期（仍受条数上限约束）。
    private var clock: (any TimeSource)?
    /// `close()` 之后到下一次 `open()` 之前：不接通道，也不收命令。
    private var closed = false
    /// 至今挂上过的连接里最晚到的那条的到达序号（接听台给的号，越晚到越大）。
    private var newestArrival = 0
    /// 现在挂着的那条连接归第几通电话（挂的时候说了才有）。没挂着连接时这个数没有意义，不看它。
    private var attachedCall: Int?
    /// 车机那头最近一次报来的昼夜；没人报过就是白天。这是「现在是什么样」，不是一条要补发的操作：
    /// 喊停、重新启动都不清——下一位接收端不报昼夜的话，最后知道的那个比瞎猜强。
    private var night: Bool
    /// 车机那头此刻是不是把主声音拿着（见 `setMainAudioTaken`）。和昼夜一样是「现在是什么样」：每条事件通道
    /// 挂上来说一遍——新的一通里手机那头的模式是从 `GET /info` 那份初始值起的，不说它就照放。每次启动从
    /// 「没拿着」起（`open()`）。
    private var mainAudioTaken = false

    /// - Parameter initialNightMode: 启动时已知的昼夜状态（深色 / 夜间为 true）；已配对手机若在启动完成前就
    ///   抢先连上事件通道，开场首包直接按此值发送，避免深色模式下先闪一下白天。
    init(initialNightMode: Bool = false) {
        self.night = initialNightMode
    }

    /// 注入单调钟（用于「通道就绪前排队命令」的过期判定）。须在 attach 前调用。
    func setClock(_ clock: any TimeSource) {
        self.clock = clock
    }

    deinit {
        // 没走 close() 就被释放时，也要让写任务退出，不留下永远挂起的任务。
        wake?.finish()
        writer?.cancel()
    }

    /// 内容源启动时调：上一次 `close()` 之后重新放行。到达序号从头算（每次启动是一张新的接听台）。
    func open() {
        closed = false
        newestArrival = 0
        mainAudioTaken = false
        // 触控的账一次投屏一本。
        _ = touches.takeTally()
        touchTallies.set(touches.tally)
    }

    /// 挂上一条事件连接（换掉原来挂着的那条）。返回这一次挂接的代次：之后这条连接读到头了、要在上面回应答，
    /// 都凭它来说——已经被换掉的旧连接说的话不算数。喊停之后才到的连接当场关掉，返回 nil。
    ///
    /// - Parameter arrival: 这条连接的到达序号（越晚到越大）。给了的话，比已经挂上过的还早到的连接不挂、
    ///   当场关掉、返回 nil：它已经被后来的顶掉了，只是走到这一步走得慢，挂上去会把新的那条顶下来。
    /// - Parameter call: 这条连接归第几通电话。给了的话，来摘通道的（`callTookOver` / `callEnded`）认得出
    ///   它是不是比要摘的那一通新。
    @discardableResult
    func attach(
        transport: any Transport, cipher: HAPSecureSession, arrival: Int? = nil, call: Int? = nil
    ) async -> Int? {
        // 已经喊停了才到的连接（喊停和「事件连接刚接进来」撞在一起）：当场关掉。
        // 挂上去的话，喊停那一头已经关完走了，不会再有人来关它。
        guard !closed else {
            await transport.close()
            return nil
        }
        if let arrival {
            guard arrival > newestArrival else {
                await transport.close()
                return nil
            }
            newestArrival = arrival
        }
        // 通道建好前排队的命令：先捕获，detach 会清空；建好后把未过期的按序补发。
        let buffered = pending
        let attachNow = clock?.now()
        let previous = detach()
        generation += 1
        let current = generation
        // 只需「有活可干」这一个信号，多次唤醒合并成一次。
        let (wakeups, continuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        self.transport = transport
        attachedCall = call
        wake = continuation
        writer = Task { [weak self] in
            for await _ in wakeups {
                while let message = await self?.dequeue(generation: current) {
                    ReceiverInterleaving.at(.commandDequeued)
                    // 超长消息在加密前就被拒（不消耗 nonce），丢这一条即可，通道不受影响。
                    guard let frame = try? cipher.encrypt(message) else { continue }
                    guard (try? await transport.send(frame)) != nil else {
                        await self?.channelBroke(generation: current)
                        return
                    }
                    ReceiverInterleaving.at(.commandSent)
                }
            }
        }
        // 每条事件通道挂上来，第一条命令是此刻的昼夜：手机这一通的界面按它定深浅色。参考实现每次会话都在
        // 事件口一连上就发这一条，真手机的日志里每一份都有、排在手机问 `/info` 之前。
        // 手机等不等它没有依据；向已知能用的看齐。
        if let body = try? BinaryPlist.serialize(Self.nightModeCommand(night)) {
            pending.append(
                Pending(body: body, key: nil, queuedAt: attachNow, kind: "nightMode", saysNightMode: true))
        }
        // 车机那头正把主声音拿着：这条新通道上也说一遍，排在昼夜后面。
        if mainAudioTaken, let body = try? BinaryPlist.serialize(CarPlayModes.takeMainAudio()) {
            pending.append(Pending(body: body, key: nil, queuedAt: attachNow, kind: "modes"))
        }
        // 按序补发：过期的（排队超过 pendingLifetime）不回放；上一条通道没发完的昼夜不带过来（开场已经说了）。
        for item in buffered where !item.saysNightMode {
            if let attachNow, let queuedAt = item.queuedAt,
                attachNow.nanos - queuedAt.nanos > Self.pendingLifetime.nanos
            {
                continue
            }
            pending.append(item)
        }
        if !pending.isEmpty { wake?.yield(()) }
        ReceiverInterleaving.at(.eventBoxSwapped)
        await previous?.close()
        return current
    }

    /// 第 `call` 通电话顶上来了（它的控制连接验证通过）：它之前各通的事件通道摘掉。
    func callTookOver(_ call: Int) async {
        await hangUp(callsUpTo: call - 1)
    }

    /// 第 `call` 通电话结束了（它的控制连接走到头）：它的事件通道摘掉。
    func callEnded(_ call: Int) async {
        await hangUp(callsUpTo: call)
    }

    /// 第 `call` 通电话和它之前的都不在了：摘掉挂在它们名下的事件通道、关掉连接，手指状态和没发完的命令
    /// 清掉。之后来的命令照「通道还没建好」排队，下一通的事件连接挂上来时补发没过期的。本来就没挂着通道时
    /// 什么都不动——排着队等第一条通道的命令留着。
    ///
    /// **挂着的是更新的一通的通道时不动。** 来摘的是控制连接自己的任务，从「这一通被顶掉了 / 结束了」到
    /// 「来摘通道」之间隔着挂起点；这段工夫里新的一通可能已经验证完、它的事件连接也挂上了。不认是哪一通的
    /// 话，晚到的这一下摘掉的是新一通的通道——触控、按键、要关键帧从此都发不出去，而且没有任何报错，
    /// 直到下一次重连。挂的时候没说归哪一通的（`attach` 的 `call` 没给），照旧一律摘。
    private func hangUp(callsUpTo call: Int) async {
        guard transport != nil else { return }
        if let attachedCall, attachedCall > call { return }
        let dropped = detach()
        ReceiverInterleaving.at(.eventBoxDetached)
        await dropped?.close()
    }

    /// 第 `generation` 次挂上的那条连接读到头了（手机关了事件通道）：摘掉它。已经被换掉的不算。
    func channelEnded(generation: Int) async {
        await channelBroke(generation: generation)
    }

    /// 在第 `generation` 次挂上的那条连接上回一条写好的报文（对手机发来的请求的应答）。和命令走同一条
    /// 保序队列——加密次序必须等于上线次序。那条连接已经被换掉时丢弃。
    func reply(_ message: Data, generation: Int) {
        guard !closed, generation == self.generation, wake != nil else { return }
        pending.append(Pending(body: message, key: nil, queuedAt: clock?.now(), raw: true))
        wake?.yield(())
    }

    /// 命令入队。通道尚未建立时先排队（与画面流互不等待），attach 时按序补发未过期的；
    /// 队列只在条数超限时丢最旧。`wake` 为空（未 attach）时只排队、不唤醒写任务。
    func sendCommand(_ plist: BinaryPlist.Value, coalescing: Coalescing = .none) {
        // 喊停之后来的命令直接丢：留着的话会在下一次启动、通道建好时被回放。
        guard !closed, let body = try? BinaryPlist.serialize(plist) else { return }
        let now = clock?.now()
        let kind = SentCommandLedger.kind(of: plist)
        switch coalescing {
        case .none:
            pending.append(Pending(body: body, key: nil, queuedAt: now, kind: kind))
        case .replaceLast(let key):
            if let last = pending.indices.last, pending[last].key == key {
                pending[last].body = body
                pending[last].queuedAt = now
                return
            }
            pending.append(Pending(body: body, key: key, queuedAt: now, kind: kind))
        case .unique(let key):
            if pending.contains(where: { $0.key == key }) { return }
            pending.append(Pending(body: body, key: key, queuedAt: now, kind: kind))
        }
        // 仅在未 attach（无通道可消费）时限制积压条数——避免手机连上前命令无界堆积；
        // attach 之后由单写任务持续排空，不在这里丢命令（否则一口气来 300 条会被截掉）。
        if wake == nil, pending.count > Self.maxPending {
            pending.removeFirst(pending.count - Self.maxPending)
        }
        wake?.yield(())
    }

    /// 车机那头的昼夜变了。记下最新的；事件通道挂着就马上告诉手机（一次切换一条，不合并：昼夜是低频的离散
    /// 切换，每一次都发才守得住「下发的先后 = 到达的先后」）。通道没挂着时**不排队**：下一条通道挂上来，
    /// 第一条命令发的就是记下的这个最新值——排了队的话手机会连着收到两条。
    func setNightMode(_ night: Bool) {
        self.night = night
        guard !closed, wake != nil, let body = try? BinaryPlist.serialize(Self.nightModeCommand(night))
        else { return }
        pending.append(
            Pending(body: body, key: nil, queuedAt: clock?.now(), kind: "nightMode", saysNightMode: true))
        wake?.yield(())
    }

    /// 车机那头把主声音拿走了（它自己别的音源要出声）/ 不拿着了。记下最新的；事件通道挂着就马上告诉手机
    /// （`CarPlayModes`：拿走，或者放回去），没挂着时不排队——拿着的话下一条通道挂上来会说。和上一次一样的
    /// 不重复说。
    ///
    /// - Parameter givingBack: 不拿着了的时候要不要向手机发「放回去」。手机自己已经把主声音要回去了的
    ///   （它发来 `modesChanged` 说的），不用再发。
    func setMainAudioTaken(_ taken: Bool, givingBack: Bool = true) {
        guard taken != mainAudioTaken else { return }
        mainAudioTaken = taken
        guard !closed, wake != nil, taken || givingBack else { return }
        let command = taken ? CarPlayModes.takeMainAudio() : CarPlayModes.untakeMainAudio()
        guard let body = try? BinaryPlist.serialize(command) else { return }
        pending.append(Pending(body: body, key: nil, queuedAt: clock?.now(), kind: "modes"))
        wake?.yield(())
    }

    static func nightModeCommand(_ night: Bool) -> BinaryPlist.Value {
        .dict(["type": .string("setNightMode"), "params": .dict(["nightMode": .bool(night)])])
    }

    /// 触控事件 → 全槽位 HID 报告。`width`/`height` 是 iPhone 侧 CarPlay 画面的像素尺寸。
    func sendTouch(_ touch: TouchEvent, uuid: String, width: Int, height: Int) {
        guard !closed else { return }
        let x = CarPlayHID.coordinate(touch.point.x, extent: width)
        let y = CarPlayHID.coordinate(touch.point.y, extent: height)
        let update = touches.apply(finger: touch.pointerID, x: x, y: y, phase: touch.phase)
        touchTallies.set(touches.tally)
        guard let update else { return }
        sendCommand(
            .dict([
                "type": .string("hidSendReport"),
                "uuid": .string(uuid),
                "hidReport": .data(update.report),
            ]),
            coalescing: update.pureMove ? .replaceLast("touch-move:\(update.downMask)") : .none)
    }

    /// 喊停：关掉通道。之后到下一次 `open()` 之前，再来的连接当场关掉、再来的命令丢掉。
    func close() async {
        closed = true
        let dropped = detach()
        ReceiverInterleaving.at(.eventBoxDetached)
        await dropped?.close()
    }

    /// 待发命令数（诊断/测试用）。
    var pendingCount: Int { pending.count }

    // MARK: - 私有

    /// 写任务取下一条：出队时才编 CSeq，保证线上 CSeq 连续（被合并掉的命令不占号）。
    private func dequeue(generation: Int) -> Data? {
        guard generation == self.generation, wake != nil, !pending.isEmpty else { return nil }
        let next = pending.removeFirst()
        if next.raw { return next.body }
        let body = next.body
        cseq += 1
        sentCommands.sent(cseq: cseq, kind: next.kind, channel: generation)
        let header = Data(
            ("POST /command RTSP/1.0\r\nContent-Type: application/x-apple-binary-plist\r\n"
                + "Content-Length: \(body.count)\r\nCSeq: \(cseq)\r\n\r\n").utf8)
        // 预留 header+body，一次分配后追加，不再 `Data + body` 多拷一次 body。
        var frame = Data(capacity: header.count + body.count)
        frame.append(header)
        frame.append(body)
        return frame
    }

    private func channelBroke(generation: Int) async {
        guard generation == self.generation else { return }
        let dropped = detach()
        ReceiverInterleaving.at(.eventBoxDetached)
        await dropped?.close()
    }

    /// 同步摘除当前通道的全部状态（不跨 await，避免 actor 重入时新旧状态交错），
    /// 返回待关闭的旧连接。
    private func detach() -> (any Transport)? {
        wake?.finish()
        wake = nil
        writer?.cancel()
        writer = nil
        pending.removeAll()
        touches.reset()
        // 两指正同时按着的那一回到这里算完了（见 `TouchContactTable.reset`）：账变了，抄一份出去。
        touchTallies.set(touches.tally)
        defer { transport = nil }
        return transport
    }
}
