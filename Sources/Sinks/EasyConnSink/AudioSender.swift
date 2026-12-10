import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation

/// 亿连下行音频的保序 + 实时发送器（业务通道 0x20090 AudioStart + 0x6000_00x0 AudioData）。
///
/// 为什么单独一条写任务、不在 `SessionCoordinator` 的发帧循环里直接 `await biz.send`：
/// - **实时**：发帧循环是视频+音频共用的单线，音频的网络写一旦在慢链路上阻塞，后面的视频帧
///   就全排在它后面，画面跟着卡。这里把音频写搬到独立任务，发帧循环入队即返回，互不阻塞。
/// - **保序 + 延迟封顶**：音频必须按序播，不能乱序；但链路跟不上时，与其无限堆积让声音越来越滞后，
///   不如丢最旧的几帧把延迟压回来（丢帧=一次轻微断音，总比持续延迟强）。队列按 FIFO，
///   仅在积压超过 `maxBacklog` 时丢队头。
/// - 亿连该音频路是**裸 PCM**（AudioStart 的 `format` 填枚举值 3，即 16 位小端）；非 PCM 编码无法在此直送（会被车机当 PCM
///   播成噪声），故非 PCM 帧直接丢弃而不是送出去。真实链路里 CarPlay 接收端给的就是 PCM。
/// - **几路声音各放各的**：内容源可能同时出好几路（`AudioFrame.Lane`），采样率、声道数各不相同。车机那头
///   每种声音类型有自己的队列和播放器，播放器按声明的格式建——所以每种类型
///   各声明各的格式、各用各的数据命令号。都当成一种类型接着发的话，格式对不上的那一路会变调。
///   哪一路走哪种类型见 `audioType(for:)`；同一种类型上格式变了怎么办见 `deliver`。
/// - **起播先垫一小段**（`cushion`）：车机的播放器收到就放、严格按实时放、缓冲很小（真接收端上音乐那一种
///   只有 48 毫秒）。真手机的媒体声音是成批来的——0.4 秒一批、一批 17 包一起到——上一批刚好放完下一批才到，
///   晚到几毫秒就断几毫秒：三遍真机投屏车机那头断音 2.7%–4.8%，而车机里碰巧压着 2.5 秒的那一遍是 0。
///   所以每种类型头一包之前先发一小段静音：它一直压在车机的队列里当余量，下一批晚到这么久以内都不断，
///   代价是这种声音整体晚这么久。垫多少按类型分（`EasyConnAudioCushion`）。垫的那一段用光了（停了一阵
///   再响、源卡了一下）见 `padding(before:as:)`。
/// - **播报放完了要告诉车机**（`promptEndsAfter`）：音乐以外的那几种，车机申请的是「短暂」的声音焦点，
///   只有收到 AudioStop 才放掉。手机放完一句播报只是不再来包，所以这里断了一阵就替它发 AudioStop。
/// 每种声音起播之前先垫多长的静音（见 `AudioSender` 的说明）。
///
/// 垫多少照手机自己对这一路的设定来（真手机的系统日志，12 遍逐字相同）：
/// - 音乐那一路（`main` / `mainHigh`）：手机按「接收端有 1000 毫秒的抖动缓冲」来发，0.4 秒一批。垫 250 毫秒：
///   真接收端上不垫时每批断十几毫秒；批到达的晚点在浏览器那头录到的是 150 毫秒盖得住绝大多数、300 毫秒只剩
///   极少数大卡顿（那份录像含录的那台机器自己的抖动，是上界）。远在手机的 1000 毫秒之内。
/// - 播报那一路（`alternate`）：手机选的是 20 毫秒一包、按 80 毫秒缓冲。垫得比 80 毫秒多，就比手机预期的
///   晚了，所以取 80。真手机上实测过一句 6.28 秒、314 包、每 20 毫秒一包匀着到达的播报（见 `promptEndsAfter` 说明）。
///
/// - 音乐刚开始响的那一次多垫（`musicAtStart`，625 毫秒）：真机起播时头一批到达后第二批约隔 0.77 秒
///   才到，之后才是 0.4 秒一批——头一批比预期到达早了约 0.37 秒。只垫 250 毫秒时起播头一秒半会连断两次，
///   一开始就垫 625 毫秒（0.37 秒加 250 毫秒余量）可避免起播断音，且稳态延迟仍在 1000 毫秒内。
///
/// 250 毫秒那一档，真手机投测试台上的真接收端一遍（十几分钟），起播那两下之后手机这头估的断音是 0 次；
/// 起播多垫的 625 毫秒档用于消除开播初期的这两下断音（625 毫秒档是否完全消除未在实车上量过）。
public struct EasyConnAudioCushion: Sendable, Equatable {
    public var music: TimeSpan
    public var prompts: TimeSpan
    /// 音乐这一路从没有声音到开始有（刚起播、停了一秒以上又响）的那一次垫多少。
    public var musicAtStart: TimeSpan

    /// - Parameter musicAtStart: 不给就和 `music` 一样（起播不另外多垫）。
    public init(music: TimeSpan, prompts: TimeSpan, musicAtStart: TimeSpan? = nil) {
        self.music = music
        self.prompts = prompts
        self.musicAtStart = musicAtStart ?? music
    }

    public static let standard = EasyConnAudioCushion(
        music: .milliseconds(250), prompts: .milliseconds(80), musicAtStart: .milliseconds(625))

    func nanos(for type: EasyConnAudio.AudioType) -> Int64 {
        switch type {
        case .music: return music.nanos
        case .tts, .vr, .talkie: return prompts.nanos
        }
    }

    /// 这一路刚开始有声音的那一次垫多少。
    func nanosAtStart(for type: EasyConnAudio.AudioType) -> Int64 {
        type == .music ? max(musicAtStart.nanos, music.nanos) : nanos(for: type)
    }
}

