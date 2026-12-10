import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import PosixNetworking
import Simulation
import SystemRuntime

/// `castlink-preview easyconn`：把 CastLink 的亿连**发送端**（手机侧）对着可达的 EasyConn 接收端
/// （实车，或运行在模拟器里的接收端）跑起来。
///
/// 拓扑（亿连 = 车机反连手机）：本工具 = 手机；监听 10922/10711/10710；向接收端 `host:10930` 发邀请；
/// 接收端反连回那三个端口。连接经端口转发暴露的本机接收端时常用 `--car 127.0.0.1:10930`、
/// `--listen 0.0.0.0`。
///
/// 源：默认按**协商尺寸**起 ffmpeg 现编一路真实 H.264（测试图样）；`--synthetic` 换成合成关键帧
/// （真实 SPS + 占位 IDR 片：能验证分帧与首帧校验，真解码器解不出画面）。
enum EasyConnCommand {
    static func run(_ raw: [String]) async throws {
        let arguments = try Arguments(
            raw,
            valueOptions: [
                "car", "listen", "fps", "frames", "max-fps", "profile", "retries", "retry-delay-ms",
                "bitrate", "prefetch", "max-depth", "max-age-ms", "link-rate", "link-rtt", "dump",
                "recast", "invite-cooldown-ms", "invite-retry-ms", "sim-car-size", "audio-script",
                "reconnects", "backoff-ms", "backoff-cap-ms", "sim-car-script", "keyframe-interval",
                "bitrate-ceiling", "tone-switch-after", "car-mic-type", "car-mic-rate", "car-mic-after",
                "car-mic-for", "car-mic-again", "car-mic-dump", "h264", "video-stall-ms", "tone-silence",
            ],
            flagOptions: [
                "synthetic", "tone", "second-tone", "sim-car", "keyframe-on-request", "audio-off",
                "only-invited-callbacks", "via-carplay", "carplay-bare", "car-mic", "loop", "liveness-off",
                "quiet-when-silent", "ignore-activation", "no-prompts-while-displaced", "car-mic-anyway",
            ])
        // --sim-car：对端换成进程内的虚拟车机，走内存传输，不占用任何端口（亿连的端口是固定的，
        // 同一台机器上有人在用真接收端时，自检发送端就用这个）。它不是真解码器，也没有真实网络。
        let simulated = arguments.flag("sim-car")
        guard !simulated || (arguments.string("car") == nil && arguments.string("listen") == nil) else {
            throw ToolError("--sim-car 用的是进程内的虚拟车机，不能和 --car / --listen 一起给")
        }
        let car = simulated ? "car:10930" : (arguments.string("car") ?? "127.0.0.1:10930")
        let listen = simulated ? "phone" : (arguments.string("listen") ?? "0.0.0.0")
        // 链路模型只存在于进程内那条路上；真实 TCP 的劣化需要在独立网络层代理（如 Tools/net/tcp_shaper.py）中做。
        guard
            simulated
                || (arguments.string("link-rate") == nil && arguments.string("link-rtt") == nil
                    && arguments.string("dump") == nil && arguments.string("sim-car-size") == nil
                    && arguments.string("sim-car-script") == nil)
        else {
            throw ToolError(
                "--link-rate / --link-rtt / --dump / --sim-car-size / --sim-car-script 是进程内虚拟车机的参数，"
                    + "要和 --sim-car 一起用")
        }
        // 虚拟车机到点换一档布局：会话中途改尺寸，或者断开、让下一条会话按新尺寸来。
        let carScript = try CarScript.parse(arguments.string("sim-car-script"))
        // 虚拟车机向手机要多大的画面。默认是宽屏半屏的 1908×672。
        let simCarSize = try Self.parseSize(arguments.string("sim-car-size") ?? "1908x672")
        let linkRateKbps = try arguments.int("link-rate", default: 0, in: 0...1_000_000)
        let linkRTTMillis = try arguments.int("link-rtt", default: 0, in: 0...10_000)
        let link = LinkModel(
            bitsPerSecond: linkRateKbps > 0 ? Double(linkRateKbps) * 1000 : nil,
            oneWayDelay: Double(linkRTTMillis) / 2000)
        let fps = try arguments.int("fps", default: 30, in: 1...120)
        let maxFPS = try arguments.int("max-fps", default: 30, in: 1...120)
        let frames = try arguments.int("frames", default: 1800, in: 1...1_000_000)
        let retries = try arguments.int("retries", default: 0, in: 0...10_000)
        let retryDelayMillis = try arguments.int("retry-delay-ms", default: 1000, in: 0...60_000)
        let profile = arguments.string("profile") ?? "baseline"
        guard ["baseline", "main", "high"].contains(profile) else {
            throw ToolError("--profile 应为 baseline / main / high")
        }
        // 弱网试验用的开关，不给就是原来的行为。
        let bitrateKbps =
            arguments.string("bitrate") == nil
            ? nil : try arguments.int("bitrate", default: 0, in: 100...100_000)
        let keyframeOnRequest = arguments.flag("keyframe-on-request")
        // 编码参数调节：预定的关键帧隔几秒一个、码率封顶到平均的百分之多少。
        // 不给就是原来的行为（2 秒一个；封顶等于平均码率）。
        let keyframeIntervalSeconds = try arguments.int("keyframe-interval", default: 2, in: 1...60)
        let bitrateCeilingPercent = try arguments.int("bitrate-ceiling", default: 100, in: 100...1000)
        guard bitrateKbps != nil || arguments.string("bitrate-ceiling") == nil else {
            throw ToolError("--bitrate-ceiling 是相对 --bitrate 说的，两个要一起给")
        }
        // 这三个不给就用产品的默认值（`--max-age-ms 0` 表示不按滞留时间清队）。
        let prefetch = try arguments.int(
            "prefetch", default: EasyConnReverseSink.defaultPrefetch, in: 0...64)
        let maxDepth = try arguments.int(
            "max-depth", default: EasyConnReverseSink.defaultMaxDepth, in: 1...4096)
        let defaultAgeMillis = Int((EasyConnReverseSink.defaultMaximumFrameAge?.nanos ?? 0) / 1_000_000)
        let maxAgeMillis = try arguments.int("max-age-ms", default: defaultAgeMillis, in: 0...60_000)
        // 「停止后马上再投」：源发完、会话收尾之后隔这么多毫秒，在同一个进程里对同一台车机再投一次
        // （重启进程本身就要一百多毫秒，量不到车机断开后那 100ms）。不给就只投一次。
        let recastGapMillis =
            arguments.string("recast") == nil ? nil : try arguments.int("recast", default: 0, in: 0...600_000)
        // 再次邀请前的冷却、邀请没换来反连时的重发间隔：不给就用产品的默认值，0 表示关掉。
        let inviteCooldownMillis = try arguments.int(
            "invite-cooldown-ms",
            default: Int((EasyConnReverseSink.defaultInviteCooldown?.nanos ?? 0) / 1_000_000), in: 0...60_000)
        let inviteRetryMillis = try arguments.int(
            "invite-retry-ms",
            default: Int((EasyConnReverseSink.defaultInviteRetryInterval?.nanos ?? 0) / 1_000_000),
            in: 0...60_000)

        // 会话出错后编排器自动重连的参数。不给就是编排器的默认值（最多 3 次、退避 200ms、不翻倍）；
        // 产品里用的是最多 8 次、250ms 起翻倍、5 秒封顶。
        let reconnects = try arguments.int("reconnects", default: 3, in: 0...10_000)
        let backoffMillis = try arguments.int("backoff-ms", default: 200, in: 0...600_000)
        let backoffCapMillis =
            arguments.string("backoff-cap-ms") == nil
            ? nil : try arguments.int("backoff-cap-ms", default: 0, in: 1...600_000)
        // 声音的「停 / 恢复」脚本：到点对编排器调 pauseAudio() / resumeAudio()，用于测试台复现停音与恢复。
        let audioScript = try AudioScript.parse(arguments.string("audio-script"))
        // 这次投屏照「投屏时传输声音」关着开的投走：声音一包不往车机发，连成之后请车机切到蓝牙音乐（`0x20210`）。
        let audioOff = arguments.flag("audio-off")

        // 反连只认被邀请的那个地址（产品的组合根对车机这条路是开着的；宿自己的默认是不核对）。
        let onlyInvitedCallbacks = arguments.flag("only-invited-callbacks")
        // 判活的两个试验开关：只在这个工具里有，App 的设置里没有。量「不动手的话卡住的那条口多久自己缓过来」
        // 用——整个关掉，或者只把画面口的门槛挪一挪。
        let livenessOff = arguments.flag("liveness-off")
        // 对未激活车机的 0x103B0 校验回空「收到」、不回「不支持」（App 实验功能默认开；本工具默认关以便对照）。
        let ignoreActivation = arguments.flag("ignore-activation")
        let promptsWhileDisplaced = !arguments.flag("no-prompts-while-displaced")
        let videoStallMillis =
            arguments.string("video-stall-ms") == nil
            ? nil : try arguments.int("video-stall-ms", default: 0, in: 500...600_000)
        guard !livenessOff || videoStallMillis == nil else {
            throw ToolError("--liveness-off 是整个判活都关掉，--video-stall-ms 是只挪画面口的门槛，两个只能给一个")
        }
        var liveness = EasyConnLiveness.standard
        if let videoStallMillis { liveness.videoStallAfter = .milliseconds(Int64(videoStallMillis)) }

        // 测试音：主声音一路、另一路、主声音放到一半换格式（验几路声音各放各的、同一路换格式时重新声明）。
        let switchAfter =
            arguments.string("tone-switch-after") == nil
            ? nil : try arguments.int("tone-switch-after", default: 0, in: 1...3600)
        guard switchAfter == nil || arguments.flag("tone") else {
            throw ToolError("--tone-switch-after 要和 --tone 一起用")
        }
        // 「没声音时不发全零」（默认关）和配它用的源：测试音在给的那一段里换成全零。
        let quietWhenSilent = arguments.flag("quiet-when-silent")
        var toneSilence: ClosedRange<Int>?
        if let text = arguments.string("tone-silence") {
            let parts = text.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 2, parts[0] >= 0, parts[1] > parts[0], arguments.flag("tone") else {
                throw ToolError("--tone-silence 写成「起-止」（秒，比如 10-40），要和 --tone 一起用")
            }
            toneSilence = parts[0]...parts[1]
        }
        let tone = HarnessTones(
            main: arguments.flag("tone"), second: arguments.flag("second-tone"),
            switchAfterSeconds: switchAfter, silentSeconds: toneSilence)
        // 现编的源才记统计：合成源每帧都是同一份字节，帧与帧对不上号。
        let stats: HarnessStats? = arguments.flag("synthetic") ? nil : HarnessStats()
        let source: any HarnessSource
        // `--h264` 的那段码流总是播完从头再来；`--loop` 留着只是为了已有的脚本，写不写一样。
        guard arguments.string("h264") != nil || !arguments.flag("loop") else {
            throw ToolError("--loop 是说 --h264 的那段码流播完从头再来，两个要一起给")
        }
        if let path = arguments.string("h264") {
            // 现成的码流：帧有大有小，和真内容一样（现编的测试图样每幅差不多大）。尺寸要和车机协商出来的
            // 一样——亿连宿不发编码尺寸对不上的画面。
            guard !arguments.flag("synthetic"), bitrateKbps == nil,
                arguments.string("keyframe-interval") == nil,
                arguments.string("profile") == nil
            else {
                throw ToolError(
                    "--h264 播的是现成的码流，不能和 --synthetic / --bitrate / --keyframe-interval / --profile 一起用"
                )
            }
            guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else {
                throw ToolError("读不到码流文件 \(path)（要 H.264 Annex-B 基本流）")
            }
            source = FileHarnessSource(
                data: data, fps: fps, frameCount: frames, tone: tone, keyframeOnRequest: keyframeOnRequest,
                stats: stats
            ) { log($0) }
        } else if arguments.flag("synthetic") {
            guard bitrateKbps == nil, !keyframeOnRequest, arguments.string("keyframe-interval") == nil else {
                throw ToolError(
                    "--bitrate / --keyframe-on-request / --keyframe-interval 只对 ffmpeg 现编的源有效，不能和 --synthetic 一起用"
                )
            }
            source = SyntheticHarnessSource(fps: fps, frameCount: frames, tone: tone) { log($0) }
        } else {
            guard ServeCommand.findExecutable("ffmpeg") != nil else {
                throw ToolError("真实码流源需要 ffmpeg（PATH 里没找到）；只验证协议可加 --synthetic")
            }
            source = EncodedHarnessSource(
                fps: fps, frameCount: frames, profile: profile, tone: tone,
                bitrateKbps: bitrateKbps, bitrateCeilingPercent: bitrateCeilingPercent,
                keyframeIntervalSeconds: keyframeIntervalSeconds, keyframeOnRequest: keyframeOnRequest,
                stats: stats
            ) { log($0) }
        }

        // --via-carplay：画面先按 CarPlay 码流的样子送进产品的 CarPlay 接收端，再交给亿连（见 `CarPlayRelaySource`）。
        // --carplay-bare 是它的对照：接收端补在关键帧前面的参数集，交给亿连之前又剥掉。
        let viaCarPlay = arguments.flag("via-carplay")
        let carPlayBare = arguments.flag("carplay-bare")
        guard viaCarPlay || !carPlayBare else {
            throw ToolError("--carplay-bare 是 --via-carplay 的对照，两个要一起给")
        }
        // --car-mic：虚拟手机向车要麦克风的声音（真手机叫 Siri、打电话时会要），编排器把车机麦克风的声音转过去。
        let carMic = arguments.flag("car-mic")
        // --car-mic-anyway：车机在握手里说它没有麦克风也照请它录。产品默认遵循 `supportMic` 不请；
        // 测试台对照需强制走录音路径时带上它。
        let carMicAnyway = arguments.flag("car-mic-anyway")
        let carMicOptions = ["type", "rate", "after", "for", "again", "dump"].map { "car-mic-\($0)" }
        guard viaCarPlay || !carMic else {
            throw ToolError("--car-mic 是虚拟手机向车要麦克风，要和 --via-carplay 一起给")
        }
        guard carMic || (carMicOptions.allSatisfy({ arguments.string($0) == nil }) && !carMicAnyway) else {
            throw ToolError("--car-mic-… 这几个参数要和 --car-mic 一起给")
        }
        var microphonePlan: CarPlayRelaySource.MicrophonePlan?
        var microphoneDump: WAVFile?
        if carMic {
            let audioType = arguments.string("car-mic-type") ?? "speechRecognition"
            guard ["speechRecognition", "telephony"].contains(audioType) else {
                throw ToolError("--car-mic-type 应为 speechRecognition（Siri）或 telephony（电话）")
            }
            let rate = try arguments.int("car-mic-rate", default: 16000, in: 8000...48000)
            guard [8000, 16000, 24000, 32000, 48000].contains(rate) else {
                throw ToolError("--car-mic-rate 应为 8000 / 16000 / 24000 / 32000 / 48000")
            }
            let after = try arguments.int("car-mic-after", default: 3, in: 0...3600)
            let duration = try arguments.int("car-mic-for", default: 0, in: 0...3600)
            let again = try arguments.int("car-mic-again", default: 0, in: 0...3600)
            guard again == 0 || duration > 0 else {
                throw ToolError("--car-mic-again 是「不要了之后隔多久再要」，要和 --car-mic-for 一起给")
            }
            if let path = arguments.string("car-mic-dump") {
                microphoneDump = try WAVFile(path: path, sampleRate: rate)
            }
            let dump = microphoneDump
            microphonePlan = CarPlayRelaySource.MicrophonePlan(
                audioType: audioType, sampleRate: rate, after: .seconds(Int64(after)),
                duration: duration > 0 ? .seconds(Int64(duration)) : nil,
                again: again > 0 ? .seconds(Int64(again)) : nil, onAudio: { dump?.append($0) })
            log(
                "[carplay] 虚拟手机会在打通 \(after) 秒后向车要麦克风的声音（\(audioType)，\(rate) Hz）"
                    + (duration > 0 ? "，要 \(duration) 秒" : "，一直要到结束")
                    + (again > 0 ? "，隔 \(again) 秒再要一轮" : "")
                    + (microphoneDump == nil ? "" : "；手机收到的声音存到 \(arguments.string("car-mic-dump") ?? "")"))
        }
        let castSource: any ProjectionSource
        if viaCarPlay {
            castSource = CarPlayRelaySource(
                inner: source, bareOutput: carPlayBare, microphone: microphonePlan
            ) { log($0) }
        } else {
            castSource = source
        }

        let fabric: any TransportFabric = simulated ? InMemoryFabric() : PosixTransportFabric()
        // 宿和编排器「记一笔」的内容（连接各步、格式变化、尺寸对不上的画面）照打到日志里。
        let env = RuntimeEnv(
            clock: SystemClock(), random: SystemRandom(), fabric: fabric, notes: PrintedNotes { log($0) })
        let sink = EasyConnReverseSink(
            carInvite: TransportEndpoint(car), phoneHost: listen,
            capabilities: SinkCapabilities(
                codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: maxFPS,
                wantsAudio: false, sendsInput: true),
            maxDepth: maxDepth,
            maximumFrameAge: maxAgeMillis > 0 ? .milliseconds(Int64(maxAgeMillis)) : nil,
            prefetch: prefetch,
            quietAfterSilence: quietWhenSilent ? EasyConnReverseSink.quietAfterSilenceWhenOn : nil,
            livenessTimeout: livenessOff ? nil : liveness.silenceLimit,
            liveness: liveness,
            inviteCooldown: inviteCooldownMillis > 0 ? .milliseconds(Int64(inviteCooldownMillis)) : nil,
            inviteRetryInterval: inviteRetryMillis > 0 ? .milliseconds(Int64(inviteRetryMillis)) : nil,
            callbackAdmission: onlyInvitedCallbacks ? EasyConnReverseSink.admitsOnlyTheInvitedAddress : nil,
            // 握手里报的自己的情况：与 App 发送的握手键集合保持一致。
            // 标识每次运行随机生成，系统版本报这台机器自己的。
            phoneInfo: EasyConnReverseSink.PhoneInfo(
                identifier: UUID().uuidString, systemVersion: hostSystemVersion(),
                package: "castlink.preview", versionCode: 1),
            ignoresActivation: ignoreActivation, playsPromptsWhileDisplaced: promptsWhileDisplaced,
            acquiresBluetoothAudio: audioOff,
            asksForMicrophoneEvenIfTheCarSaysNone: carMicAnyway)
        log(
            "[easyconn] 宿参数：预取 \(prefetch) 帧，队深上限 \(maxDepth) 帧，"
                + (maxAgeMillis > 0 ? "队头滞留上限 \(maxAgeMillis)ms" : "不按滞留时间清队")
                + (inviteCooldownMillis > 0 ? "；再次邀请前冷却 \(inviteCooldownMillis)ms" : "；不留冷却")
                + (inviteRetryMillis > 0 ? "，等不到反连每 \(inviteRetryMillis)ms 重发邀请" : "，不重发邀请")
                + (onlyInvitedCallbacks ? "；反连只认被邀请的地址" : "；反连不核对来源地址"))
        if quietWhenSilent {
            let after = EasyConnReverseSink.quietAfterSilenceWhenOn.nanos / 1_000_000
            log("[easyconn] 没声音时不发全零（试验用，产品默认不开）：一路声音连着 \(after)ms 全是零就停发、停掉车机那一种的播放器")
        }
        if !promptsWhileDisplaced {
            log("[easyconn] 声音被车机别的音源占着时播报也不发（对照用；产品默认照发）：--second-tone 那一路（播报）在车机报永久失去之后和音乐一起停")
        }
        if audioOff {
            log(
                "[easyconn] 声音不经投屏走（--audio-off，产品里是「投屏时传输声音」关着开的投）：声音一包不往车机发；连成、整条会话重建之后请车机切到蓝牙音乐（0x20210），看 easyconn.bluetooth.acquire state=sent / acked"
            )
        }
        if ignoreActivation {
            log("[easyconn] 忽略激活（App 实验功能默认开）：未激活车机发 0x103B0 时回空「收到」、不回「不支持」")
        }
        if livenessOff {
            log("[easyconn] 判活整个关掉（试验用）：哪条口卡住都不动手，业务口第二条上的心跳也不发")
        } else if let videoStallMillis {
            let standard = EasyConnLiveness.standard.videoStallAfter.nanos / 1_000_000
            log("[easyconn] 画面口静默 \(videoStallMillis)ms 才判卡住（试验用；产品是 \(standard)ms）")
        }
        // 进程内的虚拟车机：请求宽屏半屏的尺寸，一直拉帧直到发送端收尾。它连回手机的几条连接都套上
        // 链路模型（没给链路参数时模型不起作用，只借它记下每帧送到车机的时刻）。
        // 邀请按真接收端的规矩处理：会话还连着、以及断开后的 100ms 里，邀请只应答不反连。
        // 和真车一样每 3 秒在业务口上发一个心跳：车机切到别的界面期间没有画面可拉，手机靠它知道车机还在。
        let virtualCar: VirtualEasyConnCar? =
            simulated
            ? VirtualEasyConnCar(
                inviteEndpoint: TransportEndpoint(car), phoneHost: listen, width: simCarSize.width,
                height: simCarSize.height, pullCount: 10_000_000, enforceFirstFrameCheck: true,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval,
                // --car-mic：虚拟车机被请开录时发 3 秒的声音（1 kHz 的正弦，30 毫秒一包，一口气发完——它不照
                // 钟点发，手机这头宿只留最新的 8 包，所以到虚拟手机的只有一小段；真车机应用是照钟点发的）。
                microphonePackets: carMic ? 100 : nil)
            : nil
        if let virtualCar {
            // 车机从它自己的地址连过来（`--car` 的主机部分）：手机只认这个地址连进来的连接。
            let carHost = car.split(separator: ":").dropLast().joined(separator: ":")
            let carNetwork = (fabric as? InMemoryFabric).map { $0.host(carHost) } ?? fabric
            let carFabric = ShapedFabric(carNetwork, link: link) { chunk in stats?.delivered(chunk) }
            virtualCar.start(
                env: RuntimeEnv(clock: SystemClock(), random: SystemRandom(), fabric: carFabric))
            if link.isActive { log("[easyconn] 链路模型：\(link.summary)（没有丢包、乱序和 TCP 行为）") }
        }

        // 被信号打断时带走编码器子进程（否则它要等管道断开才带着一屏 Broken pipe 退出）。
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let signalQueue = DispatchQueue(label: "castlink.easyconn.signals")
        let signalSources = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
            let signalSource = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
            signalSource.setEventHandler {
                source.shutdown()
                exit(0)
            }
            signalSource.resume()
            return signalSource
        }
        defer { signalSources.forEach { $0.cancel() } }

