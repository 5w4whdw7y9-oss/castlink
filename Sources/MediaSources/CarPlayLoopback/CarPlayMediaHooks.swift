import BinaryPlist
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation

/// 一通电话的时钟同步通道。真机上是一个 UDP 口：手机和接收端在上面互相对表，声音靠它对齐。
///
/// 接收端自己不实现它（这一层只有按字节流连接），由外面经 `CarPlayMediaHooks` 给。
public protocol CarPlayTimingChannel: Sendable {
    /// 本端收对表报文的口。构造出来就得是绑好的：它要写进 SETUP 应答的 `timingPort`。
    var localPort: UInt16 { get }
    /// 开始对表。在 SETUP 应答发出去之前叫，只叫一次；要马上返回。
    func start() async
    /// 此刻对好了的时间（64 位 NTP 定点数：高 32 位是秒）。`/feedback` 应答里各路声音报的时间用它。
    func currentNTPTimestamp() async -> UInt64
    /// 这一通结束了。可能被叫不止一次，也可能在 `start()` 之前就被叫——那之后再 `start()` 什么都不做。
    func stop() async
}

/// 一路声音。真机上是 UDP：一个数据口、一个控制口，由外面经 `CarPlayMediaHooks` 给。
public protocol CarPlayAudioChannel: Sendable {
    /// 本端收声音的口和控制口。构造出来就得是绑好的：它们要写进 SETUP 应答。
    var dataPort: UInt16 { get }
    var controlPort: UInt16 { get }
    /// 开始收，返回解好的声音，接收端把它们放进帧流。只叫一次；要马上返回。`stop()` 之后这条流要结束。
    func start() async -> AsyncStream<AudioFrame>
    /// `/feedback` 应答里这一路的那一项；返回 nil 是这一路不报。
    func feedback(ntpTimestamp: UInt64) async -> BinaryPlist.Value?
    /// 这一路停了（手机 TEARDOWN、同一类型重新 SETUP、通话结束、喊停）。可能被叫不止一次，
    /// 也可能在 `start()` 之前就被叫——那之后再 `start()` 要给一条已经结束的流。
    func stop() async
    /// 这一路要往手机送麦克风的声音的话（叫 Siri、打电话的那一路是两个方向的），手机要的样子；不送是 nil。
    /// 构造出来就定了，之后不变。手机要了、这一头却送不了的（没有对应的编码器），也是 nil。
    /// 手机要没要，用 `CarPlayMicrophoneAsk` 认（`AudioRequest.microphone`）。默认 nil。
    var microphone: CarPlayMicrophoneFormat? { get }
    /// 往手机送一块麦克风的声音：整 20 毫秒、单声道、16 位小端 PCM，采样率是 `microphone` 里的那个。
    /// 编码（换大端，或者 Opus）、封包（`MicrophonePacketizer`）、发往「手机的地址 + 它在 SETUP 里报的口」，
    /// 都在这里面做。不要等：发不动就丢。`stop()` 之后再来的不发；可能在 `start()` 之前就被叫（口是构造时绑好
    /// 的）。默认什么都不做。
    func sendMicrophone(_ pcm: Data) async
    /// 通知声音通道当前是否没有接收端在收帧（true 时跳过本机 AAC/Opus→PCM 解码与出帧，仅维持 RTP 序号与对表）。
    func setDecodingSuspended(_ suspended: Bool) async
    /// 带单调代次的暂停解码通知：通道只采纳不早于已应用代次的指令，防并发重连与新音轨注册乱序覆盖。
    func setDecodingSuspended(_ suspended: Bool, generation: UInt64) async
}

extension CarPlayAudioChannel {
    public var microphone: CarPlayMicrophoneFormat? { nil }
    public func sendMicrophone(_ pcm: Data) async {}
    public func setDecodingSuspended(_ suspended: Bool) async {}
    public func setDecodingSuspended(_ suspended: Bool, generation: UInt64) async {
        await setDecodingSuspended(suspended)
    }
}

/// 手机向车要的麦克风声音长什么样。交给接收端的每一块是 20 毫秒：`sampleRate / 50` 帧，单声道、16 位小端。
public struct CarPlayMicrophoneFormat: Sendable, Equatable {
    /// 采样率（单声道）。
    public let sampleRate: Int
    /// 手机要的是不是 Opus（不是就是 16 位 PCM）。编码在送出去的那一头做，交来的总是 PCM。
    public let opus: Bool

    public init(sampleRate: Int, opus: Bool) {
        self.sampleRate = sampleRate
        self.opus = opus
    }

    /// 一块（20 毫秒）有多少字节。
    public var chunkBytes: Int { sampleRate / 50 * 2 }
}

/// 手机在一路声音的 SETUP 里是不是在向车要麦克风的声音，要的话要什么样、往哪个口送。
///
/// 认法照参考实现【读它的源码得出，真手机上只见过一次这一路的 SETUP，那一次没记下这几项】：流类型 100；
/// `audioType`（不分大小写）是 telephony / speechRecognition / default 之一；请求里带了大于 0 的 `dataPort`
/// （参考写的是「`input` 为真或 `dataPort` 大于 0」，但没有口它也不发，所以要紧的是口）；格式是单声道的 PCM
/// 或 Opus。别的都不算。
public struct CarPlayMicrophoneAsk: Sendable, Equatable {
    public let format: CarPlayMicrophoneFormat
    /// 手机收麦克风声音的口（它在 SETUP 里报的 `dataPort`）。
    public let peerPort: Int

