import CastLinkCore
import Foundation
import VideoFraming

/// 把一路 H.264 Annex-B 基本流当内容源：文件（按帧率节拍、可循环）或实时管道（stdin / 子进程 stdout）。
///
/// 仅供 `castlink-preview` 联调：它不能应 `keyframeRequest` 现编关键帧（码流是现成的），
/// 新连上的浏览器要等到码流里的下一个 IDR 才出画面。真实源（CarPlay）会应请求发 IDR。
/// 文件输入可以用 `keyframeOnRequest` 演一个近似的：有人要关键帧，就跳到码流里往后最近的那个 IDR 接着播
/// （画面内容跳了一截，但「一要就来一个关键帧、平时很久才有一个」这一点和真手机一样）。
final class H264StreamSource: ProjectionSource, @unchecked Sendable {
    enum Input {
        /// 整个文件读进内存，按 `fps` 节拍发；`loop` 为真则播完从头再来，否则停在最后一帧。
        /// `startOnViewer` 为真则等第一个浏览器就绪（它会请求关键帧）才从头开播——
        /// 文件开头就是 IDR，这样先开服务、后开浏览器也能从第一帧看起。
        case file(Data, loop: Bool, startOnViewer: Bool)
        /// 实时管道：读到多少发多少。
        case pipe(FileHandle)
        /// 实时管道，而且能中途换尺寸：`relaunch` 按新格式另起一路编码器，返回它的输出管道，和一个把
        /// 上一路收掉的动作（等这边记下新管道之后才调）。起不来返回 nil，照旧用原来那一路。
        case encoder(
            FileHandle,
            relaunch:
                @Sendable (NegotiatedFormat) -> (output: FileHandle, retirePrevious: @Sendable () -> Void)?)
    }

    /// 测试音：48kHz 双声道 440Hz 正弦，幅度 0.25，每 20ms 一包 PCM16。
    static let toneSampleRate = 48000
    static let toneFrequency = 440.0
    static let toneAmplitude = 0.25
    /// 第二路测试音（另一路声音，和第一路叠着响）：24kHz 单声道 1320Hz 正弦，幅度 0.125，每 20ms 一包。
    /// 故意和第一路的采样率、声道数都不一样——真的几路声音就是这样（音乐双声道、提示音单声道）。
    static let secondToneSampleRate = 24000
    static let secondToneFrequency = 1320.0
    static let secondToneAmplitude = 0.125

    let id = SourceID("preview.h264")
    let capabilities: SourceCapabilities

    private let input: Input
    private let codec: VideoCodec
    private let tone: Bool
    private let secondTone: Bool
    private let toneBurst: Int
    private let toneLateMillis: Int
    private let toneLateAfterSeconds: Int
    private let toneLane: AudioFrame.Lane
    private let toneBurstSpreadMillis: Int
    private let fps: Int
    private let keyframeOnRequest: Bool
    private let onInput: @Sendable (InputEvent) -> Void
    private let onFrame: @Sendable (_ index: UInt64, _ keyframe: Bool) -> Void
    private let onWarning: @Sendable (String) -> Void
    private let lock = NSLock()
    private let pipeDrained = DispatchSemaphore(value: 0)
    private var stopped = false
    private var viewerReady = false
    /// 有人要了关键帧、还没应（只在 `keyframeOnRequest` 时用）。
    private var keyframeWanted = false
    private var warnedAboutBFrames = false
    /// 换格式之后接着读的那条管道（新编码器的输出）。
    private var replacement: FileHandle?
    /// 上一路编码器剩下的输出不再交出去（正在换格式）。
    private var discarding = false