        if simulated {
            log("[easyconn] 手机侧发送端启动：对端是进程内的虚拟车机（内存传输，不占用任何端口）")
        } else {
            log("[easyconn] 手机侧发送端启动：监听 \(listen):10922/10711/10710，向车机 \(car) 发邀请")
        }

        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        guard let peer = peers.first else { throw ToolError("没有可连接的车机端点") }

        // 投一次，直到源发完。编排器在会话出错后自己重连（--reconnects 等三个参数）；重连额度用完、或
        // 重连时那次邀请本身失败，`run` 就抛错，这里再按 --retries 从头来一次；复用同一个 sink 值，
        // 跨会话的关键帧缓存得以保留。
        // 注意两种重来对声音不一样：编排器自己的重连记得「声音被车机切走了 / 被关掉了」，新会话不出声；
        // --retries 的重来在编排器看来是新的一次投屏，照常出声。
        func cast(_ name: String) async throws {
            let timeline = CastTimeline()
            let coordinator = SessionCoordinator()
            // 声音脚本从这次投屏发起时开始计时。
            let scripted = audioScript.run(on: coordinator) { log($0) }
            defer { scripted.cancel() }
            let carScripted = virtualCar.map { car in carScript.run(on: car) { log($0) } }
            defer { carScripted?.cancel() }
            var failures = 0
            while true {
                do {
                    try await coordinator.run(
                        source: castSource, sink: sink, peer: peer, env: env, maxReconnects: reconnects,
                        backoff: .milliseconds(Int64(backoffMillis)),
                        maxBackoff: backoffCapMillis.map { .milliseconds(Int64($0)) },
                        relaysMicrophone: carMic,
                        onEvent: { timeline.note($0) }, audioPaused: audioOff,
                        onAudioOutput: { output in
                            let text: String
                            switch output {
                            case .idle: text = "没在送声音"
                            case .playing: text = "在出声"
                            case .displaced: text = "被车机别的音源占用"
                            }
                            log("[easyconn] 声音：\(text)")
                        },
                        onFormatChange: { format in
                            log("[easyconn] 车机在会话中途改了格式：\(format.width)×\(format.height)@\(format.fps)")
                        },
                        onPresence: { presence in
                            switch presence {
                            case .away: log("[easyconn] 车机切到了别的界面：画面先不发，声音照送，不重连")
                            case .recovering: log("[easyconn] 车机的画面连接断了，正在等它自己连回来（不重连）")
                            case .presenting: log("[easyconn] 车机在投屏页面")
                            }
                        })
                    source.shutdown()
                    log("[easyconn] \(name)结束（源已发完）；\(timeline.summary)")
                    return
                } catch let error as ToolError {
                    source.shutdown()
                    throw error
                } catch {
                    source.shutdown()
                    failures += 1
                    let reason = describe(error, car: car, listen: listen)
                    guard failures <= retries else {
                        throw ToolError("\(name)失败（发起后 \(timeline.elapsedMillis)ms）：\(reason)")
                    }
                    log("[easyconn] \(name)中断：\(reason)")
                    log("[easyconn] \(retryDelayMillis)ms 后重新邀请（第 \(failures)/\(retries) 次）")
                    try await Task.sleep(nanoseconds: UInt64(retryDelayMillis) * 1_000_000)
                }
            }
        }

