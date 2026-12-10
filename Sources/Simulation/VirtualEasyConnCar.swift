import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation

/// 忠实于真实流程的虚拟亿连车机：监听邀请 → 反向连接手机三端口 → 跑握手 → 拉帧 → 回传触控。
/// 捕获车机收到的「正在播放」信息（供测试断言）。
public actor NowPlayingRecorder {
    public private(set) var infos: [NowPlayingInfo] = []
    func record(_ info: NowPlayingInfo) { infos.append(info) }
    func attachCover(format: Int, data: Data) {
        guard !infos.isEmpty else { return }
        infos[infos.count - 1].coverFormat = format
        infos[infos.count - 1].coverData = data
    }
    public func count() -> Int { infos.count }
}

/// 车机镜像会话里可供断言的观测量。
public actor MirrorObservations {
    /// 手机在 0x11 里应答的码流尺寸（车机据此开解码器、校验首帧、摆放视图）。
    public private(set) var repliedSize: (width: Int, height: Int)?
    /// 车机镜像视图的像素尺寸（触控坐标空间）。
    public private(set) var viewSize: (width: Int, height: Int)?
    /// 镜像视图在屏区里的留边偏移。车机发触控时会把它多减一次（见 `VirtualEasyConnCar.layoutView`）。
    public private(set) var viewOffset: (x: Int, y: Int)?
    /// 被首帧尺寸校验丢掉的帧数。
    public private(set) var rejectedFrames = 0
    /// 车机按邀请里的 `phoneType` 判定的传输类型（iOS WiFi App vs 安卓 WiFi）。
    public private(set) var transportClass: EasyConnInvite.TransportClass?
    /// 车机已把本次会话要回传的东西（默认那一组，或脚本里的触控）全部发出。
    /// 置位之后车机不会再主动发任何报文，用例可据此核「它一共发了什么」。
    public private(set) var repliesSent = false
    /// 车机应答过的邀请数（每个邀请都回 `{"status":true}`）。
    public private(set) var invitesAnswered = 0
    /// 其中应答了却没有执行（不反连）的邀请数。只有开了 `disconnectSettleTime` 才会不为 0。
    /// 和 `invitesAnswered` 一样是在发应答之前记的：对端拿到应答时，这个数已经是新的。
    public private(set) var invitesIgnored = 0
    /// 握手之后手机在业务口第一条（C2P）上发来的、不是车机任何请求的回包的报文（按到达次序记命令字）。
    /// 应当一直是空的：真车的这条通道由车机发起、严格一问一答，手机多发一个包，车机此后读到的回包就
    /// 全部错一位——实测里连实体返回键的回包都因此读错。
    public private(set) var unsolicitedC2P: [UInt32] = []
    /// 车机已经把 C2P 读到头（对端关了它）。置位之后 `unsolicitedC2P` 不会再变。
    /// 置位时车机已经动手收尾了：发现断开后要先等一段的（`disconnectSettleTime`），那个定时器已经在钟上，
    /// 用例等到它就可以拨钟；不等的，各条连接已经关了。
    public private(set) var c2pEnded = false
    /// 司机在车机上切到了别的界面（`goToBackground()`）之后，车机应用又被手机拉回前台的次数：
    /// 这期间手机发来了邀请。真接收端上实测，邀请会把车机的投屏应用拉回前台、把司机从别的界面踢回来。
    /// 应当一直是 0。
    public private(set) var foregroundHijacks = 0
    /// 手机应答了的 C2P 心跳个数（开了 `heartbeatInterval` 才有）。到点该发的个数看
    /// `VirtualEasyConnCar.heartbeatsDue`。
    public private(set) var heartbeatsAnswered = 0
    /// 手机应答了的控制口心跳个数（开了 `controlHeartbeatInterval` 才有；握手里的那一次不算）。
    public private(set) var controlHeartbeatsAnswered = 0
    /// 手机在业务口第二条（P2C）上发来的心跳（`0x70000000`）个数，不管车机答没答。
    public private(set) var p2cHeartbeatsReceived = 0
    /// 车机因为「没有激活」把会话拆掉的次数（`license: .notActivated`、手机对授权校验回了「不支持」
    /// 才会有）。
    public private(set) var notActivatedTeardowns = 0
    /// 画面的口被手机关掉之后，车机没有拆会话、只把画面两条口重新连了一遍的次数（开了
    /// `mirrorRebuildDelay`、手机在握手里又要了这种做法才会有）。动手那一刻就记，连没连上另看。
    public private(set) var mirrorRebuilds = 0
    /// 其中车机已经处理完的个数：应答发出去了；或者被拨成不应答（`setAnswersP2CHeartbeats(false)`），
    /// 决定不答。用例拨钟之前等它到数，再调 `syncP2C()`。
    public private(set) var p2cHeartbeatsSettled = 0
    /// 手机在业务口第二条（P2C）上发来的、车机不认得的命令（按到达次序记命令字）。车机只认偶数请求号，
    /// 其余一律回 `0x80000010`——比如把回执号（奇数）当请求号发过去。应当一直是空的。
    public private(set) var unsupportedP2C: [UInt32] = []
    /// 收到的 AudioStart 个数。车机永久失去声音焦点之后，要再来一个才会重新出声。
    public private(set) var audioStarts = 0
    /// 收到的「请车机切到蓝牙音频」（P2C `0x20210`）记录：每一条里的 `sendPlayEvent`（读不出时为 nil）。
    public private(set) var bluetoothAudioAcquires: [Bool?] = []
    /// 车机请手机停止投屏（C2P `0x106F0`，`VirtualEasyConnCar.requestStop`）时手机每一次应答的命令号：
    /// `0x106F1` 是照办，`0x80000010` 是「不支持」。
    public private(set) var stopRequestAnswers: [UInt32] = []
    /// 收到的每一个 AudioStart 声明的是什么（哪种声音类型、采样率、声道数），按到达次序。车机认没认另看
    /// `audioStartsRefused`。
    public private(set) var audioStartLog: [EasyConnAudio.StartConfig] = []
    /// 车机没认的 AudioStart 个数：这种声音类型的播放器开着，没先收到 AudioStop 就又来一个格式不一样的。
    /// 在一版真接收端上见到这时新的一路被拒（实测），播放器不换、之后的数据照旧格式放导致变调是推出来的。
    /// 应当一直是 0。
    public private(set) var audioStartsRefused = 0
    /// 到了车机、但没放出来的声音数据包数（没进 `recorder`）：它这种声音类型的播放器没开（没声明过、
    /// 被叫停了、永久失去了焦点），或者静着音。
    public private(set) var audioPacketsDiscarded = 0
    /// 收到的 AudioStop 个数。
    public private(set) var audioStops = 0
    /// 手机每请一次录车机的麦克风记一项：请的采样率。
    public private(set) var microphoneRequests: [Int] = []
    /// 手机请停录的次数。
    public private(set) var microphoneStops = 0
    /// 开录、停录按到达的先后：`start 16000` / `stop`。
    public private(set) var microphoneCommands: [String] = []
    /// 已经发给手机的麦克风声音包数。等「车机的包都发完了」要看它——只看「请过了、没有没回执的」的话，
    /// 请求刚记下、头一包还没发的那一下也是这个样子。
    public private(set) var microphonePacketsSent = 0
    /// 车机别的音源（收音机之类）正占着声音时，手机发来 AudioStart 把它打断的次数。
    /// 真接收端上实测：这时来的 AudioStart 会让车机立刻重新申请声音焦点，正在放的那一方被打断——
    /// 不管是同一条会话里重发的、自动重连后新会话发的，还是第一次投屏发的。
    public private(set) var audioFocusSteals = 0
    /// 车机别的音源正占着声音时，手机发来音乐以外那几种（播报、语音、对讲）的 AudioStart 的次数：别的音源
    /// 只是被压低或者暂停一下，没被顶掉（播报那一种测试台上量过，见 `CarAudio.started`）。
    public private(set) var audioDucksOfOtherSource = 0
    /// 视频这一路按先后发生的事，给「尺寸对不对」的用例用：
    /// 「应答 宽×高」——车机收到手机对视频配置的应答（每条会话开头一次，会话中途改尺寸再来一次）；
    /// 「关键帧 宽×高」——到了一帧带参数集的画面，后面是参数集里写的编码尺寸（按车机首帧校验的算法算）；
    /// 「帧」——到了一帧不带参数集的画面。被首帧校验拒掉的帧也记在里面。
    ///
    /// 一帧记上来的时候，它的首帧校验已经做完、被拒的那一笔（`rejectedFrames`）也已经记了：两样是同一步
    /// 记的（`noteFrame`）。用例等到「时间线上有这一帧」就可以接着让车机换尺寸、切走、重建画面。
    public private(set) var videoTimeline: [String] = []

    func setSizes(
        replied: (width: Int, height: Int), view: (width: Int, height: Int), offset: (x: Int, y: Int)
    ) {
        repliedSize = replied
        viewSize = view
        viewOffset = offset
    }
    /// 视频口上到了一帧，校验做完了：记进时间线；被首帧校验拒掉的同一步里记一笔。
    func noteFrame(_ entry: String, rejected: Bool) {
        videoTimeline.append(entry)
        if rejected { rejectedFrames += 1 }
    }
    func setTransportClass(_ value: EasyConnInvite.TransportClass) { transportClass = value }
    func markRepliesSent() { repliesSent = true }
    func countAnsweredInvite() { invitesAnswered += 1 }
    func countIgnoredInvite() { invitesIgnored += 1 }
    func recordUnsolicitedC2P(_ command: UInt32) { unsolicitedC2P.append(command) }
    func recordUnsupportedP2C(_ command: UInt32) { unsupportedP2C.append(command) }
    func countForegroundHijack() { foregroundHijacks += 1 }
    func countHeartbeatAnswered() { heartbeatsAnswered += 1 }
    func countControlHeartbeatAnswered() { controlHeartbeatsAnswered += 1 }
    func countMirrorRebuild() { mirrorRebuilds += 1 }
    func countNotActivatedTeardown() { notActivatedTeardowns += 1 }
    func countP2CHeartbeatSettled() { p2cHeartbeatsSettled += 1 }
    func countP2CHeartbeat() { p2cHeartbeatsReceived += 1 }
    func markC2PEnded() { c2pEnded = true }
    func countAudioStart() { audioStarts += 1 }
    func logAudioStart(_ config: EasyConnAudio.StartConfig, accepted: Bool) {
        audioStartLog.append(config)
        if !accepted { audioStartsRefused += 1 }
    }
    func countDiscardedAudio() { audioPacketsDiscarded += 1 }
    func countAudioStop() { audioStops += 1 }
    func recordBluetoothAudioAcquire(sendPlayEvent: Bool?) {
        bluetoothAudioAcquires.append(sendPlayEvent)
    }
    func recordStopRequestAnswer(_ command: UInt32) { stopRequestAnswers.append(command) }
    func noteMicrophoneRequest(sampleRate: Int) {
        microphoneRequests.append(sampleRate)
        microphoneCommands.append("start \(sampleRate)")
    }
    func countMicrophoneStop() {
        microphoneStops += 1
        microphoneCommands.append("stop")
    }
    func countMicrophonePacket() { microphonePacketsSent += 1 }
    func countAudioFocusSteal() { audioFocusSteals += 1 }
    func countAudioDuckOfOtherSource() { audioDucksOfOtherSource += 1 }
    func logVideo(_ entry: String) { videoTimeline.append(entry) }
}

/// 一条会话里车机的画面布局：屏区（它向手机要的尺寸）、手机应答的码流尺寸，以及据此摆出的视图。
private actor MirrorLayout {
    private var area: (width: Int, height: Int)
    private var replied: (width: Int, height: Int)
    /// 会话中途改了尺寸、手机也应答了，但新尺寸的画面还没到：到了再换。
    private var pending: (area: (width: Int, height: Int), replied: (width: Int, height: Int))?
    /// 最近到的那个带参数集的关键帧写的编码尺寸：屏上现在是这个尺寸的画面。
    private var onScreen: (width: Int, height: Int)?
    /// 画面这是第几次打开（会话开头那一次是 0，车机每重新走一遍视频配置加一）。上面几样都是这一次的。
    private var opening = 0

    init(area: (width: Int, height: Int), replied: (width: Int, height: Int)) {
        self.area = area
        self.replied = replied
    }

    var repliedSize: (width: Int, height: Int) { replied }

    /// 会话开头手机应答了码流尺寸。返回这是画面第几次打开（见 `frameArrived`）。
    func negotiated(replied: (width: Int, height: Int)) -> Int {
        self.replied = replied
        return opening
    }

    /// 车机应用回到前台、重新走了一遍视频配置：播放器是新建的，布局当场按这次的屏区和应答来。
    /// 返回这是画面第几次打开。
    func reopened(area: (width: Int, height: Int), replied: (width: Int, height: Int)) -> Int {
        self.area = area
        self.replied = replied
        pending = nil
        onScreen = nil
        opening += 1
        return opening
    }

    /// 视频口上到的一帧，播放器怎么处置。
    struct Arrival {
        /// 这一帧让布局换成了等着的新尺寸：换完之后的应答尺寸和显示区。
        var switched:
            (replied: (width: Int, height: Int), view: (width: Int, height: Int, offsetX: Int, offsetY: Int))?
        /// 首帧校验没过（只在要求校验时才可能）。
        var rejected = false
    }

    /// 第 `opening` 次打开的那条视频连接上到了一帧：带参数集的先看要不要换布局（`coded` 是它写的编码
    /// 尺寸），`checking` 为真再做首帧校验——**照这一次打开时应答的尺寸核**。一步做完，中间不让别的事插进来。
    ///
    /// 画面这之后又重新打开过的话返回 nil：这一帧属于已经不在的那个播放器，不换布局、不核。真车机每条
    /// 视频连接有自己的播放器，不会拿后来才协商出来的尺寸去核早先连接上到的帧；这里读帧的任务和重新
    /// 打开画面的任务是两个，原来「读到帧」和「核它」之间能插进一次重新打开，核的时候拿到的已经是新
    /// 尺寸，旧尺寸的关键帧被错拒。
    func frameArrived(
        _ body: Data, coded: (width: Int, height: Int)?, checking: Bool, opening: Int
    ) -> Arrival? {
        guard opening == self.opening else { return nil }
        var arrival = Arrival()
        if let coded, keyframeArrived(codedWidth: coded.width, codedHeight: coded.height) {
            arrival.switched = (replied, view)
        }
        if checking {
            arrival.rejected = !EasyConnFirstFrameCheck.accepts(
                firstFrame: body, repliedWidth: replied.width, repliedHeight: replied.height)
        }
        return arrival
    }

    var view: (width: Int, height: Int, offsetX: Int, offsetY: Int) {
        VirtualEasyConnCar.layoutView(
            areaWidth: area.width, areaHeight: area.height, mirrorWidth: replied.width,
            mirrorHeight: replied.height)
    }

    /// 会话中途改了尺寸、手机应答了。屏上已经是应答的那个尺寸的画面（码流尺寸没变；或者新尺寸的
    /// 关键帧在视频口上先到了一步——应答和画面走的是两条连接，谁先被处理说不准）就当场换布局，
    /// 返回 true；否则等那个尺寸的关键帧到了再换。
    func reconfigured(area: (width: Int, height: Int), replied: (width: Int, height: Int)) -> Bool {
        if let onScreen, onScreen == replied {
            self.area = area
            self.replied = replied
            pending = nil
            return true
        }
        pending = (area, replied)
        return false
    }

    /// 到了一帧带参数集的画面。正是在等的新尺寸的话，从这一帧起换布局，返回 true。
    private func keyframeArrived(codedWidth: Int, codedHeight: Int) -> Bool {
        onScreen = (codedWidth, codedHeight)
        guard let next = pending, next.replied.width == codedWidth, next.replied.height == codedHeight
        else { return false }
        area = next.area
        replied = next.replied
        pending = nil
        return true
    }
}

