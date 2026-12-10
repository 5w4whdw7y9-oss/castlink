import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation

/// 最小虚拟亿连车机（服务端）：接收 Sink 发来的视频业务包并记入 recorder；可回传触控。
public final class VirtualEasyConnHeadUnit: @unchecked Sendable {
    public let recorder: FrameRecorder
    public let captureWidth: Int
    public let captureHeight: Int

    // set-once in serve()（在 injectTouch 之前），故直接访问；@unchecked Sendable 自负其责。
    private var transport: (any Transport)?

    public init(width: Int = 2016, height: Int = 756, recorder: FrameRecorder = FrameRecorder()) {
        self.captureWidth = width
        self.captureHeight = height
        self.recorder = recorder
    }

    /// 作为 `InMemoryFabric.serve` 的处理器：拿到服务端传输，开始收视频。
    public func serve(_ transport: any Transport) {
        self.transport = transport
        let recorder = self.recorder
        Task {
            var buffer = Data()
            for await chunk in transport.incoming {
                buffer.append(chunk)
                while let packet = try? EasyConnFraming.next(&buffer, business: true) {
                    if packet.command == EasyConnMedia.videoCommand {
                        await recorder.record(
                            .video(
                                VideoFrame(
                                    codec: .h264, annexB: packet.body, ptsNanos: 0, keyframe: false)))
                    }
                }
            }
        }
    }

    /// 车机侧注入一次触控（业务包 0x40010，10 字节），回传给手机。
    public func injectTouch(x: Int, y: Int, phase: EasyConnTouch.Event.Phase) async {
        guard let transport = self.transport else { return }
        let eventType: UInt32
        switch phase {
        case .down: eventType = 0
        case .move: eventType = 2
        case .up: eventType = 1
        }
        var body = Data()
        body += EasyConnFraming.le(eventType, 2)
        body += EasyConnFraming.le(UInt32(x), 2)
        body += EasyConnFraming.le(UInt32(y), 2)
        body += EasyConnFraming.le(0, 2)  // slot
        body += EasyConnFraming.le(0, 2)  // keyCode
        try? await transport.send(EasyConnFraming.business(EasyConnTouch.command, body))
    }
}