    public init?(streamType: Int, audioType: String, formatBits: UInt64, fields: BinaryPlist.Value) {
        guard streamType == 100,
            ["telephony", "speechrecognition", "default"].contains(audioType.lowercased()),
            case .dict(let dict) = fields, let port = dict["dataPort"]?.bits64, (1...65535).contains(port),
            let parsed = try? CarPlayAudioFormat(bits: formatBits), parsed.channels == 1,
            parsed.codec == .pcm || parsed.codec == .opus
        else { return nil }
        format = CarPlayMicrophoneFormat(sampleRate: parsed.sampleRate, opus: parsed.codec == .opus)
        peerPort = Int(port)
    }
}

/// 声音和时钟同步交给外面去收。默认两样都没有：声音口是按字节流连接的占位，SETUP 应答里 `timingPort` 是 0。
///
/// 这两样在真机上走 UDP，实现放在别的模块里（可以整块裁掉的那个），这里只留接口——接收端不依赖那个模块。
/// 接收端管的是它们的生死：
/// - 每一通电话的第一段 SETUP 里叫 `makeTiming`，把它的口写进应答；这一通结束（手机挂断、被新的一通顶掉、
///   喊停）时停掉。
/// - 手机 SETUP 一路声音（流类型 100 / 101 / 102）时叫 `makeAudio`，把它的两个口写进应答，解出来的声音放进帧流。
///   同一通里同一个类型再 SETUP 一次，旧的停掉、新的顶上；手机 TEARDOWN 点到的类型停掉（不点名是全部）；
///   这一通结束时全部停掉。停掉、换掉之后才到的声音不进帧流。
/// - 手机来 `/feedback` 时，应答是 `{"streams": [各路声音的 feedback(…)]}`；没有活着的声音时和原来一样答空体。
/// - 工厂抛错（口绑不上之类）：那一路不写进应答（时钟则答 0），记一笔 `carplay.receiver.media`，通话不断。
///
/// 两个工厂都在处理控制连接的任务里叫，是同步的：在里面把口绑好就返回，别等。
public struct CarPlayMediaHooks: Sendable {
    public struct TimingRequest: Sendable {
        /// 第几通电话（和 `ReceiverEvent` 里的 `call` 是同一个数）。
        public let call: Int
        /// 手机的地址（控制连接的对端）；拿不到时是空串。
        public let peerHost: String
        /// 手机那头对表的口（它在 SETUP 里报的 `timingPort`；没报是 0）。
        public let peerTimingPort: Int
    }

    public struct AudioRequest: Sendable {
        public let call: Int
        /// 这一通配对验证得出的共享密钥（各路流的密钥从它派生）。
        public let sharedSecret: Data
        /// 手机的地址（控制连接的对端）；拿不到时是空串。
        public let peerHost: String
        /// 流类型：100、101 或 102。
        public let streamType: Int
        /// 手机报的 `audioType`（`media`、`telephony` 之类）；没报是空串。
        public let audioType: String
        public let connectionID: UInt64
        /// 手机报的 `audioFormat` 位；没报是 0。
        public let formatBits: UInt64
        /// SETUP 里这一路的整个字典，要别的键自己取。
        public let fields: BinaryPlist.Value

        /// 手机在这一路上是不是在向车要麦克风的声音（要的话要什么样、往哪个口送）；没要是 nil。
        public var microphone: CarPlayMicrophoneAsk? {
            CarPlayMicrophoneAsk(
                streamType: streamType, audioType: audioType, formatBits: formatBits, fields: fields)
        }
    }

    public var makeTiming: (@Sendable (TimingRequest) throws -> any CarPlayTimingChannel)?
    public var makeAudio: (@Sendable (AudioRequest) throws -> any CarPlayAudioChannel)?

    public init(
        makeTiming: (@Sendable (TimingRequest) throws -> any CarPlayTimingChannel)? = nil,
        makeAudio: (@Sendable (AudioRequest) throws -> any CarPlayAudioChannel)? = nil
    ) {
        self.makeTiming = makeTiming
        self.makeAudio = makeAudio
    }
}

/// 外面给的声音通道、时钟通道记在这里，按通话记：哪一通名下有哪几路。
///
/// 和接听台（`CallDesk`）一样只管记账：要停的通道交还给调用方去停（`stop()` 是异步的）。
/// 锁里不停通道、不起任务；这把锁不会被取消回调拿到。
final class MediaBoard: @unchecked Sendable {
    /// 换下来、要停掉的一路声音：通道本身，和把它的声音搬进帧流的那个任务（还没起就是 nil）。
    struct Retired {
        let channel: any CarPlayAudioChannel
        let pump: Task<Void, Never>?
    }