/// 握手之后控制口上手机发来的应答（对会话中途那次视频配置的 0x11）。
private actor ControlReplies {
    private var buffered: [EasyConnFraming.Packet] = []
    private var waiter: CheckedContinuation<EasyConnFraming.Packet?, Never>?
    private var closed = false

    func deliver(_ packet: EasyConnFraming.Packet) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: packet)
        } else {
            buffered.append(packet)
        }
    }

    /// 下一个应答；连接先断了返回 nil。
    func next() async -> EasyConnFraming.Packet? {
        if !buffered.isEmpty { return buffered.removeFirst() }
        if closed { return nil }
        return await withCheckedContinuation { waiter = $0 }
    }

    func close() {
        closed = true
        waiter?.resume(returning: nil)
        waiter = nil
    }
}

/// 车机向手机要的屏区尺寸。可以在两条会话之间改（车机换了一档布局）。
private final class RequestedSize: @unchecked Sendable {
    private let lock = NSLock()
    private var size: (width: Int, height: Int)

    init(width: Int, height: Int) { size = (width, height) }

    var current: (width: Int, height: Int) { lock.withLock { size } }
    func set(width: Int, height: Int) { lock.withLock { size = (width, height) } }
}

/// 车机在等手机的一件事，而且这一等没有时限（真车这里是同步读，读不到就一直读）。等的时候登记着：用例要是
/// 卡在这儿，现场里（`StallWatch`）列得出「车机在等手机的什么」。读循环那种平时就一直等着的不登记。
private func waitingForThePhone<T>(_ what: @autoclosure () -> String, _ wait: () async -> T) async -> T {
    await StallWatch.shared.waiting("车机" + what(), wait)
}

/// 车机在 C2P 上发出去、还没等到回包的请求，先进先出。手机发来的每个包都必须是队头那个请求的回包
/// （命令字加一，或者「不支持」）。
private actor C2PLedger {
    private var outstanding: [UInt32] = []
    private var sentCount = 0
    private var settledCount = 0
    private var closed = false
    private var waiters: [(ticket: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// 最近几个回包（按请求的序号）：车机要读应答内容的那几条命令来这里取。
    private var replies: [Int: (command: UInt32, body: Data)] = [:]

    /// 有一条请求正在往线上写；后面的按记账的先后排在 `writers` 里。
    private var writing = false
    private var writers: [CheckedContinuation<Void, Never>] = []

    /// 记下一个请求并把它写到线上。记账和上线是同一步：谁先记账，谁先上线（前一条写完才写下一条）。
    /// 返回它的序号，可拿去 `waitUntilSettled`。
    ///
    /// 原来是先记账、再由调用的人自己去写，中间隔着一次挂起。车机这头同一刻有两件事各发一条时（到点的心跳和
    /// 「已到后台」），记账的先后和上线的先后会反过来：手机按上线的先后应答，头一个应答对不上队头、被记成
    /// 「手机多回的」，队头那一条从此销不了账，后面每一条等回包的都错一位，最后一条永远等不到——用例停在
    /// 车机「回到前台」上，整个测试进程挂住（挤着连跑 2160 遍撞到 5 遍）。真车的 C2P 是发完同步读
    /// 应答，一次只有一问在路上，没有这种先后。
    @discardableResult
    func post(_ command: UInt32, _ body: Data = Data(), on transport: any Transport) async -> Int {
        outstanding.append(command)
        sentCount += 1
        let ticket = sentCount
        if writing {
            await withCheckedContinuation { writers.append($0) }
        } else {
            writing = true
        }
        try? await transport.send(EasyConnFraming.business(command, body))
        if writers.isEmpty { writing = false } else { writers.removeFirst().resume() }
        return ticket
    }

    /// 收到手机的一个包：是队头请求的回包就销账并返回那个请求，否则返回 nil。
    func settle(_ command: UInt32, body: Data = Data()) -> UInt32? {
        guard let request = outstanding.first, command == request &+ 1 || command == 0x8000_0010 else {
            return nil
        }
        outstanding.removeFirst()
        settledCount += 1
        replies[settledCount] = (command, body)
        replies[settledCount - 16] = nil
        wake()
        return request
    }

    /// 这个序号的请求等到的回包；还没等到、连接先断了、或者已经是很早的一个，是 nil。
    func reply(to ticket: Int) -> (command: UInt32, body: Data)? { replies[ticket] }

    /// 发出去了、还没等到回包的请求。
    var unanswered: [UInt32] { outstanding }

    /// 这条连接已经读到头了。
    var isClosed: Bool { closed }

    /// 等到这个序号的请求收到回包；连接先断了也返回。
    func waitUntilSettled(_ ticket: Int) async {
        guard settledCount < ticket, !closed else { return }
        await withCheckedContinuation { waiters.append((ticket, $0)) }
    }

    /// 这条连接读到头了：不会再有回包，还在等的都放行。
    func close() {
        closed = true
        wake()
    }

    private func wake() {
        let ready = waiters.filter { closed || $0.ticket <= settledCount }
        waiters.removeAll { closed || $0.ticket <= settledCount }
        for waiter in ready { waiter.continuation.resume() }
    }
}

/// 车机这头的放音状态：有没有声音焦点决定到了的声音数据是播还是丢。
/// 一台车机一份，跨会话：声音焦点是车机系统的，不随投屏会话的断开重连而复位。
private actor CarAudio {
    /// 各种声音类型现在开着的播放器，和各自声明的格式（车机每种类型一个队列、一个播放器）。
    /// 收到 AudioStart 开起来；被手机叫停、永久失去焦点、连接断开之后就没有了，要等新的 AudioStart。
    /// 按连接分开记：播放器跟着连接走，上一条连接收尾得晚，不能把下一条连接刚开的播放器关掉。
    private var players: [UUID: [EasyConnAudio.AudioType: EasyConnAudio.StartConfig]] = [:]
    /// 短暂失去焦点：静音，焦点回来自己恢复。
    private var muted = false
    /// 车机别的音源正占着声音（永久失去焦点之后，直到焦点回来或被新的 AudioStart 抢回）。
    private var otherSourceHasFocus = false

    func focusChanged(_ change: EasyConnCarStatus.AudioFocusChange) {
        switch change {
        case .gained, .gainedTransiently, .gainedWithDucking:
            muted = false
            otherSourceHasFocus = false
        case .lostPermanently:
            players.removeAll()
            otherSourceHasFocus = true
        case .lostTransiently: muted = true
        case .ducked: break
        }
    }

    /// 来了新的 AudioStart：这种类型的播放器（重新）建起来。返回这一下是不是把车机别的音源打断了、是不是
    /// 只把它压低了，以及车机认不认这一次声明。
    ///
    /// 车机别的音源占着声音的时候：只有音乐那一种申请的是长期的声音焦点，才把它顶掉（实测）。
    /// 播报、对讲申请的是「短暂、可压低」，语音是「短暂」：
    /// 别的音源被压低或者暂停，这一种放完（AudioStop）焦点就还它——它照旧占着声音。播报那一种
    /// 在测试台上量过：别的应用被压低 14 分贝、照放，播报出声，AudioStop
    /// 之后它的音量回来，车机这期间不发新的声音焦点通知，音乐照旧停着。语音、对讲没量；实车上没验。
    ///
    /// 不认的那一种：这种类型的播放器开着，没先收到 AudioStop 就又来一个格式不一样的。在一版真接收端上
    /// 见到这时新的一路被拒（实测）；播放器不换、之后的数据照旧格式放是推出来的——这里照这个做。
    /// 格式一样的重发照认（焦点丢了之后重新出声就是这样做的，实测）。
    func started(
        _ config: EasyConnAudio.StartConfig, on connection: UUID
    ) -> (stoleFocus: Bool, duckedOther: Bool, accepted: Bool) {
        if let running = players[connection]?[config.type], running != config { return (false, false, false) }
        players[connection, default: [:]][config.type] = config
        guard otherSourceHasFocus else { return (false, false, true) }
        guard config.type == .music else { return (false, true, true) }
        otherSourceHasFocus = false
        return (true, false, true)
    }

    /// 手机发来 AudioStop：这种类型的播放器停掉，它之后的数据丢掉，直到新的 AudioStart。读不出是哪种
    /// 类型的，全停。（真车实测：播放器停掉，声音焦点并不放。）
    func stoppedByPhone(_ type: EasyConnAudio.AudioType?, on connection: UUID) {
        if let type { players[connection]?[type] = nil } else { players[connection] = nil }
    }

    /// 这条连接没了：车机把它的播放器都放掉。焦点是车机系统的，不跟着复位。
    func connectionEnded(_ connection: UUID) { players[connection] = nil }

    /// 这种类型的数据现在放不放得出来：它的播放器开着、没静音。放得出来返回播放器的格式。
    func player(for type: EasyConnAudio.AudioType, on connection: UUID) -> EasyConnAudio.StartConfig? {
        muted ? nil : players[connection]?[type]
    }
}

/// 当前这次会话里，用例能从外面动到的东西。
private final class LiveSession: @unchecked Sendable {
    private let lock = NSLock()
    struct Parts {
        let c2p: any Transport
        let p2c: any Transport
        /// `syncP2C()` 在业务口第二条上发出去、还在等手机应答的那些包。
        let p2cSync: C2PLedger
        let ledger: C2PLedger
        let channels: SessionChannels
        let link: MirrorLink
        let layout: MirrorLayout
        let fabric: any TransportFabric
        let clock: any TimeSource
        /// 手机在握手里要了「画面的口断了只重建画面」（`0x10011` 的 `mirrorRequestReconnect`），车机也认。
        let rebuildsMirror: Bool
    }

    private var current: Parts?

    func set(_ value: Parts?) { lock.withLock { current = value } }

    var value: Parts? { lock.withLock { current } }
}

/// 画面这一路在车机这头的两条连接（控制口、视频口）。车机应用退到后台时车机自己把它们关掉，
/// 回到前台重新连；业务口两条不动。
private final class MirrorLink: @unchecked Sendable {
    private let lock = NSLock()
    private var control: (any Transport)?
    private var video: (any Transport)?
    private var replies = ControlReplies()
    /// 每连一次加一。读循环凭它认出自己那两条连接是不是已经被换掉了。
    private var generation = 0
    /// 当前这两条是车机自己关的（退到后台），读到头不算手机掉线。
    private var closedByCar = false
    /// 这次会话里已经上屏的帧数（跨前后台累计）。
    private var shown = 0
    /// 正在连的有几对（握手走到一半）。
    private var openings = 0
    private var settleWaiters: [CheckedContinuation<Void, Never>] = []

    var ctrl: (any Transport)? { lock.withLock { control } }
    /// 第 `generation` 对连接的视频口；已经换掉或关掉了返回 nil。
    func video(_ generation: Int) -> (any Transport)? {
        lock.withLock { generation == self.generation ? video : nil }
    }
    var controlReplies: ControlReplies { lock.withLock { replies } }
    var framesShown: Int { lock.withLock { shown } }
    func countShown() { lock.withLock { shown += 1 } }

    /// 新连上了一对。返回这一对的序号。
    func opened(ctrl: any Transport, media: any Transport, replies: ControlReplies) -> Int {
        lock.withLock {
            control = ctrl
            video = media
            self.replies = replies
            closedByCar = false
            generation += 1
            return generation
        }
    }

    /// 第 `generation` 对连接读到头时：是不是车机自己关的。已经换成新的一对了也算（旧的不用管）。
    func wasClosedByCar(_ generation: Int) -> Bool {
        lock.withLock { closedByCar || generation != self.generation }
    }

    /// 第 `generation` 对里有一条被手机关了，而这条会话是「画面的口断了只重建画面」的：车机放下这一对。
    /// 两条口的读循环都会来报，只有头一个拿到要关的连接；另一个（以及这一对已经被换掉、或者是车机
    /// 自己关的）拿到 nil。放下之后算车机自己关的：读循环读到头不算手机掉线。
    func releaseForRebuild(_ generation: Int) -> (ctrl: (any Transport)?, media: (any Transport)?)? {
        lock.withLock {
            guard generation == self.generation, !closedByCar else { return nil }
            closedByCar = true
            defer {
                control = nil
                video = nil
            }
            return (control, video)
        }
    }

    /// 第 `generation` 对放下之后，到现在还没有新的一对连上、也没有在连：那就开始连（记一次「正在连」），
    /// 返回 true。这期间画面已经因为别的原因连回来了（或者正在连）返回 false。
    func beginOpeningIfStillDown(since generation: Int) -> Bool {
        lock.withLock {
            guard generation == self.generation, control == nil, video == nil, openings == 0 else {
                return false
            }
            openings += 1
            return true
        }
    }

    /// 要开始连一对了。和 `endOpening()` 成对：连成、没连成都要调它。
    func beginOpening() { lock.withLock { openings += 1 } }

    func endOpening() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            openings -= 1
            guard openings == 0 else { return [] }
            defer { settleWaiters = [] }
            return settleWaiters
        }
        waiters.forEach { $0.resume() }
    }

    /// 正在连的那一对连完（或没连成）才返回；没有在连的就立刻返回。
    private func settled() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let idle = lock.withLock { () -> Bool in
                if openings == 0 { return true }
                settleWaiters.append(continuation)
                return false
            }
            if idle { continuation.resume() }
        }
    }

    /// 控制口；这一对正连到一半的话，等它连完再给（没连成就是 nil）。理由同 `closeByCar()`：手机那头
    /// 握手算走完的时候，车机这头接视频口的那一步可能还没轮到跑，这时直接读 `ctrl` 是空的。
    func ctrlOnceSettled() async -> (any Transport)? {
        await settled()
        return ctrl
    }

    /// 车机自己关掉这两条：先视频口、再控制口（真车的次序）。
    ///
    /// 这一对正连到一半的话，等它连完再关。手机那头四条都接住、握手算走完的时候，车机这头接视频口的
    /// 那一步可能还没轮到跑：这时就关的话什么都关不到，而那一对随后照常连上，「退到后台」就丢了。
    /// 返回这一下关掉了几条（0 到 2）。
    @discardableResult
    func closeByCar() async -> Int {
        await settled()
        let (ctrl, media) = lock.withLock { () -> ((any Transport)?, (any Transport)?) in
            closedByCar = true
            defer {
                control = nil
                video = nil
            }
            return (control, video)
        }
        await media?.close()
        await ctrl?.close()
        return (media == nil ? 0 : 1) + (ctrl == nil ? 0 : 1)
    }
}

/// 一个可以随时拨的开关。
/// 没应答、留着晚点答的心跳的序号。
private final class HeldHeartbeats: @unchecked Sendable {
    private let lock = NSLock()
    private var sequences: [UInt32] = []
    func add(_ sequence: UInt32) { lock.withLock { sequences.append(sequence) } }
    func takeAll() -> [UInt32] {
        lock.withLock {
            defer { sequences = [] }
            return sequences
        }
    }
}

private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var on: Bool
    init(on: Bool) { self.on = on }
    var isOn: Bool { lock.withLock { on } }
    func set(_ value: Bool) { lock.withLock { on = value } }
}

