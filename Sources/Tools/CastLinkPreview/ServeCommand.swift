import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import PosixNetworking
import SystemRuntime
import VideoFraming

/// `castlink-preview serve`：起真实的浏览器接收端（HTTP 发页 + WebSocket 推流），
/// 把一路 H.264 经 **与产品相同的管道**（`SessionCoordinator` → `BrowserReceiverSink`）推给浏览器。
enum ServeCommand {
    /// `--viewers-from` 的值：`loopback`（只收本机来的）、`same-subnet`（只收和本机同一个网段的），
    /// 或者用逗号隔开的几个地址。
    static func viewerAdmission(_ value: String) throws -> PeerAdmission {
        switch value {
        case "loopback": return PeerAdmissions.loopbackOnly
        case "same-subnet": return PeerAdmissions.sameSubnet(as: SystemLocalAddresses())
        default:
            // 地址只能是 IP 字面量（对端地址就是这么报的）：写成主机名的话一条也对不上，等于谁都不收。
            let hosts = value.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            let literal = { (host: String) -> Bool in
                !host.isEmpty && (host.contains(".") || host.contains(":"))
                    && host.allSatisfy { $0.isHexDigit || $0 == "." || $0 == ":" }
            }
            guard !hosts.isEmpty, hosts.allSatisfy(literal) else {
                throw ToolError("--viewers-from 应是 loopback、same-subnet，或者用逗号隔开的 IP 地址")
            }
            return PeerAdmissions.only(Set(hosts))
        }
    }

    static func run(_ raw: [String]) async throws {
        let arguments = try Arguments(
            raw,
            valueOptions: [
                "h264", "h265", "port", "bind", "fps", "size", "viewers-from", "tone-bursts", "tone-late",
                "tone-late-after", "tone-burst-spread", "page-version",
            ],
            flagOptions: [
                "demo", "loop", "start-on-viewer", "tone", "second-tone", "tone-media", "events-json",
                "fit-window", "follow-screen", "keyframe-on-request", "notes",
            ])
        guard arguments.positional.isEmpty else {
            throw ToolError("多余的参数：\(arguments.positional.joined(separator: " "))")
        }
        let port = try arguments.int("port", default: 8080, in: 0...65535)
        let fps = try arguments.int("fps", default: 30, in: 1...120)
        let bind = arguments.string("bind") ?? "0.0.0.0"
        let eventsJSON = arguments.flag("events-json")
        let viewerAdmission = try arguments.string("viewers-from").map(Self.viewerAdmission)
        // 画面编多大跟着观众的窗口走。只有现编的画面（--demo）换得了尺寸；现成的码流换不了，
        // 编排器会在第一次改尺寸时以「协商失败」结束投屏，所以在这里就拦下。
        let fitWindow = arguments.flag("fit-window")
        guard !fitWindow || arguments.flag("demo") else {
            throw ToolError("--fit-window 只能和 --demo 一起用：现成的码流中途换不了尺寸")
        }
        // 跟屏出流：接收端上报该听的那位观众窗口屏幕像素，画面来源中途换不了
        // 尺寸，这个命令就照 App 里控制器的做法——按报上来的像素重新开始一趟。同样只有现编的画面配得上。
        let followScreen = arguments.flag("follow-screen")
        guard !followScreen || (arguments.flag("demo") && !fitWindow) else {
            throw ToolError("--follow-screen 只能和 --demo 一起用，而且不和 --fit-window 同时用")
        }
        // 演示图样编多大（--size）。带 --fit-window / --follow-screen 时它是上限：窗口再大也不超过它。
        var demoSize: (width: Int, height: Int)?
        if arguments.flag("demo") {
            let parts = (arguments.string("size") ?? "1280x720").split(separator: "x").map { Int($0) }
            guard parts.count == 2, let width = parts[0], let height = parts[1], width >= 16, height >= 16,
                width <= 8192, height <= 8192
            else { throw ToolError("--size 应形如 1280x720") }
            demoSize = (width, height)
        }

        // 先探一下端口：占用的话在起编码器之前就报错，免得子进程刚起来又被带走、刷一屏管道错误。
        // --follow-screen 配 --port 0（让系统挑）：每重新开始一趟都要回到同一个口上（网页自己连回来靠的就是地址
        // 不变），所以这里就把系统挑的那个口定下来，之后一直用它。
        var listenPort = port
        if port != 0 || followScreen {
            guard let probe = try? PosixTransportFabric().listen(on: TransportEndpoint("\(bind):\(port)"))
            else {
                throw ToolError("监听 \(bind):\(port) 失败：端口被占用或地址不可用")
            }
            listenPort = Int(probe.port)
            await probe.close()
        }

        let child = ChildProcess()
        let input: H264StreamSource.Input
        var codec = VideoCodec.h264
        if let path = arguments.string("h265") {
            guard arguments.string("h264") == nil, !arguments.flag("demo") else {
                throw ToolError("--h265 不能和 --h264 / --demo 同时用")
            }
            guard path != "-", let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                throw ToolError("读不了输入文件：\(path)（H.265 只支持文件，不支持管道）")
            }
            codec = .h265
            input = .file(
                data, loop: arguments.flag("loop"), startOnViewer: arguments.flag("start-on-viewer"))
        } else {
            input = try clipInput(
                arguments, fps: fps, demoSize: demoSize, child: child, reformats: !followScreen)
        }

