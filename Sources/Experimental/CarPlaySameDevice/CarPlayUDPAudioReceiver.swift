import BinaryPlist
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation

/// 单条 CarPlay 音频流的解码器端口（保持 AAC-LC / Opus 跨包重叠状态）。
///
/// 平台实现（真机 `AppleCarPlayAudioDecoder`）使用 `AVAudioConverter` 解码为
/// CastLink 约定的 16-bit 小端交错 PCM。
public protocol CarPlayAudioStreamDecoder: Sendable {
    /// 解码一包已解密载荷，返回 16-bit 小端交错 PCM 字节；空数据表示解码器尚未产出样本。
    func decode(_ payload: Data) throws -> Data
}

/// 按协商格式创建单流解码器的工厂端口。
public protocol CarPlayAudioDecoderFactory: Sendable {
    func makeDecoder(format: CarPlayAudioFormat) throws -> any CarPlayAudioStreamDecoder
}

/// CarPlay 线上 L16 PCM 解码器（纯 Swift，无平台依赖）。
///
/// 按 RFC 3551 §4.5.11（L16 网络字节序）与参考实现，CarPlay 线上未压缩 PCM 为 **16-bit 大端交错**
/// （真机待验）；本解码器经 `CastLinkCore.PCMConverter` 统一转为 CastLink 约定的 16-bit 小端交错 PCM，
/// 遇到非整数采样帧长度的包直接抛 `ProtocolError.malformed`。
public struct CarPlayWirePCMDecoder: CarPlayAudioStreamDecoder {
    public let sampleRate: Int
    public let channels: Int
    private let wireFormat: PCMFormat

    public init(sampleRate: Int, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.wireFormat = .int16(
            sampleRate: sampleRate, channels: channels, byteOrder: .big, layout: .interleaved)
    }

    public func decode(_ payload: Data) throws -> Data {
        guard !payload.isEmpty else { return Data() }
        let frameBytes = channels * 2
        guard frameBytes > 0, payload.count % frameBytes == 0 else {
            throw ProtocolError.malformed(
                "CarPlay L16 PCM 帧长度不对齐：\(payload.count) 字节，每帧 \(frameBytes) 字节")
        }
        let frameCount = payload.count / frameBytes
        var converter = PCMConverter(output: .asCaptured)
        let chunk = CapturedAudio(
            format: wireFormat, ptsNanos: 0, frameCount: frameCount, buffers: [payload])
        return try converter.convert(chunk)?.samples ?? Data()
    }
}

/// 纯 Swift 默认解码器工厂：对 `.pcm` 使用 `CarPlayWirePCMDecoder`（大端 L16 → 16-bit 小端交错 PCM），
/// 遇到压缩格式 `.aacLC`/`.opus` 明确报错；真机侧由 Apple 平台的 `AVAudioConverter` 适配器替换并可委托本实现处理 `.pcm`。
public struct PassthroughPCMAudioDecoderFactory: CarPlayAudioDecoderFactory {
    public init() {}

    public func makeDecoder(format: CarPlayAudioFormat) throws -> any CarPlayAudioStreamDecoder {
        guard format.codec == .pcm else {
            throw ProtocolError.malformed("未注入压缩音频解码器（需要解码 \(format.codec)）")
        }
        return CarPlayWirePCMDecoder(sampleRate: format.sampleRate, channels: format.channels)
    }
}

/// 基于 `DatagramFabric` 的 CarPlay 下行 UDP RTP 音频接收器（纯 Swift 平台无关层）。
///
/// 设计要点：
/// - 绑定 UDP `dataPort` + `controlPort`（通过 `DatagramFabric`，零手写 POSIX socket）；
/// - 仅接收已授权对端 IPv4 地址的数据报，经 `CarPlayAudioStream` 解密并拒绝重放；
/// - 通话（`telephony`）与 Siri（`speechrecognition`）音频流留在 iPhone 本机，不转发给车机；
/// - 不在手机本地开扬声器回放（彻底规避同机 `.carAudio` 路由自环），统一输出 16-bit LE 交错 PCM `AudioFrame`；
/// - 维护每流统计（收包/迟到/拒收/解码帧数）与 `feedback(ntp:)` 所需的最新时间戳。
public final class CarPlayUDPAudioReceiver: Sendable {
    public struct Stats: Sendable, Equatable {
        public var packets: Int = 0
        public var latePackets: Int = 0
        public var rejectedPackets: Int = 0
        public var decodedFrames: Int = 0
        public var suspendedPackets: Int = 0
        public var uplinkPackets: Int = 0
        public var uplinkErrors: Int = 0
    }