        try await cast(recastGapMillis == nil ? "会话" : "第 1 次投屏")
        if let recastGapMillis {
            let stopped = DispatchTime.now().uptimeNanoseconds
            try await Task.sleep(nanoseconds: UInt64(recastGapMillis) * 1_000_000)
            let gap = (DispatchTime.now().uptimeNanoseconds - stopped) / 1_000_000
            log("[easyconn] 停止后 \(gap)ms 再投同一台车机")
            try await cast("第 2 次投屏")
        }
        if let stats { log("[easyconn] 发送端：\(stats.producerSummary)") }
        if let virtualCar {
            await report(virtualCar, wentToBackground: carScript.backgroundCount)
            if let stats { print("sim-car 链路（\(link.summary)）：\(stats.deliverySummary)") }
            if let dump = arguments.string("dump") { try await write(virtualCar, to: dump) }
        }
    }

    /// 解析 `宽x高`（如 `4032x756`）。
    private static func parseSize(_ text: String) throws -> (width: Int, height: Int) {
        let parts = text.lowercased().split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, (16...16384).contains(parts[0]), (16...16384).contains(parts[1]) else {
            throw ToolError("--sim-car-size 应为 宽x高（各 16 到 16384），例如 4032x756；给的是 \(text)")
        }
        return (parts[0], parts[1])
    }

    /// `--sim-car`：虚拟车机那头收到了什么。会话收尾时它可能还差最后几帧没记完，等计数不再变再报。
    private static func report(_ car: VirtualEasyConnCar, wentToBackground: Int) async {
        var video = await car.recorder.videoCount()
        var audio = await car.recorder.audioCount()
        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            let latestVideo = await car.recorder.videoCount()
            let latestAudio = await car.recorder.audioCount()
            if latestVideo == video, latestAudio == audio { break }
            video = latestVideo
            audio = latestAudio
        }
        let rejected = await car.mirror.rejectedFrames
        let replied = await car.mirror.repliedSize
        let answered = await car.mirror.invitesAnswered
        let ignored = await car.mirror.invitesIgnored
        let unsolicited = await car.mirror.unsolicitedC2P.count
        let size = replied.map { "\($0.width)×\($0.height)" } ?? "无（没走到协商）"
        let view = await car.mirror.viewSize
        let offset = await car.mirror.viewOffset
        if let view, let offset {
            print("sim-car 视图：\(view.width)×\(view.height)，留边偏移 (\(offset.x), \(offset.y))")
        }
        let timeline = await car.mirror.videoTimeline
        if timeline.contains(where: { $0.hasPrefix("应答") }) {
            print("sim-car 画面尺寸：\(Self.sizeHistory(timeline))")
        }
        let audioStarts = await car.mirror.audioStarts
        let audioStops = await car.mirror.audioStops
        let audioDiscarded = await car.mirror.audioPacketsDiscarded
        let audioSteals = await car.mirror.audioFocusSteals
        if audioStarts > 0 || audioStops > 0 || audioDiscarded > 0 {
            print(
                "sim-car 声音：收到 AudioStart \(audioStarts) 次、AudioStop \(audioStops) 次；"
                    + "因车机播放器停着或静音而丢掉的声音包 \(audioDiscarded) 个；"
                    + "打断车机别的音源 \(audioSteals) 次")
        }
        let hijacks = await car.mirror.foregroundHijacks
        if wentToBackground > 0 || hijacks > 0 {
            print("sim-car 前后台：脚本里切到别的界面 \(wentToBackground) 次；车机应用被手机的邀请拉回前台 \(hijacks) 次（应为 0）")
        }
        print(
            "sim-car 结果：协商 \(size)；虚拟车机收到视频 \(video) 帧、音频 \(audio) 包；"
                + "首帧校验拒收 \(rejected) 帧；应答邀请 \(answered) 个，其中 \(ignored) 个只应答没反连；"
                + "手机在 C2P 上主动发了 \(unsolicited) 个包（应为 0）")
    }

    /// 把虚拟车机的视频时间线压成一行：每次应答的尺寸，后面跟着此后到的带参数集的关键帧各是什么尺寸、
    /// 各几个，和不带参数集的帧数。尺寸对不上的关键帧一眼看得出来。
    static func sizeHistory(_ timeline: [String]) -> String {
        var parts: [String] = []
        var keyframes: [(size: String, count: Int)] = []
        var others = 0
        var open = false
        func close() {
            guard open else { return }
            let keys = keyframes.map { "\($0.size) 的关键帧 \($0.count) 个" }.joined(separator: "、")
            parts[parts.count - 1] += "（" + (keys.isEmpty ? "没有关键帧" : keys) + "，其余 \(others) 帧）"
        }
        for entry in timeline {
            if entry.hasPrefix("应答 ") {
                close()
                parts.append(entry)
                keyframes = []
                others = 0
                open = true
            } else if entry.hasPrefix("关键帧 ") {
                let size = String(entry.dropFirst("关键帧 ".count))
                if let last = keyframes.indices.last, keyframes[last].size == size {
                    keyframes[last].count += 1
                } else {
                    keyframes.append((size, 1))
                }
            } else {
                others += 1
            }
        }
        close()
        return parts.joined(separator: " → ")
    }

    /// `--dump`：把虚拟车机收下的码流按到达次序写成一个 Annex-B 文件，可交给 ffprobe/ffmpeg 独立解码，
    /// 核对清队、补关键帧之后送到车机的码流仍然解得出来。
    private static func write(_ car: VirtualEasyConnCar, to path: String) async throws {
        var stream = Data()
        for frame in await car.recorder.frames {
            guard case .video(let video) = frame else { continue }
            stream += video.annexB
        }
        do {
            try stream.write(to: URL(fileURLWithPath: path))
        } catch {
            throw ToolError("写不了 \(path)：\(error.localizedDescription)")
        }
        log("[easyconn] 虚拟车机收下的码流已写到 \(path)（\(stream.count) 字节）")
    }

    /// 连接这一步的几种失败，宿已经分开报了（`SinkConnectError`）；这里各说一句人话，后面带上原始错误。
    private static func describe(_ error: Error, car: String, listen: String) -> String {
        switch error {
        case SinkConnectError.localPortUnavailable(let port, let inUse):
            return inUse
                ? "本机 \(listen):\(port) 已被别的程序占着，重试之后仍然开不起来（\(error)）"
                : "本机 \(listen):\(port) 开不起来，不是被占用：地址不属于本机，或没有权限（\(error)）"
        case SinkConnectError.invitedButNoCallback(let sent, let accepted):
            return "车机 \(car) 答应了邀请（发了 \(sent) 个，\(accepted) 个被答应）却没有反连（\(error)）"
        case SinkConnectError.receiverNotActivated:
            return "车机 \(car) 的投屏应用没有激活：它查了授权、随即断开（\(error)）；再连也一样，不重试"
        case TransportError.refused:
            return "refused：车机 \(car) 的邀请端口没在监听"
        default:
            return "\(error)"
        }
    }
}