        let events = EventPrinter(json: eventsJSON)
        let tone = arguments.flag("tone")
        let secondTone = arguments.flag("second-tone")
        let toneBurst = try arguments.int("tone-bursts", default: 1, in: 1...100)
        let toneLate = try arguments.int("tone-late", default: 0, in: 0...2000)
        let toneLateAfter = try arguments.int("tone-late-after", default: 0, in: 0...3600)
        let toneMedia = arguments.flag("tone-media")
        let toneSpread = try arguments.int("tone-burst-spread", default: 0, in: 0...200)
        guard tone || toneBurst == 1 else { throw ToolError("--tone-bursts 要和 --tone 一起用") }
        guard toneBurst > 1 || toneSpread == 0 else {
            throw ToolError("--tone-burst-spread 要和 --tone-bursts 一起用")
        }
        guard tone || !toneMedia else { throw ToolError("--tone-media 要和 --tone 一起用") }
        guard toneBurst > 1 || (toneLate == 0 && toneLateAfter == 0) else {
            throw ToolError("--tone-late / --tone-late-after 要和 --tone-bursts 一起用")
        }
        let keyframeOnRequest = arguments.flag("keyframe-on-request")
        let h264File = arguments.string("h264").map { $0 != "-" } ?? false
        guard !keyframeOnRequest || h264File || arguments.string("h265") != nil else {
            throw ToolError("--keyframe-on-request 只能配文件输入（--h264 <文件> / --h265 <文件>）：要在现成的码流里往后找关键帧")
        }
        let makeSource: @Sendable (H264StreamSource.Input) -> H264StreamSource = { [codec] input in
            H264StreamSource(
                input: input, codec: codec, fps: fps, tone: tone, secondTone: secondTone,
                toneBurst: toneBurst, toneLateMillis: toneLate, toneLateAfterSeconds: toneLateAfter,
                toneOnMediaLane: toneMedia, toneBurstSpreadMillis: toneSpread,
                keyframeOnRequest: keyframeOnRequest,
                onInput: { events.input($0) },
                onFrame: { index, keyframe in events.frame(index: index, keyframe: keyframe) },
                onWarning: { log("⚠ \($0)") })
        }
        // 平时从头到尾就这一个；--follow-screen 每重新开始一趟换一个（连同它的编码器）。
        let current = CurrentSource(makeSource(input))

