import CarLifeProtocol
import CastLinkCore
import CastLinkPorts
import Foundation

/// 忠实于 CarLife 时序的虚拟车机（4.x profile）：
/// 等手机 poke 发现端口 → 反连通道 1/2/6 → 版本/设备/认证/完成 → 视频协商 →
/// 开始投屏并收帧 → 回传触控与按键。
public final class VirtualCarLifeCar: @unchecked Sendable {
    public let recorder: FrameRecorder
    private let discoveryEndpoint: TransportEndpoint
    private let phoneHost: String
    private let screenWidth: Int
    private let screenHeight: Int
    private let fps: Int
    private let frameTarget: Int
    private let touchScript: [Data]?
    private let disconnectAfterNegotiation: Bool
    private let lock = NSLock()
    private var readers: [CarLifeChannelReader] = []

    /// 车机收到的心跳（131074）条数，各通道合计。
    public var heartbeatsReceived: Int { lock.withLock { readers }.reduce(0) { $0 + $1.heartbeats } }

    /// `touchScript`：自定义触控脚本（通道 6 的 raw 触控载荷，逐条发送）；
    /// 为空时发默认的「按下中心点再抬起」。
    /// `disconnectAfterNegotiation`：协商完成后立即断开（测试掉线→重连）。
    public init(
        discoveryEndpoint: TransportEndpoint = TransportEndpoint("carlife-car:7999"),
        phoneHost: String = "phone",
        screenWidth: Int = 800, screenHeight: Int = 480, fps: Int = 30,
        frameTarget: Int = 3,
        recorder: FrameRecorder = FrameRecorder(),
        touchScript: [Data]? = nil,
        disconnectAfterNegotiation: Bool = false
    ) {
        self.touchScript = touchScript
        self.disconnectAfterNegotiation = disconnectAfterNegotiation
        self.discoveryEndpoint = discoveryEndpoint
        self.phoneHost = phoneHost
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.fps = fps
        self.frameTarget = frameTarget
        self.recorder = recorder
    }

    public func start(env: RuntimeEnv) {
        guard let listener = try? env.fabric.listen(on: discoveryEndpoint) else { return }
        let fabric = env.fabric
        Task {
            for await poke in listener.connections {
                await poke.close()
                await self.run(fabric: fabric, phoneHost: self.phoneHost)
                break
            }
        }
    }