/// `castlink-preview easyconn-car`：`easyconn` 的本机对端——把仓库里的虚拟亿连车机跑在真实 TCP 上，
/// 用来在没有可达的 EasyConn 接收端（实车或模拟器接收端）时自检发送端 harness。它**不是**真解码器：只实现协议的分帧
/// （4 字节长度 + 裸 Annex-B）和首帧 SPS 尺寸校验。`--dump` 把收下的码流写出来，可交给 ffprobe/ffmpeg
/// 独立解码。它占用亿连的固定端口；同一台机器上有人在用真接收端时，改用 `easyconn --sim-car`。
enum EasyConnCarCommand {
    static func run(_ raw: [String]) async throws {
        let arguments = try Arguments(
            raw, valueOptions: ["invite", "phone", "width", "height", "pulls", "timeout", "dump"],
            flagOptions: [])
        let invite = arguments.string("invite") ?? "127.0.0.1:10930"
        let phone = arguments.string("phone") ?? "127.0.0.1"
        let width = try arguments.int("width", default: 1908, in: 16...4096)
        let height = try arguments.int("height", default: 672, in: 16...4096)
        let pulls = try arguments.int("pulls", default: 60, in: 1...100_000)
        let timeout = try arguments.int("timeout", default: 30, in: 1...3600)

        let env = RuntimeEnv(
            clock: SystemClock(), random: SystemRandom(), fabric: PosixTransportFabric())
        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(invite), phoneHost: phone,
            width: width, height: height, pullCount: pulls, enforceFirstFrameCheck: true)
        car.start(env: env)
        log("[easyconn-car] 虚拟车机在 \(invite) 等邀请；请求 \(width)×\(height)，要拉 \(pulls) 帧")

