import BinaryPlist
import CarPlayLoopback
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation

extension CarPlayMediaTiming: CarPlayTimingChannel {}

/// 将 `CarPlayMediaTiming` 与 `CarPlayUDPAudioReceiver` 适配为 `CarPlayLoopback.CarPlayMediaHooks`。
///
/// 保持单向依赖：`CarPlayLoopback` 完全不知道本实验模块存在，由 `CarPlaySameDeviceSource`
/// 在运行时按需组装并注入。
public enum CarPlaySameDeviceMediaHooks {
    /// 把控制通道的对端地址转为 IPv4 UDP 套接字可用的地址（配合四口不限本机地址的监听策略）。
    ///
    /// - 映射型 IPv6（`:ffff:a.b.c.d`）→ `a.b.c.d`；
    /// - IPv6 回环（`:1` 及其展开写法）→ `127.0.0.1`；
    /// - 标准 IPv4 → 原样返回；
    /// - 其余纯 IPv6（如 `fe80:…%en0`）在 IPv4-only 的 `PosixDatagramFabric` 上发不出去，
    /// 退回同机本机 IPv4（`fallback`）或空串，避免 100% 静音与对时丢包。
    public static func resolveIPv4PeerHost(_ raw: String, fallback: String? = nil) -> String {
        let normalized = PeerAddress.normalized(raw)
        // 空串表示传输层未提供对端地址（如无 from 的内存仿真连接），保持空串不伪造对端 IP；
        // 仅当对端确为纯 IPv6 时才退回同机本机 IPv4。
        guard !normalized.isEmpty else { return "" }
        if normalized.hasPrefix("::ffff:") {
            let tail = String(normalized.dropFirst("::ffff:".count))
            if let v4 = validIPv4(tail) { return v4 }
        }
        if let groups = PeerAddress.ipv6Groups(normalized) {
            if groups == [0, 0, 0, 0, 0, 0, 0, 1] { return "127.0.0.1" }
            if groups[0..<5] == [0, 0, 0, 0, 0][...], groups[5] == 0xFFFF {
                let b0 = groups[6] >> 8
                let b1 = groups[6] & 0xFF
                let b2 = groups[7] >> 8
                let b3 = groups[7] & 0xFF
                return "\(b0).\(b1).\(b2).\(b3)"
            }
            return validIPv4(fallback) ?? ""
        }
        if let v4 = validIPv4(normalized) { return v4 }
        return validIPv4(fallback) ?? ""
    }

    private static func validIPv4(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let s = PeerAddress.normalized(raw)
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return s
    }

    static func peerFilter(
        rawHost: String, resolvedIPv4: String, peerAdmission: PeerAdmission?
    ) -> (@Sendable (String) -> Bool)? {
        // 若控制口走纯 IPv6（非 IPv4 且非 :ffff: 映射），手机发来的 IPv4 UDP 可能来自 127.0.0.1 或
        // 本机 Wi-Fi/热点地址：结合既有本机准入（peerAdmission）放行本机 IPv4，依然拒收外部主机。
        let normalizedRaw = PeerAddress.normalized(rawHost)
        let rawWasPureIPv6 =
            PeerAddress.ipv6Groups(normalizedRaw) != nil && !normalizedRaw.hasPrefix("::ffff:")
        guard rawWasPureIPv6, let peerAdmission else { return nil }
        return { fromHost in
            if !resolvedIPv4.isEmpty, fromHost == resolvedIPv4 { return true }
            return peerAdmission(fromHost)
        }
    }