    /// 双向语音流（流 100 的 Siri / 通话）向手机回传车机麦克风声音的配置。
    public struct MicrophoneUplink: Sendable {
        public let peerPort: UInt16
        public let format: CarPlayAudioFormat
        public let encoder: any CarPlayAudioStreamEncoder

        public init(
            peerPort: UInt16, format: CarPlayAudioFormat, encoder: any CarPlayAudioStreamEncoder
        ) {
            self.peerPort = peerPort
            self.format = format
            self.encoder = encoder
        }
    }

    public struct Feedback: Sendable, Equatable {
        public let streamType: Int
        public let sampleRate: Int
        public let streamConnectionID: UInt64
        public let sampleTime: UInt32?
        public let ntpTimestamp: UInt64
        public let timestampRawNs: Int64?

        public init(
            streamType: Int,
            sampleRate: Int,
            streamConnectionID: UInt64,
            sampleTime: UInt32?,
            ntpTimestamp: UInt64,
            timestampRawNs: Int64? = nil
        ) {
            self.streamType = streamType
            self.sampleRate = sampleRate
            self.streamConnectionID = streamConnectionID
            self.sampleTime = sampleTime
            self.ntpTimestamp = ntpTimestamp
            self.timestampRawNs = timestampRawNs
        }

        /// 编码为 RTSP `POST /feedback` 中 `streams` 数组单项使用的二进制 plist 字典。
        ///
        /// - Parameter usesStandardSR: 默认 `false` 保持既有 `"sampleRate"` 整数格式；置 `true`（调试开关
        /// `-CastLinkAudioFeedbackV2`）时按实际报文里的格式写 `"sr"`（浮点采样率）并补 `"timestampRawNs"`，
        /// 待真机确认消除手机系统的音频时间戳告警、且声音无退化后再评估切换默认。
        public func toBinaryPlist(usesStandardSR: Bool = false) -> BinaryPlist.Value {
            var dict: [String: BinaryPlist.Value] = ["type": .integer(Int64(streamType))]
            if usesStandardSR {
                dict["sr"] = .real(Double(sampleRate))
            } else {
                dict["sampleRate"] = .integer(Int64(sampleRate))
            }
            if let sampleTime {
                dict["sampleTime"] = .integer(Int64(sampleTime))
                // 两个都是会用到最高位的无符号数（NTP 秒数现在恒不小于 2^31，流号是随机的）：照参考实现的写法，
                // 不小于 2^63 的写成 16 字节的正数，不是 8 字节的负数。
                dict["timestamp"] = .uint64(ntpTimestamp)
                dict["streamConnectionID"] = .uint64(streamConnectionID)
                if usesStandardSR, let timestampRawNs {
                    dict["timestampRawNs"] = .integer(timestampRawNs)
                }
            }
            return .dict(dict)
        }
    }

    public let streamType: Int
    public let audioType: String
    public let format: CarPlayAudioFormat
    public let connectionID: UInt64
    public let dataPort: UInt16
    public let controlPort: UInt16
    /// 通话与 Siri 语音流留在手机本机，不外发给车机。
    public let forwardsToSink: Bool
    /// 是否按标准 `"sr"`（浮点）+ `"timestampRawNs"` 格式上报 `/feedback`（默认 false）。
    public let usesStandardAudioFeedback: Bool

    private let state: State

    /// 允许写入诊断的 `audioType` 白名单（其余一律归一为 `"other"`，防对端任意文本入诊断）。
    private static let allowedAudioTypes: Set<String> = [
        "media", "default", "alert", "telephony", "speechrecognition", "compatibility",
    ]