        var received = 0
        for _ in 0..<(timeout * 10) {
            received = await car.recorder.videoCount()
            if received >= pulls { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let replied = await car.mirror.repliedSize
        let view = await car.mirror.viewSize
        let rejected = await car.mirror.rejectedFrames
        let repliedText = replied.map { "\($0.width)×\($0.height)" } ?? "无（没走到 0x10/0x11 协商）"
        let viewText = view.map { "\($0.width)×\($0.height)" } ?? "无"
        print(
            "easyconn-car 结果：requested=\(width)×\(height) replied=\(repliedText) view=\(viewText) "
                + "accepted=\(received)/\(pulls) rejectedByFirstFrameCheck=\(rejected)")

        if let dump = arguments.string("dump") {
            var stream = Data()
            var keyframes = 0
            for frame in await car.recorder.frames {
                guard case .video(let video) = frame else { continue }
                stream += video.annexB
                if video.keyframe { keyframes += 1 }
            }
            do {
                try stream.write(to: URL(fileURLWithPath: dump))
            } catch {
                throw ToolError("写不了 \(dump)：\(error.localizedDescription)")
            }
            log("[easyconn-car] 收下的码流已写到 \(dump)（\(stream.count) 字节，其中关键帧 \(keyframes) 个）")
        }

        guard replied != nil else {
            throw ToolError("\(timeout) 秒内没完成协商：发送端没启动，或 \(invite) 被占用导致车机没监听上")
        }
        guard received >= pulls else {
            throw ToolError("\(timeout) 秒内只收下 \(received)/\(pulls) 帧（首帧校验拒收 \(rejected) 帧）")
        }
        guard rejected == 0 else {
            throw ToolError("首帧校验拒收了 \(rejected) 帧后才接受")
        }
    }
}

/// `--audio-script`：到点对编排器做「停声音」「恢复声音」（直接调用编排器 `pauseAudio()` / `resumeAudio()`）。
/// 写法 `pause@5,resume@10`，数字是从这次投屏发起算起的秒数（可以带小数）。
private struct AudioScript: Sendable {
    enum Action: String, Sendable {
        case pause
        case resume
    }

    let steps: [(at: Double, action: Action)]

    static func parse(_ text: String?) throws -> AudioScript {
        guard let text, !text.isEmpty else { return AudioScript(steps: []) }
        var steps: [(at: Double, action: Action)] = []
        for item in text.split(separator: ",") {
            let parts = item.split(separator: "@")
            guard parts.count == 2, let action = Action(rawValue: String(parts[0])),
                let at = Double(parts[1]), at >= 0
            else {
                throw ToolError("--audio-script 的写法是 pause@秒,resume@秒（如 pause@5,resume@10）；看不懂的一项：\(item)")
            }
            steps.append((at, action))
        }
        return AudioScript(steps: steps.sorted { $0.at < $1.at })
    }

    func run(on coordinator: SessionCoordinator, log: @escaping @Sendable (String) -> Void) -> Task<
        Void, Never
    > {
        let steps = self.steps
        return Task {
            let start = DispatchTime.now().uptimeNanoseconds
            for step in steps {
                let due = start + UInt64(step.at * 1_000_000_000)
                let now = DispatchTime.now().uptimeNanoseconds
                if due > now { try? await Task.sleep(nanoseconds: due - now) }
                if Task.isCancelled { return }
                switch step.action {
                case .pause:
                    log("[easyconn] 声音脚本：第 \(step.at) 秒，停声音（pauseAudio）")
                    await coordinator.pauseAudio()
                case .resume:
                    log("[easyconn] 声音脚本：第 \(step.at) 秒，恢复声音（resumeAudio）")
                    await coordinator.resumeAudio()
                }
            }
        }
    }
}

/// `--sim-car-script`：虚拟车机到点做一件事。
/// `resize@秒:宽x高`——在当前会话的控制连接上再发一次视频配置（会话中途改尺寸）；
/// `reconnect@秒:宽x高`——把当前会话断掉，下一条会话按新尺寸来（重连后尺寸变了）；
/// `background@秒`——司机切到别的界面：车机关掉视频口、控制口，半秒后报「已到后台」，业务口留着；
/// `foreground@秒` 或 `foreground@秒:宽x高`——司机切回来：车机报「回到前台」、把两条口连回来
/// （给了尺寸就是回来时换了一档布局）；
/// `rebuild@秒:毫秒`——车机不报前后台，把画面的两条口关掉、隔这么多毫秒再连回来（来电时车机把投屏
/// 应用挪到另一块屏那种走法）。
private struct CarScript: Sendable {
    enum Action: String, Sendable {
        case resize
        case reconnect
        case background
        case foreground
        case rebuild
    }

    struct Step: Sendable {
        let at: Double
        let action: Action
        let width: Int?
        let height: Int?
        /// `rebuild`：关口之后隔多少毫秒连回来。
        var gapMillis: Int?
    }

    let steps: [Step]

    /// 脚本里切到别的界面几次。
    var backgroundCount: Int { steps.filter { $0.action == .background }.count }

    static func parse(_ text: String?) throws -> CarScript {
        guard let text, !text.isEmpty else { return CarScript(steps: []) }
        var steps: [Step] = []
        for item in text.split(separator: ",") {
            let parts = item.split(separator: "@")
            let rest = parts.count == 2 ? parts[1].split(separator: ":") : []
            if parts.first == "rebuild" {
                guard rest.count == 2, let at = Double(rest[0]), at >= 0, let gap = Int(rest[1]),
                    (0...600_000).contains(gap)
                else { throw unreadable(item) }
                steps.append(Step(at: at, action: .rebuild, width: nil, height: nil, gapMillis: gap))
                continue
            }
            let size =
                rest.count == 2 ? rest[1].lowercased().split(separator: "x").compactMap { Int($0) } : []
            let sizeGiven = rest.count == 2
            let sizeValid =
                size.count == 2 && (16...16384).contains(size[0]) && (16...16384).contains(size[1])
            guard let action = parts.first.flatMap({ Action(rawValue: String($0)) }),
                (1...2).contains(rest.count), let at = Double(rest[0]), at >= 0,
                !sizeGiven || sizeValid
            else { throw unreadable(item) }
            // 改尺寸、断开重连要给尺寸；切到别的界面不带尺寸；切回来可带可不带。
            switch action {
            case .resize, .reconnect: guard sizeGiven else { throw unreadable(item) }
            case .background: guard !sizeGiven else { throw unreadable(item) }
            case .foreground, .rebuild: break
            }
            steps.append(
                Step(
                    at: at, action: action, width: sizeGiven ? size[0] : nil,
                    height: sizeGiven ? size[1] : nil))
        }
        return CarScript(steps: steps.sorted { $0.at < $1.at })
    }

    private static func unreadable(_ item: Substring) -> ToolError {
        ToolError(
            "--sim-car-script 的写法是 resize@秒:宽x高、reconnect@秒:宽x高、background@秒、"
                + "foreground@秒 或 foreground@秒:宽x高、rebuild@秒:毫秒，用逗号隔开"
                + "（如 background@4,foreground@10）；看不懂的一项：\(item)")
    }

    func run(on car: VirtualEasyConnCar, log: @escaping @Sendable (String) -> Void) -> Task<Void, Never> {
        let steps = self.steps
        return Task {
            let start = DispatchTime.now().uptimeNanoseconds
            for step in steps {
                let due = start + UInt64(step.at * 1_000_000_000)
                let now = DispatchTime.now().uptimeNanoseconds
                if due > now { try? await Task.sleep(nanoseconds: due - now) }
                if Task.isCancelled { return }
                let size = step.width.flatMap { width in step.height.map { "\(width)×\($0)" } }
                switch step.action {
                case .resize:
                    guard let width = step.width, let height = step.height else { continue }
                    log("[easyconn] 车机脚本：第 \(step.at) 秒，会话中途改要 \(size ?? "")")
                    if let replied = await car.reconfigure(width: width, height: height) {
                        log("[easyconn] 车机脚本：手机应答 \(replied.width)×\(replied.height)")
                    } else {
                        log("[easyconn] 车机脚本：没等到手机的应答（当前没有会话）")
                    }
                case .reconnect:
                    guard let width = step.width, let height = step.height else { continue }
                    log("[easyconn] 车机脚本：第 \(step.at) 秒，断开当前会话，下一条会话改要 \(size ?? "")")
                    car.setRequestedSize(width: width, height: height)
                    await car.dropSession()
                case .background:
                    log("[easyconn] 车机脚本：第 \(step.at) 秒，司机切到别的界面（车机关掉视频口、控制口，半秒后报「已到后台」）")
                    await car.goToBackground()
                case .foreground:
                    log(
                        "[easyconn] 车机脚本：第 \(step.at) 秒，司机切回投屏页面"
                            + (size.map { "，这次要 \($0)" } ?? ""))
                    if let width = step.width, let height = step.height {
                        car.setRequestedSize(width: width, height: height)
                    }
                    await car.returnToForeground()
                    log("[easyconn] 车机脚本：车机把控制口、视频口连回来了")
                case .rebuild:
                    let gap = step.gapMillis ?? 0
                    log("[easyconn] 车机脚本：第 \(step.at) 秒，车机关掉视频口、控制口（不报前后台），\(gap) 毫秒后重新连")
                    await car.goToBackground(announceAfter: nil)
                    try? await Task.sleep(nanoseconds: UInt64(gap) * 1_000_000)
                    if Task.isCancelled { return }
                    await car.reopenMirror()
                    log("[easyconn] 车机脚本：车机把控制口、视频口连回来了")
                }
            }
        }
    }
}

/// 把「记一笔」的内容打到日志里。
private struct PrintedNotes: DiagnosticNotes {
    let log: @Sendable (String) -> Void

