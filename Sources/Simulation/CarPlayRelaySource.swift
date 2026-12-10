import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation

/// 把另一个内容源的画面按 CarPlay 码流的样子送进产品的 CarPlay 接收端，再把接收端交出来的帧交给下游。
///
/// CarPlay 的码流和本机编码器出的不一样：开流时参数集单独先来一份、头一个关键帧不自带（89/89 读到；
/// 之后每多一个关键帧多两份单独参数集，按个数推：后来的关键帧自己也不带，不是直接读到的）。下游的解码器一重建
/// （车机切到别的界面再回来、镜像重开、会话断了重连），拿到的第一帧可能是不带参数集的关键帧；接收端
/// （`CarPlayLoopbackSource`）把记下的参数集补在每个关键帧前面，车机才认。这件事原先只在仿真里验过——
/// 这个源把它放到真车机面前：
///
///     里面的源（现编的 H.264，关键帧自带参数集）
///       → 进程里的虚拟手机：真配对、真加密；参数集只在开流时发一次，关键帧上的剥掉
///       → 产品的 CarPlay 接收端：解密、补参数集、追关键帧
///       → 下游（亿连 → 车机）
///
/// `bareOutput` 是对照：把接收端补上的参数集再剥掉，交给下游的就是没有那个修复时的样子。真车机上
/// 「不补就黑、补了不黑」要两头都有实测，才算验到了这个修复。
///
/// 预览工具（`castlink-preview easyconn --via-carplay`）用它。虚拟手机不是真手机：握手次序照参考实现，
/// 真手机没接过。只认 H.264。
public final class CarPlayRelaySource: ProjectionSource, @unchecked Sendable {
    public let id = SourceID("simulation.carplay-relay")
    public let capabilities: SourceCapabilities

    /// 虚拟手机向车要麦克风的声音这件事怎么演。真手机在叫 Siri、打电话时要；这里没有人叫，按钟点来。
    ///
    /// 要了之后的路和真机上一样：里面那台接收端认出来、经 `microphoneRequests()` 告诉上层「要」，上层把车机
    /// 麦克风的声音一块一块交来（`deliverMicrophoneAudio`），接收端封好送到手机。区别在最后一段：真机上是
    /// UDP、可能是 Opus，这里是进程里的连接、只有 PCM。
    public struct MicrophonePlan: Sendable {
        /// `speechRecognition`（Siri）或 `telephony`（电话）。
        public var audioType: String
        /// 手机要的采样率（单声道 16 位 PCM）。
        public var sampleRate: Int
        /// 手机打通之后过多久要。
        public var after: TimeSpan
        /// 要多久之后不要了；nil 是一直要到挂断。
        public var duration: TimeSpan?
        /// 不要了之后隔多久再要一轮；nil 是只要一轮。
        public var again: TimeSpan?
        /// 手机收到的每一块声音（拆开、解密、换回小端之后；一块 20 毫秒）。预览工具拿去存成文件。
        public var onAudio: @Sendable (Data) -> Void

        public init(
            audioType: String = "speechRecognition", sampleRate: Int = 16000, after: TimeSpan = .seconds(2),
            duration: TimeSpan? = nil, again: TimeSpan? = nil,
            onAudio: @escaping @Sendable (Data) -> Void = { _ in }
        ) {
            self.audioType = audioType
            self.sampleRate = sampleRate
            self.after = after
            self.duration = duration
            self.again = again
            self.onAudio = onAudio
        }
    }

    private let inner: any ProjectionSource
    private let bareOutput: Bool
    private let microphone: MicrophonePlan?
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var receiver: CarPlayLoopbackSource?
    private var phone: StreamingCarPlayPhone?
    private var tasks: [Task<Void, Never>] = []
    /// 上层给的显示设定（`useDisplay`）：下一次 `start` 时接收端照它报给手机。
    private var display: SourceDisplay?
    private let hidReports = HIDReportCount()
    private let nightModes = HIDReportCount()