actor AudioSender {
    /// 积压上限（帧）。按 ~20ms/帧算约 1 秒；只有链路真卡住才会触发丢弃。
    static let maxBacklog = 50
    /// 同一种类型上来了另一种格式的帧：连着来够这么多帧（中间没有夹着当前格式的帧）才换过去。
    /// 按 ~20ms/帧算约 0.1 秒。见 `deliver`。
    static let framesBeforeSwitching = 5

    /// 这一路声音用车机的哪种声音类型发。
    ///
    /// - `main`、`mainHigh` → 音乐。只出一路声音的源出的都是 `main`，一直是按音乐发的（车机为它申请长期的
    ///   声音焦点）。这两路按名字是同一个用途的两档，多半不同时响；真同时来了见 `deliver` 的那道保险。
    /// - `alternate` → 导航播报（TTS）：自己的播放器，和音乐叠着响；车机为它申请的是「短暂、可压低」的
    ///   焦点，停了就放。测试台上这种类型走网络是出声的。
    static func audioType(for lane: AudioFrame.Lane) -> EasyConnAudio.AudioType {
        switch lane {
        case .main, .mainHigh: return .music
        case .alternate: return .tts
        }
    }

    private var pending: [AudioFrame] = []
    private var wake: AsyncStream<Void>.Continuation?
    private var writer: Task<Void, Never>?
    /// 现在这个写任务是第几个（每接一条业务通道、每收一次尾加一）：写任务自己退出时凭它认「我还是不是当前
    /// 的那个」。
    private var writerNumber = 0
    /// `pause` 留下的、要告诉车机停掉的类型，和等着「停止发完了」的那几次 `pause`。
    ///
    /// 停止由写任务发（和「放完了」的一样，见 `ended`）：这条业务通道上的东西只有它一个人写，停止才一定
    /// 排在它手上那一下的后面、下一帧的前面。若 `pause` 并发直接写，停止可能抢在在途音频包前面上线，
    /// 后到的音频包又会把车机播放器重新拉起来。
    private var owedStops: [EasyConnAudio.AudioType] = []
    private var pausing: [CheckedContinuation<Void, Never>] = []
    /// 当前业务通道（P2C），供停止时发 AudioStop。
    private var transport: (any Transport)?
    /// 一种声音类型声明的格式。
    private struct Format: Equatable {
        var sampleRate: Int
        var channels: Int
        init(_ frame: AudioFrame) {
            sampleRate = frame.sampleRate
            channels = frame.channels
        }
    }
    /// 已经向车机声明过（发过 AudioStart、之后没停）的各种类型，和各自声明的格式。发 AudioStop 时按它
    /// 一种一种停。
    private var declared: [EasyConnAudio.AudioType: Format] = [:]
    /// 和某种类型当前声明的格式不一样、先扣着没发的帧（见 `deliver`）。
    private var waitingToSwitch: [EasyConnAudio.AudioType: [AudioFrame]] = [:]
    /// 因为两路抢同一种类型丢过帧的类型：每次接上业务通道，每种类型只记一笔。
    private var skippingNoted: Set<EasyConnAudio.AudioType> = []
    private let notes: (any DiagnosticNotes)?
    /// 先不出声的原因；nil 是照常出声。期间到来的声音帧丢掉，重新出声前要再声明一次（AudioStart）。
    private enum Hold {
        /// 车机那头永久失去了声音焦点（它切到了收音机之类）。车机的播放器是停的，发过去的数据全被丢掉。
        /// 车机不会主动还回来（实测），要等上层触发恢复重新声明，或车机说焦点回来。
        case displaced
        /// 上层要求先不出声（用户关了「传声音」，或这条会话一开始就不该出声）。
        case paused
    }
    private var hold: Hold?
    /// 车机报声音焦点变化的那几笔，一条会话里最多记这么多：车机来回切音源的时候不把记录占满。
    static let focusNoteLimit = 20
    private var focusNotes = 0
    /// 被车机别的音源占着的时候（`Hold.displaced`），音乐以外的那几种（播报、语音、对讲）还发不发。
    ///
    /// 测试台上一版接收端量过：播报（TTS/VR/对讲）响的时候别的音源被压低、播完发 AudioStop 后音量回来，
    /// 其间车机不发新的焦点通知；实车上未验证。因此默认在音乐焦点被占时仍允许播报发送。
    private let promptsWhileDisplaced: Bool
    /// 对上层报告的声音情况，以及它变化时的通知。
    private var output: SinkAudioOutput = .idle
    private let onOutputChange: @Sendable (SinkAudioOutput) -> Void

    /// 车机那头一种声音的播放器里还剩多少没放，估出来的：从垫底的那一刻起一共发出去多长的声音，
    /// 减去从那一刻到现在过了多久（车机按实时放）。
    private struct Playout {
        var startedAt: Int64
        var sentNanos: Int64
        func left(at now: Int64) -> Int64 { sentNanos - (now - startedAt) }
    }
    private var playout: [EasyConnAudio.AudioType: Playout] = [:]
    /// 每种类型这条业务通道上因为队满丢了几包（`maxBacklog`）；其中上一包发出去之后丢的几包；记过几笔。
    private var dropped: [EasyConnAudio.AudioType: Int] = [:]
    private var droppedSinceSent: [EasyConnAudio.AudioType: Int] = [:]
    private var dropNotes: [EasyConnAudio.AudioType: Int] = [:]
    /// 每种类型这条业务通道上垫过几次（记诊断用；头一次是起播，再有就是停了一阵又响）。
    private var paddings: [EasyConnAudio.AudioType: Int] = [:]
    /// 每种类型这条业务通道上估着断过几次音（来晚了、晚得比余量还久，没有再垫的那一种）。
    private var gaps: [EasyConnAudio.AudioType: Int] = [:]
    /// 每种类型上一次这样断音是什么时刻（之后垫过就清掉）。
    private var lastGapAt: [EasyConnAudio.AudioType: Int64] = [:]
    /// 每种类型上一包是什么时刻到的、这一阵声音是从什么时刻开始来的（之前静了 `flowStartsAfterQuiet` 以上）。
    /// 到了就记，先不出声的时候到的也记：要知道的是「源那头是不是刚开始出声」，和我们放没放无关。
    private var lastArrivalAt: [EasyConnAudio.AudioType: Int64] = [:]
    private var flowStartedAt: [EasyConnAudio.AudioType: Int64] = [:]
    private let cushion: EasyConnAudioCushion?
    private let now: @Sendable () -> Int64
    private let clock: (any TimeSource)?
    /// 每种类型一共发过几包数据：「放完了」的定时器凭它确认到点时这之后没有再发过。
    private var packetsSent: [EasyConnAudio.AudioType: Int] = [:]
    private var quietTimers: [EasyConnAudio.AudioType: any CancelToken] = [:]
    /// 到点了、该告诉车机放完了的类型，和到点时它一共发过几包。由写任务在两帧之间办：停和发都只有它
    /// 一个人做，先后不会乱；办的时候这个数变了（到点之后又发过包），就是没放完。
    private var ended: [EasyConnAudio.AudioType: Int] = [:]
    /// 每种类型这条业务通道上替手机报过几次「放完了」。
    private var endings: [EasyConnAudio.AudioType: Int] = [:]

    /// 一路声音连着这么久全是零，就不再发它的全零包（见 `enqueue`）；nil 是照发（默认）。
    ///
    /// 手机什么都不放的时候，系统照样按满速交来全是零的声音，我们照样按满速发给车机——开车只看导航不放歌，
    /// Wi‑Fi 一直在发，20 分钟两百多兆全是零，发热和耗电白花。开了这个：某一种声音连着这么久全是零，照
    /// 「这一种放完了」收（发 AudioStop，车机停掉这一种的播放器），之后来的全零包不发；第一个不是零的包
    /// 到了，照「隔了一阵再响」重新声明、垫起步的那一段再发。
    ///
    /// 默认不开：车机停了播放器再起，头一个音吃不吃、晚多少，要在测试台真车机应用上量过、真手机上听过才定。
    private let quietAfterSilence: TimeSpan?
    /// 每种类型从什么时刻起到的包全是零（中间来过一个不是零的就从头算）。
    private var zeroSince: [EasyConnAudio.AudioType: Int64] = [:]
    /// 已经全零够久、不再发的那几种；写任务把排着的发完之后把它停掉（见 `stopWhatHasEnded`）。
    private var silent: Set<EasyConnAudio.AudioType> = []
    /// 每种类型这条业务通道上因为没声音停过几次、省下没发的全零包有几个。
    private var quiets: [EasyConnAudio.AudioType: Int] = [:]
    private var unsent: [EasyConnAudio.AudioType: Int] = [:]

    /// 一包声音有多响，只分三档（`PCMLoudness`：全是零 / 带一点底噪的静音 / 有声音）。
    typealias Loudness = PCMLoudness

    static let faintPeak = PCMLoudness.faintPeak

    static func loudness(of payload: Data) -> Loudness { PCMLoudness.of(payload) }

    /// 每种类型这条业务通道上到过几包（先不出声的时候到的也算），其中全是零的、几乎是零的各几包。
    ///
    /// 一直记，和「没声音时不发全零」开没开无关：真手机什么都不放的时候交来的是逐字节全零、还是带一点底噪，
    /// 没有量过——是后者的话那个开关在手机上不起作用。随便投一遍，收场的总账里就看得出来。
    private var arrivals: [EasyConnAudio.AudioType: (packets: Int, zeros: Int, faint: Int)] = [:]

    /// 音乐以外的那几种（播报、语音、对讲）这么久没有新的包，就告诉车机这一种放完了（AudioStop）。
    ///
    /// 车机为这几种申请的是「短暂」的声音焦点——播报是「短暂、可压低」，它一响，车机自己的收音机、音乐被
    /// 压低——只有收到 AudioStop 才放掉；只是不再发数据的话，播放器一直开着、
    /// 焦点一直占着：导航报一句路，收音机就再也回不到原来的音量。手机放完一句播报是把那一路整个拆掉
    /// （真手机上见过：一句 6.28 秒、314 包、20 毫秒一包匀着来，然后拆掉），到这里只是不再来包。一句播报
    /// 中间不断包（停顿也有数据），所以断了这么久就是放完了；万一只是卡了一下，下一包来了重新声明、接着放。
    /// 音乐不这样办：车机对音乐的 AudioStop 不放焦点，停了再声明只是白折腾一次播放器。
    static let promptEndsAfter = TimeSpan.seconds(1)

    /// 垫的静音一块最多这么多字节。
    static let largestSilencePiece = 8192

    /// 断过一次音（没垫）之后这么久以内又断：余量没有自己回来，垫（见 `padding(before:as:)`）。
    /// 取 2 秒，约五批真手机的音乐：重新起播而没有余量的话，这几批里总有一批晚到。
    static let gapsCloseTogether = TimeSpan.seconds(2)

    /// 一种声音这么久没有包到，再到的就算「重新开始出声」：真手机的音乐 0.4 秒一批，静了两批半以上不是
    /// 晚到，是停了。重新开始的那一次按起播垫（`EasyConnAudioCushion.musicAtStart`）。
    static let flowStartsAfterQuiet = TimeSpan.seconds(1)

    /// 垫了一次、估着断了一次音，记进诊断各最多记这么多笔（每种类型、每条业务通道）：这两样都该是偶尔的事，
    /// 一直在发生说明余量不够或者源一直供不上，头几笔就看得出来。
    static let paddingNotesLimit = 5

    /// - Parameters:
    ///   - notes: 诊断记录写到哪里（声明了哪种类型什么格式、有没有因为两路抢同一种类型丢帧）。
    ///   - cushion: 每种类型起播之前先垫多长的静音（见 `EasyConnAudioCushion`）。nil 不垫。
    ///   - quietAfterSilence: 一路声音连着这么久全是零就不再发它的全零包；nil 照发（见同名属性）。
    ///   - promptsWhileDisplaced: 被车机别的音源占着的时候，音乐以外的那几种还发不发（见同名属性）。
    ///   - now: 读钟（纳秒）。只用来估车机那头放到哪了。
    ///   - clock: 挂「播报放完了」的定时器用（见 `promptEndsAfter`）。不给就不替手机发 AudioStop。
    ///   - onOutputChange: 声音情况每变一次调一次（见 `SinkAudioOutput`）。
    init(
        notes: (any DiagnosticNotes)? = nil, cushion: EasyConnAudioCushion? = nil,
        quietAfterSilence: TimeSpan? = nil, promptsWhileDisplaced: Bool = true,
        now: @escaping @Sendable () -> Int64 = { 0 }, clock: (any TimeSource)? = nil,
        onOutputChange: @escaping @Sendable (SinkAudioOutput) -> Void = { _ in }
    ) {
        self.notes = notes
        self.cushion = cushion
        self.quietAfterSilence = quietAfterSilence
        self.promptsWhileDisplaced = promptsWhileDisplaced
        self.now = now
        self.clock = clock
        self.onOutputChange = onOutputChange
    }

    deinit {
        wake?.finish()
        writer?.cancel()
        quietTimers.values.forEach { $0.cancel() }
    }

    func attach(_ transport: any Transport) {
        wake?.finish()
        writer?.cancel()
        forgetDeclarations()
        forgetOwedStops()
        skippingNoted = []
        noteTotals()
        hold = nil
        output = .idle
        pending.removeAll()
        self.transport = transport
        let (wakeups, continuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        wake = continuation
        writerNumber += 1
        let number = writerNumber
        writer = Task { [weak self] in
            writing: for await _ in wakeups {
                guard await self?.payOwedStops(on: transport) != false else { break }
                while let frame = await self?.dequeue() {
                    guard await self?.deliver(frame, on: transport) == true,
                        await self?.payOwedStops(on: transport) != false
                    else { break writing }
                }
                guard await self?.stopWhatHasEnded(on: transport) != false else { break }
            }
            await self?.writerEnded(number)
        }
    }

    /// 第 `number` 个写任务退出了。它要还是当前的那个（传输坏了，自己退的），这条业务通道上就再没有人写了：
    /// 之后来的帧不收，等着停止发完的 `pause` 放行——不然它们等的是一个再也不会来的人。
    private func writerEnded(_ number: Int) {
        guard number == writerNumber else { return }
        wake?.finish()
        wake = nil
        forgetOwedStops()
    }

    /// 车机报告声音焦点变了（真接收端实测的四种）。
    /// - 永久失去：停发，并记下「下次出声前要重新声明」。车机此后一直静音，直到收到新的 AudioStart。
    /// - 到手：可以发了。若此前是永久失去，下一帧之前会重新发 AudioStart。（实测里永久失去之后车机
    ///   从不报「到手」，这一支留给会报的接收端。）上层要求停着的时候不因此恢复。
    /// - 短暂失去、被压低：什么都不改。车机自己静音或压低、自己恢复；实测我们照常发不妨碍它恢复。
    ///   （短暂失去期间车机把数据丢掉，这段带宽是白花的；停发会不会妨碍它恢复没有量过，所以不动。）
    ///
    /// 每一次记一笔 `easyconn.audio.focus code=<车机报的数> hold=none|displaced|paused`（`hold` 是处理完之后
    /// 的样子），一条会话里记到 `focusNoteLimit` 笔为止。
    func focusChanged(_ change: EasyConnCarStatus.AudioFocusChange) {
        defer { noteFocus(change) }
        switch change {
        case .lostPermanently:
            forgetDeclarations()
            pending.removeAll()
            // 上层要求停着的时候，车机再把声音让给谁都不改变「是上层不要声音」这件事。
            guard hold != .paused else { return }
            hold = .displaced
            report(.displaced)
        case .gained, .gainedTransiently, .gainedWithDucking:
            guard hold == .displaced else { return }
            hold = nil
            report(.idle)
        case .lostTransiently, .ducked:
            break
        }
    }

    private func noteFocus(_ change: EasyConnCarStatus.AudioFocusChange) {
        guard focusNotes < Self.focusNoteLimit else { return }
        focusNotes += 1
        let held: String
        switch hold {
        case nil: held = "none"
        case .displaced?: held = "displaced"
        case .paused?: held = "paused"
        }
        notes?.note("easyconn.audio.focus", ["code": "\(change.rawValue)", "hold": held])
    }

    /// 先不出声，直到 `resume()`。已经向车机声明过的话，发 AudioStop 让它停掉播放器
    /// （只是不再发数据的话，车机的播放器一直开着）。实测：播放器停了，声音焦点车机并不放。
    ///
    /// 停止由写任务发（见 `owedStops`），发完了才返回。写任务不在了（没接业务通道、传输坏了、收尾了）就不等。
    func pause() async {
        await enterHold(.paused, reporting: .idle)
    }

    /// 告知声音正被车机别的音源占着（如重连或自动续投继承被占态）：音乐先不出，播报/语音仍按
    /// `promptsWhileDisplaced` 放行，且车机主动报焦点回来时可恢复。上层已要求彻底停声时维持 `.paused`。
    func displace() async {
        guard hold != .paused else { return }
        await enterHold(.displaced, reporting: .displaced)
    }

    private func enterHold(_ target: Hold, reporting newOutput: SinkAudioOutput) async {
        let playing = declaredTypes
        hold = target
        forgetDeclarations()
        pending.removeAll()
        report(newOutput)
        guard let wake, !playing.isEmpty else { return }
        owedStops += playing.filter { !owedStops.contains($0) }
        wake.yield(())
        await withCheckedContinuation { pausing.append($0) }
    }

    /// 写任务在每一帧之前、两帧之间调：`pause` 留下的停止在这里发，等着的那几次 `pause` 放行。返回 false
    /// 表示写任务该退出了。
    private func payOwedStops(on transport: any Transport) async -> Bool {
        guard !owedStops.isEmpty || !pausing.isEmpty else { return true }
        let (types, waiting) = (owedStops, pausing)
        owedStops = []
        pausing = []
        await stop(types, on: transport)
        waiting.forEach { $0.resume() }
        return !Task.isCancelled
    }

    /// 欠着的停止不发了（换了业务通道、收尾了、写任务没了）：等着的 `pause` 放行。
    private func forgetOwedStops() {
        let waiting = pausing
        owedStops = []
        pausing = []
        waiting.forEach { $0.resume() }
    }

    /// 重新出声：在「被车机别的音源占用」或「上层要求停着」时起作用，别的时候什么都不做。
    /// 下一包声音之前会重新声明（AudioStart），车机收到就把焦点拿回来——实测会立刻打断正在放的那一方，
    /// 所以只能由用户的明确动作触发。
    func resume() {
        guard hold != nil else { return }
        hold = nil
        report(.idle)
    }

    /// 这一种声音此刻是不是先不出。上层要求停着：都不出。被车机别的音源占着：音乐不出；别的几种看
    /// `promptsWhileDisplaced`。
    private func isHeld(_ type: EasyConnAudio.AudioType) -> Bool {
        switch hold {
        case nil: return false
        case .paused: return true
        case .displaced: return type == .music || !promptsWhileDisplaced
        }
    }

    private func report(_ new: SinkAudioOutput) {
        guard new != output else { return }
        output = new
        onOutputChange(new)
    }

    /// 入队一帧（非阻塞）。非 PCM 直接丢；先不出声期间（见 `Hold`）直接丢；积压超限丢最旧，封住音频延迟。
    func enqueue(_ frame: AudioFrame) {
        guard frame.encoding == .pcm else { return }
        let (type, at) = (Self.audioType(for: frame.lane), now())
        let loudness = Self.loudness(of: frame.payload)
        var tally = arrivals[type] ?? (0, 0, 0)
        tally.packets += 1
        if loudness == .zero { tally.zeros += 1 }
        if loudness == .faint { tally.faint += 1 }
        arrivals[type] = tally
        if let limit = quietAfterSilence {
            if loudness == .zero {
                let since = zeroSince[type] ?? at
                zeroSince[type] = since
                if at - since >= limit.nanos {
                    // 全零够久了：这一包不发，也不算「到了一包」——之后第一个不是零的包才算这一路重新开始响。
                    // 头一回走到这里时叫醒写任务，让它把这一种停掉。
                    if wake != nil, !isHeld(type) { unsent[type, default: 0] += 1 }
                    if silent.insert(type).inserted { wake?.yield(()) }
                    return
                }
            } else {
                zeroSince[type] = nil
                silent.remove(type)
            }
        }
        if lastArrivalAt[type].map({ at - $0 >= Self.flowStartsAfterQuiet.nanos }) ?? true {
            flowStartedAt[type] = at
        }
        lastArrivalAt[type] = at
        guard let wake, !isHeld(type) else { return }
        pending.append(frame)
        if pending.count > Self.maxBacklog {
            // 队满了（链路卡住，写任务发不出去）：丢最旧的，按类型记下丢了几包——收场的总账里有，接上的那一刻
            // 也记一笔（见 `padding(before:as:)`）。原来丢了哪里都不留痕迹。
            for lost in pending.prefix(pending.count - Self.maxBacklog) {
                let lostType = Self.audioType(for: lost.lane)
                dropped[lostType, default: 0] += 1
                droppedSinceSent[lostType, default: 0] += 1
            }
            pending.removeFirst(pending.count - Self.maxBacklog)
        }
        wake.yield(())
    }

    /// 干净停止：写任务先停下，再告诉车机停掉声明过的那几种（AudioStop，停对应的混音队列）。
    /// 车机掉线时传输已坏、发送失败无妨（try?）。
    ///
    /// 停止次序：
    /// - 写任务手上那一下写完或者放手了才往下。返回之后这条业务通道上不再有它写的东西——调用方接下来要么
    ///   关连接，要么把连接交出去留着晚点关，两种都不能还有一下正在写。
    /// - 停止排在它最后那一下的后面。先发停止的话，写任务排着的包会跟在停止后面到车机，把刚停掉的播放器
    ///   又拉起来。
    /// - 声明的账在头一步就清掉：两遍停同时在跑（会话的收尾可以重复调）时，后来的那一遍看到的是「没有声明
    ///   过」，车机只收到一次停止。
    /// - Parameter tellingTheCar: 给 false 就不往业务通道上写停止（连接要留着晚点关、此刻不能写的时候）。
    func stop(tellingTheCar: Bool = true) async {
        // `pause` 留下的、写任务还没来得及发的停止也算在内。
        let playing = EasyConnAudio.AudioType.allCases.filter {
            declared[$0] != nil || owedStops.contains($0)
        }
        let (transport, writer) = (self.transport, self.writer)
        noteTotals()
        close()
        await writer?.value
        if tellingTheCar, let transport { await stop(playing, on: transport) }
    }

    /// 这条业务通道上每种类型一共垫过几次、估着断过几次、报过几次「放完了」，记一笔总数，然后从头数。
    /// 那三样各自只记头几笔（`paddingNotesLimit`），多出来的靠这一笔知道。什么都没发生过的类型不记。
    private func noteTotals() {
        for type in EasyConnAudio.AudioType.allCases {
            let (cushions, breaks, ends) = (paddings[type] ?? 0, gaps[type] ?? 0, endings[type] ?? 0)
            let lost = dropped[type] ?? 0
            let (quieted, saved) = (quiets[type] ?? 0, unsent[type] ?? 0)
            let came = arrivals[type] ?? (0, 0, 0)
            guard cushions + breaks + ends + lost + quieted + saved + came.packets > 0 else { continue }
            var totals = DiagnosticNote(
                "easyconn.audio.totals",
                [
                    "type": Self.name(type), "cushions": "\(cushions)", "gaps": "\(breaks)",
                    "ended": "\(ends)", "dropped": "\(lost)", "packets": "\(came.packets)",
                    "zeros": "\(came.zeros)", "faint": "\(came.faint)",
                ])
            // 开了「没声音时不发」才多这两项：因为没声音停过几次、省下没发的全零包有几个。
            if quietAfterSilence != nil {
                totals.fields.append(.init("quiets", "\(quieted)"))
                totals.fields.append(.init("unsent", "\(saved)"))
            }
            notes?.record(totals)
        }
        paddings = [:]
        gaps = [:]
        endings = [:]
        dropped = [:]
        dropNotes = [:]
        quiets = [:]
        unsent = [:]
        arrivals = [:]
    }

    func close() {
        wake?.finish()
        wake = nil
        writer?.cancel()
        writer = nil
        writerNumber += 1
        pending.removeAll()
        transport = nil
        forgetDeclarations()
        forgetOwedStops()
    }

    /// 待发帧数（诊断/测试用）。
    var backlog: Int { pending.count }

    // MARK: - 私有

    private func dequeue() -> AudioFrame? {
        guard wake != nil, !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }

    /// 声明过的类型，按固定的次序（发 AudioStop 的先后不随字典的排法变）。
    private var declaredTypes: [EasyConnAudio.AudioType] {
        EasyConnAudio.AudioType.allCases.filter { declared[$0] != nil }
    }

    /// 之前的声明都不作数了（车机那头的播放器停了，或者换了一条业务通道）：下一帧之前要重新声明。
    /// 播放器是新的，里面什么都没垫着；也没有哪一种还等着「放完了」。队满丢过、还没等到接上的那几包也
    /// 不留到下一次起播时再记「丢了几包」——那时响的是另一段声音（总账里的累计数照有）。
    private func forgetDeclarations() {
        droppedSinceSent.removeAll()
        declared.removeAll()
        waitingToSwitch.removeAll()
        playout.removeAll()
        lastGapAt.removeAll()
        quietTimers.values.forEach { $0.cancel() }
        quietTimers.removeAll()
        ended.removeAll()
    }

    /// 刚发出去一包音乐以外的声音：从现在起 `promptEndsAfter` 之内没有下一包，就算放完了。
    private func watchForTheEnd(of type: EasyConnAudio.AudioType) {
        guard let clock, type != .music else { return }
        let sent = (packetsSent[type] ?? 0) + 1
        packetsSent[type] = sent
        quietTimers[type]?.cancel()
        quietTimers[type] = clock.schedule(after: Self.promptEndsAfter) { [weak self] in
            Task { await self?.wentQuiet(type, after: sent) }
        }
    }

    /// 定时器到点。`sent` 是挂它的那一刻这种类型一共发过几包：之后又发过的话，这个定时器是被取消了的
    /// （真的钟上，取消和到点可能擦肩而过，它照样会走到这里），不算数。
    func wentQuiet(_ type: EasyConnAudio.AudioType, after sent: Int) {
        guard packetsSent[type] == sent, declared[type] != nil else { return }
        ended[type] = sent
        wake?.yield(())
    }

    /// 写任务在两帧之间调：到点的那几种，告诉车机放完了（AudioStop），忘掉它的声明——再来包时重新声明、
    /// 重新垫。到点之后这种类型又发过包、或者又排进了包的不停（没放完）。返回 false 表示写任务该退出了。
    private func stopWhatHasEnded(on transport: any Transport) async -> Bool {
        // 全零够久、不再发的那几种（见 `quietAfterSilence`）：排着的发完了就停掉，忘掉声明。
        for type in EasyConnAudio.AudioType.allCases where silent.contains(type) && declared[type] != nil {
            guard !pending.contains(where: { Self.audioType(for: $0.lane) == type }) else { continue }
            declared[type] = nil
            waitingToSwitch[type] = nil
            playout[type] = nil
            ended[type] = nil
            quietTimers.removeValue(forKey: type)?.cancel()
            await stop([type], on: transport)
            guard !Task.isCancelled else { return false }
            let count = (quiets[type] ?? 0) + 1
            quiets[type] = count
            if count <= Self.paddingNotesLimit {
                notes?.note("easyconn.audio.quiet", ["type": Self.name(type), "n": "\(count)"])
            }
        }
        for type in EasyConnAudio.AudioType.allCases {
            guard let sentWhenQuiet = ended.removeValue(forKey: type) else { continue }
            guard declared[type] != nil, packetsSent[type] == sentWhenQuiet,
                !pending.contains(where: { Self.audioType(for: $0.lane) == type })
            else { continue }
            declared[type] = nil
            waitingToSwitch[type] = nil
            playout[type] = nil
            await stop([type], on: transport)
            guard !Task.isCancelled else { return false }
            let count = (endings[type] ?? 0) + 1
            endings[type] = count
            if count <= Self.paddingNotesLimit {
                notes?.note("easyconn.audio.ended", ["type": Self.name(type), "n": "\(count)"])
            }
        }
        return true
    }

    /// 告诉车机停掉这几种类型的播放器。传输坏了发不出去无妨。
    private func stop(_ types: [EasyConnAudio.AudioType], on transport: any Transport) async {
        for type in types {
            _ = try? await transport.send(
                EasyConnFraming.business(EasyConnAudio.stopCommand, EasyConnAudio.encodeStop(type)))
        }
    }

    /// 发一帧；返回 false 表示传输已坏（写任务应退出）。
    ///
    /// 每种声音类型第一帧之前先声明（AudioStart，带这一帧的采样率和声道数）。之后这种类型上来的帧：
    /// - 格式和声明的一样：照发。
    /// - 格式不一样（同一路换了格式，或者走同一种类型的另一路开始响了）：先扣着。连着来够
    ///   `framesBeforeSwitching` 帧、中间没有夹着当前格式的帧，说明原来那一路停了——先 AudioStop 再按新格式
    ///   AudioStart，扣着的几帧接着发。在一版真接收端上不先停就再来一个 AudioStart 时新的一路被拒（实测）；
    ///   播放器不换、声音照旧格式放导致变调是推出来的。
    /// - 扣着的时候当前格式的帧又来了：两路在同时用这一种类型。来回重新声明的话两路都没法听，所以留在
    ///   当前格式上，扣着的丢掉，记一笔（`easyconn.audio.skipped`，每种类型一笔）。
    ///
    /// 每一处等待（发 AudioStop、发 AudioStart）回来都先看这个写任务是不是已经被换掉了（换了一条业务通道，
    /// 或者收尾了）。被换掉的不再往下做：声明的账这时已经是新通道的，旧任务再记一笔「声明过了」，新通道上
    /// 这种类型就不会再声明，数据到了车机没有播放器接。
    private func deliver(_ frame: AudioFrame, on transport: any Transport) async -> Bool {
        guard !Task.isCancelled else { return false }
        // 这一帧出队之后、发出去之前变成了「先不出声」：不发（返回 true，写任务接着等）。
        let type = Self.audioType(for: frame.lane)
        guard !isHeld(type) else { return true }
        let format = Format(frame)
        guard let current = declared[type] else {
            guard await declare(type, as: frame, on: transport) else { return false }
            // 声明的这一会儿里变成了「先不出声」（这种类型已经被叫停）：这一帧不发。
            guard !isHeld(type), declared[type] == format else { return true }
            return await send(frame, as: type, on: transport)
        }
        if current == format {
            if let skipped = waitingToSwitch.removeValue(forKey: type), let first = skipped.first {
                noteSkipping(type, first, playing: current)
            }
            return await send(frame, as: type, on: transport)
        }
        var waiting = waitingToSwitch[type] ?? []
        // 扣着的是第三种格式的：从这一帧重新数。
        if let first = waiting.first, Format(first) != format { waiting = [] }
        waiting.append(frame)
        guard waiting.count >= Self.framesBeforeSwitching else {
            waitingToSwitch[type] = waiting
            return true
        }
        waitingToSwitch[type] = nil
        declared[type] = nil
        playout[type] = nil
        await stop([type], on: transport)
        guard !Task.isCancelled else { return false }
        // 停的这一会儿里变成了「先不出声」：不再声明，扣着的不发。
        guard !isHeld(type) else { return true }
        guard await declare(type, as: frame, on: transport) else { return false }
        for held in waiting {
            guard !Task.isCancelled else { return false }
            guard !isHeld(type), declared[type] == format else { return true }
            guard await send(held, as: type, on: transport) else { return false }
        }
        return true
    }

    /// 向车机声明这种类型（AudioStart），格式照这一帧的。返回 false 表示传输已坏。
    private func declare(
        _ type: EasyConnAudio.AudioType, as frame: AudioFrame, on transport: any Transport
    ) async -> Bool {
        declared[type] = Format(frame)
        // format 必须是协议枚举值 3（16 位小端 PCM），不能发位深 16，
        // 否则车机判格式非法、拒绝建音轨导致无声。
        let config = EasyConnAudio.StartConfig(
            type: type, sampleRate: frame.sampleRate, channel: frame.channels,
            format: EasyConnAudio.formatS16LE)
        guard
            (try? await transport.send(
                EasyConnFraming.business(EasyConnAudio.startCommand, EasyConnAudio.encodeStart(config))))
                != nil
        else { return false }
        guard !Task.isCancelled else { return false }
        notes?.note(
            "easyconn.audio.declared",
            [
                "type": Self.name(type), "lane": Self.name(frame.lane),
                "sampleRate": "\(frame.sampleRate)", "channels": "\(frame.channels)",
            ])
        // 声明发出去了。发的这一会儿里要是又变成「先不出声」，就不算在出声。被车机别的音源占着的时候照发的
        // 那几种（播报）也不算：对上层说的还是「被占」——音乐没回来。
        if hold == nil { report(.playing) }
        return true
    }

    private func send(
        _ frame: AudioFrame, as type: EasyConnAudio.AudioType, on transport: any Transport
    ) async -> Bool {
        let command = EasyConnAudio.dataCommand(for: type)
        for silence in padding(before: frame, as: type) {
            guard (try? await transport.send(EasyConnFraming.business(command, silence))) != nil else {
                return false
            }
            guard !Task.isCancelled else { return false }
            // 发静音的这一会儿里这种类型被叫停了、或者换了格式重新声明：这一帧不跟在后面发。
            guard !isHeld(type), declared[type] == Format(frame) else { return true }
        }
        guard (try? await transport.send(EasyConnFraming.business(command, frame.payload))) != nil else {
            return false
        }
        guard !Task.isCancelled else { return false }
        // 发这一包的那一会儿里这种类型被叫停了（先不出声、换了业务通道、收尾）：不为它挂「放完了」的
        // 定时器——声明的账已经清了，挂上去也没有人撤。
        guard !isHeld(type), declared[type] == Format(frame) else { return true }
        watchForTheEnd(of: type)
        return true
    }

    /// 这一帧发出去之前要不要先垫静音；要的话返回切好的几包（格式照这一帧的）。
    ///
    /// 车机那头放到哪了这里看不见，是按「它收到就放、严格按实时放」估的（`Playout`）。它起播比我们发出去
    /// 晚一点，所以真剩下的只会比估的多。分三种：
    /// - 这种类型的播放器刚声明、里面是空的：垫。
    /// - 估着它已经放空了、空了不短于垫的那一段：当成重新起播（停了一阵再响、暂停之后继续），垫。不垫的话，
    ///   之后每一批又是「上一批刚好放完才到」。
    /// - 估着它放空了、但空得比垫的那一段短：多半是这一批来晚了（晚得比余量还久）。车机断了这一下之后接着
    ///   放，它的进度从此整体晚了这么多——下一批只要不比这一批更晚就赶得上，余量比原来只多不少。这时再垫，
    ///   只是把这一下断音白白拉长。不垫，记一笔（`easyconn.audio.gap`）。
    /// - 可是这样断过一次之后没多久又断（`gapsCloseTogether` 之内）：余量并没有自己回来。那上一次就不是
    ///   「同一个节拍上来晚了」，而是这一路停了一下重新起的（切歌、很短的暂停），节拍从头算，车机里一点
    ///   余量都没有，之后每一批晚几毫秒就断几毫秒。这时垫。（头一次分不出是哪一种：看的只有到达时刻。）
    private func padding(before frame: AudioFrame, as type: EasyConnAudio.AudioType) -> [Data] {
        guard let cushionNanos = cushion?.nanos(for: type), cushionNanos > 0 else { return [] }
        let bytesPerFrame = 2 * max(1, frame.channels)
        let rate = Int64(max(1, frame.sampleRate))
        let length = Int64(frame.payload.count / bytesPerFrame) * 1_000_000_000 / rate
        let at = now()
        // 上一包发出去之后，这种类型因为队满丢过几包（链路卡住过）。
        let lost = droppedSinceSent.removeValue(forKey: type) ?? 0
        if lost > 0 {
            let count = (dropNotes[type] ?? 0) + 1
            dropNotes[type] = count
            if count <= Self.paddingNotesLimit {
                notes?.note(
                    "easyconn.audio.dropped",
                    ["type": Self.name(type), "packets": "\(lost)", "n": "\(count)"])
            }
        }
        if var playing = playout[type] {
            let left = playing.left(at: at)
            if left >= 0 {
                playing.sentNanos += length
                playout[type] = playing
                return []
            }
            if lost > 0 {
                // 车机放空了，可这一回是我们卡住了发不出去、队都排满过：排着的那一整队紧跟着就发，它本身就是
                // 余量（满队是一秒多的声音，比垫的那一段长）。再垫一段静音，只是让声音比画面再晚这么多。
                // 不垫；车机里还剩多少从这一刻重新估。断的这一下照记。
                playout[type] = Playout(startedAt: at, sentNanos: length)
                lastGapAt[type] = at
                let count = (gaps[type] ?? 0) + 1
                gaps[type] = count
                if count <= Self.paddingNotesLimit {
                    notes?.note(
                        "easyconn.audio.gap",
                        ["type": Self.name(type), "ms": "\(-left / 1_000_000)", "n": "\(count)"])
                }
                return []
            }
            let again = lastGapAt[type].map { at - $0 < Self.gapsCloseTogether.nanos } ?? false
            if -left < cushionNanos, !again {
                playout[type] = Playout(startedAt: at, sentNanos: length)
                lastGapAt[type] = at
                let count = (gaps[type] ?? 0) + 1
                gaps[type] = count
                if count <= Self.paddingNotesLimit {
                    notes?.note(
                        "easyconn.audio.gap",
                        ["type": Self.name(type), "ms": "\(-left / 1_000_000)", "n": "\(count)"])
                }
                return []
            }
        }
        lastGapAt[type] = nil
        let ranDryFor = playout[type].map { -$0.left(at: at) }
        // 源那头是刚开始出这种声音（这一阵是不到一秒之前才开始来的），还是一直在出、只是我们这头重新声明了
        // （叫停又恢复、换格式）或者中间卡了一下：刚开始的按起播垫。
        let starting = flowStartedAt[type].map { at - $0 < Self.flowStartsAfterQuiet.nanos } ?? true
        let padNanos = starting ? (cushion?.nanosAtStart(for: type) ?? cushionNanos) : cushionNanos
        playout[type] = Playout(startedAt: at, sentNanos: padNanos + length)
        let count = (paddings[type] ?? 0) + 1
        paddings[type] = count
        if count <= Self.paddingNotesLimit {
            notes?.note(
                "easyconn.audio.cushion",
                [
                    "type": Self.name(type), "ms": "\(padNanos / 1_000_000)", "n": "\(count)",
                    "ranDryMs": ranDryFor.map { "\($0 / 1_000_000)" } ?? "-",
                ])
        }
        // 静音切成块发，一块和这一帧一样大；这一帧不到 20 毫秒的（用例里常见的几个字节）按 20 毫秒的量，
        // 免得切成几千块。再封顶 8 KB，正常声音包不会超过这个大小。
        let silent = Int(rate * padNanos / 1_000_000_000) * bytesPerFrame
        let twentyMillis = Int(rate / 50) * bytesPerFrame
        let likeThisFrame = max(frame.payload.count / bytesPerFrame * bytesPerFrame, twentyMillis)
        let piece = max(
            bytesPerFrame, min(likeThisFrame, Self.largestSilencePiece / bytesPerFrame * bytesPerFrame))
        return stride(from: 0, to: silent, by: piece).map { Data(count: min(piece, silent - $0)) }
    }

    private func noteSkipping(_ type: EasyConnAudio.AudioType, _ skipped: AudioFrame, playing: Format) {
        guard skippingNoted.insert(type).inserted else { return }
        notes?.note(
            "easyconn.audio.skipped",
            [
                "type": Self.name(type), "lane": Self.name(skipped.lane),
                "sampleRate": "\(skipped.sampleRate)", "channels": "\(skipped.channels)",
                "playingSampleRate": "\(playing.sampleRate)", "playingChannels": "\(playing.channels)",
            ])
    }

    private static func name(_ type: EasyConnAudio.AudioType) -> String {
        switch type {
        case .tts: return "tts"
        case .vr: return "vr"
        case .talkie: return "talkie"
        case .music: return "music"
        }
    }

    private static func name(_ lane: AudioFrame.Lane) -> String {
        switch lane {
        case .main: return "main"
        case .alternate: return "alternate"
        case .mainHigh: return "mainHigh"
        }
    }
}