    func record(_ note: DiagnosticNote) {
        let fields = note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        log("[记一笔] \(note.topic)" + (fields.isEmpty ? "" : " " + fields))
    }
}

/// 一次投屏从发起到连上、到开始出帧各用了多久（按编排器报的事件记，只记第一次）。
private final class CastTimeline: @unchecked Sendable {
    private let lock = NSLock()
    private let start = DispatchTime.now().uptimeNanoseconds
    private var connectedAt: UInt64?
    private var streamingAt: UInt64?

    func note(_ event: SessionEvent) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            switch event {
            case .connected: if connectedAt == nil { connectedAt = now }
            case .streaming: if streamingAt == nil { streamingAt = now }
            default: break
            }
        }
    }

    var elapsedMillis: UInt64 { (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }

    var summary: String {
        let (connected, streaming) = lock.withLock { (connectedAt, streamingAt) }
        func millis(_ instant: UInt64?) -> String {
            instant.map { "\(($0 - start) / 1_000_000)ms" } ?? "没有发生"
        }
        return "发起后 \(millis(connected)) 连上，\(millis(streaming)) 开始出帧"
    }
}

private protocol HarnessSource: ProjectionSource {
    /// 立刻收掉源持有的外部资源（编码器子进程）。可重复调用；信号处理里也会调，所以是同步的。
    func shutdown()
}

/// 测试音要哪几路。
struct HarnessTones: Sendable {
    /// 主声音：1 kHz、48kHz 立体声。
    var main = false
    /// 另一路：1320 Hz、24kHz 单声道，标成 `alternate`——和主声音同时响、格式不一样。
    var second = false
    /// 主声音放这么多秒之后换一档：660 Hz、44.1kHz 立体声，标成 `mainHigh`——同一种声音类型上换格式。
    var switchAfterSeconds: Int?
    /// 主声音在这一段里（从开始送算起的秒数，含起不含止）换成全是零的包，照常按 20 毫秒一包送：手机什么都
    /// 不放的时候，系统交来的就是这样的声音。
    var silentSeconds: ClosedRange<Int>?

    var described: [String] {
        var lines: [String] = []
        if main {
            lines.append(
                "同时送一路 1kHz 测试音（48kHz 立体声裸 PCM）验网络音频"
                    + (switchAfterSeconds.map { "；\($0) 秒后换成 660Hz、44.1kHz 立体声的另一档" } ?? "")
                    + (silentSeconds.map { "；第 \($0.lowerBound)–\($0.upperBound) 秒送全是零的包" } ?? ""))
        }
        if second { lines.append("再送一路 1320Hz 测试音（24kHz 单声道，标成另一路）") }
        return lines
    }
}

/// 一路测试音的样子。
private struct ToneSpec: Sendable {
    var frequency: Double
    var sampleRate: Int
    var channels: Int
    var lane: AudioFrame.Lane
    var amplitude: Double
}

/// 照 `tones` 往内容流里注入测试音，每一路一个任务。
private func pumpTones(
    _ tones: HarnessTones, into continuation: AsyncStream<MediaFrame>.Continuation
) -> [Task<Void, Never>] {
    var tasks: [Task<Void, Never>] = []
    if tones.main {
        let first = ToneSpec(frequency: 1000, sampleRate: 48000, channels: 2, lane: .main, amplitude: 0.25)
        let next = tones.switchAfterSeconds.map {
            (ToneSpec(frequency: 660, sampleRate: 44100, channels: 2, lane: .mainHigh, amplitude: 0.25), $0)
        }
        tasks.append(
            pumpTone(first, then: next, silent: tones.silentSeconds, named: "测试音", into: continuation))
    }
    if tones.second {
        let spec = ToneSpec(
            frequency: 1320, sampleRate: 24000, channels: 1, lane: .alternate, amplitude: 0.125)
        tasks.append(pumpTone(spec, then: nil, silent: nil, named: "第二路测试音", into: continuation))
    }
    return tasks
}

/// 往内容流里注入一路测试音（PCM16，20ms 一包），用来在真接收端上验亿连网络音频（AudioStart + 裸 PCM）
/// 到底出不出声、音高对不对。音画各自产出、互不阻塞。`then` 给了的话，放够那么多秒之后换成另一个样子
/// （另一档格式、另一个音高），相位从头算。
private func pumpTone(
    _ first: ToneSpec, then next: (spec: ToneSpec, afterSeconds: Int)?, silent: ClosedRange<Int>?,
    named name: String, into continuation: AsyncStream<MediaFrame>.Continuation
) -> Task<Void, Never> {
    let packetNanos: UInt64 = 20_000_000
    return Task {
        var spec = first
        var sample = 0
        var packets: UInt64 = 0
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            if packets > 0, seconds > 0 {
                let rate = String(format: "%.2f", Double(packets) / seconds)
                let elapsed = String(format: "%.1f", seconds)
                log("[easyconn] \(name)：发出 \(packets) 包，用时 \(elapsed) 秒（\(rate) 包/秒，实时应为 50）")
            }
        }
        while !Task.isCancelled {
            if let next, packets == UInt64(next.afterSeconds) * 50 {
                spec = next.spec
                sample = 0
                log(
                    "[easyconn] \(name)：换成 \(Int(spec.frequency))Hz、\(spec.sampleRate)Hz "
                        + "\(spec.channels) 声道（第 \(packets) 包起）")
            }
            let framesPerPacket = spec.sampleRate / 50  // 20ms
            var pcm = Data(capacity: framesPerPacket * spec.channels * 2)
            // 全零的那一段：包照常送，里面一个不是零的字节都没有；相位照走，出了这一段接着原来的音。
            let second = Int(packets / 50)
            let quiet = silent.map { second >= $0.lowerBound && second < $0.upperBound } ?? false
            if quiet {
                pcm.append(Data(count: framesPerPacket * spec.channels * 2))
                sample += framesPerPacket
            }
            for _ in 0..<(quiet ? 0 : framesPerPacket) {
                let theta = 2 * Double.pi * spec.frequency * Double(sample) / Double(spec.sampleRate)
                let value = Int16(max(-1.0, min(1.0, sin(theta) * spec.amplitude)) * 32767)
                for _ in 0..<spec.channels {
                    pcm.append(UInt8(truncatingIfNeeded: Int(value)))
                    pcm.append(UInt8(truncatingIfNeeded: Int(value) >> 8))
                }
                sample += 1
            }
            continuation.yield(
                .audio(
                    AudioFrame(
                        encoding: .pcm, payload: pcm, ptsNanos: 0, sampleRate: spec.sampleRate,
                        channels: spec.channels, lane: spec.lane)))
            packets += 1
            // 下一包按**绝对时刻**排。「发完再睡 20ms」会把合成与调度的耗时逐包累加进去，实测比实时
            // 慢约 3%（48.5 包/秒），接收端的音频缓冲会被慢慢抽干。被耽搁了就连着发几包追上。
            let due = start + packets * packetNanos
            let now = DispatchTime.now().uptimeNanoseconds
            if due > now { try? await Task.sleep(nanoseconds: due - now) }
        }
    }
}