    public static func make(
        datagrams: any DatagramFabric,
        clock: any TimeSource,
        decoderFactory: any CarPlayAudioDecoderFactory = PassthroughPCMAudioDecoderFactory(),
        encoderFactory: any CarPlayAudioEncoderFactory = PassthroughPCMAudioEncoderFactory(),
        forwardsVoiceAudio: Bool = false,
        forwardsSiriAudio: Bool = false,
        enablesMicrophoneUplink: Bool = false,
        enablesSiriMicrophoneUplink: Bool = false,
        usesStandardAudioFeedback: Bool = false,
        localIPv4Fallback: String? = nil,
        peerAdmission: PeerAdmission? = nil,
        notes: (any DiagnosticNotes)? = nil
    ) -> CarPlayMediaHooks {
        return CarPlayMediaHooks(
            makeTiming: { request in
                let validPort: UInt16 =
                    (0...65535).contains(request.peerTimingPort) ? UInt16(request.peerTimingPort) : 0
                let resolvedHost = resolveIPv4PeerHost(request.peerHost, fallback: localIPv4Fallback)
                return try CarPlayMediaTiming(
                    datagrams: datagrams,
                    clock: clock,
                    peer: DatagramEndpoint(host: resolvedHost, port: validPort),
                    peerAdmits: peerFilter(
                        rawHost: request.peerHost, resolvedIPv4: resolvedHost,
                        peerAdmission: peerAdmission))
            },
            makeAudio: { request in
                let format = try CarPlayAudioFormat(bits: request.formatBits)
                let resolvedHost = resolveIPv4PeerHost(request.peerHost, fallback: localIPv4Fallback)
                var microphoneUplink: CarPlayUDPAudioReceiver.MicrophoneUplink?
                var microphoneFormat: CarPlayMicrophoneFormat?
                let allowsMicrophoneUplink =
                    enablesMicrophoneUplink
                    || (enablesSiriMicrophoneUplink
                        && request.audioType.lowercased() == "speechrecognition")
                if allowsMicrophoneUplink, let ask = request.microphone, !resolvedHost.isEmpty,
                    let peerPort = UInt16(exactly: ask.peerPort)
                {
                    do {
                        let encoder = try encoderFactory.makeEncoder(format: format)
                        microphoneUplink = CarPlayUDPAudioReceiver.MicrophoneUplink(
                            peerPort: peerPort, format: format, encoder: encoder)
                        microphoneFormat = ask.format
                    } catch {
                        notes?.note(
                            "carplay.udp_audio.mic_encoder_unavailable",
                            [
                                "stream": "\(request.streamType)",
                                "codec": "\(format.codec)",
                                "rate": "\(format.sampleRate)",
                            ])
                    }
                }
                let receiver = try CarPlayUDPAudioReceiver(
                    datagrams: datagrams,
                    sharedSecret: request.sharedSecret,
                    peerHost: resolvedHost,
                    streamType: request.streamType,
                    audioType: request.audioType.isEmpty ? "media" : request.audioType,
                    connectionID: request.connectionID,
                    format: format,
                    decoderFactory: decoderFactory,
                    forwardsVoiceAudio: forwardsVoiceAudio,
                    forwardsSiriAudio: forwardsSiriAudio,
                    usesStandardAudioFeedback: usesStandardAudioFeedback,
                    clock: clock,
                    microphoneUplink: microphoneUplink,
                    peerAdmits: peerFilter(
                        rawHost: request.peerHost, resolvedIPv4: resolvedHost,
                        peerAdmission: peerAdmission),
                    notes: notes)
                return UDPAudioChannelAdapter(receiver: receiver, microphone: microphoneFormat)
            })
    }
}

private final class UDPAudioChannelAdapter: CarPlayAudioChannel, Sendable {
    private let receiver: CarPlayUDPAudioReceiver
    let microphone: CarPlayMicrophoneFormat?

    init(receiver: CarPlayUDPAudioReceiver, microphone: CarPlayMicrophoneFormat? = nil) {
        self.receiver = receiver
        self.microphone = microphone
    }

    var dataPort: UInt16 { receiver.dataPort }
    var controlPort: UInt16 { receiver.controlPort }

    func start() async -> AsyncStream<AudioFrame> {
        await receiver.start()
    }

    func feedback(ntpTimestamp: UInt64) async -> BinaryPlist.Value? {
        await receiver.feedback(ntpTimestamp: ntpTimestamp).toBinaryPlist(
            usesStandardSR: receiver.usesStandardAudioFeedback)
    }

    func sendMicrophone(_ pcm: Data) async {
        await receiver.sendMicrophone(pcm)
    }

    func setDecodingSuspended(_ suspended: Bool) async {
        await receiver.setDecodingSuspended(suspended)
    }

    func setDecodingSuspended(_ suspended: Bool, generation: UInt64) async {
        await receiver.setDecodingSuspended(suspended, generation: generation)
    }

    func stop() async {
        await receiver.stop()
    }
}
