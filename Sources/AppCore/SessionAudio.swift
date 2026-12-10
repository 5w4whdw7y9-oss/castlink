import CastLinkCore
import Foundation

/// 这一次投屏的声音现在是什么情况。界面据此显示状态。
public enum SessionAudio: Sendable, Equatable {
    /// 这一次投屏不带声音的原因。几项同时成立时按「留给手机 → 源没有 → 接收端不收 → 手机没交来」的次序报：头一项是
    /// 用户自己定的，而且只有它管着手机的声音去哪儿（中间两项成立时手机的声音照样被投屏接管）。
    public enum Absence: Sendable, Equatable {
        /// 内容源不出声音。
        case sourceHasNone
        /// 接收端不收声音。
        case receiverTakesNone
        /// 「投屏时传输声音」关着开的投：这一遍的声音不经投屏走，留给手机自己（连着车机蓝牙就从车机蓝牙出，
        /// 没连就手机自己响）。开投那一下定的；投着的时候拨开关，这一遍不变。
        case leftToPhone
        /// 这一遍本该带声音，可是手机没有把声音交给投屏：画面那一路建起来了，声音一路都没开
        /// （`SourceActivity.phoneWithholdsAudio`）。手机的声音还在它原来的出口上。不是「这会儿没在放东西」
        /// ——那是 `.idle`。和别的几种不一样，这一种投着的时候会变：手机后来开了声音流就不再是它。
        case phoneSendsNone
    }

    /// 这一次投屏不带声音。
    case off(Absence)
    /// 带声音，眼下没有在送：还没有声音包来（手机没在放东西），或者正在重连。
    case idle
    /// 声音在往接收端送。
    case playing
    /// 接收端在放它自己别的声音（用户在车机上切到了收音机、本地音乐），投屏的声音先让给它。
    /// 自动恢复通路在手机侧把声音要回（用户在车载界面上按播放）或音乐静默一阵后再起播时，向接收端重新声明声音。
    case displaced
}

/// 把几处的事实合成 `SessionAudio` 的纯状态机：源和接收端带不带声音、这一遍开投时「投屏时传输声音」开没开、
/// 编排器报上来的情况。它也回答这一次投屏一开始声音要不要先停着。
struct SessionAudioTracker: Sendable, Equatable {
    let sourceProvides: Bool
    let receiverTakes: Bool
    /// 这一遍开投时「投屏时传输声音」关着：声音留给手机自己走。这一遍里不再变。
    let leftToPhone: Bool
    /// 这一次是自动连上的，而上一次投屏结束时声音正被接收端别的音源占着：这一次也先停着（一出声就会把
    /// 车机正在放的打断），对用户仍说「被占用」，直到自动恢复把声音拿回来。
    private(set) var inheritedDisplacement: Bool
    /// 编排器报上来的（它已经把同一次投屏里跨重连的记忆合进去了）。
    private(set) var reported: SinkAudioOutput = .idle
    /// 内容源说的：手机这一通里画面起来了、声音一路都没开（`SourceActivity.phoneWithholdsAudio`）。
    private(set) var phoneWithholdsAudio = false

    init(sourceProvides: Bool, receiverTakes: Bool, leftToPhone: Bool, inheritedDisplacement: Bool = false) {
        self.sourceProvides = sourceProvides
        self.receiverTakes = receiverTakes
        self.leftToPhone = leftToPhone
        // 不带声音的投屏谈不上「被占用」：`snapshot` 先看那几项。
        self.inheritedDisplacement = inheritedDisplacement
    }

    /// 这一次投屏带不带声音：开投时开关开着，源出、接收端也收。
    private var carriesAudio: Bool { !leftToPhone && sourceProvides && receiverTakes }

    /// 快照里的样子。
    var snapshot: SessionAudio {
        guard !leftToPhone else { return .off(.leftToPhone) }
        guard sourceProvides else { return .off(.sourceHasNone) }
        guard receiverTakes else { return .off(.receiverTakesNone) }
        // 手机没把声音交来：先说这一句。「被占」「暂无声音」说的都是交来了之后的事。
        // 真在往接收端送的时候不说（内容源那一句晚到了一步）。
        if phoneWithholdsAudio, reported != .playing { return .off(.phoneSendsNone) }
        if inheritedDisplacement { return .displaced }
        switch reported {
        case .displaced: return .displaced
        case .playing: return .playing
        case .idle: return .idle
        }
    }

    /// 这一次投屏一开始声音就对接收端停着、而且一直停着（给编排器的起始参数）：开投时开关关着，内容源却照样
    /// 出声音。认这个开关的内容源（车载界面）关着时根本不向手机要声音、到不了这里；不认的（只出测试音的那些）
    /// 交来的声音不往接收端送——用户说了不传。
    var startsPaused: Bool { leftToPhone && sourceProvides && receiverTakes }

    /// 这一次投屏一开始就当声音被接收端别的音源占着（给编排器的起始参数）：先不出声，而且编排器知道是
    /// 「被占」——它据此告诉内容源，内容源说对端把声音要回去了时它自己恢复。
    var startsDisplaced: Bool { carriesAudio && inheritedDisplacement }

    /// 编排器报来接收端那头的声音情况。带着「被占」开始的那一次，它头一句报的就是「被占」；之后它报了别的，
    /// 是声音回来了（在车载界面上按了播放或静默后再起播，内容源或编排器把声音要了回来）——从此不再算被占。
    mutating func report(_ output: SinkAudioOutput) {
        if reported == .displaced, output != .displaced { inheritedDisplacement = false }
        reported = output
    }

    /// 内容源说手机这一通里有没有把声音交给投屏（`SourceActivity.phoneWithholdsAudio`）。
    mutating func phoneWithholds(_ withholds: Bool) {
        phoneWithholdsAudio = withholds
    }
}