    /// 虚拟手机至今从事件通道上收到几份 HID 报告（触控、按键；接收端编好发来的）。
    public var phoneHIDReports: Int { hidReports.count }

    /// 虚拟手机至今从事件通道上收到几条昼夜。接收端每挂上一条事件通道，头一条发的就是它：收到过一条，
    /// 事件通道就已经通了——之后送的触控不会撞上「通道刚挂上、手指状态清一遍」的那一下。
    public var phoneNightModes: Int { nightModes.count }

    private final class HIDReportCount: @unchecked Sendable {
        private let lock = NSLock()
        private var reports = 0
        func add() { lock.withLock { reports += 1 } }
        var count: Int { lock.withLock { reports } }
    }

    /// 向里面的源要关键帧这件事：要过一次、它还没出来之前，不重复要。
    ///
    /// 接收端等不到关键帧会每秒再要一次（真手机上再要一次无妨）。但预览工具里的源「出一个关键帧」是靠重启
    /// 编码器，机器忙的时候重启一次不止一秒——每来一次请求就重启一次的话，编码器一直在重启、一帧也出不来。
    private final class KeyframeAsk: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting = false

        /// 这一次要不要转给里面的源：上一次要的已经出来了才转。
        func shouldForward() -> Bool {
            lock.withLock {
                guard !waiting else { return false }
                waiting = true
                return true
            }
        }