    private static func sanitizedAudioType(_ raw: String) -> String {
        let lowered = raw.lowercased()
        return allowedAudioTypes.contains(lowered) ? lowered : "other"
    }

    public init(
        datagrams: any DatagramFabric,
        sharedSecret: Data,
        peerHost: String,
        streamType: Int,
        audioType: String = "media",
        connectionID: UInt64,
        format: CarPlayAudioFormat,
        decoderFactory: any CarPlayAudioDecoderFactory = PassthroughPCMAudioDecoderFactory(),
        forwardsVoiceAudio: Bool = false,
        forwardsSiriAudio: Bool = false,
        usesStandardAudioFeedback: Bool = false,
        clock: (any TimeSource)? = nil,
        microphoneUplink: MicrophoneUplink? = nil,
        peerAdmits: (@Sendable (String) -> Bool)? = nil,
        notes: (any DiagnosticNotes)? = nil
    ) throws {
        let normalizedType = Self.sanitizedAudioType(audioType)
        let forwards: Bool =
            switch normalizedType {
            case "speechrecognition": forwardsVoiceAudio || forwardsSiriAudio
            case "telephony": forwardsVoiceAudio
            default: true
            }
        let decoder: (any CarPlayAudioStreamDecoder)? =
            forwards ? try decoderFactory.makeDecoder(format: format) : nil

        let socketOptions = DatagramOptions(receiveBufferBytes: 512 * 1024)
        let dataSocket = try datagrams.bind(port: 0, options: socketOptions)
        let controlSocket: any DatagramSocket
        do {
            controlSocket = try datagrams.bind(port: 0, options: socketOptions)
        } catch {
            Task { await dataSocket.close() }
            throw error
        }

        self.streamType = streamType
        self.audioType = normalizedType
        self.format = format
        self.connectionID = connectionID
        self.dataPort = dataSocket.localPort
        self.controlPort = controlSocket.localPort
        self.forwardsToSink = forwards
        self.usesStandardAudioFeedback = usesStandardAudioFeedback

        self.state = State(
            dataSocket: dataSocket,
            controlSocket: controlSocket,
            peerHost: peerHost,
            peerAdmits: peerAdmits,
            streamType: streamType,
            audioType: normalizedType,
            forwardsToSink: forwards,
            connectionID: connectionID,
            format: format,
            sharedSecret: sharedSecret,
            decoder: decoder,
            clock: clock,
            microphoneUplink: microphoneUplink,
            notes: notes)
    }

    /// 开始接收 UDP RTP 音频包并产出 16-bit 小端交错 PCM `AudioFrame` 流。
    public func start() async -> AsyncStream<AudioFrame> {
        await state.start()
    }

    /// 向手机发送一块 16-bit 小端交错 PCM 车机麦克风音频（经编码 + `MicrophonePacketizer` 加密后经 UDP `dataSocket` 发往对端 `dataPort`）。
    /// 失败即丢不阻塞；`stop` 之后调用为空操作。
    public func sendMicrophone(_ pcmLE16: Data) async {
        await state.sendMicrophone(pcmLE16)
    }

    /// 切换是否暂停本机解码（无宿接收期间置 true 跳过 AAC/Opus→PCM 解码与出帧，保留 RTP 序号与对表）。
    /// 传入单调递增 `generation` 时，早于已应用代次的滞后调用会被忽略，防并发重连与新音轨注册乱序覆盖。
    public func setDecodingSuspended(_ suspended: Bool, generation: UInt64? = nil) async {
        await state.setDecodingSuspended(suspended, generation: generation)
    }

    /// 生成供 RTSP `POST /feedback` 上报的音频同步反馈结构。
    public func feedback(ntpTimestamp: UInt64) async -> Feedback {
        await state.feedback(ntpTimestamp: ntpTimestamp)
    }

    public func currentStats() async -> Stats {
        await state.currentStats()
    }

    public func stop() async {
        await state.stop()
    }
}