        let env = RuntimeEnv(
            clock: SystemClock(), random: SystemRandom(), fabric: PosixTransportFabric(),
            notes: ServeNotes(all: arguments.flag("notes")))
        var sink = BrowserReceiverSink.http(
            port: UInt16(listenPort), bind: bind,
            // 现成的码流是多大不知道（网页从码流里读），照老样子报 1080p；演示图样是自己编的，报实际的。
            preferred: NegotiatedFormat(
                width: demoSize?.width ?? 1920, height: demoSize?.height ?? 1080, fps: fps, videoCodec: codec,
                hasAudio: tone || secondTone),
            sizing: followScreen ? .followsLeadViewer() : fitWindow ? .followsLargestWindow() : .fixed,
            configuration: BrowserHTTPListener.Configuration(
                viewerAdmission: viewerAdmission, viewerSilence: .standard),
            onListening: { actual in
                events.listening(port: actual)
                log("浏览器接收端已就绪，用浏览器打开：")
                log("  http://127.0.0.1:\(actual)/        （本机；localhost 是安全上下文 → 走 WebCodecs）")
                for address in PosixTransportFabric.localIPv4Addresses() {
                    log("  http://\(address):\(actual)/   （局域网；非安全上下文：Chrome 走 MSE，Safari 仍走 WebCodecs）")
                }
                log("  地址后加 ?decoder=mse 或 ?decoder=webcodecs 可强制解码路径。Ctrl-C 退出。")
                if viewerAdmission != nil { log("  只收 --viewers-from 点到的来源，别的连接直接关掉。") }
            },
            onViewerReport: { events.viewer($0) })
        // 摆「App 更新过、浏览器里开着的那一页还是旧的」：问候里报一个和页面自己身上不一样的版本。
        if let announced = arguments.string("page-version") { sink.pageVersion = announced }

        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        guard let peer = peers.first else { throw ToolError("浏览器 Sink 没有产出接入点") }
        let configured = sink
        let casting = Task {
            var sink: any ProjectionSink = configured
            while true {
                let coordinator = SessionCoordinator()
                do {
                    try await coordinator.run(
                        source: current.source, sink: sink, peer: peer, env: env,
                        onFormatChange: { events.format($0) })
                    return
                } catch {
                    // 接收端要的像素换了、画面来源中途换不了：这一趟到此为止。跟屏出流时照控制器的做法，
                    // 按新像素另起编码器、让接收端从这个像素起步，重新开始一趟（接收页这时显示「正在按屏幕
                    // 调整画面」，自己连回来）。别的失败照旧往外抛。
                    guard followScreen, !Task.isCancelled,
                        let change = await coordinator.unfollowedFormatChange
                    else { throw error }
                    let (width, height) = (change.to.width, change.to.height)
                    let (process, output) = try launchDemoEncoder(size: "\(width)x\(height)", fps: fps)
                    child.replace(with: process)?.terminate()
                    current.source = makeSource(.encoder(output, relaunch: { _ in nil }))
                    sink = configured.adoptingPictureSize(width: width, height: height)
                    events.restart(width: width, height: height)
                }
            }
        }