/// 视频口上读到一帧之后、交给播放器之前要先等的那件事（见 `VirtualEasyConnCar.holdFrames`）。
private final class FrameHold: @unchecked Sendable {
    private let lock = NSLock()
    private var hold: (@Sendable () async -> Void)?
    var value: (@Sendable () async -> Void)? { lock.withLock { hold } }
    func set(_ hold: (@Sendable () async -> Void)?) { lock.withLock { self.hold = hold } }
}

/// 一个加一的计数。
private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

/// 车机这一头的声音放到哪儿了（`CarAudioPlayout`），加上喂它时间的那只钟。跨会话是同一份：播放器是车机的。
private final class AudioPlayoutBox: @unchecked Sendable {
    private let lock = NSLock()
    private var playout: CarAudioPlayout
    private var clock: (any TimeSource)?

    init(queueLimit: Int) { playout = CarAudioPlayout(queueLimit: queueLimit) }

    func use(_ clock: any TimeSource) { lock.withLock { self.clock = clock } }

    func started(_ config: EasyConnAudio.StartConfig?, at now: Instant) {
        // 车机认的三种采样格式：0 是 8 位、3 是 16 位、14 是 32 位浮点。
        let bytesPerSample = config?.format == 0 ? 1 : config?.format == 14 ? 4 : 2
        lock.withLock {
            playout.start(
                sampleRate: config?.sampleRate ?? 48000, channels: config?.channel ?? 2,
                bytesPerSample: bytesPerSample, at: now)
        }
    }

    func accept(bytes: Int, at now: Instant) -> Bool {
        lock.withLock { playout.accept(bytes: bytes, at: now) }
    }
    func flush(at now: Instant) { lock.withLock { playout.flush(at: now) } }

    func report() -> CarAudioPlayout.Report {
        lock.withLock { playout.report(at: clock?.now() ?? Instant(nanos: 0)) }
    }

    func resetPeak() {
        lock.withLock {
            guard let clock else { return }
            playout.resetPeak(at: clock.now())
        }
    }
}

/// 控制口上的心跳：发一个、等手机应答、歇一段再发下一个（真车是同步的一问一答，所以同一时刻至多一个在途）。
/// 定时器走不计数的那一种（`FixtureClock`）：它是车机自己的，不混进用例等「被测代码挂上了定时器」的读数。
private final class ControlHeartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: FixtureClock
    private let interval: TimeSpan
    private let send: @Sendable () -> Void
    private var timer: (any CancelToken)?
    private var stopped = false

    init(clock: any TimeSource, interval: TimeSpan, send: @escaping @Sendable () -> Void) {
        self.clock = FixtureClock(clock)
        self.interval = interval
        self.send = send
    }

    /// 歇一段之后发下一个（握手走完、或者上一个被应答了的时候调）。
    func armNext() {
        let token = clock.schedule(after: interval) { [weak self] in
            guard let self, self.lock.withLock({ !self.stopped }) else { return }
            self.send()
        }
        let late = lock.withLock { () -> Bool in
            guard !stopped else { return true }
            timer = token
            return false
        }
        if late { token.cancel() }
    }

    /// 这条控制连接没了：不再发。
    func stop() {
        let token = lock.withLock { () -> (any CancelToken)? in
            stopped = true
            defer { timer = nil }
            return timer
        }
        token?.cancel()
    }
}

/// 一条会话的 C2P 心跳节拍：按注入的时钟一拍一拍地排。
private final class Heartbeats: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: (any CancelToken)?
    private var running = false

    func start(on clock: any TimeSource, every interval: TimeSpan, _ beat: @escaping @Sendable () -> Void) {
        lock.withLock { running = true }
        arm(clock, interval, beat)
    }

    /// 定时器走不计数的那一种（`FixtureClock`）：心跳是车机自己的，不混进用例看「被测代码挂着哪些定时器」的读数
    /// ——长压卡住时打出来的定时器清单里，原先总有它，看着像是被测代码的。
    private func arm(_ clock: any TimeSource, _ interval: TimeSpan, _ beat: @escaping @Sendable () -> Void) {
        let token = FixtureClock(clock).schedule(after: interval) { [weak self] in
            guard let self, self.lock.withLock({ self.running }) else { return }
            // 先排下一拍、再办这一拍：下一拍的时刻从这一拍到点的时刻算起。
            self.arm(clock, interval, beat)
            beat()
        }
        let stopped = lock.withLock { () -> Bool in
            guard running else { return true }
            timer = token
            return false
        }
        if stopped { token.cancel() }
    }

    func stop() {
        let token = lock.withLock { () -> (any CancelToken)? in
            running = false
            defer { timer = nil }
            return timer
        }
        token?.cancel()
    }
}

/// 司机此刻是不是把车机切到了别的界面（投屏应用在后台）。车机的事，跨会话。
private final class Foreground: @unchecked Sendable {
    private let lock = NSLock()
    private var away = false

    func leave() { lock.withLock { away = true } }
    /// 回到前台。返回此前是不是在别的界面。
    func comeBack() -> Bool {
        lock.withLock {
            defer { away = false }
            return away
        }
    }
    var isAway: Bool { lock.withLock { away } }
}

/// 一次会话的各条连接。多个通道的监视任务可能同时发现断连，`closeAll` 只真正执行一次。
private final class SessionChannels: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var transports: [any Transport]
    /// 各条连接已经动手关了（`closeTransports` 跑过）。之后才来登记的连接当场关（见 `track`）。
    private var transportsClosed = false
    private let settle: (clock: any TimeSource, time: TimeSpan)?
    private let partial: VirtualEasyConnCar.PartialDropTimes?
    private let onEnded: @Sendable () -> Void

    /// 会话的四条连接。
    enum Lane: Hashable {
        /// 业务口第一条：车机问、手机答。
        case c2p
        /// 业务口第二条：手机问、车机答。
        case p2c
        case control
        case video
    }
    /// 车机发现断了的那几条，和收尾定在什么时刻（只在给了 `partial` 时用）。
    private var droppedLanes: Set<Lane> = []
    private var endTimer: (any CancelToken)?
    private var endAt: Int64?
    private var ended = false

    /// - Parameters:
    ///   - settle: 给了就先等这么久再收尾（真车发现断开后固定等一段）；不给就立刻收尾。
    ///   - partial: 给了就按「断的是哪一条」定多久收尾（见 `VirtualEasyConnCar.PartialDropTimes`）；
    ///     要同时给 `settle`。
    ///   - onEnded: 车机认定这次会话结束时调一次，随后才关各条连接。接收端日志里的次序也是先清
    ///     「已连接」标志、再关连接，所以时间一到车机就已经肯接下一个邀请。
    init(
        _ transports: [any Transport], settle: (clock: any TimeSource, time: TimeSpan)? = nil,
        partial: VirtualEasyConnCar.PartialDropTimes? = nil,
        onEnded: @escaping @Sendable () -> Void = {}
    ) {
        self.transports = transports
        self.settle = settle
        self.partial = partial
        self.onEnded = onEnded
    }

    /// 车机发现这一条连接断了（对端关的，或读不下去了）。没给 `partial` 就是 `closeAll()`。
    ///
    /// 给了 `partial`：多久收尾看断的是哪一条；四条都断了按 `settle`。后来发现的那一条要是让收尾更早，
    /// 就改到更早的那个时刻。和 `closeAll()` 一样，返回时定时器一定已经在钟上。
    func dropped(_ lane: Lane) async {
        guard let partial, let settle else { return await closeAll() }
        let wait = lock.withLock { () -> TimeSpan in
            droppedLanes.insert(lane)
            if droppedLanes.count == 4 { return settle.time }
            if droppedLanes.contains(.p2c) { return partial.p2c }
            if droppedLanes.contains(.c2p) {
                return droppedLanes.contains(.control) ? partial.c2pWithControl : partial.c2p
            }
            return partial.mirrorOnly
        }
        end(after: wait)
    }

    /// 定下收尾的时刻；已经定了的，只往早改。只在给了 `partial` 时用。返回时定时器已经在钟上。
    private func end(after wait: TimeSpan) {
        guard let settle else { return }
        let old = lock.withLock { () -> (any CancelToken)? in
            guard !ended else { return nil }
            let due = settle.clock.now().nanos + wait.nanos
            if let endAt, endAt <= due { return nil }
            closed = true
            endAt = due
            let before = endTimer
            endTimer = FixtureClock(settle.clock).schedule(after: wait) { [self] in finish() }
            return before
        }
        old?.cancel()
    }

    private func finish() {
        let first = lock.withLock { () -> Bool in
            if ended { return false }
            ended = true
            return true
        }
        guard first else { return }
        onEnded()
        Task { await self.closeTransports() }
    }

    /// 车机发现会话断了：结束会话并把各条连接都关掉（开了 `settle` 则等够了再做）。
    ///
    /// 四条连接各有各的读循环，谁先读到头谁先来叫，后来的什么都不做。要先等一段的：定时器和「已经在
    /// 收尾」在同一把锁里定下来，所以不管是第几个来叫的，返回时定时器一定已经在钟上——分两步的话，
    /// 后来的那个可能在先来的那个挂上定时器之前就返回了，它后面的「业务口读到头了」先被用例看到，
    /// 用例一拨钟，定时器挂在拨钟之后，永远不到点。
    func closeAll() async {
        // 给了 `partial`：车机自己认定会话没了（比如视频口静默到点），按 `settle` 收尾；已经定了更早的不动。
        if partial != nil, let settle { return end(after: settle.time) }
        let later: @Sendable () -> Void = {
            self.onEnded()
            Task { await self.closeTransports() }
        }
        let first = lock.withLock { () -> Bool in
            if closed { return false }
            closed = true
            if let settle { _ = FixtureClock(settle.clock).schedule(after: settle.time, later) }
            return true
        }
        guard first, settle == nil else { return }
        onEnded()
        await closeTransports()
    }

    /// 立刻结束会话、关掉各条连接，不等 `settle`（接收端进程没了那种断法）。
    func closeNow() async {
        let (first, timer) = lock.withLock { () -> (Bool, (any CancelToken)?) in
            let timer = endTimer
            endTimer = nil
            if partial != nil {
                if ended { return (false, timer) }
                ended = true
                closed = true
                return (true, timer)
            }
            if closed { return (false, timer) }
            closed = true
            return (true, timer)
        }
        timer?.cancel()
        if first { onEnded() }
        await closeTransports()
    }

    /// 车机已经认定这次会话结束了（正在收尾，或者已经收完）。
    var isEnding: Bool { lock.withLock { closed } }

    /// 会话中途新建的连接（控制口、视频口：开头连的那一对，和车机应用回到前台时重新连的）也归这次会话管。
    ///
    /// 这次会话的连接已经都关了之后才来登记的，当场关掉。连接刚连上、还没登记到这里的那一下会话被整个断掉
    /// （`closeNow`）的话，关的那一遍里没有它：车机拿着这条没人关的视频口接着等画面，一次只办一个邀请的那
    /// 一档就腾不出手接下一个；手机那头要是把旧连接留着晚点关，两头互相等，等满 10 秒的时限才散
    /// （挤着跑撞出来的，`CastControllerDropBeforePictureTests` 360 遍里 11 遍）。
    func track(_ transport: any Transport) async {
        let late = lock.withLock { () -> Bool in
            transports.append(transport)
            return transportsClosed
        }
        if late { await transport.close() }
    }

    private func closeTransports() async {
        let all = lock.withLock { () -> [any Transport] in
            transportsClosed = true
            return transports
        }
        for transport in all { await transport.close() }
    }
}

/// 车机是否正被一次会话占着。占着的时候来的邀请只应答、不执行。
private final class InviteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false

    /// 空闲则占上并返回 true；已被占着返回 false。
    func tryEnter() -> Bool {
        lock.withLock {
            if busy { return false }
            busy = true
            return true
        }
    }

    func leave() { lock.withLock { busy = false } }
}

/// 捕获车机收到的导航 HUD（供测试断言）。
public actor NavHudRecorder {
    public private(set) var infos: [NavHudInfo] = []
    func record(_ info: NavHudInfo) { infos.append(info) }
    public func count() -> Int { infos.count }
}

/// 通用控制信息记录器（捕获车机收到的某类控制下行，供测试断言）。
public actor ControlRecorder<T: Sendable> {
    public private(set) var items: [T] = []
    func record(_ item: T) { items.append(item) }
    public func count() -> Int { items.count }
}

public final class VirtualEasyConnCar: @unchecked Sendable {
    public let recorder: FrameRecorder
    public let nowPlaying = NowPlayingRecorder()
    public let mirror = MirrorObservations()
    public let navHud = NavHudRecorder()
    public let phoneCalls = ControlRecorder<EasyConnPhoneCall.CallInfo>()
    public let vrTexts = ControlRecorder<EasyConnVRText.Info>()
    public let inputStarts = ControlRecorder<EasyConnInput.FieldInfo>()
    public let inputTexts = ControlRecorder<String>()
    public let hudPictures = ControlRecorder<EasyConnHudPicture.PictureInfo>()
    public let weatherPayloads = ControlRecorder<String>()
    public let vrTips = ControlRecorder<String>()
    private let inviteEndpoint: TransportEndpoint
    private let phoneHost: String
    private let requested: RequestedSize
    private let fps: Int
    private let quality: Int
    private let pullCount: Int
    private let enforceFirstFrameCheck: Bool
    private let reconnectable: Bool
    private let tearDownAllOnDrop: Bool
    private let videoSilenceTimeout: TimeSpan?
    private let disconnectSettleTime: TimeSpan?
    private let partialDropTimes: PartialDropTimes?
    private let refusesInvitesWhileInSession: Bool
    private let scriptedTouches: [Data]
    private let heartbeatInterval: TimeSpan?
    private let controlHeartbeatInterval: TimeSpan?
    private let heartbeatTally = Tally()
    private let mirrorDelays: [TimeSpan]
    private let sessionTally = Tally()
    private let mirrorDelayTally = Tally()
    private let mirrorRebuildDelay: TimeSpan?
    private let microphonePackets: Int?
    private let microphonePacketBytes: Int?
    private let saysItHasAMicrophone: Bool?
    private let reportedHUID: String?
    private let license: License
    private let foreground = Foreground()
    private let frameHold = FrameHold()
    private let p2cHeartbeatAnswers = Switch(on: true)
    /// 不应答的那一段里收到的 P2C 心跳（包头里的序号，按到的先后），留着晚点答（`answerHeldP2CHeartbeats`）。
    private let heldP2CHeartbeats = HeldHeartbeats()

    /// 到点该发的 C2P 心跳个数（开了 `heartbeatInterval` 才有；跨会话累计）。每到一拍当场加一，
    /// 手机应答了的个数在 `mirror.heartbeatsAnswered`：用例拨钟之后等两者相等再接着拨，手机的判活
    /// 就不会因为任务调度得慢而误判。
    public var heartbeatsDue: Int { heartbeatTally.value }

    /// 开始过几次「连控制口之前多等一段」（见 `mirrorDelays`；跨会话累计）。定时器先挂上、这个数再加：
    /// 用例看到它涨了，就可以认定那一段已经在钟上走着，拨钟才算数。
    public var mirrorDelaysBegun: Int { mirrorDelayTally.value }
    private let live = LiveSession()
    private let carAudio = CarAudio()
    private let playout: AudioPlayoutBox