/// 播一段现成的 H.264 码流（`--h264`），按 `--fps` 的节拍发，播完从头再来，发满 `--frames` 帧结束。
///
/// 现编的测试图样每一幅差不多大；真内容的帧有大有小（静着的几百字节，动起来几万字节）。队列、弱网、
/// 「跟不上时慢在哪一头」这些和帧大小有关的判断，要拿这种码流来验。车机要关键帧时
/// （`--keyframe-on-request`）跳到码流里往后最近的那个关键帧接着播——真手机是把编码器重建一遍，
/// 这里只演得出「下一幅是关键帧」。
private final class FileHarnessSource: HarnessSource, @unchecked Sendable {
    let id = SourceID("easyconn.harness.file")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: 120, providesAudio: false)

    private let data: Data
    private let fps: Int
    private let frameCount: Int
    private let tone: HarnessTones
    private let keyframeOnRequest: Bool
    private let stats: HarnessStats?
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    /// 这一次 `start` 起的那个读文件的源。每次 `start` 新起一个：上一次收尾时它已经停了，停了的再用出不了帧
    /// （出错重试、`--recast` 都会对同一个源再 `start` 一次）。
    private var playing: H264StreamSource?

    init(
        data: Data, fps: Int, frameCount: Int, tone: HarnessTones, keyframeOnRequest: Bool,
        stats: HarnessStats?, log: @escaping @Sendable (String) -> Void
    ) {
        self.data = data
        self.fps = max(1, fps)
        self.frameCount = frameCount
        self.tone = tone
        self.keyframeOnRequest = keyframeOnRequest
        self.stats = stats
        self.log = log
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let log = self.log
        // 总是循环着读：不循环的读法播完之后停在最后一帧、流不结束，`--frames` 比文件长的时候就一直等下去了。
        let inner = H264StreamSource(
            input: .file(data, loop: true, startOnViewer: false), fps: fps,
            keyframeOnRequest: keyframeOnRequest,
            onInput: { _ in }, onFrame: { _, _ in }, onWarning: { log("[easyconn] ⚠ \($0)") })
        let previous = lock.withLock { () -> H264StreamSource? in
            defer { playing = inner }
            return playing
        }
        await previous?.stop()
        let frames = try await inner.start(prefer: prefer, env: env)
        log(
            "[easyconn] 车机协商：\(prefer.width)×\(prefer.height)@\(prefer.fps)；播现成的 H.264 码流，每秒 \(fps) 幅，"
                + "播完从头再来，发满 \(frameCount) 帧结束"
                + (keyframeOnRequest ? "，被要关键帧时跳到往后最近的那个关键帧" : "，不响应关键帧请求")
                + "（码流的尺寸要和协商的一样，不一样的宿不发）")
        let (frameCount, stats, tone) = (frameCount, stats, tone)
        for line in tone.described { log("[easyconn] \(line)") }
        return AsyncStream { continuation in
            let audioTasks = pumpTones(tone, into: continuation)
            let task = Task {
                var count = 0
                for await frame in frames {
                    guard case .video(let video) = frame else { continue }
                    count += 1
                    stats?.produced(video.annexB, keyframe: video.keyframe)
                    if video.keyframe {
                        log("[easyconn] 第 \(count) 帧是关键帧（\(video.annexB.count) 字节）")
                    } else if count % 60 == 0 {
                        log("[easyconn] 已产出 \(count) 帧")
                    }
                    continuation.yield(frame)
                    if count >= frameCount || Task.isCancelled { break }
                }
                await inner.stop()
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                audioTasks.forEach { $0.cancel() }
            }
        }
    }

    func inject(_ event: InputEvent) async { await lock.withLock { playing }?.inject(event) }

    func stop() async { await lock.withLock { playing }?.stop() }

    /// 没有编码器子进程要收。
    func shutdown() {}
}