        // Ctrl-C / SIGTERM：把这次投屏好好收掉——还连着的网页会收到「投屏已停止」（或「没能开始」），
        // 而不是连接突然断掉、回去干等。收尾 2 秒内没做完（有连接卡死）就直接退出，编码器子进程照样带走。
        let terminate: @Sendable () -> Void = {
            casting.cancel()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                child.terminate()
                current.source.waitForPipeEnd(seconds: 2)
                exit(0)
            }
        }
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let signalQueue = DispatchQueue(label: "castlink.preview.signals")
        let sources = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
            let source = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
            source.setEventHandler(handler: terminate)
            source.resume()
            return source
        }
        defer { sources.forEach { $0.cancel() } }

        do {
            try await casting.value
        } catch is CancellationError {
            // 被 Ctrl-C / SIGTERM 喊停：正常收场。
        } catch TransportError.addressInUse {
            child.terminate()
            throw ToolError("监听 \(bind):\(port) 失败：端口已被占用")
        } catch TransportError.refused {
            child.terminate()
            throw ToolError("监听 \(bind):\(port) 失败：地址不可用")
        }
        child.terminate()
        current.source.waitForPipeEnd(seconds: 2)
        log(casting.isCancelled ? "已停止。" : "画面来源已结束。")
    }

    /// H.264 的画面来源：文件、标准输入，或现起一个 ffmpeg 编演示图样。
    /// - Parameter reformats: 现编的那种输入中途换不换得了尺寸（另起一路编码器）。跟屏出流时故意说换不了：
    ///   要走的就是「换不了 → 整条重来」那条路。
    private static func clipInput(
        _ arguments: Arguments, fps: Int, demoSize: (width: Int, height: Int)?, child: ChildProcess,
        reformats: Bool = true
    ) throws -> H264StreamSource.Input {
        let input: H264StreamSource.Input
        switch (arguments.string("h264"), arguments.flag("demo")) {
        case (let path?, false) where path == "-":
            input = .pipe(FileHandle.standardInput)
        case (let path?, false):
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                throw ToolError("读不了输入文件：\(path)")
            }
            input = .file(
                data, loop: arguments.flag("loop"), startOnViewer: arguments.flag("start-on-viewer"))
        case (nil, true):
            guard let demoSize else { throw ToolError("--size 应形如 1280x720") }
            let (process, output) = try launchDemoEncoder(
                size: "\(demoSize.width)x\(demoSize.height)", fps: fps)
            child.adopt(process)
            // 接收端中途要别的尺寸：按新尺寸另起一路编码器，上一路收掉。
            input = .encoder(
                output,
                relaunch: { format in
                    guard reformats,
                        let (next, nextOutput) = try? launchDemoEncoder(
                            size: "\(format.width)x\(format.height)", fps: fps)
                    else { return nil }
                    let previous = child.replace(with: next)
                    return (nextOutput, { previous?.terminate() })
                })
        default:
            throw ToolError("请指定一个画面来源：--h264 <文件|->、--h265 <文件> 或 --demo（选一个）")
        }
        return input
    }

    /// 起一个 ffmpeg 子进程，产出低延迟 H.264（无 B 帧、默认每 2 秒一个 IDR、每个 IDR 带参数集）。
    /// - Parameters:
    ///   - profile: x264 的 profile **上限**。ultrafast 预设不用 CABAC / 8x8 变换，所以光给上限时
    ///     码流实际仍是 Constrained Baseline；要真出 Main/High 得用 `extraX264Params` 打开对应工具。
    ///   - extraX264Params: 追加的 x264 参数（如 `cabac=1`、`8x8dct=1`）。
    ///   - frameLimit: 编够这么多帧就结束；`nil` 为一直编。
    ///   - keyframeIntervalSeconds: 隔几秒一个 IDR。
    static func launchDemoEncoder(
        size: String, fps: Int, profile: String = "high", extraX264Params: [String] = [],
        frameLimit: Int? = nil, keyframeIntervalSeconds: Int = 2
    ) throws -> (Process, FileHandle) {
        guard let ffmpeg = findExecutable("ffmpeg") else {
            throw ToolError(
                "--demo 需要 ffmpeg（PATH 里没找到）。也可以自己编码后用管道喂：… -f h264 - | castlink-preview serve --h264 -")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments =
            [
                "-hide_banner", "-loglevel", "error", "-re",
                "-f", "lavfi", "-i", "testsrc2=size=\(size):rate=\(fps)",
                "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
                "-profile:v", profile, "-pix_fmt", "yuv420p", "-bf", "0",
                "-g", String(fps * max(1, keyframeIntervalSeconds)),
                "-x264-params", (["scenecut=0"] + extraX264Params).joined(separator: ":"),
            ] + (frameLimit.map { ["-frames:v", String($0)] } ?? []) + ["-f", "h264", "pipe:1"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        // 子进程会继承**调用线程**的信号屏蔽字，而这里跑在 Swift 并发的工作线程上——libdispatch 给
        // 工作线程屏蔽了几乎所有信号。不清掉的话 ffmpeg 收不到 SIGTERM/SIGINT，只能等管道断开才带着
        // 一屏 Broken pipe 死掉。所以起子进程的这一下临时清空屏蔽字，起完恢复。
        var unblocked = sigset_t()
        var previous = sigset_t()
        sigemptyset(&unblocked)
        pthread_sigmask(SIG_SETMASK, &unblocked, &previous)
        defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
        do {
            try process.run()
        } catch {
            throw ToolError("启动 ffmpeg 失败：\(error.localizedDescription)")
        }
        return (process, pipe.fileHandleForReading)
    }

    static func findExecutable(_ name: String) -> String? {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
        return paths.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// 编码器子进程的句柄（`Process` 本身不是 Sendable，信号处理闭包里要用，包一层）。
private final class ChildProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?

    func adopt(_ process: Process) { lock.withLock { self.process = process } }

    /// 换成新起的那个子进程，把原来的交回给调用方去收掉。
    func replace(with next: Process) -> RetiredProcess? {
        lock.withLock {
            defer { process = next }
            return process.map(RetiredProcess.init)
        }
    }

    /// 被换下来的子进程。
    final class RetiredProcess: @unchecked Sendable {
        private let process: Process
        init(_ process: Process) { self.process = process }
        func terminate() { if process.isRunning { process.terminate() } }
    }

    /// 让子进程收尾（SIGTERM）。调用方随后应等它的输出管道读到 EOF 再退出。
    func terminate() {
        guard let running = lock.withLock({ process }), running.isRunning else { return }
        running.terminate()
    }
}

/// 现在用的那个画面来源（--follow-screen 每重新开始一趟换一个）。
private final class CurrentSource: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: H264StreamSource

    init(_ source: H264StreamSource) { stored = source }

    var source: H264StreamSource {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// 接收端「记一笔」的去处。来源没收的连接总是打一行；`--notes` 时别的每一笔也原样打出来（`[记一笔] 主题 键=值 …`，
/// 和 `easyconn` 命令打的是同一个样子；主题和键就是手机上投屏记录里的那些）——到真手机上要看哪几笔，先拿这个
/// 命令在本机预演一遍。
private struct ServeNotes: DiagnosticNotes {
    let all: Bool

    func record(_ note: DiagnosticNote) {
        if note.topic == "browser.viewer.rejected" {
            log("⚠ 没收一条连接：来自 \(note["from"] ?? "?")（第 \(note["n"] ?? "?") 条）")
        } else if all {
            let fields = note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            log("[记一笔] \(note.topic)" + (fields.isEmpty ? "" : " " + fields))
        }
    }
}

/// 把会话事件打印出来：给人看的走 stderr；`--events-json` 时另在 stdout 每行一条 JSON（给自动化脚本读）。
private final class EventPrinter: @unchecked Sendable {
    private let json: Bool
    private let lock = NSLock()
    private var moves = 0
    private var viewerSummaries: [String: String] = [:]

    init(json: Bool) { self.json = json }

    private func emit(_ fields: [String: Any]) {
        guard json, let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        else { return }
        lock.withLock {
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
    }

    func listening(port: UInt16) { emit(["event": "listening", "port": Int(port)]) }

    /// 接收端中途改了它要的画面格式（尺寸跟着观众的窗口走时）。
    func format(_ format: NegotiatedFormat) {
        emit(["event": "format", "width": format.width, "height": format.height, "fps": format.fps])
        log("画面改按 \(format.width)x\(format.height) 编（跟着观众的窗口）")
    }

    /// 跟屏出流：按观众的屏幕像素重新开始了一趟。
    func restart(width: Int, height: Int) {
        emit(["event": "restart", "width": width, "height": height])
        log("观众的屏幕是 \(width)x\(height)：按它重新开始一趟")
    }

    /// 观众自报的播放情况：每份都进 JSON；给人看的只在内容变了的时候说一句。
    func viewer(_ report: BrowserWire.ViewerReport) {
        emit([
            "event": "viewer", "viewer": report.viewer, "decoder": report.decoder,
            "secure": report.secureContext, "visible": report.visible, "codec": report.codec,
            "width": report.width,
            "height": report.height, "framesIn": report.framesReceived, "framesShown": report.framesShown,
            "audio": report.audio, "audioPlayed": report.audioPacketsPlayed, "errors": report.errorCount,
            "lastError": report.lastError, "status": report.status,
            "viewW": report.viewWidth, "viewH": report.viewHeight, "dpr": report.pixelRatio,
        ])
        let window = report.viewPixels.map { "，窗口 \($0.width)x\($0.height) 像素" } ?? ""
        let summary =
            "\(report.decoder) \(report.codec) \(report.width)x\(report.height)\(window) 声音 \(report.audio)"
            + (report.visible ? "" : "（页面在后台）")
            + (report.errorCount > 0 ? " 报错 \(report.errorCount) 次：\(report.lastError)" : "")
            + (report.codec.isEmpty && !report.status.isEmpty ? " 页面提示「\(report.status)」" : "")
        let changed = lock.withLock { () -> Bool in
            let previous = viewerSummaries[report.viewer]
            viewerSummaries[report.viewer] = summary
            return previous != summary
        }
        if changed { log("观众 \(report.viewer.prefix(8))：\(summary)") }
    }

    /// 每帧发出的墙钟时刻（毫秒）：自动化脚本拿它和浏览器里该帧显示的时刻相减，得到端到端延迟。
    func frame(index: UInt64, keyframe: Bool) {
        guard json else { return }
        emit(["event": "frame", "n": Int(index), "key": keyframe, "t": Date().timeIntervalSince1970 * 1000])
    }

    func input(_ event: InputEvent) {
        switch event {
        case .touch(let touch):
            let phase: String
            switch touch.phase {
            case .began: phase = "began"
            case .moved: phase = "moved"
            case .ended: phase = "ended"
            case .cancelled: phase = "cancelled"
            }
            emit([
                "event": "touch", "phase": phase, "id": touch.pointerID, "x": touch.point.x,
                "y": touch.point.y,
            ])
            if touch.phase == .moved {
                // 移动事件很密：给人看的日志每 30 条报一次。
                let count = lock.withLock { () -> Int in
                    moves += 1
                    return moves
                }
                guard count % 30 == 0 else { return }
            }
            log(
                String(
                    format: "触控 %@ #%d  x=%.3f y=%.3f", phase, touch.pointerID, touch.point.x, touch.point.y))
        case .keyframeRequest:
            emit(["event": "keyframeRequest"])
            log("浏览器请求关键帧（本工具的码流是现成的，只能等下一个 IDR）")
        default:
            emit(["event": "other"])
        }
    }
}
