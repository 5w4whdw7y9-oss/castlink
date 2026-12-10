import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation

/// 亿连 Sink：通过传输连接车机，把统一媒体帧按亿连封包发出去，并解析触控回传。
/// 注：这是**早期的简化单通道 push 路径**，媒体封包用仿真占位命令
/// （见 `EasyConnMedia.videoCommand`），仅用于损伤/背压等传输层仿真实验。
/// 真实协议已由 `EasyConnReverseSink` 实现（反向三通道 + 拉帧 + 裸 Annex-B 帧）；新代码一律用后者。
public struct EasyConnSink: ProjectionSink, Sendable {
    public let id = SinkID("easyconn")
    public let capabilities: SinkCapabilities
    private let endpoint: TransportEndpoint
    private let peerName: String

    public init(
        endpoint: TransportEndpoint,
        peerName: String = "亿连车机",
        capabilities: SinkCapabilities = SinkCapabilities(
            codecs: [.h264], maxWidth: 2016, maxHeight: 756, maxFPS: 30,
            wantsAudio: false, sendsInput: true)
    ) {
        self.endpoint = endpoint
        self.peerName = peerName
        self.capabilities = capabilities
    }

    public func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let peer = DiscoveredPeer(id: endpoint.id, name: peerName, sinkID: id)
        return AsyncStream { continuation in
            continuation.yield(peer)
            continuation.finish()
        }
    }

    public func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let transport = try await env.fabric.connect(to: TransportEndpoint(peer.id))
        guard let codec = capabilities.codecs.first else {
            throw ProtocolError.negotiationFailed("Sink 无可用编码")
        }
        let format = NegotiatedFormat(
            width: capabilities.maxWidth, height: capabilities.maxHeight, fps: capabilities.maxFPS,
            videoCodec: codec, hasAudio: capabilities.wantsAudio)
        return EasyConnSinkSession(
            transport: transport, negotiated: format,
            captureWidth: capabilities.maxWidth, captureHeight: capabilities.maxHeight)
    }
}

/// 一次亿连会话：视频 → 业务包；入站业务包解析 0x40010 触控 → InputEvent。
final class EasyConnSinkSession: SinkSession, @unchecked Sendable {
    let negotiated: NegotiatedFormat
    let inputEvents: AsyncStream<InputEvent>
    private let transport: any Transport

    init(
        transport: any Transport, negotiated: NegotiatedFormat, captureWidth: Int, captureHeight: Int
    ) {
        self.transport = transport
        self.negotiated = negotiated
        var cont: AsyncStream<InputEvent>.Continuation!
        self.inputEvents = AsyncStream { cont = $0 }
        let continuation = cont!

        Task {
            var buffer = Data()
            for await chunk in transport.incoming {
                buffer.append(chunk)
                while let packet = try? EasyConnFraming.next(&buffer, business: true) {
                    guard let touch = EasyConnTouch.parse(packet) else { continue }
                    if let event = EasyConnTouch.inputEvent(
                        from: touch, captureWidth: captureWidth, captureHeight: captureHeight)
                    {
                        continuation.yield(event)
                    }
                }
            }
            continuation.finish()
        }
    }

    func send(_ frame: MediaFrame) async throws {
        guard case .video(let video) = frame else { return }
        try await transport.send(EasyConnFraming.business(EasyConnMedia.videoCommand, video.annexB))
    }

    func teardown() async {
        await transport.close()
    }
}