extension CarPlayUDPAudioReceiver {
    private actor State {
        private let dataSocket: any DatagramSocket
        private let controlSocket: any DatagramSocket
        private let peerHost: String
        private let peerAdmits: (@Sendable (String) -> Bool)?
        private let streamType: Int
        private let audioType: String
        private let forwardsToSink: Bool
        private let connectionID: UInt64
        private let format: CarPlayAudioFormat
        private let cipher: CarPlayAudioStream
        private let decoder: (any CarPlayAudioStreamDecoder)?
        private let clock: (any TimeSource)?
        private let uplinkPeer: DatagramEndpoint?
        private let uplinkFormat: CarPlayAudioFormat?
        private let uplinkEncoder: (any CarPlayAudioStreamEncoder)?
        private let uplinkPacketizer: MicrophonePacketizer?
        private let notes: (any DiagnosticNotes)?

        private var stats = Stats()
        private var uplinkSkipNoted: Set<String> = []
        private var lastTimestamp: UInt32?
        private var unwrappedTimestamp: UInt64 = 0
        private var renderedSampleTime: UInt32?
        private var renderedMonotonicNanos: Int64?
        private var decodingSuspended = false
        private var suspendGeneration: UInt64 = 0
        private var started = false
        private var stopped = false
        private var readTask: Task<Void, Never>?
        private var controlDrainTask: Task<Void, Never>?
        private var continuation: AsyncStream<AudioFrame>.Continuation?

        init(
            dataSocket: any DatagramSocket,
            controlSocket: any DatagramSocket,
            peerHost: String,
            peerAdmits: (@Sendable (String) -> Bool)?,
            streamType: Int,
            audioType: String,
            forwardsToSink: Bool,
            connectionID: UInt64,
            format: CarPlayAudioFormat,
            sharedSecret: Data,
            decoder: (any CarPlayAudioStreamDecoder)?,
            clock: (any TimeSource)?,
            microphoneUplink: MicrophoneUplink?,
            notes: (any DiagnosticNotes)?
        ) {
            self.dataSocket = dataSocket
            self.controlSocket = controlSocket
            self.peerHost = peerHost
            self.peerAdmits = peerAdmits
            self.streamType = streamType
            self.audioType = audioType
            self.forwardsToSink = forwardsToSink
            self.connectionID = connectionID
            self.format = format
            self.cipher = CarPlayAudioStream(sharedSecret: sharedSecret, connectionID: connectionID)
            self.decoder = decoder
            self.clock = clock
            if let uplink = microphoneUplink, !peerHost.isEmpty {
                self.uplinkPeer = DatagramEndpoint(host: peerHost, port: uplink.peerPort)
                self.uplinkFormat = uplink.format
                self.uplinkEncoder = uplink.encoder
                self.uplinkPacketizer = MicrophonePacketizer(
                    sharedSecret: sharedSecret, connectionID: connectionID)
            } else {
                self.uplinkPeer = nil
                self.uplinkFormat = nil
                self.uplinkEncoder = nil
                self.uplinkPacketizer = nil
            }
            self.notes = notes
        }

        func start() -> AsyncStream<AudioFrame> {
            let (stream, cont) = AsyncStream<AudioFrame>.makeStream()
            guard !started, !stopped else {
                cont.finish()
                return stream
            }
            started = true
            continuation = cont
            var startedFields: [DiagnosticNote.Field] = [
                DiagnosticNote.Field("stream", "\(streamType)"),
                DiagnosticNote.Field("audioType", audioType),
                DiagnosticNote.Field("codec", "\(format.codec)"),
                DiagnosticNote.Field("rate", "\(format.sampleRate)"),
                DiagnosticNote.Field("channels", "\(format.channels)"),
                DiagnosticNote.Field("forwards", forwardsToSink ? "1" : "0"),
            ]
            if uplinkPeer != nil {
                startedFields.append(DiagnosticNote.Field("micUplink", "1"))
            }
            notes?.record(DiagnosticNote(topic: "carplay.udp_audio.started", fields: startedFields))
            let incoming = dataSocket.incoming
            readTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.readLoop(incoming)
            }
            // 控制口当前仅保活绑定；持续排空入站数据报，避免长时间驾驶下底层无界流积压内存。
            let controlIncoming = controlSocket.incoming
            controlDrainTask = Task<Void, Never> {
                for await _ in controlIncoming {
                    if Task.isCancelled { break }
                }
            }
            return stream
        }