    /// - Parameters:
    ///   - tone: 同时送一路测试音（验证接收页的音频通路）。
    ///   - secondTone: 再送一路测试音，标成另一路（验证几路声音同时来时各放各的）。
    ///   - toneBurst: 第一路测试音每攒够这么多包才一起交（1 是到点就交）。真手机的媒体声音就是成批来的：
    ///     约 0.4 秒一批、一批十几包一起到。
    ///   - toneLateMillis: 成批交的时候每四批里有一批晚这么多毫秒——摆「下一批晚到了」。不成批时不起作用。
    ///   - toneLateAfterSeconds: 开头这么多秒里不晚（先让对面按准点的批排好，再开始晚）。
    ///   - toneOnMediaLane: 第一路测试音标成「高质量的那一路」——真手机的媒体声音走的就是它。
    ///   - toneBurstSpreadMillis: 成批交的时候一批里的包前后散开这么多毫秒（真手机一批散在二十几毫秒里）。
    ///   - keyframeOnRequest: 文件输入时，有人要关键帧就跳到码流里往后最近的那个 IDR 接着播（到头绕回开头）。
    ///   - onFrame: 每发出一帧回调一次（帧序号从 0 起、循环时继续累加），供测量端到端延迟。
    ///   - codec: 码流的编码。H.265 只支持文件输入（整段切帧）。
    init(
        input: Input, codec: VideoCodec = .h264, fps: Int, tone: Bool = false, secondTone: Bool = false,
        toneBurst: Int = 1, toneLateMillis: Int = 0, toneLateAfterSeconds: Int = 0,
        toneOnMediaLane: Bool = false, toneBurstSpreadMillis: Int = 0, keyframeOnRequest: Bool = false,
        onInput: @escaping @Sendable (InputEvent) -> Void,
        onFrame: @escaping @Sendable (_ index: UInt64, _ keyframe: Bool) -> Void,
        onWarning: @escaping @Sendable (String) -> Void
    ) {
        self.input = input
        self.codec = codec
        self.tone = tone
        self.secondTone = secondTone
        self.toneBurst = max(1, toneBurst)
        self.toneLateMillis = max(0, toneLateMillis)
        self.toneLateAfterSeconds = max(0, toneLateAfterSeconds)
        self.toneLane = toneOnMediaLane ? .mainHigh : .main
        self.toneBurstSpreadMillis = max(0, toneBurstSpreadMillis)
        self.capabilities = SourceCapabilities(
            codecs: [codec], maxWidth: 3840, maxHeight: 2160, maxFPS: 120, providesAudio: tone || secondTone)
        self.fps = max(1, fps)
        self.keyframeOnRequest = keyframeOnRequest
        self.onInput = onInput
        self.onFrame = onFrame
        self.onWarning = onWarning
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
        switch input {
        case .file(let data, let loop, let startOnViewer):
            Task { await self.playFile(data, loop: loop, startOnViewer: startOnViewer, into: continuation) }
        case .pipe(let handle), .encoder(let handle, _):
            Thread.detachNewThread { self.readPipe(handle, into: continuation) }
        }
        if tone {
            Task {
                await self.playTone(
                    frequency: Self.toneFrequency, amplitude: Self.toneAmplitude,
                    sampleRate: Self.toneSampleRate,
                    channels: 2, lane: self.toneLane, burst: self.toneBurst, lateMillis: self.toneLateMillis,
                    lateAfterSeconds: self.toneLateAfterSeconds, spreadMillis: self.toneBurstSpreadMillis,
                    into: continuation)
            }
        }
        if secondTone {
            Task {
                await self.playTone(
                    frequency: Self.secondToneFrequency, amplitude: Self.secondToneAmplitude,
                    sampleRate: Self.secondToneSampleRate, channels: 1, lane: .alternate, into: continuation)
            }
        }
        return stream
    }