    /// 反连 `phoneHost` 的通道端口并走完整个会话。
    func run(fabric: any TransportFabric, phoneHost: String) async {
        func dial(_ port: Int, _ which: String) async -> (any Transport)? {
            await waitingForThePhone("在连手机的\(which)（\(port)）") {
                try? await fabric.connect(to: TransportEndpoint("\(phoneHost):\(port)"))
            }
        }
        guard let command = await dial(7240, "命令口"), let video = await dial(8240, "视频口"),
            let touch = await dial(9340, "触控口")
        else { return }
        let commandReader = CarLifeChannelReader(transport: command, channel: 1)
        let videoReader = CarLifeChannelReader(transport: video, channel: 2)
        lock.withLock { readers += [commandReader, videoReader] }

        func sendCommand(_ id: Int, _ payload: Data = Data()) async {
            guard
                let wire = try? CarLifeFraming.encode(
                    CarLifeMessage(channel: 1, id: id, payload: payload))
            else { return }
            try? await command.send(wire)
        }

        // 版本（4.x）→ 期待 65538。
        await sendCommand(98305, CarLifeProtoWriter().number(1, 4).number(2, 0).data)
        _ = await waitingForThePhone("等手机答版本（发了 98305，等 65538）") { await commandReader.next() }
        // 设备信息。
        await sendCommand(98307)
        _ = await waitingForThePhone("等手机答设备信息（发了 98307，等 65540）") { await commandReader.next() }
        // 认证：挑战 → 校验应答 → 结果 → 完成。
        await sendCommand(98376, CarLifeProtoWriter().text(1, "2.0;sim-challenge").data)
        let challenged = await waitingForThePhone("等手机答认证挑战（发了 98376）") { await commandReader.next() }
        guard let answerMessage = challenged,
            let answer = (try? CarLifeProto(parsing: answerMessage.payload))?.text(1),
            answer
                == (try? CarLifeAuth.answer(
                    brand: "CastLink", model: "Relay", sdk: "1", challenge: "2.0;sim-challenge"))
        else { return }
        await sendCommand(98378, CarLifeProtoWriter().number(1, 1).data)
        _ = await waitingForThePhone("等手机答认证结果（发了 98378，等 65611）") { await commandReader.next() }
        await sendCommand(98380)
        _ = await waitingForThePhone("等手机的能力表（发了 98380，等 65617）") { await commandReader.next() }

        // 视频协商（在视频通道上发，编码通道随之确定）。
        let display = CarLifeProtoWriter()
            .number(1, Int64(screenWidth)).number(2, Int64(screenHeight))
            .number(3, Int64(fps)).data
        if let wire = try? CarLifeFraming.encode(
            CarLifeMessage(channel: 2, id: 98311, payload: display))
        {
            try? await video.send(wire)
        }
        // 65544 带手机输出尺寸；触控坐标用该（视频）坐标系。
        var videoWidth = screenWidth
        var videoHeight = screenHeight
        let negotiated = await waitingForThePhone("等手机答视频协商（发了 98311，等 65544）") {
            await videoReader.next()
        }
        if let reply = negotiated, reply.id == 65544,
            let proto = try? CarLifeProto(parsing: reply.payload),
            let w = proto.number(1), let h = proto.number(2)
        {
            videoWidth = Int(w)
            videoHeight = Int(h)
        }

        // 掉线仿真：协商完成后立即断开命令/视频通道（测试会话的掉线→重连路径）。
        if disconnectAfterNegotiation {
            await command.close()
            await video.close()
            await touch.close()
            return
        }

        // 开始投屏并收帧。
        await sendCommand(98313)
        var got = 0
        while got < frameTarget {
            let received = got
            let next = await waitingForThePhone("等手机的画面（收到 \(received) 帧，要 \(frameTarget) 帧）") {
                await videoReader.next()
            }
            guard let frame = next else { break }
            guard frame.id == 131073 else { continue }
            await recorder.record(
                .video(
                    VideoFrame(
                        codec: .h264, annexB: frame.payload, ptsNanos: 0,
                        keyframe: frame.payload.contains(0x65))))
            got += 1
        }

        // 触控（raw，通道 6）：默认按下中心点再抬起；给了脚本则逐条发脚本。
        var down = Data([0, 0, 0, 0])
        down += Data([
            0, UInt8((videoWidth / 2) >> 8), UInt8((videoWidth / 2) & 0xFF),
            UInt8((videoHeight / 2) >> 8), UInt8((videoHeight / 2) & 0xFF),
        ])
        var up = Data([0, 0, 0, 1])
        up += Data([
            0, UInt8((videoWidth / 2) >> 8), UInt8((videoWidth / 2) & 0xFF),
            UInt8((videoHeight / 2) >> 8), UInt8((videoHeight / 2) & 0xFF),
        ])
        for payload in touchScript ?? [down, up] {
            if let wire = try? CarLifeFraming.encode(
                CarLifeMessage(channel: 6, id: 425998, payload: payload))
            {
                try? await touch.send(wire)
            }
        }
        // 按键：Android 4（返回）。
        if let wire = try? CarLifeFraming.encode(
            CarLifeMessage(
                channel: 6, id: 425992, payload: CarLifeProtoWriter().number(1, 4).data))
        {
            try? await touch.send(wire)
        }
    }
}

/// 车机在等手机的一件事，而且这一等没有时限。等的时候登记着：用例等不到、或者整个卡在这儿时，失败信息和现场里
/// （`StallWatch`）说得出「车机在等手机的什么」。
private func waitingForThePhone<T>(_ what: @autoclosure () -> String, _ wait: () async -> T) async -> T {
    await StallWatch.shared.waiting("CarLife 车机" + what(), wait)
}

/// 单通道顺序读取 CarLife 消息。
///
/// 心跳（131074）不交给调用方：手机超过 1 秒没东西可发就会发一条，随时可能夹在两步握手之间；
/// 真车机按消息号分发，不会把它当成正在等的回包。这里跳过并计数。
final class CarLifeChannelReader: @unchecked Sendable {
    private var buffer = Data()
    private var iterator: AsyncStream<Data>.AsyncIterator
    private let channel: Int
    private let lock = NSLock()
    private var heartbeatCount = 0

    var heartbeats: Int { lock.withLock { heartbeatCount } }

    init(transport: any Transport, channel: Int) {
        self.iterator = transport.incoming.makeAsyncIterator()
        self.channel = channel
    }

    func next() async -> CarLifeMessage? {
        while true {
            do {
                if let message = try CarLifeFraming.take(from: &buffer, channel: channel) {
                    if message.id == 131_074 {
                        lock.withLock { heartbeatCount += 1 }
                        continue
                    }
                    return message
                }
            } catch {
                return nil
            }
            guard let chunk = await iterator.next() else { return nil }
            buffer.append(chunk)
        }
    }
}