        func sendMicrophone(_ pcmLE16: Data) async {
            guard !stopped else { return }
            guard let peer = uplinkPeer else {
                noteUplinkNotReady(kind: "no_peer")
                return
            }
            guard let uplinkFormat, let encoder = uplinkEncoder, let packetizer = uplinkPacketizer else {
                noteUplinkNotReady(kind: "not_ready")
                return
            }
            let frameBytes = uplinkFormat.channels * 2
            guard frameBytes > 0, !pcmLE16.isEmpty, pcmLE16.count % frameBytes == 0 else {
                recordUplinkError(kind: "misaligned")
                return
            }
            let totalFrames = UInt32(pcmLE16.count / frameBytes)
            let payloads: [Data]
            do {
                payloads = try encoder.encode(pcmLE16)
            } catch {
                recordUplinkError(kind: "encode_failed")
                return
            }
            guard !payloads.isEmpty else { return }
            // Opus 编码器固定 20 ms/包（mFramesPerPacket = sampleRate / 50）：即使偶发某次攒包返 0、
            // 下一次连续吐出 2 包，每包时间戳步进仍恒为 sampleRate / 50，不按单次输入均摊折半。
            let perPacketFrames: UInt32 =
                uplinkFormat.codec == .opus
                ? UInt32(max(1, uplinkFormat.sampleRate / 50))
                : max(1, totalFrames / UInt32(payloads.count))
            for payload in payloads {
                guard !stopped else { return }
                let wire: Data
                do {
                    wire = try packetizer.seal(payload, frames: perPacketFrames)
                } catch {
                    recordUplinkError(kind: "seal_failed")
                    continue
                }
                do {
                    try await dataSocket.send(wire, to: peer)
                    stats.uplinkPackets += 1
                    if stats.uplinkPackets == 1 {
                        notes?.note(
                            "carplay.udp_audio.mic_first_packet",
                            [
                                "stream": "\(streamType)",
                                "codec": "\(uplinkFormat.codec)",
                                "rate": "\(uplinkFormat.sampleRate)",
                                "bytes": "\(wire.count)",
                            ])
                    }
                } catch {
                    recordUplinkError(kind: "send_failed")
                }
            }
        }

        func setDecodingSuspended(_ suspended: Bool, generation: UInt64? = nil) {
            if let generation {
                guard generation >= suspendGeneration else { return }
                suspendGeneration = generation
            }
            decodingSuspended = suspended
        }

        func feedback(ntpTimestamp: UInt64) -> Feedback {
            Feedback(
                streamType: streamType,
                sampleRate: format.sampleRate,
                streamConnectionID: connectionID,
                sampleTime: renderedSampleTime,
                ntpTimestamp: ntpTimestamp,
                timestampRawNs: renderedMonotonicNanos)
        }

        func currentStats() -> Stats {
            stats
        }

        func stop() async {
            guard !stopped else { return }
            stopped = true
            let wasStarted = started
            let pendingRead = readTask
            readTask = nil
            let pendingControl = controlDrainTask
            controlDrainTask = nil
            pendingRead?.cancel()
            pendingControl?.cancel()
            await dataSocket.close()
            await controlSocket.close()
            await pendingRead?.value
            await pendingControl?.value
            continuation?.finish()
            continuation = nil
            if wasStarted || stats.uplinkPackets > 0 || stats.uplinkErrors > 0 {
                var fields: [DiagnosticNote.Field] = [
                    DiagnosticNote.Field("stream", "\(streamType)"),
                    DiagnosticNote.Field("audioType", audioType),
                    DiagnosticNote.Field("forwards", forwardsToSink ? "1" : "0"),
                    DiagnosticNote.Field("packets", "\(stats.packets)"),
                    DiagnosticNote.Field("late", "\(stats.latePackets)"),
                    DiagnosticNote.Field("rejected", "\(stats.rejectedPackets)"),
                    DiagnosticNote.Field("frames", "\(stats.decodedFrames)"),
                ]
                if stats.suspendedPackets > 0 {
                    fields.append(DiagnosticNote.Field("suspended", "\(stats.suspendedPackets)"))
                }
                if uplinkPeer != nil || stats.uplinkPackets > 0 || stats.uplinkErrors > 0 {
                    fields.append(DiagnosticNote.Field("micPackets", "\(stats.uplinkPackets)"))
                    fields.append(DiagnosticNote.Field("micErrors", "\(stats.uplinkErrors)"))
                }
                notes?.record(DiagnosticNote(topic: "carplay.udp_audio.stopped", fields: fields))
            }
        }