    /// 真接收端在视频口上容忍的硬静默时长：实测 10.08 秒，约等于那台接收端的
    /// `socketTimeoutPeriodWifi`（9 秒）+ 1 秒。本虚拟车机握手里报的 `socketTimeoutPeriodWifi` 是 15；
    /// 时限若确由该字段决定，对应的就是 16 秒左右——这一点没有实测过。
    public static let measuredVideoSilenceTimeout = TimeSpan.milliseconds(10_080)

    /// 真接收端在 C2P 上发心跳的间隔（测试台抓包）。
    public static let measuredHeartbeatInterval = TimeSpan.seconds(3)

    /// 真接收端在控制口上发心跳的间隔（测试台抓包：恢复之后每 1.008 秒一次）。
    public static let measuredControlHeartbeatInterval = TimeSpan.seconds(1)

    /// 车机应用退到后台时，从它关掉视频口到在 C2P 上报「已到后台」（`runStatus` 4177）隔了多久。
    /// 测试台实测：视频口先关，约 110 毫秒后关控制口，约 500 毫秒后才发这条通知。
    public static let measuredBackgroundAnnounceDelay = TimeSpan.milliseconds(500)

    /// 车机的授权情况，决定它每次连接在 C2P 上做哪一种授权校验。
    public enum License: Sendable {
        /// 不做授权校验（旧行为）。
        case unchecked
        /// 出厂激活过的车机：发 `0x103E0`，手机回「不支持」它就静默跳过，照常投屏。
        case activated
        /// 没有授权文件的车机：发 `0x103B0`，手机回「不支持」之后它弹「软件尚未激活」，
        /// `measuredNotActivatedTeardown` 之后把会话拆掉；这期间它不去连控制口、视频口
        /// （真接收端实测：拆的时候画面那一路还没建）。
        case notActivated
    }

    /// 没有激活的车机从收到「不支持」到把业务口拆掉隔了多久。真接收端实测两次：99.9、100.2 毫秒。
    public static let measuredNotActivatedTeardown = TimeSpan.milliseconds(100)

    /// 真接收端认 `mirrorRequestReconnect` 时，从手机关掉视频口到车机重新来连控制口隔了多久。
    /// 测试台实测约 660.8 毫秒。
    public static let measuredMirrorRebuildDelay = TimeSpan.milliseconds(660)

    /// 同上，但手机只关了控制口、车机那头的视频口还开着（手机这头的视频口被系统废了，车机不知情）：
    /// 车机重新起画面之前还要等旧视频口的一次读超时。测试台实测三遍，关控制口之后 1557–1570 毫秒两条口
    /// 连回来。
    public static let measuredMirrorRebuildDelayWithVideoStillOpen = TimeSpan.milliseconds(1560)

    /// 重新连的时候手机不在听：隔这么久再试一次，业务口还连着就一直试（测试台实测约 300 毫秒）。
    public static let measuredMirrorRebuildRetry = TimeSpan.milliseconds(300)

    /// 实车（较新的一版车机应用）：车机应用起来之后的头一条会话，业务口两条握完手到它来连控制口，中间多等约
    /// 5 秒（两遍实测 5.01 / 5.45 秒）；同一次运行里的第二条会话起不等（0.12–0.34 秒，五条对照）。测试台上
    /// 那一版（较旧）没有这一段。这 5 秒里的内部处理不作仿真，只模拟「多等这么久」。
    /// 等到一半连接被手机掐断之后它是什么状态、下一条会话还等不等，没有测过。
    public static let measuredFirstSessionMirrorDelay = TimeSpan.seconds(5)

    /// 真接收端发现会话断开后，要过这么久才收尾、才肯执行下一次邀请。实测：四条连接一起断开后 101.5ms
    /// 以内到的邀请都被应答却没有反连，114.8ms 起每次都反连；只断其中一条时，其余几条最早在 102ms 后才被
    /// 车机关掉。约 100ms 的收尾窗口据此取值。
    public static let measuredDisconnectSettleTime = TimeSpan.milliseconds(100)

    /// 四条连接里只有一部分被手机关了、其余的不通也不断的时候，车机过多久才认定会话没了、肯执行下一个邀请。
    /// 看断的是哪几条。真接收端实测（其余的黑洞，每 150 毫秒邀请一次，量到新的反连到达）：
    /// - 只关手机问车机答的那条业务口：308 毫秒；
    /// - 只关车机问手机答的那条：975 / 995 / 1720 毫秒（撞上控制口正在等心跳的应答时，它还要等那一次
    ///   1 秒超时）；
    /// - 那一条和控制口一起关（先业务口、后控制口，或者控制口早 80 毫秒）：8 轮 992–1280 毫秒，没有一次去
    ///   重连控制口；
    /// - 只关控制口或视频口：它不放手，只想把画面那一路重新连起来，11.0 / 11.8 秒，和四条全黑洞的 10.7 秒
    ///   一样。
    /// 这里各取量到的最慢的一档。没有实测的组合（带视频口的、三条的）按其中「最快让它放手」的那一档算，
    /// 四条都断了才按 `disconnectSettleTime`。
    public struct PartialDropTimes: Sendable {
        /// 业务口第二条（手机问、车机答）断了。
        public var p2c = TimeSpan.milliseconds(300)
        /// 业务口第一条（车机问、手机答）断了，控制口没断。
        public var c2p = TimeSpan.milliseconds(1700)
        /// 业务口第一条和控制口都断了。
        public var c2pWithControl = TimeSpan.milliseconds(1300)
        /// 只有控制口、视频口断了。
        public var mirrorOnly = TimeSpan.seconds(11)

        public init() {}

        public static let measured = PartialDropTimes()
    }

    /// - Parameters:
    ///   - fps: 写进 0x10 配置的帧率字段；真车恒为 0（按需拉帧）。
    ///   - quality: 码率提示；真车上见到的是 0x400000。
    ///   - enforceFirstFrameCheck: 真车对 iPhone 首帧做 SPS 尺寸校验、不符即丢弃全部帧。
    ///     合成源产出的是没有真实 SPS 的伪码流，所以默认不开；带真实 SPS 的用例应打开。
    ///   - reconnectable: 处理完一次邀请后继续接受下一次（测重连/补帧用）；默认只接一次。
    ///   - tearDownAllOnDrop: 真车在任一通道断开时拆掉整条会话。开后：四条连接里任何一条读不下去
    ///     （对端关了它，或来了解不开的报文），车机就把其余几条也关掉。没有通道断就什么都不关。
    ///     默认关：断了一条，其余几条原样留着（旧行为）。
    ///   - videoSilenceTimeout: 视频口硬静默的时限。发出拉帧请求后这么久一个字节的应答都没等到，车机就
    ///     关掉视频连接；任何应答（含长度为 0 的保活空帧）都会重新计时。按 `env.clock` 计时，
    ///     真实值见 `measuredVideoSilenceTimeout`。只关视频这一条——要连带拆掉整条会话，同时打开
    ///     `tearDownAllOnDrop`。默认 nil：永远等下去（旧行为）。
    ///   - disconnectSettleTime: 真车对邀请一律应答 `{"status":true}`，但只有空闲时才真的反连：会话还连着
    ///     的时候（含正在反连的途中），以及发现会话断开之后的这段时间里，邀请应答完就丢掉，正在进行的会话
    ///     不受影响。开后按这个规矩处理邀请——每个邀请到了就应答，不排队；被丢掉的记在
    ///     `mirror.invitesIgnored`。
    ///     开后同时带有 `reconnectable` 和 `tearDownAllOnDrop` 的行为，并且收尾的时刻也照真车来：发现任何
    ///     一条连接断开后，等满这段时间才把其余几条关掉、回到空闲（单开 `tearDownAllOnDrop` 是立刻关）。
    ///     按 `env.clock` 计时，真实值见 `measuredDisconnectSettleTime`。
    ///   - partialDropTimes: 只断了一部分连接时多久收尾，看最先断的是哪一条（见 `PartialDropTimes`）；
    ///     要同时开 `disconnectSettleTime`。默认 nil：任何一条断了都按 `disconnectSettleTime`（旧行为）。
    ///     没照搬的：真车只断一条时各条被关的时刻并不一样（只断视频口，业务口第二条要到 484ms；只断控制口
    ///     或业务口第一条，其余几条在 580–998ms 之间），这里一律按这段时间算。
    ///     没有实测的：反连建到一半失败时车机怎么收尾，这里按「关掉已建的连接、过同样长的时间回到空闲」
    ///     处理；真车只断一条时关连接要花几百毫秒，这期间来的邀请会怎样也没有实测，这里按时间一到就肯接算。
    ///     默认 nil：邀请一个一个排队处理，前一个的脚本走完就接下一个（旧行为）。
    ///   - refusesInvitesWhileInSession: 实车上较新的车机应用占着会话的时候邀请口不听——连它当场被拒，不是「连上了
    ///     只应答、不执行」（那是测试台上较旧的那一版）。实车记录里读出来的：会话没了的 10 秒里邀请连了 4 回，
    ///     回回被拒（`system=refused code=61`），我们把旧连接关掉之后 1.3 秒它才接了新的邀请。开了它：执行
    ///     一个邀请的那一刻起把邀请口关掉，车机认定那条会话结束了才重新听。要同时开 `disconnectSettleTime`。
    ///     没有实测的：它是执行邀请的哪一步关的口、会话结束之后隔多久重新听——这里按「一执行就关、一结束
    ///     就听」。默认 false：占着的时候邀请照样连得上、应答了不执行（旧行为）。
    ///   - scriptedTouches: 非空时，收满帧后按序把这些 0x20 触控体原样发回控制通道（每条 18 字节，
    ///     不校验内容，可直接喂真实报文的体），并且不再发默认那一组触控/按键/实体键/昼夜回传。
    ///     默认空：发默认那一组（旧行为）。
    ///   - heartbeatInterval: 真车在 C2P 上每 3 秒发一次心跳（`0x70000000`，等手机回 `0x70000001`），
    ///     车机应用在后台时也照发。给了它就照这个间隔发，按 `env.clock` 计时（实测值见
    ///     `measuredHeartbeatInterval`）。手机靠「太久没收到车机任何东西」判活，要让一条没有画面的会话
    ///     在虚拟时钟上活过它的判活时限，就得开这个。默认 nil：不发（旧行为）。
    ///   - controlHeartbeatInterval: 真车在控制口上每秒发一次心跳（`0x40`，等手机回空体的 `0x41`）：一问一答，
    ///     等到应答之后歇这么久再发下一个，所以同一时刻至多一个在途；控制口关着（车机应用在后台）时不发。
    ///     给了它就照办，按 `env.clock` 计时，定时器不计入虚拟时钟的 `pendingCount`（实测值见
    ///     `measuredControlHeartbeatInterval`）。应答了几个在 `mirror.controlHeartbeatsAnswered`。
    ///     断网之后各条连接接上的先后取决于各自在途的数据是什么时候发的——控制口上在途的就是这个心跳。
    ///     默认 nil：只有握手里的那一次（旧行为）。
    ///   - mirrorRebuildDelay: 真车在手机的 `0x10011` 里带了 `"mirrorRequestReconnect": true` 时，控制口或
    ///     视频口被手机关掉（或出错）不拆会话：把这两条口都放下，过这么久，业务口还连着、投屏应用还在前台，
    ///     就自己把两条口重新连上（视频配置、心跳、启动重走），业务口和声音不动；手机不在听就隔
    ///     `measuredMirrorRebuildRetry` 再试。视频口静默超时关的不算（那种照旧）。手机没带那个键也照旧。
    ///     按 `env.clock` 计时，实测值见 `measuredMirrorRebuildDelay`；动过几次手在 `mirror.mirrorRebuilds`。
    ///     默认 nil：不认这个键（旧行为：按 `tearDownAllOnDrop` 办）。
    ///   - microphonePackets: 手机请录麦克风（`0x200F0`）时照真接收端的样子发这么多包：每包 30 毫秒、按请求的
    ///     采样率、单声道 16 位（48 kHz 一包 2880 字节，16 kHz 960 字节，见 `microphoneSample`），在业务口第一条
    ///     上一口气发完（不按时刻、不等回执，也不管手机后来请没请停）。请了什么、停了几次在
    ///     `mirror.microphoneRequests` / `mirror.microphoneStops`。默认 nil：只发两包各 4 个字节的（旧行为）。
    ///   - microphonePacketBytes: 上面那些包改成每包这么多字节（同一段声音，只是切法不同；给奇数就会切在
    ///     半个采样上）。默认 nil：每包 30 毫秒。
    ///   - license: 车机的授权情况（见 `License`）。给了 `.activated` 或 `.notActivated`，业务口握完手
    ///     就在 C2P 上发对应的那条授权校验。没有激活的车机等到这条校验的应答才往下走：应答是「不支持」，
    ///     它不去连控制口、视频口，按 `env.clock` 过 `measuredNotActivatedTeardown` 把业务口两条关掉
    ///     （记在 `mirror.notActivatedTeardowns`）——手机那头握手还没走完。
    ///     默认 `.unchecked`：不发（旧行为）。
    ///   - mirrorDelays: 第 n 条会话（这台虚拟车机建起业务口两条的第 n 次，从头数）在业务口握完手之后、
    ///     连控制口之前多等多久，按 `env.clock` 计时；排在表外的会话不等。这一段里业务口照常：心跳照发、
    ///     手机发来的照答。等完发现业务口第一条已经断了（手机把这次连接收掉了），画面这一路就不建了。
    ///     实车头一条会话的值见 `measuredFirstSessionMirrorDelay`（`[那个值]` 就是「只有头一条等」）。
    ///     定时器不计入虚拟时钟的 `pendingCount`；开始等了几次在 `mirrorDelaysBegun`。默认空：都不等（旧行为）。
    ///   - audioQueueLimit: 声音队列装多少包；满了之后新来的包丢掉（不进 `recorder`，记在
    ///     `audioPlayout().droppedByFullQueue`）。默认是真车音乐队列的上限 200 包。
    ///   - saysItHasAMicrophone: 握手里（`0x10010`）报的 `supportMic`。实车和测试台上的车机应用报的都是
    ///     false。报什么都不影响这台虚拟车机录不录：手机请它录（`0x200F0`）它照录——测试台的车机就是这样
    ///     （报没有、请了照录）；实车报没有、也不给录音那一路，这里没有摆。默认 nil：不带这个键（旧行为）。
    ///   - reportedHUID: 握手里（`0x10010`）报的车机编号 `HUID`。实车报的是出厂编号，它取一次 MD5 的小写
    ///     十六进制就是这台车机在局域网上宣告的那个号——要摆「会话里报的和宣告的对得上」，这里给出厂编号、
    ///     宣告里给它的摘要（成套的见 `VirtualCarIdentity`）。给 nil 不带这个键（握手里没报编号的车机）。
    ///     默认还是原来写死的那个值（旧行为）。
    public init(
        inviteEndpoint: TransportEndpoint = TransportEndpoint("car:10930"),
        phoneHost: String = "phone",
        width: Int = 2016, height: Int = 756, fps: Int = 0, quality: Int = 0x40_0000,
        pullCount: Int = 10,
        enforceFirstFrameCheck: Bool = false,
        reconnectable: Bool = false,
        tearDownAllOnDrop: Bool = false,
        videoSilenceTimeout: TimeSpan? = nil,
        disconnectSettleTime: TimeSpan? = nil,
        partialDropTimes: PartialDropTimes? = nil,
        refusesInvitesWhileInSession: Bool = false,
        scriptedTouches: [Data] = [],
        heartbeatInterval: TimeSpan? = nil,
        controlHeartbeatInterval: TimeSpan? = nil,
        mirrorRebuildDelay: TimeSpan? = nil,
        microphonePackets: Int? = nil,
        microphonePacketBytes: Int? = nil,
        license: License = .unchecked,
        mirrorDelays: [TimeSpan] = [],
        audioQueueLimit: Int = CarAudioPlayout.defaultQueueLimit,
        saysItHasAMicrophone: Bool? = nil,
        reportedHUID: String? = "HU-SIM-001",
        recorder: FrameRecorder = FrameRecorder()
    ) {
        self.saysItHasAMicrophone = saysItHasAMicrophone
        self.reportedHUID = reportedHUID
        self.playout = AudioPlayoutBox(queueLimit: audioQueueLimit)
        self.mirrorDelays = mirrorDelays
        self.mirrorRebuildDelay = mirrorRebuildDelay
        self.microphonePackets = microphonePackets
        self.microphonePacketBytes = microphonePacketBytes
        self.license = license
        self.heartbeatInterval = heartbeatInterval
        self.controlHeartbeatInterval = controlHeartbeatInterval
        self.inviteEndpoint = inviteEndpoint
        self.phoneHost = phoneHost
        self.requested = RequestedSize(width: width, height: height)
        self.fps = fps
        self.quality = quality
        self.pullCount = pullCount
        self.enforceFirstFrameCheck = enforceFirstFrameCheck
        self.reconnectable = reconnectable
        self.tearDownAllOnDrop = tearDownAllOnDrop || disconnectSettleTime != nil
        self.videoSilenceTimeout = videoSilenceTimeout
        self.disconnectSettleTime = disconnectSettleTime
        self.partialDropTimes = partialDropTimes
        self.refusesInvitesWhileInSession = refusesInvitesWhileInSession
        self.scriptedTouches = scriptedTouches
        self.recorder = recorder
    }