    /// 连续的正弦波，切成 20ms 一包；相位跨包连续（否则包边界会有咔哒声，波形核对也会出错）。
    ///
    /// `burst` 大于 1 时不是到点就交，而是攒够一批、等这一批最后一包到点一起交：真手机的媒体声音就是这样来的。
    /// 声音本身不变，只是到得一阵一阵的。`lateMillis` 大于 0 时，过了开头的 `lateAfterSeconds` 秒，每四批里有
    /// 一批再晚这么多毫秒才交（其余三批准点）。`spreadMillis` 大于 0 时一批里的包不是一口气交完，前后散开这么久。
    private func playTone(
        frequency: Double, amplitude: Double, sampleRate: Int, channels: Int, lane: AudioFrame.Lane,
        burst: Int = 1, lateMillis: Int = 0, lateAfterSeconds: Int = 0, spreadMillis: Int = 0,
        into continuation: AsyncStream<MediaFrame>.Continuation
    ) async {
        // 一批里相邻两包之间隔多久再交（把一批散开）。
        let spreadNanos = burst > 1 ? UInt64(spreadMillis) * 1_000_000 / UInt64(burst) : 0
        let framesPerPacket = sampleRate / 50
        let packetNanos: UInt64 = 20_000_000
        let step = 2 * Double.pi * frequency / Double(sampleRate)
        let start = DispatchTime.now().uptimeNanoseconds
        var packet: UInt64 = 0
        var sample = 0
        var held: [MediaFrame] = []
        var batch = 0
        while !isStopped {
            var due = start + packet * packetNanos
            if held.count + 1 < burst {
                due = 0  // 这一批还没攒够：这一包先做出来放着，不等
            } else if burst > 1 {
                let warmedUp = packet * packetNanos >= UInt64(lateAfterSeconds) * 1_000_000_000
                if warmedUp, batch % 4 == 3 { due += UInt64(lateMillis) * 1_000_000 }
                batch += 1
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if due > now { try? await Task.sleep(nanoseconds: due - now) }
            var pcm = Data(capacity: framesPerPacket * 2 * channels)
            for _ in 0..<framesPerPacket {
                let value = Int16((sin(step * Double(sample)) * amplitude * 32767).rounded())
                let low = UInt8(truncatingIfNeeded: value)
                let high = UInt8(truncatingIfNeeded: value >> 8)
                for _ in 0..<channels { pcm.append(contentsOf: [low, high]) }  // 小端，各声道同相
                sample += 1
            }
            held.append(
                .audio(
                    AudioFrame(
                        encoding: .pcm, payload: pcm, ptsNanos: Int64(packet * packetNanos),
                        sampleRate: sampleRate, channels: channels, lane: lane)))
            packet += 1
            if held.count >= burst {
                for (index, frame) in held.enumerated() {
                    if index > 0, spreadNanos > 0 { try? await Task.sleep(nanoseconds: spreadNanos) }
                    continuation.yield(frame)
                }
                held.removeAll(keepingCapacity: true)
            }
        }
    }

    func inject(_ event: InputEvent) async {
        if event == .keyframeRequest {
            lock.withLock {
                viewerReady = true
                keyframeWanted = true
            }
        }
        onInput(event)
    }

    /// 接收端要的格式变了。只有现编的那种输入换得了：另起一路编码器按新尺寸编，上一路剩下的输出不再交出去，
    /// 新的一路开头就是参数集和关键帧。已经交出去、还没被取走的那几帧收不回来（浏览器按码流的次序解，不受影响）。
    func reformat(to format: NegotiatedFormat) async -> Bool {
        guard case .encoder(_, let relaunch) = input else { return false }
        lock.withLock { discarding = true }
        guard let next = relaunch(format) else {
            lock.withLock { discarding = false }
            return false
        }
        // 先记下新管道，再收掉上一路：读管道的那一头读到上一路的结尾时，要已经知道接着读哪条。
        lock.withLock { replacement = next.output }
        next.retirePrevious()
        return true
    }

    func stop() async { lock.withLock { stopped = true } }

    /// 等管道输入读到 EOF（即喂数据的编码器进程已经写完并退出），最多等 `seconds` 秒。
    /// 退出前要等这个：我方若先走，管道随之关闭，还在写的编码器会刷一屏 Broken pipe。
    func waitForPipeEnd(seconds: Double) {
        switch input {
        case .pipe, .encoder: break
        case .file: return
        }
        _ = pipeDrained.wait(timeout: .now() + seconds)
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// 有没有人要过关键帧、还没应；问过就算应了。
    private func takeKeyframeRequest() -> Bool {
        lock.withLock {
            defer { keyframeWanted = false }
            return keyframeWanted
        }
    }

    private func frame(_ unit: H264AccessUnitSplitter.AccessUnit, ptsNanos: Int64) -> MediaFrame {
        if unit.hasBSlice,
            !lock.withLock({ () -> Bool in
                let already = warnedAboutBFrames
                warnedAboutBFrames = true
                return already
            })
        {
            onWarning("码流里有 B 帧：解码序 ≠ 显示序，画面顺序会错。投屏码流不该有 B 帧（x264 加 -bf 0）。")
        }
        return .video(
            VideoFrame(codec: .h264, annexB: unit.annexB, ptsNanos: ptsNanos, keyframe: unit.isKeyframe))
    }

    private func playFile(
        _ data: Data, loop: Bool, startOnViewer: Bool,
        into continuation: AsyncStream<MediaFrame>.Continuation
    ) async {
        let frames: [(annexB: Data, isKeyframe: Bool, h264: H264AccessUnitSplitter.AccessUnit?)]
        if codec == .h265 {
            frames = HEVCAccessUnitSplitter.split(data).map { ($0.annexB, $0.isKeyframe, nil) }
        } else {
            var splitter = H264AccessUnitSplitter()
            frames = (splitter.append(data) + splitter.finish()).map { ($0.annexB, $0.isKeyframe, $0) }
        }
        guard !frames.isEmpty else {
            onWarning("没切出任何帧：输入不是 Annex-B 基本流？")
            continuation.finish()
            return
        }
        if startOnViewer {
            while !isStopped, !lock.withLock({ viewerReady }) {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        let frameNanos = UInt64(1_000_000_000 / fps)
        let start = DispatchTime.now().uptimeNanoseconds
        var index: UInt64 = 0
        var position = 0
        while !isStopped {
            if position >= frames.count {
                guard loop else { break }
                position = 0
            }
            // 有人要了关键帧：接下来的这一帧换成码流里往后最近的那个关键帧（到头绕回开头）。
            if keyframeOnRequest, takeKeyframeRequest() {
                position = frames[position...].firstIndex { $0.isKeyframe } ?? 0
            }
            let unit = frames[position]
            // 按绝对时刻排帧，睡眠误差不累积。
            let due = start + index * frameNanos
            let now = DispatchTime.now().uptimeNanoseconds
            if due > now { try? await Task.sleep(nanoseconds: due - now) }
            onFrame(index, unit.isKeyframe)
            let pts = Int64(index * frameNanos)
            if let h264 = unit.h264 {
                continuation.yield(frame(h264, ptsNanos: pts))
            } else {
                let video = VideoFrame(
                    codec: codec, annexB: unit.annexB, ptsNanos: pts, keyframe: unit.isKeyframe)
                continuation.yield(.video(video))
            }
            index += 1
            position += 1
        }
        // 不循环：流保持打开，画面停在最后一帧（服务继续在线，直到进程退出）。
        while !isStopped { try? await Task.sleep(nanoseconds: 200_000_000) }
        continuation.finish()
    }

    private func readPipe(_ first: FileHandle, into continuation: AsyncStream<MediaFrame>.Continuation) {
        var handle = first
        defer { try? handle.close() }
        var splitter = H264AccessUnitSplitter()
        let start = DispatchTime.now().uptimeNanoseconds
        // 一直读到 EOF（即使已 stop 也继续排空，否则编码器会卡在写管道上收不了尾）。
        while true {
            let chunk = handle.availableData  // 阻塞到有数据；空 = EOF
            if chunk.isEmpty {
                // 这一路编码器结束了。是为了换格式收掉的，就接着读新的那一路（从头切帧）；否则是真的结束了。
                let next = lock.withLock { () -> FileHandle? in
                    defer {
                        replacement = nil
                        discarding = false
                    }
                    return replacement
                }
                guard let next else { break }
                try? handle.close()
                handle = next
                splitter = H264AccessUnitSplitter()
                continue
            }
            if isStopped || lock.withLock({ discarding }) { continue }
            let pts = Int64(DispatchTime.now().uptimeNanoseconds - start)
            for unit in splitter.append(chunk) { continuation.yield(frame(unit, ptsNanos: pts)) }
        }
        let pts = Int64(DispatchTime.now().uptimeNanoseconds - start)
        for unit in splitter.finish() { continuation.yield(frame(unit, ptsNanos: pts)) }
        continuation.finish()
        pipeDrained.signal()
    }
}