        /// 里面的源出了一个关键帧（预定的、应请求的都算）。
        func keyframeCameOut() {
            lock.withLock { waiting = false }
        }
    }

    /// - Parameters:
    ///   - inner: 真正出画面的源。它的关键帧要自带参数集（预览工具现编的码流都是）。
    ///   - bareOutput: 对照用：交给下游之前把关键帧上的参数集再剥掉（没有修复时的样子）。
    ///   - microphone: 虚拟手机要不要向车要麦克风的声音、怎么要（见 `MicrophonePlan`）；nil 是不要。
    ///   - log: 这个源自己的几句说明（打通了、接收端要关键帧、交出的关键帧带不带参数集、麦克风收到多少）。
    public init(
        inner: any ProjectionSource, bareOutput: Bool = false, microphone: MicrophonePlan? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.inner = inner
        self.bareOutput = bareOutput
        self.microphone = microphone
        self.log = log
        capabilities = inner.capabilities
    }

    public func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let produced = try await inner.start(prefer: prefer, env: env)

        // 手机和接收端之间走进程里的内存连接；别的（时钟、记录）用外面给的，接收端记的那些照样打出来。
        let wire = InMemoryFabric()
        let inside = RuntimeEnv(clock: env.clock, random: env.random, fabric: wire, notes: env.notes)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("preview-phone".utf8)
        // 上层给过显示设定的话，里面这台真的接收端照它报给（虚拟）手机——和产品里的车载界面内容源一样，
        // 记录里的 `carplay.receiver.display` 也就是真会报出去的那一份。
        let declared =
            lock.withLock { display }.map {
                CarPlayDisplayDeclaration(
                    widthPhysicalMM: $0.physicalWidthMM, heightPhysicalMM: $0.physicalHeightMM)
            } ?? CarPlayDisplayDeclaration()
        let receiver = CarPlayLoopbackSource(
            accessoryID: Data("preview-receiver".utf8), accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey, knownControllers: [controllerID: controller.publicKey],
            display: declared)
        let received: AsyncStream<MediaFrame>
        do {
            received = try await receiver.start(prefer: prefer, env: inside)
        } catch {
            await inner.stop()
            throw error
        }
        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey)
        log(
            "[carplay] 画面先经虚拟手机按不带参数集的关键帧（开流单独发参数集）送进接收端，再交给下游"
                + (bareOutput ? "；对照：接收端补上的参数集在交给下游之前又剥掉了（没有修复时的样子）" : ""))

        let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
        let (inner, log, bareOutput, microphone) = (self.inner, self.log, self.bareOutput, self.microphone)
        let ask = KeyframeAsk()
        let (hidReports, nightModes) = (self.hidReports, self.nightModes)

        // 里面的源 → 虚拟手机。声音、导航这些不经过手机，直接交给下游。
        let feeding = Task {
            var sent: (sps: Data, pps: Data)?
            var frames = 0
            // 手机要麦克风的那出戏：每打通一次从头演；挂断之前先停（它和挂断都要用控制连接）。
            var asking: Task<Void, Never>?
            for await frame in produced {
                guard case .video(let video) = frame else {
                    continuation.yield(frame)
                    continue
                }
                let units = Self.units(in: video.annexB)
                let sps = units.first { ($0.first ?? 0) & 0x1F == 7 }
                let pps = units.first { ($0.first ?? 0) & 0x1F == 8 }
                if units.contains(where: { ($0.first ?? 0) & 0x1F == 5 }) { ask.keyframeCameOut() }
                if let sps, let pps, sent?.sps != sps || sent?.pps != pps {
                    // 头一次、或者参数集换了（里面的源换了尺寸）：手机重新打一通，开流时把新的参数集发过去。
                    if sent != nil {
                        log("[carplay] 码流的参数集换了：手机挂断重拨")
                        asking?.cancel()
                        await asking?.value
                        await phone.close()
                    }
                    do {
                        try await phone.connect(env: inside, host: "carplay-receiver", sps: sps, pps: pps) {
                            command in
                            guard case .dict(let fields) = command else { return }
                            if fields["hidReport"] != nil { hidReports.add() }
                            if fields["type"] == .string("setNightMode") { nightModes.add() }
                            guard fields["type"] == .string("forceKeyFrame") else { return }
                            guard ask.shouldForward() else {
                                log("[carplay] 接收端又向手机要关键帧：上一次要的还没出来，不重复要")
                                return
                            }
                            log("[carplay] 接收端向手机要关键帧")
                            await inner.inject(.keyframeRequest)
                        }
                    } catch {
                        log("[carplay] 虚拟手机没打通：\(error)")
                        break
                    }
                    sent = (sps, pps)
                    if let microphone {
                        asking = Task { await Self.play(microphone, phone: phone, env: inside, log: log) }
                    }
                }
                guard sent != nil else { continue }  // 还没见过参数集：这一帧接收端解不了，不发。
                // 剥掉参数集，别的原样（顺序不变）。
                let stripped = units.filter { unit in
                    let type = (unit.first ?? 0) & 0x1F
                    return type != 7 && type != 8
                }
                guard !stripped.isEmpty else { continue }
                do {
                    try await phone.send(Self.annexB(stripped))
                } catch {
                    log("[carplay] 手机发不出帧：\(error)")
                    break
                }
                frames += 1
            }
            asking?.cancel()
            await asking?.value
            await phone.close()
            await receiver.stop()
            if hidReports.count > 0 {
                log("[carplay] 手机从事件通道上收到 \(hidReports.count) 份 HID 报告（触控、按键）")
            }
        }

        // 接收端 → 下游。
        let delivering = Task {
            var keyframes = 0
            var patched = 0
            // 对照的那一档里上一次单独交出去的参数集（只在开流、换了的时候单独交一次，和手机发来的样子一样）。
            var bareSets: Data?
            for await frame in received {
                guard case .video(var video) = frame else {
                    continuation.yield(frame)
                    continue
                }
                let units = Self.units(in: video.annexB)
                let types = units.map { ($0.first ?? 0) & 0x1F }
                let hasPicture = types.contains { (1...5).contains($0) }
                let hasParameterSets = types.contains(7)
                if types.contains(5) {
                    keyframes += 1
                    if hasParameterSets { patched += 1 }
                    if keyframes <= 3 || keyframes % 20 == 0 {
                        log(
                            "[carplay] 接收端交出第 \(keyframes) 个关键帧："
                                + (hasParameterSets ? "带参数集" : "不带参数集")
                                + "（至今 \(patched) / \(keyframes) 个带）")
                    }
                }
                if bareOutput, hasPicture, hasParameterSets {
                    // 接收端自己不再把单独来的参数集往下交（它不是画面）。对照要的是手机发来的样子：参数集
                    // 单独成一帧（不标关键帧），之后的关键帧是裸的。
                    let sets = Self.annexB(zip(units, types).filter { $0.1 == 7 || $0.1 == 8 }.map(\.0))
                    if sets != bareSets {
                        bareSets = sets
                        let alone = VideoFrame(
                            codec: video.codec, annexB: sets, ptsNanos: video.ptsNanos, keyframe: false)
                        continuation.yield(.video(alone))
                    }
                    let bare = zip(units, types).filter { $0.1 != 7 && $0.1 != 8 }.map(\.0)
                    video = VideoFrame(
                        codec: video.codec, annexB: Self.annexB(bare), ptsNanos: video.ptsNanos,
                        keyframe: video.keyframe)
                }
                continuation.yield(.video(video))
            }
            continuation.finish()
        }
        lock.withLock {
            self.receiver = receiver
            self.phone = phone
            tasks = [feeding, delivering]
        }
        continuation.onTermination = { _ in
            feeding.cancel()
            delivering.cancel()
        }
        return stream
    }

    /// 下游来的输入都走接收端那条路，和产品里一样：要关键帧（事件通道上向手机要，要不到会接着追；手机收到再向
    /// 里面的源要），触控和按键（接收端派槽、编成 HID 报告，经事件通道发给手机）。手机收下触控和按键、不演——
    /// 里面的源没有界面可点——所以另外原样交给里面的源一份，它原来就收得到。
    ///
    /// 原来触控和按键只交给里面的源、不经过接收端：预览工具对着真车机点屏幕，点的那几下一下都到不了产品里
    /// 「车机给手指编的号 → 两个槽」那一段，喊停时也没有 `carplay.receiver.touch.totals`（在测试台上撞到）。
    public func inject(_ event: InputEvent) async {
        guard let receiver = lock.withLock({ receiver }) else {
            await inner.inject(event)
            return
        }
        if case .keyframeRequest = event {
            await receiver.requestKeyFrame()
            return
        }
        await receiver.inject(event)
        await inner.inject(event)
    }

    /// 和产品的 CarPlay 内容源一样：中途换不了尺寸。
    public func reformat(to format: NegotiatedFormat) async -> Bool { false }

    // 包着别的源的源要转给里层的那几样（不转用到的就是协议的默认实现：没有原因、没人听、不理会）。

    /// 为什么结束，问里面真正出画面的那个源。
    public func endingBeforeFirstPicture() async -> ContentSourceEnding? {
        await inner.endingBeforeFirstPicture()
    }

    public func endingAfterPicture() async -> ContentSourceInterruption? {
        await inner.endingAfterPicture()
    }

    public func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        inner.observeActivity(onChange)
    }

    public func setSinkSuspended(_ suspended: Bool) async {
        await inner.setSinkSuspended(suspended)
        if let receiver = lock.withLock({ receiver }) {
            await receiver.setSinkSuspended(suspended)
        }
    }

    public var holdsSinkUntilWiFiReady: Bool { inner.holdsSinkUntilWiFiReady }

    public func setVideoBackpressure(_ active: Bool) async {
        await inner.setVideoBackpressure(active)
        if let receiver = lock.withLock({ receiver }) {
            await receiver.setVideoBackpressure(active)
        }
    }

    /// 接收端的声音归不归它自己别的音源：告诉里面那台接收端（它去跟手机说）。没启动时不理会。
    public func setReceiverHoldsAudio(_ held: Bool) async {
        if let receiver = lock.withLock({ receiver }) {
            await receiver.setReceiverHoldsAudio(held)
        }
    }

    /// 手机把声音要回去了没有：听里面那台接收端的。没启动时一个值都不出。
    public func audioReclaims() async -> AsyncStream<Void> {
        guard let receiver = lock.withLock({ receiver }) else { return AsyncStream { $0.finish() } }
        return await receiver.audioReclaims()
    }

    /// 麦克风：要不要，问里面那台接收端（手机向它要了它才要）；交来的声音也给它，它送到手机。
    /// 没启动时是「不要」。
    public func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        guard let receiver = lock.withLock({ receiver }) else {
            return AsyncStream { continuation in
                continuation.yield(nil)
                continuation.finish()
            }
        }
        return receiver.microphoneRequests()
    }

    public func deliverMicrophoneAudio(_ audio: MicrophoneAudio) {
        lock.withLock { receiver }?.deliverMicrophoneAudio(audio)
    }

    /// 显示设定：转给里面的源，自己也记着——下一次 `start` 时里面那台接收端照它报给手机。
    public func useDisplay(_ display: SourceDisplay) {
        lock.withLock { self.display = display }
        inner.useDisplay(display)
    }

    public func stop() async {
        let (receiver, phone, tasks) = lock.withLock {
            () -> (CarPlayLoopbackSource?, StreamingCarPlayPhone?, [Task<Void, Never>]) in
            defer {
                self.receiver = nil
                self.phone = nil
                self.tasks = []
            }
            return (self.receiver, self.phone, self.tasks)
        }
        tasks.forEach { $0.cancel() }
        await phone?.close()
        await receiver?.stop()
        await inner.stop()
        for task in tasks { await task.value }
    }

    // MARK: - 麦克风那出戏

    /// 手机这头收到的麦克风声音的账：包数、先后对不对、声音有多大。锁里只动数。
    final class MicrophoneTally: @unchecked Sendable {
        private let lock = NSLock()
        private let frames: Int
        private var packets = 0
        private var undecodable = 0
        private var sequenceBreaks = 0
        private var clockJumps = 0
        private var oddSizes = 0
        private var last: (sequence: UInt16, timestamp: UInt32)?
        private var squares = 0.0
        private var samples = 0
        private var peak = 0

        /// - Parameter sampleRate: 手机要的采样率；一包该是它的 20 毫秒。
        init(sampleRate: Int) {
            frames = sampleRate / 50
        }

        /// 记一包（nil 是拆不开的）。
        func note(_ packet: PhoneMicrophoneInlet.Packet?) {
            lock.withLock {
                guard let packet else {
                    undecodable += 1
                    return
                }
                packets += 1
                if let last {
                    if packet.sequence != last.sequence &+ 1 { sequenceBreaks += 1 }
                    if packet.timestamp != last.timestamp &+ UInt32(frames) { clockJumps += 1 }
                }
                last = (packet.sequence, packet.timestamp)
                if packet.payload.count != frames * 2 { oddSizes += 1 }
                // 线上是 16 位大端。
                var index = packet.payload.startIndex
                while index + 1 < packet.payload.endIndex {
                    let raw = UInt16(packet.payload[index]) << 8 | UInt16(packet.payload[index + 1])
                    let sample = Int(Int16(bitPattern: raw))
                    squares += Double(sample * sample)
                    peak = max(peak, abs(sample))
                    samples += 1
                    index += 2
                }
            }
        }

        /// 到此刻的数，写成一句话。
        var summary: String {
            lock.withLock {
                let seconds = String(format: "%.2f", Double(samples) / Double(max(1, frames * 50)))
                var text = "收到 \(packets) 包（\(seconds) 秒的声音）"
                text += "，序号断 \(sequenceBreaks) 次、时刻跳 \(clockJumps) 次"
                text += "、块长不对 \(oddSizes) 包、拆不开 \(undecodable) 包"
                if samples > 0 {
                    let rms = (squares / Double(samples)).squareRoot()
                    text += "；音量 均方根 \(Self.decibels(rms))、峰值 \(Self.decibels(Double(peak)))"
                }
                return text
            }
        }

        /// 相对满幅的分贝数（满幅是 0，越小越轻；一点声音没有写「无声」）。
        private static func decibels(_ amplitude: Double) -> String {
            guard amplitude >= 1 else { return "无声" }
            return String(format: "%.1f dBFS", 20 * log10(amplitude / 32768))
        }
    }

    /// 照 `plan` 演：过一会儿要，要一阵之后不要，隔一会儿再来一轮。所在的任务被取消就收（收之前要着的不去
    /// 说「不要」——随后的挂断会把它带走）。
    private static func play(
        _ plan: MicrophonePlan, phone: StreamingCarPlayPhone, env: RuntimeEnv,
        log: @escaping @Sendable (String) -> Void
    ) async {
        await env.clock.sleep(for: plan.after)
        var round = 0
        while !Task.isCancelled {
            round += 1
            let tally = MicrophoneTally(sampleRate: plan.sampleRate)
            let onAudio = plan.onAudio
            do {
                let accepted = try await phone.askForMicrophone(
                    env: env, audioType: plan.audioType, sampleRate: plan.sampleRate
                ) { packet in
                    tally.note(packet)
                    if let packet { onAudio(packet.littleEndianPCM) }
                }
                guard accepted else {
                    log("[carplay] 手机向车要麦克风的声音：接收端没接这一路")
                    return
                }
                log(
                    "[carplay] 手机向车要麦克风的声音（第 \(round) 轮）：\(plan.audioType)，"
                        + "\(plan.sampleRate) Hz 单声道 PCM，20 毫秒一包")
                if let duration = plan.duration {
                    await env.clock.sleep(for: duration)
                } else {
                    // 一直要：每 5 秒报一次数，直到被取消。
                    while !Task.isCancelled {
                        await env.clock.sleep(for: .seconds(5))
                        if !Task.isCancelled { log("[carplay] 手机这头的麦克风声音：\(tally.summary)") }
                    }
                }
                guard !Task.isCancelled else {
                    log("[carplay] 手机这头的麦克风声音（第 \(round) 轮，到挂断为止）：\(tally.summary)")
                    return
                }
                try await phone.releaseMicrophone()
                log("[carplay] 手机不要麦克风了（第 \(round) 轮）：\(tally.summary)")
            } catch {
                log("[carplay] 手机要麦克风这一步没走通：\(error)")
                return
            }
            guard let again = plan.again else { return }
            await env.clock.sleep(for: again)
        }
    }

    /// 把一帧 Annex-B 切成一个个单元（不带起始码）。三字节、四字节的起始码都认。
    static func units(in annexB: Data) -> [Data] {
        let bytes = [UInt8](annexB)
        var starts: [(code: Int, payload: Int)] = []
        var index = 0
        while index + 3 <= bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0 {
                if bytes[index + 2] == 1 {
                    starts.append((index, index + 3))
                    index += 3
                    continue
                }
                if index + 4 <= bytes.count, bytes[index + 2] == 0, bytes[index + 3] == 1 {
                    starts.append((index, index + 4))
                    index += 4
                    continue
                }
            }
            index += 1
        }
        return starts.enumerated().compactMap { position, start -> Data? in
            let end = position + 1 < starts.count ? starts[position + 1].code : bytes.count
            return start.payload < end ? Data(bytes[start.payload..<end]) : nil
        }
    }

    private static func annexB(_ units: [Data]) -> Data {
        units.reduce(into: Data()) { result, unit in
            result.append(contentsOf: [0, 0, 0, 1])
            result.append(unit)
        }
    }
}