    private func endpoint(_ port: Int) -> TransportEndpoint { TransportEndpoint("\(phoneHost):\(port)") }

    /// 车机一侧的声音焦点变了：车机先按新状态处理到来的声音数据，再在 C2P 上通知手机（`0x10460`），
    /// 等手机回包后返回。真接收端的行为（实测）：
    /// - 短暂失去：立刻静音，数据照收但丢掉；焦点回来自己恢复。
    /// - 被压低：照常播放。
    /// - 永久失去：播放器停掉，数据丢掉，焦点回来也不恢复，直到收到新的 AudioStart。
    ///   没有焦点时收到新的 AudioStart，车机立刻重新申请焦点、重新出声，把正在放的那一方打断
    ///   （实测）；这里同样按「重新出声」处理。
    /// 被丢掉的数据记在 `mirror.audioPacketsDiscarded`。
    ///
    /// 声音焦点是车机的，不是某一条会话的：永久失去之后会话断开重连，车机别的音源照旧占着声音；
    /// 这时任何一条会话发来 AudioStart 都会把它打断（记在 `mirror.audioFocusSteals`）。
    /// 当前没有会话时只改车机自己的状态，不发通知。
    public func changeAudioFocus(_ change: EasyConnCarStatus.AudioFocusChange) async {
        await carAudio.focusChanged(change)
        await sendCarStatus(EasyConnCarStatus.encode(change))
    }

    /// 车机应不应答手机在业务口第二条（P2C）上发来的心跳。真车会答（`0x70000001`，带回包头里的序号）；
    /// 拨成 false 之后收到了也不答——从手机那头看，这条连接上再没有车机的任何东西，别的通道照常。
    public func setAnswersP2CHeartbeats(_ answers: Bool) {
        p2cHeartbeatAnswers.set(answers)
    }

    /// 把拨成不应答的那一段里收到的 P2C 心跳现在补答了（按到的先后，各带回自己的序号）。摆「断了一下网，
    /// 应答晚了几秒才回来」用：真网络上那几个应答是等到重传才一起到的。当前没有会话就什么都不做。
    public func answerHeldP2CHeartbeats() async {
        guard let session = live.value else { return }
        for sequence in heldP2CHeartbeats.takeAll() {
            try? await session.p2c.send(EasyConnFraming.business(0x7000_0001, extra: sequence))
        }
    }

    /// 给虚拟时钟的用例对拍用（真车没有这个动作）：等手机把业务口第二条（P2C）上车机到现在为止发的
    /// 东西都读完、处理完。做法是在这条连接上发一个心跳（`0x70000000`）、等手机的应答——手机按到达的
    /// 先后处理，应答回来时排在它前面的（车机对手机心跳的应答）都处理过了。
    ///
    /// 为什么要有它：手机在这条连接上发心跳、按「发出去多久没等到应答」判这条连接的死活，时刻取的是
    /// 处理到应答的那一刻。用例拨一下钟只要几微秒；车机的应答还在路上（处理它的线程被系统换下去
    /// 几毫秒）而钟已经拨过去十几秒，手机看到的就是「心跳发出十几秒没应答」。拨钟之前先等
    /// `mirror.p2cHeartbeatsSettled` 到数（到点的心跳车机都答了），再调这个（那些应答手机都处理了）。
    ///
    /// 手机会把这个包记成这条连接上的一次动静。车机被拨成不应答 P2C 心跳时（那条连接只进不出）什么都
    /// 不发、立刻返回；当前没有会话、或者这条连接已经断了，也立刻返回。
    public func syncP2C() async {
        guard let session = live.value, p2cHeartbeatAnswers.isOn else { return }
        let ticket = await session.p2cSync.post(0x7000_0000, on: session.p2c)
        await waitingForThePhone("等手机应答 P2C 上对拍用的那个心跳（syncP2C）") {
            await session.p2cSync.waitUntilSettled(ticket)
        }
    }

    /// 车机这一头声音播放的现状，按 `env.clock` 此刻算：声音滞后量（收下了还没放出来的声音有多长）、它到过的
    /// 最大值、断音的次数与时长、队列满了丢掉的包数。真车不预缓冲也不跳过：手机补发多少旧声音，车机的声音
    /// 就永久晚多少（见 `CarAudioPlayout`）。还没有过会话时各项都是 0。
    public func audioPlayout() -> CarAudioPlayout.Report { playout.report() }

    /// 从此刻起重新记声音滞后量的最大值。
    public func resetAudioLagPeak() { playout.resetPeak() }

    /// 核这台车机自己的用例用（包外看不到）：视频口上每读到一帧，交给播放器之前先调它、等它返回；给 nil
    /// 撤掉。摆「帧读到了、还没处置，这时车机重新打开了画面」这种先后用——读帧的任务和重新打开画面的
    /// 任务是两个，平时碰不到一起。
    func holdFrames(until hold: (@Sendable () async -> Void)?) { frameHold.set(hold) }

    /// 之后的会话按这个屏区尺寸向手机要画面（车机换了一档布局，比如从半屏换到另一种宽度）。
    /// 正在进行的会话不受影响。
    public func setRequestedSize(width: Int, height: Int) {
        requested.set(width: width, height: height)
    }

    /// 会话中途车机改了屏区尺寸：在同一条控制连接上再发一次视频配置，等手机应答后返回应答的码流尺寸
    /// （连接先断了返回 nil）。之后的会话也按这个尺寸请求。画面那两条口正连到一半时（手机那头握手
    /// 已经算走完、车机这头接视频口的那一步还没轮到跑），等它们连完再发——不然这一次什么都发不出去，
    /// 手机一直不知道尺寸变了。
    ///
    /// 我们测试过的接收端只在连接开头发一次配置，未在真接收端实测过中途改尺寸，因此以下行为按假设仿真：
    /// 布局和触控换算等第一帧新尺寸的画面到了才换——在那之前屏上还是旧画面；首帧尺寸校验不重做，
    /// 假设解码器遇到新尺寸关键帧可继续解。
    ///
    /// `mirror.videoTimeline` 里「应答」和画面帧的先后：应答走控制口、画面走视频口，手机发出应答之后
    /// 马上发新尺寸的关键帧时，车机这头哪个先记下来说不准。调用方等本方法返回之后才出的帧，
    /// 一定记在这次「应答」之后。
    @discardableResult
    public func reconfigure(width: Int, height: Int) async -> (width: Int, height: Int)? {
        requested.set(width: width, height: height)
        guard let session = live.value, let ctrl = await session.link.ctrlOnceSettled() else { return nil }
        try? await ctrl.send(
            EasyConnFraming.control(0x10, captureConfig(width: width, height: height)))
        guard let reply = await session.link.controlReplies.next(), reply.body.count >= 8 else {
            return nil
        }
        let replied = (
            width: Int(EasyConnFraming.readLE(reply.body, 4, 2)),
            height: Int(EasyConnFraming.readLE(reply.body, 6, 2))
        )
        if await session.layout.reconfigured(area: (width, height), replied: replied) {
            let view = await session.layout.view
            await mirror.setSizes(
                replied: replied, view: (view.width, view.height), offset: (view.offsetX, view.offsetY))
        }
        await mirror.logVideo("应答 \(replied.width)×\(replied.height)")
        return replied
    }

    /// 手指在镜像视图里的 (x, y)（视图内像素）按下、移动或抬起：车机照真车的做法减去**当前布局**的
    /// 留边偏移，在控制口上发一次触控。当前没有会话时什么都不做。
    ///
    /// 返回这一下发没发出去。没发出去（此刻没有会话、控制口没连着——画面的口正在重建、车机应用在后台——或者
    /// 写不上去）在真车上也是到不了手机的一下；用例拿这个返回值分清「点了、手机没收到」和「根本没点出去」，
    /// 不用等到「手机一直没收到」超时才知道（有一遍等满 30 秒的就分不清是哪一种）。
    @discardableResult
    public func touch(_ phase: EasyConnTouch.Event.Phase, viewX: Int, viewY: Int, slot: Int = 0) async -> Bool
    {
        guard let session = live.value, let ctrl = session.link.ctrl else { return false }
        let view = await session.layout.view
        let eventType: UInt32
        switch phase {
        case .up: eventType = 1
        case .down: eventType = 2
        case .move: eventType = 3
        }
        var touch = Data()
        touch += EasyConnFraming.le(eventType, 2)
        touch += Self.signed16(viewX - view.offsetX)
        touch += Self.signed16(viewY - view.offsetY)
        touch += EasyConnFraming.le(UInt32(slot), 2) + EasyConnFraming.le(0, 2)
        touch += EasyConnFraming.le(0) + EasyConnFraming.le(0)
        do {
            try await ctrl.send(EasyConnFraming.control(EasyConnTouch.controlCommand, touch))
            return true
        } catch {
            return false
        }
    }

    /// 手指按在镜像视图里的 (x, y)。返回值同 `touch`。
    @discardableResult
    public func touchDown(viewX: Int, viewY: Int) async -> Bool {
        await touch(.down, viewX: viewX, viewY: viewY)
    }