        private func readLoop(_ incoming: AsyncStream<DatagramPacket>) async {
            for await datagram in incoming {
                if stopped || Task.isCancelled { return }
                let admitted: Bool
                if let peerAdmits {
                    admitted = peerAdmits(datagram.from.host)
                } else {
                    admitted = peerHost.isEmpty || datagram.from.host == peerHost
                }
                guard admitted else {
                    recordRejection(kind: "peer_mismatch")
                    continue
                }
                let packet: CarPlayAudioStream.Packet
                do {
                    packet = try cipher.receive(datagram.data)
                } catch {
                    recordRejection(kind: "decrypt_failed")
                    continue
                }
                stats.packets += 1
                if let last = lastTimestamp {
                    let delta = Int32(bitPattern: packet.timestamp &- last)
                    if delta <= 0 {
                        stats.latePackets += 1
                        continue
                    }
                    unwrappedTimestamp &+= UInt64(delta)
                } else {
                    unwrappedTimestamp = UInt64(packet.timestamp)
                }
                lastTimestamp = packet.timestamp
                renderedSampleTime = packet.timestamp
                renderedMonotonicNanos = clock?.now().nanos

                if decodingSuspended {
                    stats.suspendedPackets += 1
                    continue
                }
                guard let decoder else { continue }
                let pcm: Data
                do {
                    pcm = try decoder.decode(packet.samples)
                } catch ProtocolError.malformed {
                    recordRejection(kind: "payload_malformed")
                    continue
                } catch {
                    recordRejection(kind: "decode_failed")
                    continue
                }
                guard !pcm.isEmpty else { continue }
                stats.decodedFrames += 1
                if stats.decodedFrames == 1 {
                    notes?.note(
                        "carplay.udp_audio.first_frame",
                        [
                            "stream": "\(streamType)",
                            "audioType": audioType,
                            "bytes": "\(pcm.count)",
                            "sampleTime": "\(packet.timestamp)",
                        ])
                }
                let rate = UInt64(format.sampleRate)
                let seconds = unwrappedTimestamp / rate
                let remainder = unwrappedTimestamp % rate
                let nanos =
                    seconds &* 1_000_000_000 &+ (remainder * 1_000_000_000 / rate)
                let ptsNanos = Int64(min(nanos, UInt64(Int64.max)))
                continuation?.yield(
                    AudioFrame(
                        encoding: .pcm,
                        payload: pcm,
                        ptsNanos: ptsNanos,
                        sampleRate: format.sampleRate,
                        channels: format.channels))
            }
            continuation?.finish()
        }

        private func recordRejection(kind: String) {
            stats.rejectedPackets += 1
            if stats.rejectedPackets <= 3 {
                notes?.note(
                    "carplay.udp_audio.rejected",
                    ["stream": "\(streamType)", "kind": kind])
            }
        }

        private func noteUplinkNotReady(kind: String) {
            guard uplinkSkipNoted.insert(kind).inserted else { return }
            notes?.note(
                "carplay.udp_audio.mic_error",
                ["stream": "\(streamType)", "kind": kind])
        }

        private func recordUplinkError(kind: String) {
            stats.uplinkErrors += 1
            if stats.uplinkErrors <= 3 {
                notes?.note(
                    "carplay.udp_audio.mic_error",
                    ["stream": "\(streamType)", "kind": kind])
            }
        }
    }
}