    private struct Stream {
        let id: Int
        let call: Int
        let type: Int
        let channel: any CarPlayAudioChannel
        var pump: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var lastID = 0
    private var streams: [Stream] = []
    private var timings: [(call: Int, channel: any CarPlayTimingChannel)] = []
    private var decodingSuspended = false
    private var suspendGeneration: UInt64 = 0
    private var stopped = false

    /// 更新所有已注册声音通道的暂停解码标志并推进单调代次，返回本次代次与受影响的在册通道供锁外异步通知。
    func setDecodingSuspended(
        _ suspended: Bool
    ) -> (generation: UInt64, channels: [any CarPlayAudioChannel]) {
        lock.withLock {
            decodingSuspended = suspended
            suspendGeneration &+= 1
            return (suspendGeneration, streams.map(\.channel))
        }
    }

    var decodingSuspendState: (generation: UInt64, suspended: Bool) {
        lock.withLock { (suspendGeneration, decodingSuspended) }
    }

    /// 记下这一通的时钟通道。返回记上了没有（喊停之后不收），和被它换下来的（同一通里又来了一次第一段 SETUP）。
    func setTiming(
        _ channel: any CarPlayTimingChannel, call: Int
    ) -> (accepted: Bool, replaced: [any CarPlayTimingChannel]) {
        lock.withLock {
            guard !stopped else { return (false, []) }
            let replaced = timings.filter { $0.call == call }.map(\.channel)
            timings.removeAll { $0.call == call }
            timings.append((call, channel))
            return (true, replaced)
        }
    }

    /// 记下一路声音。返回它的号（喊停之后不收，为 nil），和被它换下来的：同一通、同一类型原来的那一路。
    func install(
        _ channel: any CarPlayAudioChannel, call: Int, type: Int
    ) -> (id: Int?, replaced: [Retired]) {
        lock.withLock {
            guard !stopped else { return (nil, []) }
            let replaced = takeLocked { $0.call == call && $0.type == type }
            lastID += 1
            streams.append(Stream(id: lastID, call: call, type: type, channel: channel, pump: nil))
            return (lastID, replaced)
        }
    }

    /// 这一路的搬运任务起来了，记下来：停它的时候要等这个任务走完。
    /// 这一路已经不在册（刚记上就被换掉、停掉了）时返回 false——调用方自己把通道停掉、等任务走完。
    func attach(pump: Task<Void, Never>, to id: Int) -> Bool {
        lock.withLock {
            guard let index = streams.firstIndex(where: { $0.id == id }) else { return false }
            streams[index].pump = pump
            return true
        }
    }

    /// 这一路还在册就做 `work`，在锁里做——做的时候它不会被换掉。返回做了没有。
    /// 给「把一帧声音放进帧流」用，道理和 `CallDesk.ifSeated` 一样。`work` 里不等、不回头调这里。
    func ifCurrent(_ id: Int, _ work: () -> Void) -> Bool {
        lock.withLock {
            guard streams.contains(where: { $0.id == id }) else { return false }
            work()
            return true
        }
    }

    /// 手机停掉这一通的几路声音（`types` 为 nil 是全部）。返回要停的。
    func remove(call: Int, types: [Int]?) -> [Retired] {
        lock.withLock { takeLocked { $0.call == call && (types?.contains($0.type) ?? true) } }
    }

    /// 这一通结束了：它名下的声音和时钟都要停。
    func retire(call: Int) -> (audio: [Retired], timing: [any CarPlayTimingChannel]) {
        lock.withLock { retireLocked { $0 == call } }
    }

    /// 新的一通成立了：比它早的每一通名下的都要停（上一通的控制连接可能还没来得及说「我结束了」）。
    func retire(callsBefore call: Int) -> (audio: [Retired], timing: [any CarPlayTimingChannel]) {
        lock.withLock { retireLocked { $0 < call } }
    }

    /// 这一通此刻的时钟通道和活着的声音通道（按 SETUP 的先后），答 `/feedback` 用。
    func channels(call: Int) -> (timing: (any CarPlayTimingChannel)?, audio: [any CarPlayAudioChannel]) {
        lock.withLock {
            (timings.first { $0.call == call }?.channel, streams.filter { $0.call == call }.map(\.channel))
        }
    }

    /// 喊停：全部要停，之后来的一概不收。
    func stop() -> (audio: [Retired], timing: [any CarPlayTimingChannel]) {
        lock.withLock {
            stopped = true
            return retireLocked { _ in true }
        }
    }

    /// 在册的通道数：声音、时钟。
    var census: (audio: Int, timing: Int) { lock.withLock { (streams.count, timings.count) } }

    private func takeLocked(_ matches: (Stream) -> Bool) -> [Retired] {
        let taken = streams.filter(matches)
        streams.removeAll(where: matches)
        return taken.map { Retired(channel: $0.channel, pump: $0.pump) }
    }

    private func retireLocked(
        _ matches: (Int) -> Bool
    ) -> (audio: [Retired], timing: [any CarPlayTimingChannel]) {
        let audio = takeLocked { matches($0.call) }
        let timing = timings.filter { matches($0.call) }.map(\.channel)
        timings.removeAll { matches($0.call) }
        return (audio, timing)
    }
}