    /// 司机在车机上切到了别的界面：投屏应用退到后台。照真接收端实测的次序——
    /// 先关视频口、再关控制口，业务口两条留着（心跳、声音照常），过一会儿才在 C2P 上报
    /// 「已到后台」（`0x10460 {"runStatus":4177}`）。返回时两条口已经关掉；那条通知按 `env.clock`
    /// 在 `announceAfter` 之后发出（给 0 就当场发、等手机应答了才返回）。画面那两条口正连到一半时
    /// （比如手机刚握完手就调），等它们连完再关。
    ///
    /// - Parameter announceAfter: 关口之后多久发通知。给 nil 表示一直不发——那就不是退到后台，
    ///   而是这两条口真的断了，手机该按掉线处理。
    ///
    /// 这之后手机要是又发来邀请，车机应用会被拉回前台（真接收端实测如此），记在
    /// `mirror.foregroundHijacks`。当前没有会话时只记下「司机在别的界面」。
    ///
    /// - Returns: 这一下车机关掉了几条连接（0 到 2）。手机那头两条的断开各读各的；用例要等「都读到了」
    ///   时拿它当数。
    @discardableResult
    public func goToBackground(
        announceAfter delay: TimeSpan? = VirtualEasyConnCar.measuredBackgroundAnnounceDelay
    ) async -> Int {
        foreground.leave()
        guard let session = live.value else { return 0 }
        let closed = await session.link.closeByCar()
        guard let delay else { return closed }
        let status = EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.background)
        if delay.nanos <= 0 {
            await sendCarStatus(status)
        } else {
            _ = session.clock.schedule(after: delay) { Task { await self.sendCarStatus(status) } }
        }
        return closed
    }

    /// 司机回到了投屏应用：车机先在 C2P 上报「回到前台」（`runStatus` 4176，等手机应答），再重新连
    /// 控制口（视频配置、心跳、启动重走一遍）和视频口，接着拉帧。真接收端实测：通知之后 45 毫秒连
    /// 控制口，再过 9 毫秒连视频口，播放器重建、首帧重新校验。当前没有会话时什么都不做。
    ///
    /// - Parameter reconnecting: 给 false 就只报「回到前台」而不去连那两条口（用来看手机等不到时怎么办）。
    public func returnToForeground(reconnecting: Bool = true) async {
        _ = foreground.comeBack()
        guard let session = live.value else { return }
        await sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.foreground))
        guard reconnecting else { return }
        await reopenMirror(session)
    }

    /// 车机不声不响地把控制口、视频口重新连一遍（视频配置、心跳、启动重走），不报前后台。
    /// 真接收端在认 `mirrorRequestReconnect` 时这样做：手机关掉视频口后约 660 毫秒，车机自己把两条口
    /// 连回来、重发视频配置，业务口和声音不断（测试台实测）。来电时车机把投屏应用挪到另一块屏，也是
    /// 「停画面、紧接着重新起画面」，中间报不报前后台定不下来：要摆「不报」的那种，先
    /// `goToBackground(announceAfter: nil)`（关两条口、不通知），拨过想要的间隔，再调这个。
    /// 两条口还连着的话先由车机关掉。投屏应用算在前台。当前没有会话时什么都不做。
    public func reopenMirror() async {
        _ = foreground.comeBack()
        guard let session = live.value else { return }
        await session.link.closeByCar()
        await reopenMirror(session)
    }

    private func reopenMirror(_ session: LiveSession.Parts) async {
        session.link.beginOpening()
        guard case .opened(let generation, let opening) = await openMirror(session, first: false) else {
            return
        }
        Task { await self.runPulls(session, generation: generation, opening: opening) }
    }

    /// 车机那头把当前会话整个断掉：四条连接立刻全关（接收端进程被杀、车机断电那种断法）。
    /// 不经过「发现断开后等一段再收尾」。当前没有会话时什么都不做。
    public func dropSession() async {
        guard let session = live.value else { return }
        live.set(nil)
        await session.channels.closeNow()
    }

    /// 在 C2P 上发一条车机状态通知（`0x10460`，载荷原样），等手机回包后返回（连接先断了也返回）。
    /// 当前没有会话时什么都不做。
    public func sendCarStatus(_ body: Data) async {
        await sendC2P(EasyConnCarStatus.command, body)
    }

    /// 车机在 C2P 上发一条命令。真车的 C2P 是车机发起的一问一答：发完同步读应答，读到的下一个包就当成
    /// 这条命令的应答。只有 4 条命令发完不读应答（`0x102B0`、`0x10310`、`0x10320`、`0x10330`）——这里照办：
    /// 单向的发完就返回，不记在「等回包」的账上，手机要是回了，那一包记进 `mirror.unsolicitedC2P`；
    /// 其余的等到手机回包才返回（连接先断了也返回）。当前没有会话时什么都不做。
    ///
    /// - Parameter readsReply: 车机发完读不读应答。不给就按真车的那张单子。
    public func sendC2P(_ command: UInt32, _ body: Data = Data(), readsReply: Bool? = nil) async {
        guard let session = live.value else { return }
        guard readsReply ?? ![0x102B0, 0x10310, 0x10320, 0x10330].contains(command) else {
            try? await session.c2p.send(EasyConnFraming.business(command, body))
            return
        }
        let ticket = await session.ledger.post(command, body, on: session.c2p)
        await waitingForThePhone("等手机对 C2P 请求 0x\(String(command, radix: 16)) 的回包（账上第 \(ticket) 个）") {
            await session.ledger.waitUntilSettled(ticket)
        }
    }

    /// 车机问手机在哪，问完之后的结果。
    public enum LocationQueryOutcome: Sendable, Equatable {
        /// 有一次得到了位置（之后不再问）。一共问了几次。
        case fix(asked: Int)
        /// 问满了，最后一次的应答读得过去，说的是没有位置。
        case noFix(asked: Int)
        /// 问满了，最后一次的应答读不过去（「不支持」、内容不全、类型不对）。
        case unreadable(asked: Int)
    }

    /// 车机问位置隔多久问一次、一共问几次。测试台实测：得到「不支持」是隔 2 秒问、
    /// 一共 3 次；得到读得过去的「没有位置」**也是**隔 2 秒问、一共 3 次（三次均正常收到应答并继续问满
    /// 3 次）。所以这 3 次不是「读不过去才重试」，是它没拿到位置就问满 3 次。
    public static let measuredLocationQueryInterval = TimeSpan.seconds(2)
    public static let measuredLocationQueries = 3

    /// 车机问手机在哪（`0x10430`）。
    ///
    /// 规矩：请求不带内容；应答要是 `0x10431`，里面 `status`（布尔）、`longitude`、`latitude`（数）三项都在才
    /// 读得过去。没拿到位置（读不过去，或者读得过去但
    /// `status` 是假）就隔 2 秒再问，一共问 3 次（测试台实测，见上）。拿到位置之后还问不问没测过，这里按
    /// 「不再问」摆。连接先断了、或者当前没有会话，返回 nil。
    public func queryPhoneLocation() async -> LocationQueryOutcome? {
        guard let session = live.value else { return nil }
        var asked = 0
        while true {
            let ticket = await session.ledger.post(EasyConnLocationQuery.command, on: session.c2p)
            await waitingForThePhone("等手机答位置（C2P 账上第 \(ticket) 个）") {
                await session.ledger.waitUntilSettled(ticket)
            }
            asked += 1
            guard let reply = await session.ledger.reply(to: ticket) else { return nil }
            var answer: LocationAnswer?
            if reply.command == EasyConnLocationQuery.replyCommand {
                answer = try? JSONDecoder().decode(LocationAnswer.self, from: reply.body)
            }
            if answer?.status == true { return .fix(asked: asked) }
            guard asked < Self.measuredLocationQueries else {
                return answer == nil ? .unreadable(asked: asked) : .noFix(asked: asked)
            }
            await session.clock.sleep(for: Self.measuredLocationQueryInterval)
        }
    }

    /// 车机读位置应答时要的三项。类型不对（`status` 不是布尔、经纬度不是数）也读不过去。
    private struct LocationAnswer: Decodable {
        let status: Bool
        let longitude: Double
        let latitude: Double
    }

    /// 车机请手机停止投屏（C2P `0x106F0`，不带内容）。
    /// 等到手机的应答就返回它的命令号（`0x106F1` 是照办，`0x80000010` 是
    /// 「不支持」），也记在 `mirror.stopRequestAnswers`。
    ///
    /// 真车的做法：发完同步等 `0x106F1`，等到就返回，**自己不关那四条连接、不关
    /// 邀请口、不停广播**——靠手机把连接拆掉。这里照它：只问不关，广播照旧，之后来的邀请照旧接——手机要是又来
    /// 邀请，车机会被拉回投屏，那正是这条命令要防的。`closing: true` 摆的是车机上层随后自己把四条连接关了的那
    /// 一种。（不是每一版车机应用都会发这一句。）
    /// 连接先断了、或者当前没有会话，返回 nil。
    @discardableResult
    public func requestStop(closing: Bool = false) async -> UInt32? {
        guard let session = live.value else { return nil }
        let ticket = await session.ledger.post(EasyConnCommand.C2P.requestAppStopService, on: session.c2p)
        await waitingForThePhone("等手机答「请停止投屏」（C2P 账上第 \(ticket) 个）") {
            await session.ledger.waitUntilSettled(ticket)
        }
        let answer = await session.ledger.reply(to: ticket)?.command
        if let answer { await mirror.recordStopRequestAnswer(answer) }
        if closing { await dropSession() }
        return answer
    }

    /// 车机在 C2P 上发出去、还没等到手机回包的命令。真车等不到回包，10 秒后拆会话。
    public func unansweredC2P() async -> [UInt32] {
        guard let session = live.value else { return [] }
        return await session.ledger.unanswered
    }

    public func start(env: RuntimeEnv) {
        guard let listener = try? env.fabric.listen(on: inviteEndpoint) else { return }
        let fabric = env.fabric
        let clock = env.clock
        guard disconnectSettleTime != nil else {
            Task {
                for await invite in listener.connections {
                    if await self.answer(invite) {
                        await self.pulledToForeground()
                        await self.connectBack(fabric: fabric, clock: clock, onSessionEnd: {})
                    }
                    if !self.reconnectable { break }
                }
            }
            return
        }
        // 邀请按到达的先后逐个应答；空闲才反连，会话在后台跑，不挡后面的邀请。
        serveInvites(on: listener, fabric: fabric, clock: clock, gate: InviteGate())
    }

    /// 在邀请口上一个一个地应答邀请（开了 `disconnectSettleTime` 的那一档）。
    ///
    /// 开了 `refusesInvitesWhileInSession`：执行一个邀请的那一刻把这个口关掉、不再读它，车机认定那条会话
    /// 结束时重新听、接着应答。
    private func serveInvites(
        on listener: any TransportListener, fabric: any TransportFabric, clock: any TimeSource,
        gate: InviteGate
    ) {
        let mirror = self.mirror
        let closesTheDoor = refusesInvitesWhileInSession
        let inviteEndpoint = self.inviteEndpoint
        Task {
            for await invite in listener.connections {
                // 执不执行这个邀请在应答之前定下来、记下来：对端收到应答时，「这个邀请被丢掉了」已经记在
                // `invitesIgnored` 里（用例等到手机这头拿到应答就可以看这个数）。
                var executes = false
                let answered = await self.answer(invite) {
                    executes = gate.tryEnter()
                    if !executes { await mirror.countIgnoredInvite() }
                }
                guard answered else { continue }
                // 邀请把投屏应用拉回前台——不管车机执不执行这个邀请。会话还连着的话，应用回到前台时
                // 自己把控制口、视频口连回来。
                if await self.pulledToForeground(), let session = self.live.value,
                    await !session.ledger.isClosed
                {
                    Task { await self.returnToForeground(session) }
                }
                guard executes else { continue }
                // 先把口关掉再去反连：手机看到反连的时候，再连邀请口已经是被拒。
                if closesTheDoor { await listener.close() }
                Task {
                    await self.connectBack(fabric: fabric, clock: clock) {
                        gate.leave()
                        guard closesTheDoor, let reopened = try? fabric.listen(on: inviteEndpoint) else {
                            return
                        }
                        self.serveInvites(on: reopened, fabric: fabric, clock: clock, gate: gate)
                    }
                }
                if closesTheDoor { return }
            }
        }
    }

    /// 来了一个邀请：司机要是正在别的界面，投屏应用被拉回前台，记一次。返回是不是发生了这种事。
    @discardableResult
    private func pulledToForeground() async -> Bool {
        guard foreground.comeBack() else { return false }
        await mirror.countForegroundHijack()
        return true
    }

    /// 被邀请拉回前台之后：和司机自己回来一样，报「回到前台」、把两条口连回来。
    private func returnToForeground(_ session: LiveSession.Parts) async {
        await sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.foreground))
        await reopenMirror(session)
    }

    /// 读一个邀请并应答。读到的不是邀请就只关连接，返回 false。
    ///
    /// - Parameter beforeAnswering: 是邀请的话，记完数、发应答之前调一次（定下执不执行它）。
    private func answer(
        _ invite: any Transport, beforeAnswering: () async -> Void = {}
    ) async -> Bool {
        let reader = ChannelReader(invite)
        guard let packet = try? await reader.nextBusiness(), packet.command == 0x70000010 else {
            await invite.close()
            return false
        }
        // 按车机邀请分类规则，从邀请里的 phoneType 判定传输类型（iOS WiFi App vs 安卓）。
        await mirror.setTransportClass(EasyConnInvite.classify(inviteBody: packet.body))
        // 先记数再应答：对端收到应答时，这个邀请和它之前的邀请一定都已经记在 `invitesAnswered` 里。
        await mirror.countAnsweredInvite()
        await beforeAnswering()
        let ack = EasyConnFraming.business(0x70000011, Self.json(["status": true]))
        try? await invite.send(ack)
        await invite.close()
        return true
    }

    /// 执行一次邀请：反连各通道并跑完脚本。
    /// - Parameter onSessionEnd: 车机认定这次会话结束时调一次：发现断开（并等够了收尾前的那段时间），
    ///   或者（开了 `disconnectSettleTime` 时）反连没建起来。只有开了 `tearDownAllOnDrop` 车机才会发现断开。
    private func connectBack(
        fabric: any TransportFabric, clock: any TimeSource, onSessionEnd: @escaping @Sendable () -> Void
    ) async {
        // 反连建到一半失败：默认原样留着已建的连接（旧行为）。开了 `disconnectSettleTime` 时车机必须
        // 回到空闲，否则之后的邀请全被丢掉，所以关掉已建的连接，过同样长的时间结束会话。
        let settle = disconnectSettleTime
        var opened: [any Transport] = []
        func abandon() async {
            guard let settle else { return }
            for transport in opened { await transport.close() }
            _ = FixtureClock(clock).schedule(after: settle) { onSessionEnd() }
        }

        // iOS WiFi App 严格分阶段反连（真接收端实测）：
        // 10922 先建第 1 条（C2P：0x10000/0x10010 握手），完成后再建第 2 条（P2C：0x20000），
        // 两条都完成才连控制 10711，控制握手完才连视频 10710。
        let biz1Link = await waitingForThePhone("在连手机的业务口第一条（10922）") {
            try? await fabric.connect(to: endpoint(10922))
        }
        guard let biz1 = biz1Link else {
            await abandon()
            return
        }
        opened.append(biz1)
        let biz1Reader = ChannelReader(biz1)
        try? await biz1.send(EasyConnFraming.business(0x10000))
        // 期待 0x10001
        _ = await waitingForThePhone("等手机对握手 0x10000 的应答") { try? await biz1Reader.nextBusiness() }
        // 类型写明：值的种类不一样的字典靠上下文去推，两边的编译器版本认得不一样（见 `terminalFailure` 那一处）。
        var carInfo: [String: Any] = [
            "HUName": "HeadUnit-Demo", "carBrand": "DemoBrand",
            "carModel": "DemoModel", "btAddress": "AA:BB:CC:DD:EE:FF",
            "screenType": 1, "dpi": 160, "socketTimeoutPeriodWifi": 15,
            "supportHID": true,
        ]
        if let reportedHUID { carInfo["HUID"] = reportedHUID }
        if let saysItHasAMicrophone { carInfo["supportMic"] = saysItHasAMicrophone }
        try? await biz1.send(EasyConnFraming.business(0x10010, Self.json(carInfo)))
        // 期待 0x10011。手机在里面要没要「画面的口断了只重建画面」，车机认的话记下来。
        let phoneInfo = await waitingForThePhone("等手机对车机信息 0x10010 的应答") {
            try? await biz1Reader.nextBusiness()
        }
        let rebuildsMirror =
            mirrorRebuildDelay != nil && Self.asksForMirrorRebuild(phoneInfo: phoneInfo?.body)

        let biz2Link = await waitingForThePhone("在连手机的业务口第二条（10922）") {
            try? await fabric.connect(to: endpoint(10922))
        }
        guard let biz2 = biz2Link else {
            await abandon()
            return
        }
        opened.append(biz2)
        let biz2Reader = ChannelReader(biz2)
        try? await biz2.send(EasyConnFraming.business(0x20000))
        // 期待 0x20001
        _ = await waitingForThePhone("等手机对握手 0x20000 的应答") { try? await biz2Reader.nextBusiness() }

        await runCar(
            c2p: biz1, c2pReader: biz1Reader, p2c: biz2, p2cReader: biz2Reader, fabric: fabric,
            clock: clock, rebuildsMirror: rebuildsMirror, abandon: abandon, onSessionEnd: onSessionEnd)
    }

    /// 手机的 `0x10011` 里有没有 `"mirrorRequestReconnect": true`。
    private static func asksForMirrorRebuild(phoneInfo body: Data?) -> Bool {
        guard let body, let object = try? JSONSerialization.jsonObject(with: body),
            let info = object as? [String: Any]
        else { return false }
        return info["mirrorRequestReconnect"] as? Bool == true
    }

    /// `c2p`（业务 #1）：车→手机握手与事件（实体按键/昼夜）；`p2c`（业务 #2）：手机→车下行
    /// （音频/音乐/HUD/天气/车麦请求）都从这里收。业务口两条建好之后才连控制口、视频口（`openMirror`）。
    private func runCar(
        c2p: any Transport, c2pReader: ChannelReader, p2c: any Transport, p2cReader: ChannelReader,
        fabric: any TransportFabric, clock: any TimeSource, rebuildsMirror: Bool,
        abandon: () async -> Void, onSessionEnd: @escaping @Sendable () -> Void
    ) async {
        let biz = p2c  // 手机→车下行与车麦回传走 P2C；实体按键/昼夜用 c2p（见末尾）。
        let bizReader = p2cReader
        let channels = SessionChannels(
            [c2p, p2c], settle: disconnectSettleTime.map { (clock, $0) }, partial: partialDropTimes,
            onEnded: onSessionEnd)
        let tearDownAllOnDrop = self.tearDownAllOnDrop
        // 这是这台车机的第几条会话（从 0 数）：`mirrorDelays` 按它取。
        let ordinal = sessionTally.value
        sessionTally.add()
        // 握手之后 C2P 上手机只该发车机请求的回包。逐个对账，多出来的记下；读到头就是这条连接断了。
        let ledger = C2PLedger()
        let audio = self.carAudio
        let mirror = self.mirror
        let live = self.live
        // 布局先按「手机照单应答」摆着，等读到应答再改成实际的。
        let (width, height) = requested.current
        let layout = MirrorLayout(area: (width, height), replied: (width, height))
        let link = MirrorLink()
        // 画面这一路从会话一登记就算「正在连」：这之后任何时刻来的「退到后台」都等它连完再关。
        link.beginOpening()
        let p2cSync = C2PLedger()
        // 授权校验（`0x103B0`）的结局：读 C2P 的循环报上来（真 = 被回了「不支持」），开画面之前等它。
        let (licenseVerdicts, licenseVerdict) = AsyncStream<Bool>.makeStream()
        let session = LiveSession.Parts(
            c2p: c2p, p2c: p2c, p2cSync: p2cSync, ledger: ledger, channels: channels, link: link,
            layout: layout, fabric: fabric, clock: clock, rebuildsMirror: rebuildsMirror)
        live.set(session)
        let beats = Heartbeats()
        Task {
            while let packet = try? await c2pReader.nextBusiness() {
                guard let request = await ledger.settle(packet.command, body: packet.body) else {
                    await mirror.recordUnsolicitedC2P(packet.command)
                    continue
                }
                if request == 0x7000_0000 { await mirror.countHeartbeatAnswered() }
                // 没有激活的车机：授权校验得到的是「不支持」，它弹「软件尚未激活」，过一会儿拆掉整条会话。
                if request == EasyConnCommand.C2P.checkCarUuid {
                    let refused = packet.command == 0x8000_0010
                    if refused {
                        // 先上定时器、再记数：看到这个计数的人（用例）可以认定定时器已经在钟上。
                        _ = clock.schedule(after: Self.measuredNotActivatedTeardown) {
                            Task { await channels.closeNow() }
                        }
                        await mirror.countNotActivatedTeardown()
                    }
                    licenseVerdict.yield(refused)
                }
            }
            licenseVerdict.finish()
            beats.stop()
            await ledger.close()
            // 先动手收尾、再记「业务口读到头了」：收尾要先等一段的车机，那个定时器是在 `closeAll` 里挂上的。
            // 看到这一笔的人（用例）可以认定定时器已经在钟上——反过来的话，用例等到这一笔就拨钟，定时器挂在
            // 拨钟之后、永远不到点，车机一直觉得上一条会话还连着，下一个邀请它只应答不执行。
            if tearDownAllOnDrop { await channels.dropped(.c2p) }
            await mirror.markC2PEnded()
        }
        // 授权校验：真车每次连接都在 C2P 上查一次，查哪一种看它激活没有。
        switch license {
        case .unchecked:
            break
        case .activated:
            Task { await self.sendC2P(EasyConnCommand.C2P.checkSN, Self.json(["sn": "SIM-SN-0001"])) }
        case .notActivated:
            Task {
                await self.sendC2P(EasyConnCommand.C2P.checkCarUuid, Self.json(["uuid": "SIM-UUID-0001"]))
            }
        }
        // 真车在 C2P 上每 3 秒发一次心跳。开了才发（按 `env.clock` 计时）；这条连接读到头就停。
        // 下一次的定时器在到点的回调里当场排上（虚拟时钟上不会因为任务调度得慢而越排越晚），
        // 到点的次数也当场记下：用例拨钟之后可以等「到点的都被应答了」再接着拨。
        if let heartbeatInterval {
            let tally = self.heartbeatTally
            let beat: @Sendable () -> Void = {
                tally.add()
                Task {
                    if await ledger.isClosed { return }
                    await ledger.post(0x7000_0000, on: c2p)
                }
            }
            beats.start(on: clock, every: heartbeatInterval, beat)
        }

        // 业务通道后台：收音频（AudioStart JSON + AudioData 裸载荷）并记录。
        // 任务随业务流关闭自然结束（不绑定 runCar 的返回，音频可能晚于视频拉取完成）。
        let recorder = self.recorder
        let nowPlaying = self.nowPlaying
        let navHud = self.navHud
        let phoneCalls = self.phoneCalls
        let vrTexts = self.vrTexts
        let inputStarts = self.inputStarts
        let inputTexts = self.inputTexts
        let hudPictures = self.hudPictures
        let weatherPayloads = self.weatherPayloads
        let vrTips = self.vrTips
        let p2cHeartbeatAnswers = self.p2cHeartbeatAnswers
        let playout = self.playout
        playout.use(clock)
        Task {
            var pictureReasm = EasyConnHudPicture.Reassembler()
            // 这条业务口上开的播放器记在它名下。
            let connection = UUID()
            while let packet = try? await bizReader.nextBusiness() {
                // 车机 P2C 通道规矩：声音数据不回包；偶数请求号处理完回「请求号 + 1」；
                // 其余命令号（如误发回执号）回 `0x80000010`。
                // 认请求号用的是常见 P2C 偶数请求号段（末位为 0），而不是查我们自己的命令表：表要是又填错了，
                // 这里才看得出来。
                // `syncP2C()` 发的那个包的应答：对上账，不当成手机发来的命令。
                if packet.command == 0x7000_0001, await p2cSync.settle(packet.command) != nil { continue }
                if packet.command == 0x7000_0000 {
                    await mirror.countP2CHeartbeat()
                    // 这条连接变成了「只进不出」（用例拨的）：心跳收到了，应答不发。
                    if !p2cHeartbeatAnswers.isOn {
                        heldP2CHeartbeats.add(packet.extra)
                        await mirror.countP2CHeartbeatSettled()
                        continue
                    }
                }
                if EasyConnAudio.audioType(forDataCommand: packet.command) == nil {
                    let looksLikeARequest =
                        (0x20010...0x204C0).contains(packet.command) && packet.command & 0xF == 0
                    if looksLikeARequest || packet.command == 0x7000_0000 || packet.command == 0x7000_0030 {
                        try? await biz.send(
                            EasyConnFraming.business(packet.command &+ 1, extra: packet.extra))
                        if packet.command == 0x7000_0000 { await mirror.countP2CHeartbeatSettled() }
                    } else {
                        await mirror.recordUnsupportedP2C(packet.command)
                        try? await biz.send(EasyConnFraming.business(0x8000_0010, extra: packet.extra))
                    }
                }
                if packet.command == EasyConnAudio.startCommand {
                    // 读不出来的声明真车整包丢掉：只记个数。
                    if let config = try? EasyConnAudio.parseStart(packet.body) {
                        let (stoleFocus, duckedOther, accepted) = await audio.started(config, on: connection)
                        // 队列和断音的账只给音乐那一种类型记（`CarAudioPlayout` 照的是真车的音乐队列）。
                        if accepted, config.type == .music { playout.started(config, at: clock.now()) }
                        if stoleFocus { await mirror.countAudioFocusSteal() }
                        if duckedOther { await mirror.countAudioDuckOfOtherSource() }
                        await mirror.logAudioStart(config, accepted: accepted)
                    }
                    await mirror.countAudioStart()
                } else if packet.command == EasyConnAudio.stopCommand {
                    await audio.stoppedByPhone(EasyConnAudio.parseStop(packet.body), on: connection)
                    await mirror.countAudioStop()
                } else if packet.command == EasyConnAudio.acquireBluetoothCommand {
                    await mirror.recordBluetoothAudioAcquire(
                        sendPlayEvent: EasyConnAudio.parseAcquireBluetooth(packet.body))
                } else if let type = EasyConnAudio.audioType(forDataCommand: packet.command) {
                    // 这种类型的播放器没开（没声明过、被叫停了、永久失去了焦点）或者静着音：数据丢掉。
                    guard let player = await audio.player(for: type, on: connection) else {
                        await mirror.countDiscardedAudio()
                        continue
                    }
                    // 队列满了：真车把新来的这一包丢掉。
                    if type == .music {
                        guard playout.accept(bytes: packet.body.count, at: clock.now()) else { continue }
                    }
                    // 放出来的声音照播放器声明的格式记——声明和数据对不上，记下来的就是变了调的那一种。
                    // 哪一路：音乐那一种类型记成 `main`，导航播报记成 `alternate`，别的照 `main`。
                    await recorder.record(
                        .audio(
                            AudioFrame(
                                encoding: .pcm, payload: packet.body, ptsNanos: 0,
                                sampleRate: player.sampleRate, channels: player.channel,
                                lane: type == .tts ? .alternate : .main)))
                } else if packet.command == EasyConnMusic.infoCommand {
                    if let info = try? EasyConnMusic.decodeInfo(packet.body) {
                        await nowPlaying.record(info)
                    }
                } else if packet.command == EasyConnMusic.coverCommand {
                    if let cover = try? EasyConnMusic.decodeCover(packet.body) {
                        await nowPlaying.attachCover(format: cover.format, data: cover.data)
                    }
                } else if packet.command == EasyConnNavHud.hudCommand {
                    if let info = try? EasyConnNavHud.decode(packet.body) {
                        await navHud.record(info)
                    }
                } else if packet.command == EasyConnPhoneCall.command {
                    if let info = try? EasyConnPhoneCall.decode(packet.body) {
                        await phoneCalls.record(info)
                    }
                } else if packet.command == EasyConnVRText.command {
                    if let info = try? EasyConnVRText.decode(packet.body) {
                        await vrTexts.record(info)
                    }
                } else if packet.command == EasyConnInput.startCommand {
                    if let info = try? EasyConnInput.decodeStart(packet.body) {
                        await inputStarts.record(info)
                    }
                } else if packet.command == EasyConnInput.textCommand {
                    await inputTexts.record(EasyConnInput.decodeText(packet.body))
                } else if packet.command == EasyConnMicUplink.startCommand {
                    // 车机收到录车麦请求 → 在 C2P 上发两包 0x10060 裸 PCM（模拟车载麦克风上行）。
                    // 真车每发一包都同步等 0x10061；这里记在「等回包」的账上，不等它（等的话手机不回，
                    // 这条读循环就卡死了）——没回的留在 `unansweredC2P()` 里。
                    let config = try? EasyConnMicUplink.decodeStartConfig(packet.body)
                    await mirror.noteMicrophoneRequest(sampleRate: config?.sampleRate ?? 0)
                    var packets = [Data([0x11, 0x22, 0x33, 0x44]), Data([0x55, 0x66, 0x77, 0x88])]
                    if let count = microphonePackets, let rate = config?.sampleRate {
                        packets = Self.microphonePackets(
                            count, sampleRate: rate, bytes: microphonePacketBytes)
                    }
                    for pcm in packets {
                        await ledger.post(EasyConnMicUplink.audioDataCommand, pcm, on: c2p)
                        await mirror.countMicrophonePacket()
                    }
                } else if packet.command == EasyConnMicUplink.stopCommand {
                    await mirror.countMicrophoneStop()
                } else if packet.command == EasyConnHudPicture.junctionCommand
                    || packet.command == EasyConnHudPicture.laneCommand
                {
                    // 路口/车道放大图：按序重组分片，凑齐整图即记录。
                    if let info = pictureReasm.feed(packet.body) {
                        await hudPictures.record(info)
                    }
                } else if packet.command == EasyConnCommand.P2C.weatherResult {
                    await weatherPayloads.record(String(decoding: packet.body, as: UTF8.self))
                } else if packet.command == EasyConnCommand.P2C.vRTipsResult {
                    await vrTips.record(String(decoding: packet.body, as: UTF8.self))
                }
            }
            playout.flush(at: clock.now())
            await audio.connectionEnded(connection)
            await p2cSync.close()
            if tearDownAllOnDrop { await channels.dropped(.p2c) }
        }

        // 没有激活的车机先等授权校验的结局：被回了「不支持」（或者没等到应答这条连接就断了），画面这一路
        // 不建了——真接收端拆会话的时候，控制口、视频口它都还没来连。
        if license == .notActivated {
            var verdicts = licenseVerdicts.makeAsyncIterator()
            if await verdicts.next() != false {
                link.endOpening()
                return
            }
        }
        // 这条会话在连控制口之前要多等一段的（见 `mirrorDelays`）：等。等完业务口第一条已经断了，画面这一路
        // 不建了（和上面没激活的那种一样收场：会话怎么结束由读业务口的那两个循环管）。
        if let delay = mirrorDelay(forSession: ordinal) {
            await wait(delay, on: clock)
            if await ledger.isClosed {
                link.endOpening()
                return
            }
        }
        // 控制口、视频口：协商、心跳、启动，然后拉帧。
        switch await openMirror(session, first: true) {
        case .opened(let generation, let opening):
            await runPulls(session, generation: generation, opening: opening)
        case .notConnected: await abandon()
        case .handshakeFailed: break
        }
    }

    private func mirrorDelay(forSession ordinal: Int) -> TimeSpan? {
        guard mirrorDelays.indices.contains(ordinal), mirrorDelays[ordinal].nanos > 0 else { return nil }
        return mirrorDelays[ordinal]
    }

    /// 在车机自己的定时器上等一段（不计入虚拟时钟的 `pendingCount`）。先挂定时器、再记「开始等了」。
    private func wait(_ delay: TimeSpan, on clock: any TimeSource) async {
        let tally = mirrorDelayTally
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            _ = FixtureClock(clock).schedule(after: delay) { waiter.resume() }
            tally.add()
        }
    }

    private enum MirrorOpening {
        /// 连上了：这一对连接的序号，和这是画面第几次打开（`MirrorLayout.frameArrived` 认它）。
        case opened(generation: Int, opening: Int)
        /// 控制口或视频口连不上手机。
        case notConnected
        /// 连上了，手机没按规矩应答。
        case handshakeFailed
    }

    /// 车机的投屏页面开始显示：连控制口，走视频配置、心跳、启动，再连视频口。会话开头做一次，
    /// 车机应用每次从后台回到前台再做一次（真车如此：回前台时两条都重新连、配置重新发）。
    ///
    /// 调之前先 `session.link.beginOpening()`；这里无论连没连成，返回时都记一次连完。
    private func openMirror(_ session: LiveSession.Parts, first: Bool) async -> MirrorOpening {
        defer { session.link.endOpening() }
        let (channels, layout, mirror) = (session.channels, session.layout, self.mirror)
        let tearDownAllOnDrop = self.tearDownAllOnDrop
        // iOS WiFi App 严格分阶段反连（真接收端实测）：业务两条都完成才连控制 10711，
        // 控制握手（配置、启动）走完才连视频 10710。
        let ctrlLink = await waitingForThePhone("在连手机的控制口（10711）") {
            try? await session.fabric.connect(to: endpoint(10711))
        }
        guard let ctrl = ctrlLink else { return .notConnected }
        await channels.track(ctrl)
        let ctrlReader = ChannelReader(ctrl)
        let (width, height) = requested.current
        try? await ctrl.send(
            EasyConnFraming.control(0x10, captureConfig(width: width, height: height)))
        // 0x11 应答：encoder(4) + 码流宽(2) + 码流高(2)。车机把它当作手机的实际码流尺寸。
        var replied = (width: width, height: height)
        let configReply = await waitingForThePhone("等手机对视频配置 0x10 的应答") {
            try? await ctrlReader.nextControl()
        }
        if let reply = configReply, reply.command == 0x11, reply.body.count >= 8 {
            replied = (
                Int(EasyConnFraming.readLE(reply.body, 4, 2)),
                Int(EasyConnFraming.readLE(reply.body, 6, 2))
            )
            await mirror.logVideo("应答 \(replied.width)×\(replied.height)")
        }
        let opening =
            first
            ? await layout.negotiated(replied: replied)
            : await layout.reopened(area: (width, height), replied: replied)
        let view = await layout.view
        await mirror.setSizes(
            replied: replied, view: (view.width, view.height), offset: (view.offsetX, view.offsetY))
        try? await ctrl.send(EasyConnFraming.control(0x40))
        let beatReply = await waitingForThePhone("等手机对控制口心跳 0x40 的应答") {
            try? await ctrlReader.nextControl()
        }
        guard let beat = beatReply, beat.command == 0x41 else {
            // 心跳未应答按断链处理
            if tearDownAllOnDrop { await channels.closeAll() }
            return .handshakeFailed
        }
        try? await ctrl.send(EasyConnFraming.control(0x70))
        // 期待 0x71
        _ = await waitingForThePhone("等手机对启动 0x70 的应答") { try? await ctrlReader.nextControl() }
        let mediaLink = await waitingForThePhone("在连手机的视频口（10710）") {
            try? await session.fabric.connect(to: endpoint(10710))
        }
        guard let media = mediaLink else {
            await ctrl.close()
            return .notConnected
        }
        await channels.track(media)
        let controlReplies = ControlReplies()
        let link = session.link
        let generation = link.opened(ctrl: ctrl, media: media, replies: controlReplies)
        // 控制口握手到此读完。之后手机在上面只会发两种东西：对会话中途那次视频配置的应答，和心跳的应答。
        // 读到头就是这条连接断了——除非是车机自己关的（退到后台）。
        let heartbeat = controlHeartbeatInterval.map { interval in
            ControlHeartbeat(clock: session.clock, interval: interval) {
                Task { try? await ctrl.send(EasyConnFraming.control(0x40)) }
            }
        }
        heartbeat?.armNext()
        Task {
            while let packet = try? await ctrlReader.nextControl() {
                if packet.command == 0x11 {
                    await controlReplies.deliver(packet)
                } else if packet.command == 0x41, let heartbeat {
                    // 先挂下一次的定时器、后记数：用例是盯着这个数拨钟的，数先到的话它当场把钟拨过去，
                    // 下一次心跳还没挂上，就排到了再下一秒（机器忙的时候撞得到）。
                    heartbeat.armNext()
                    await mirror.countControlHeartbeatAnswered()
                }
            }
            heartbeat?.stop()
            await controlReplies.close()
            if link.wasClosedByCar(generation) { return }
            // 控制口被手机关了。这条会话是「画面的口断了只重建画面」的话，不拆会话。
            if await self.rebuildMirror(session, generation: generation) { return }
            if tearDownAllOnDrop { await channels.dropped(.control) }
        }
        return .opened(generation: generation, opening: opening)
    }

    /// 第 `generation` 对里有一条被手机关了。这条会话是「画面的口断了只重建画面」的话（手机在握手里要了、
    /// 车机也认），不拆会话：放下这一对，过 `mirrorRebuildDelay` 再自己连回来。返回 true 表示这件事归
    /// 这里管了，调用方不用再按掉线处理；不是这种会话返回 false。
    private func rebuildMirror(_ session: LiveSession.Parts, generation: Int) async -> Bool {
        guard session.rebuildsMirror, let delay = mirrorRebuildDelay else { return false }
        // 业务口已经没了，或者车机已经在收这次会话：这是整条会话在断，不是只断了画面。
        if await session.ledger.isClosed { return false }
        if session.channels.isEnding { return false }
        // 两条口的读循环都会走到这里：另一条已经动过手了，这一条什么都不用做。
        guard let pair = session.link.releaseForRebuild(generation) else { return true }
        await mirror.countMirrorRebuild()
        // 先上计时、再关口：看到口被关的人（用例）可以认定计时已经在走。
        _ = session.clock.schedule(after: delay) {
            Task { await self.reconnectMirror(session, after: generation) }
        }
        await pair.media?.close()
        await pair.ctrl?.close()
        return true
    }

    /// 放下第 `generation` 对之后到点了：业务口还连着、投屏应用还在前台、这期间画面也没有因为别的原因
    /// 连回来，就重新连控制口和视频口，接着拉帧。手机不在听就隔一会儿再试。
    private func reconnectMirror(_ session: LiveSession.Parts, after generation: Int) async {
        while await !session.ledger.isClosed, !session.channels.isEnding, !foreground.isAway,
            session.link.beginOpeningIfStillDown(since: generation)
        {
            switch await openMirror(session, first: false) {
            case .opened(let opened, let opening):
                await runPulls(session, generation: opened, opening: opening)
                return
            case .handshakeFailed:
                return
            case .notConnected:
                await session.clock.sleep(for: Self.measuredMirrorRebuildRetry)
            }
        }
    }

    /// 在第 `generation` 对连接的视频口上拉帧，直到这次会话收满 `pullCount` 帧（然后把该回传的发掉），
    /// 或者视频口读不下去了。
    ///
    /// **没收满就读不下去的，不发回传。**回传（默认的那一组触控 / 按键 / 昼夜，或者脚本里的触控）是「看完了
    /// 这么多帧之后司机做的事」；画面的口半路没了，真车机不会这时候凭空点一下屏、按一下键、报一次夜里。原来
    /// 这条路照发：接收端因为判活把画面的口重建一遍的时候（用例把钟拨过了门槛这一类意外），经控制器的台子上
    /// 凭空多出一次「车机报了夜里」和一下触控，用例红在别处、看不出来由（`CarPlayDayNight…` 的现场）。
    /// 别的几条口照旧留着不关（这一档车机本来就不拆会话），只是不再出声。
    private func runPulls(_ session: LiveSession.Parts, generation: Int, opening: Int) async {
        let (channels, layout, link, clock) = (session.channels, session.layout, session.link, session.clock)
        let (mirror, recorder, tearDownAllOnDrop) = (self.mirror, self.recorder, self.tearDownAllOnDrop)
        guard let media = link.video(generation), let ctrl = link.ctrl else { return }
        let mediaReader = ChannelReader(media)
        // 视频：持续拉帧，拉到空帧则让出重试，直到收满 pullCount 个非空帧。
        // Wi-Fi AppMirror 帧为 [4 字节长度][裸 Annex-B AU]（真接收端实测；非 Fubs264）。
        var attempts = 0
        // 每连一次视频口，播放器都是新建的：首帧校验重新来。
        var awaitingFirstFrame = enforceFirstFrameCheck
        // 视频口是不是车机自己因为静默超时关的。
        let silenceTimedOut = Switch(on: false)
        while link.framesShown < pullCount, attempts < pullCount * 5000 {
            attempts += 1
            // 静默计时在发出拉帧请求之前挂上：对端看到这条请求时，计时器一定已经在走。它是车机自己的定时器，
            // 走不计数的那一种（见 `FixtureClock`）。
            let silenceTimer = videoSilenceTimeout.map { limit in
                FixtureClock(clock).schedule(after: limit) {
                    silenceTimedOut.set(true)
                    Task { await media.close() }
                }
            }
            try? await media.send(EasyConnFraming.control(0x72))
            let pulled = await mediaReader.readPulledFrame()
            silenceTimer?.cancel()
            guard let body = pulled else {
                // 车机自己关的（退到后台）：这一对连接到此为止，会话照常。
                if link.wasClosedByCar(generation) { return }
                // 视频口读不下去了：对端关的，或静默超时自己关的。对端关的、这条会话又是「画面的口断了
                // 只重建画面」的：不拆会话（静默超时的不算，真车那种照旧拆）。
                if !silenceTimedOut.isOn, await rebuildMirror(session, generation: generation) { return }
                if tearDownAllOnDrop {
                    // 静默到点是车机自己认定会话没了；对端关的只是这一条断了。
                    if silenceTimedOut.isOn {
                        await channels.closeAll()
                    } else {
                        await channels.dropped(.video)
                    }
                }
                // 不拆会话的那一档：别的口留着，脚本到此为止——没收满，不发回传（见上面的说明）。
                return
            }
            if body.isEmpty {
                // 让别人先跑一轮再拉。不写 `Task.yield()`：它让出的那一小段，运行时不经
                // `swift_task_enqueueGlobal` 排队，数任务片段的用例设施（`QuietPoint`）看不见，会把
                // 「车机正要再拉」当成「都停下来了」。起一个空任务等它跑完，效果一样，看得见。
                await Task {}.value
                continue
            }
            // 带参数集的帧：它写的编码尺寸；会话中途改过尺寸、等的就是它的话，从这一帧起换布局。
            // 首帧尺寸校验（iOS 传输）：SPS 的宏块尺寸须等于应答尺寸，否则丢帧且继续当「首帧」等。
            // 这两样在布局那边一步做完（见 `MirrorLayout.frameArrived`）。
            var coded: (width: Int, height: Int)?
            if body.count > 5, body[body.startIndex + 4] & 0x1F == 7 {
                coded = EasyConnFirstFrameCheck.codedSize(firstFrame: body)
            }
            if let hold = frameHold.value { await hold() }
            guard
                let arrival = await layout.frameArrived(
                    body, coded: coded, checking: awaitingFirstFrame, opening: opening)
            else {
                // 画面已经重新打开过：这条连接是车机自己放下的，上面读到的不作数。
                return
            }
            if let (size, now) = arrival.switched {
                await mirror.setSizes(
                    replied: size, view: (now.width, now.height), offset: (now.offsetX, now.offsetY))
            }
            // 先换布局、核完首帧，再记：从时间线上看到这一帧的人，看到的布局已经是换过的，这一帧拒没拒
            // 也已经记了。
            await mirror.noteFrame(
                coded.map { "关键帧 \($0.width)×\($0.height)" } ?? "帧", rejected: arrival.rejected)
            if arrival.rejected { continue }
            awaitingFirstFrame = false
            await recorder.record(
                .video(
                    VideoFrame(
                        codec: .h264, annexB: body, ptsNanos: 0,
                        keyframe: Self.isKeyframeAU(body))))
            link.countShown()
        }

        if scriptedTouches.isEmpty {
            await sendDefaultReplies(
                view: await layout.view, ctrl: ctrl, c2p: session.c2p, ledger: session.ledger)
        } else {
            for body in scriptedTouches {
                try? await ctrl.send(EasyConnFraming.control(EasyConnTouch.controlCommand, body))
            }
        }
        await mirror.markRepliesSent()
        // 脚本走完后车机不再拉帧；要盯断连时由监视任务接手视频口的读取器。
        if tearDownAllOnDrop {
            Task {
                await mediaReader.drainUntilClosed()
                if !link.wasClosedByCar(generation) { await channels.dropped(.video) }
            }
        }
    }

    /// 车机麦克风录到的第 `index` 个采样（从这次录音开头数）：一个 1 kHz、幅度 8000 的正弦。
    public static func microphoneSample(_ index: Int, sampleRate: Int) -> Int16 {
        Int16((8_000 * sin(2 * Double.pi * 1_000 * Double(index) / Double(sampleRate))).rounded())
    }

    /// 照真接收端的样子切好的麦克风包：每包 30 毫秒，单声道 16 位小端。给了 `bytes` 就改成每包这么多字节
    /// （还是同一段声音，从头连着切）。
    static func microphonePackets(_ count: Int, sampleRate: Int, bytes: Int? = nil) -> [Data] {
        let perPacket = bytes ?? sampleRate * 30 / 1_000 * 2
        var pcm = Data(capacity: count * perPacket + 1)
        for index in 0..<((count * perPacket + 1) / 2) {
            let bits = UInt16(bitPattern: microphoneSample(index, sampleRate: sampleRate))
            pcm.append(UInt8(truncatingIfNeeded: bits))
            pcm.append(UInt8(truncatingIfNeeded: bits >> 8))
        }
        return (0..<count).map { pcm.subdata(in: ($0 * perPacket)..<(($0 + 1) * perPacket)) }
    }

    /// 没给脚本时的默认回传：一次触控、一次系统按键、一次实体按键、一次昼夜切换。
    private func sendDefaultReplies(
        view: (width: Int, height: Int, offsetX: Int, offsetY: Int), ctrl: any Transport,
        c2p: any Transport, ledger: C2PLedger
    ) async {
        // 回传一次触控：权威路径为控制通道 0x20、18 字节。
        // 点的是镜像视图的正中；和真车一样，
        // 线上发的是「视图内像素 − 留边偏移」（有符号 16 位）。
        var touch = Data()
        touch += EasyConnFraming.le(2, 2)  // eventType: 2 = DOWN（枚举值+1）
        touch += Self.signed16(view.width / 2 - view.offsetX)
        touch += Self.signed16(view.height / 2 - view.offsetY)
        touch += EasyConnFraming.le(0, 2)  // slot
        touch += EasyConnFraming.le(0, 2)  // keyCode（触控包此字段未定义，接收端须忽略）
        touch += EasyConnFraming.le(0) + EasyConnFraming.le(0)  // 时间戳(8)
        try? await ctrl.send(EasyConnFraming.control(EasyConnTouch.controlCommand, touch))

        // 回传一次系统按键（同 0x20 包，eventType=4、keyCode@8：0x414 = BACK）。
        var key = Data()
        key += EasyConnFraming.le(4, 2)  // eventType: 4 = 系统按键
        key += EasyConnFraming.le(0, 2) + EasyConnFraming.le(0, 2) + EasyConnFraming.le(0, 2)
        key += EasyConnFraming.le(0x414, 2)  // keyCode
        key += EasyConnFraming.le(0) + EasyConnFraming.le(0)  // 时间戳(8)
        try? await ctrl.send(EasyConnFraming.control(EasyConnTouch.controlCommand, key))

        // 回传一次实体按键（业务 0x10350，JSON；播放键单击）。车→手机事件走 C2P。
        await ledger.post(
            EasyConnButton.command, Self.json(["code": 4160, "type": 2, "channel": 0]), on: c2p)

        // 回传一次昼夜切换（业务 0x10200，JSON {night:true}）。
        await ledger.post(0x10200, Self.json(["night": true]), on: c2p)
    }

    /// 裸 Annex-B 访问单元是否为关键帧——含 SPS(7)/PPS(8)/IDR(5) 任一即解码恢复点，
    /// 扫起始码后那个 NAL 头的低 5 位。
    static func isKeyframeAU(_ annexB: Data) -> Bool {
        let bytes = Array(annexB)
        func isRecovery(_ nalHeader: UInt8) -> Bool {
            let type = nalHeader & 0x1F
            return type == 5 || type == 7 || type == 8
        }
        var i = 0
        while i + 3 < bytes.count {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    if isRecovery(bytes[i + 3]) { return true }
                    i += 3
                    continue
                }
                if i + 4 < bytes.count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    if isRecovery(bytes[i + 4]) { return true }
                    i += 4
                    continue
                }
            }
            i += 1
        }
        return false
    }

    /// 32 字节普通视频配置（布局照真车机发的那一种）。
    private func captureConfig(width: Int, height: Int) -> Data {
        EasyConnCapture.encode(
            EasyConnCapture.Config(width: width, height: height, fps: fps, quality: quality))
    }

    /// 车机镜像视图的布局算法（单精度 + 截断取整，与实测真车机一致）：
    /// 把手机应答的码流尺寸等比放进屏区并居中。留边的那个方向的偏移是「（屏区 − 视图）整除 2」，
    /// 另一个方向是 0。
    ///
    /// 真车回传触控时线上坐标比视图内像素少一个留边偏移。虚拟车机照做，这样发送端「把偏移加回去」的
    /// 处理在仿真里也经过检验。
    /// 刻意不复用手机侧的 `EasyConnCapture.viewSize` / `viewOffset`——两份独立实现互相校对。
    static func layoutView(areaWidth: Int, areaHeight: Int, mirrorWidth: Int, mirrorHeight: Int)
        -> (width: Int, height: Int, offsetX: Int, offsetY: Int)
    {
        let mirrorW = Float(mirrorWidth)
        let mirrorH = Float(mirrorHeight)
        let scaleX = Float(areaWidth) / mirrorW
        let scaleY = Float(areaHeight) / mirrorH
        if scaleX < scaleY {
            let fitted = Int(scaleX * mirrorH)
            return (areaWidth, fitted, 0, max(0, (areaHeight - fitted) / 2))
        }
        let fitted = Int(scaleY * mirrorW)
        return (fitted, areaHeight, max(0, (areaWidth - fitted) / 2), 0)
    }

    /// 有符号 16 位小端（触控坐标字段）。
    private static func signed16(_ value: Int) -> Data {
        EasyConnFraming.le(UInt32(UInt16(bitPattern: Int16(truncatingIfNeeded: value))), 2)
    }

    private static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }
}