/// 真实码流源：协商完成后按协商尺寸起 ffmpeg 现编 H.264，交给 `H264StreamSource` 切帧。
///
/// 两个开关让它更像产品里真正的源（弱网试验用，默认都关）：
/// - `bitrateKbps`：给编码器设码率和缓冲上限（x264 的 VBV）。不给就不限码率（测试图样下可达约 10 Mbps）。
/// - `keyframeOnRequest`：应请求补关键帧。ffmpeg 子进程没法中途要关键帧，这里用「重启编码器」来模拟：
///   新进程的第一帧就是关键帧。两个关键帧之间至少隔 `minimumKeyframeSpacing`（默认 500 ms），
///   间隔没到的请求等够了再执行。不开就和以前一样：只有每 2 秒一个的预定关键帧。
private final class EncodedHarnessSource: HarnessSource, @unchecked Sendable {
    let id = SourceID("easyconn.harness.x264")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: 120, providesAudio: false)

    private static let minimumKeyframeSpacing: TimeInterval = 0.5

    private let fps: Int
    private let frameCount: Int
    private let profile: String
    private let tone: HarnessTones
    private let bitrateKbps: Int?
    private let bitrateCeilingPercent: Int
    private let keyframeIntervalSeconds: Int
    private let keyframeOnRequest: Bool
    private let stats: HarnessStats?
    private let log: @Sendable (String) -> Void

    private let lock = NSLock()
    private var encoder: Process?
    /// 每次 `start` / `shutdown` 加一。出帧任务只在自己那一代仍是当前代时才重启编码器。
    private var generation = 0
    private var keyframeWanted = false
    private var lastKeyframeAt = Date.distantPast
    /// 当前编码器是我们停掉的（为了补关键帧，或者为了换尺寸），不是自己播完的。
    private var restarting = false
    /// 现在该按什么格式编。接收端要的格式变了就换（`reformat`）。
    private var target: NegotiatedFormat?
    /// 每换一次格式加一。编码器记着自己是按第几个格式起的；比当前旧的，它出的帧不再交出去。
    private var formatEpoch = 0
    /// 这次停编码器是为了换格式（不算在「补关键帧」的次数里）。
    private var restartIsForFormat = false

    init(
        fps: Int, frameCount: Int, profile: String, tone: HarnessTones, bitrateKbps: Int?,
        bitrateCeilingPercent: Int = 100, keyframeIntervalSeconds: Int = 2,
        keyframeOnRequest: Bool, stats: HarnessStats?, log: @escaping @Sendable (String) -> Void
    ) {
        self.fps = max(1, fps)
        self.frameCount = frameCount
        self.profile = profile
        self.tone = tone
        self.bitrateKbps = bitrateKbps
        self.bitrateCeilingPercent = max(100, bitrateCeilingPercent)
        self.keyframeIntervalSeconds = max(1, keyframeIntervalSeconds)
        self.keyframeOnRequest = keyframeOnRequest
        self.stats = stats
        self.log = log
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        shutdown()
        let generation = lock.withLock { () -> Int in
            self.generation += 1
            keyframeWanted = false
            restarting = false
            restartIsForFormat = false
            lastKeyframeAt = .distantPast
            target = prefer
            return self.generation
        }
        // 第一个编码器起不来就直接抛给调用方（比如 ffmpeg 没装）。
        let first = try await launch(remaining: frameCount, generation: generation, env: env)
        log(
            "[easyconn] 车机协商：\(prefer.width)×\(prefer.height)@\(prefer.fps)；"
                + "ffmpeg 现编 \(prefer.width)x\(prefer.height)@\(fps) H.264（\(profile)，"
                + (bitrateKbps.map { "码率 \($0) kbps、封顶 \($0 * bitrateCeilingPercent / 100) kbps" } ?? "不限码率")
                + "，每 \(keyframeIntervalSeconds) 秒一个 IDR"
                + (keyframeOnRequest ? "，另外应请求补关键帧" : "，不响应关键帧请求") + "）")
        let log = self.log
        let tone = self.tone
        let frameCount = self.frameCount
        let stats = self.stats
        for line in tone.described { log("[easyconn] \(line)") }
        // 管道模式下 H264StreamSource 不回调 onFrame，进度在这里自己数。
        return AsyncStream { continuation in
            let audioTasks = pumpTones(tone, into: continuation)
            let task = Task {
                var count = 0
                var keyframeRestarts = 0
                var formatRestarts = 0
                var stream: (frames: AsyncStream<MediaFrame>, epoch: Int)? = first
                while let current = stream {
                    for await frame in current.frames {
                        // 换了格式之后，旧编码器管道里剩下的帧不要了。
                        guard self.isCurrentFormat(current.epoch) else { continue }
                        count += 1
                        if case .video(let video) = frame {
                            stats?.produced(video.annexB, keyframe: video.keyframe)
                        }
                        if case .video(let video) = frame, video.keyframe {
                            self.noteKeyframe()
                            log("[easyconn] 第 \(count) 帧是关键帧（\(video.annexB.count) 字节）")
                        } else if count % 60 == 0 {
                            log("[easyconn] 已产出 \(count) 帧")
                        }
                        continuation.yield(frame)
                        self.restartIfKeyframeDue()
                    }
                    // 这个编码器结束了：是我们停掉的就再起一个，否则就是播完了。
                    guard let why = self.takeRestart(generation: generation), count < frameCount,
                        !Task.isCancelled
                    else { break }
                    switch why {
                    case .format:
                        formatRestarts += 1
                    case .keyframe:
                        keyframeRestarts += 1
                        stats?.encoderRestarted()
                    }
                    stream = try? await self.launch(
                        remaining: frameCount - count, generation: generation, env: env)
                }
                if keyframeRestarts > 0 { log("[easyconn] 应请求重启编码器补关键帧 \(keyframeRestarts) 次") }
                if formatRestarts > 0 { log("[easyconn] 为换画面格式重启编码器 \(formatRestarts) 次") }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                audioTasks.forEach { $0.cancel() }
            }
        }
    }

    /// 接收端要的格式变了：停掉当前编码器，出帧任务接着按新尺寸起一个（它的第一帧就是关键帧）。
    /// 旧编码器管道里剩下的帧不再交出去；已经交出去、编排器还没取走的收不回来——那几帧由宿拦
    /// （亿连宿不发编码尺寸和协商尺寸不一样的画面）。
    func reformat(to format: NegotiatedFormat) async -> Bool {
        let (started, running) = lock.withLock { () -> (Bool, Process?) in
            guard target != nil else { return (false, nil) }
            target = format
            formatEpoch += 1
            keyframeWanted = false
            // 编码器这会儿不在跑（正在重启的半路上）：新起的那个会读到新格式，起到一半的会发现格式
            // 变了、重起（见 `launch`）。
            guard let encoder, encoder.isRunning else { return (true, nil) }
            restarting = true
            restartIsForFormat = true
            return (true, encoder)
        }
        guard started else { return false }
        log("[easyconn] 接收端要的格式变了：改按 \(format.width)x\(format.height) 现编（重启编码器）")
        running?.terminate()
        return true
    }

    private func isCurrentFormat(_ epoch: Int) -> Bool {
        lock.withLock { formatEpoch == epoch }
    }

    /// 按当前该出的格式起一个编码器并接上切帧，返回它的帧流和它是按第几个格式起的。
    /// 已经不是当前这一代（期间被 `shutdown` 或重新 `start`）就不留它；起它的这一会儿里格式又变了，
    /// 就丢掉它、按新格式重起。
    private func launch(
        remaining: Int, generation: Int, env: RuntimeEnv
    ) async throws -> (frames: AsyncStream<MediaFrame>, epoch: Int) {
        // ultrafast 预设只用 Baseline 的工具，-profile 只是上限；要真出 Main/High 得把工具打开。
        let tools: [String]
        switch profile {
        case "main": tools = ["cabac=1"]
        case "high": tools = ["cabac=1", "8x8dct=1"]
        default: tools = []
        }
        // 封顶是 x264 的漏桶：流入速率给到封顶，桶深照旧是平均码率的四分之一秒。
        let rateControl =
            bitrateKbps.map {
                [
                    "bitrate=\($0)", "vbv-maxrate=\($0 * bitrateCeilingPercent / 100)",
                    "vbv-bufsize=\(max(200, $0 / 4))",
                ]
            } ?? []
        enum Fate { case keep, stale, retarget }
        while true {
            let (wanted, epoch) = lock.withLock { (target, formatEpoch) }
            guard let format = wanted else { throw CancellationError() }
            let (process, output) = try ServeCommand.launchDemoEncoder(
                size: "\(format.width)x\(format.height)", fps: fps, profile: profile,
                extraX264Params: tools + rateControl, frameLimit: remaining,
                keyframeIntervalSeconds: keyframeIntervalSeconds)
            let fate = lock.withLock { () -> Fate in
                guard self.generation == generation else { return .stale }
                guard formatEpoch == epoch else { return .retarget }
                encoder = process
                return .keep
            }
            switch fate {
            case .stale:
                process.terminate()
                try? output.close()
                throw CancellationError()
            case .retarget:
                process.terminate()
                try? output.close()
                continue
            case .keep:
                break
            }
            let log = self.log
            let splitter = H264StreamSource(
                input: .pipe(output), fps: fps,
                onInput: { _ in },
                onFrame: { _, _ in },
                onWarning: { log("[easyconn] ⚠ \($0)") })
            return (try await splitter.start(prefer: format, env: env), epoch)
        }
    }

    func inject(_ event: InputEvent) async {
        log("[easyconn] ← 事件：\(event)")
        guard case .keyframeRequest = event else { return }
        stats?.keyframeRequested()
        guard keyframeOnRequest else { return }
        lock.withLock { keyframeWanted = true }
        restartIfKeyframeDue()
    }

    /// 任何关键帧（预定的或补的）都满足此前的请求，并重新计间隔。
    private func noteKeyframe() {
        lock.withLock {
            lastKeyframeAt = Date()
            keyframeWanted = false
        }
    }

    /// 有人要关键帧、且离上一个关键帧已经够久：停掉当前编码器，出帧任务会接着起一个新的。
    private func restartIfKeyframeDue() {
        let running = lock.withLock { () -> Process? in
            guard keyframeWanted, !restarting, let encoder, encoder.isRunning,
                Date().timeIntervalSince(lastKeyframeAt) >= Self.minimumKeyframeSpacing
            else { return nil }
            restarting = true
            keyframeWanted = false
            return encoder
        }
        running?.terminate()
    }

    private enum RestartReason {
        case keyframe
        case format
    }

    /// 刚结束的那个编码器是不是我们停掉的；是的话，为的是什么。
    private func takeRestart(generation: Int) -> RestartReason? {
        lock.withLock {
            defer {
                restarting = false
                restartIsForFormat = false
            }
            guard restarting, self.generation == generation else { return nil }
            return restartIsForFormat ? .format : .keyframe
        }
    }

    func stop() async { shutdown() }

    func shutdown() {
        let running = lock.withLock { () -> Process? in
            generation += 1
            restarting = false
            restartIsForFormat = false
            keyframeWanted = false
            target = nil
            defer { encoder = nil }
            return encoder
        }
        guard let running, running.isRunning else { return }
        running.terminate()
        // 等编码器自己收尾退出（切帧线程会把管道排空到 EOF）：我方先退的话管道随之关闭，
        // 还在写的编码器会刷一屏 Broken pipe。
        let deadline = Date().addingTimeInterval(2)
        while running.isRunning, Date() < deadline { usleep(20_000) }
    }
}

/// 合成源：按协商出的尺寸合成关键帧（真实 SPS + 占位 IDR 片），反复发给车机。不依赖 ffmpeg。
private final class SyntheticHarnessSource: HarnessSource, @unchecked Sendable {
    let id = SourceID("easyconn.harness.synthetic")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: 120, providesAudio: false)

    private let fps: Int
    private let frameCount: Int
    private let tone: HarnessTones
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    /// 反复发的那一帧。接收端要的尺寸变了就换一份（`reformat`）。
    private var keyframe: Data?

    init(fps: Int, frameCount: Int, tone: HarnessTones, log: @escaping @Sendable (String) -> Void) {
        self.fps = max(1, fps)
        self.frameCount = frameCount
        self.tone = tone
        self.log = log
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let keyframe = SyntheticH264.keyframe(
            displayWidth: prefer.width, displayHeight: prefer.height)
        lock.withLock { self.keyframe = keyframe }
        log(
            "[easyconn] 车机协商：\(prefer.width)×\(prefer.height)@\(prefer.fps)；"
                + "按此尺寸合成关键帧（\(keyframe.count) 字节，真实 SPS + 占位 IDR）")
        let fps = self.fps
        let frameCount = self.frameCount
        let tone = self.tone
        let log = self.log
        return AsyncStream { continuation in
            let audioTasks = pumpTones(tone, into: continuation)
            let task = Task {
                var sent = 0
                let interval = UInt64(1_000_000_000 / fps)
                while !Task.isCancelled, sent < frameCount {
                    // 每帧都是完整关键帧：车机任何一次拉取拿到的都是可独立过首帧校验的帧。
                    let keyframe = self.lock.withLock { self.keyframe } ?? keyframe
                    continuation.yield(
                        .video(
                            VideoFrame(codec: .h264, annexB: keyframe, ptsNanos: 0, keyframe: true)))
                    sent += 1
                    if sent % 60 == 0 { log("[easyconn] 已产出 \(sent) 帧") }
                    try? await Task.sleep(nanoseconds: interval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                audioTasks.forEach { $0.cancel() }
            }
        }
    }

    func inject(_ event: InputEvent) async {
        log("[easyconn] ← 事件：\(event)")
    }

    /// 接收端要的格式变了：之后发的关键帧按新尺寸合成。
    func reformat(to format: NegotiatedFormat) async -> Bool {
        let next = SyntheticH264.keyframe(displayWidth: format.width, displayHeight: format.height)
        let started = lock.withLock { () -> Bool in
            guard keyframe != nil else { return false }
            keyframe = next
            return true
        }
        if started { log("[easyconn] 接收端要的格式变了：改按 \(format.width)×\(format.height) 合成关键帧") }
        return started
    }

    func stop() async {}

    func shutdown() {}
}

/// 这台机器的系统版本号（`主.次.修订`）。
private func hostSystemVersion() -> String {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
}
