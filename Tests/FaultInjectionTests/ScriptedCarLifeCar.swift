import CarLifeProtocol
import CastLinkPorts
import Foundation
import Simulation

/// 受用例驱动的 CarLife 车机（仿真里的对端，直连内存网络）。握手时序照 `VirtualCarLifeCar`（4.x）：
/// 等手机在发现端口上「敲门」→ 反连命令 / 视频 / 触控三条通道 → 版本、设备、认证 → 视频协商 → 开始投屏。
/// 之后一直收帧，触控由用例随时发。可以反复被敲门。连上发现口、那一字节没发连接就没了的不算敲门。
///
/// 真 CarLife 车机在某条通道断开时怎么做没有实测过（这条路径还没有对过真接收端）；这里按
/// 「任何一条断了就把整条会话拆掉」处理。
final class ScriptedCarLifeCar: ScriptedReceiver, @unchecked Sendable {
    struct Session: Sendable {
        /// 0 被敲门，1 三条通道连上，2 认证完成，3 视频协商完成，4 在收帧。
        var stage = 0
        var frames = ReceivedFrames()
        var ended = false
    }

    private let fabric: InMemoryFabric
    private let discovery: TransportEndpoint
    private let phoneHost: String
    private let screenWidth: Int
    private let screenHeight: Int
    private let lock = NSLock()
    private var listener: (any TransportListener)?
    private var records: [Session] = []
    private var looked = 0
    private var channels: [Int: [any Transport]] = [:]
    private var touchLinks: [Int: any Transport] = [:]

    init(
        fabric: InMemoryFabric, discovery: String = "carlife-car:7999", phoneHost: String = "phone",
        screenWidth: Int = 800, screenHeight: Int = 480
    ) {
        self.fabric = fabric
        self.discovery = TransportEndpoint(discovery)
        self.phoneHost = phoneHost
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
    }

    func start() throws {
        let listener = try fabric.listen(on: discovery)
        lock.withLock { self.listener = listener }
        Task {
            for await poke in listener.connections {
                // 等手机把那一字节发过来（或它先关了）再关：一接进来就关的话，手机的发送会撞上已关闭的连接。
                var knocked = false
                for await _ in poke.incoming {
                    knocked = true
                    break
                }
                await poke.close()
                // 那一字节没来连接就没了（手机那头当场被掐）：不算敲门，不起会话。算的话，这条「会话」随后去反连
                // 三条通道，而手机这时多半已经在重连——两趟的通道在手机的监听口上按先后混着接进去（命令通道是这
                // 一趟的、视频通道是那一趟的），握手等不到视频协商。长压在快等模式下撞到过（
                // `testConnectSurvivesACutAtEveryHandshakeStep` 的「发现口的连接一连上就断」那一格）。
                let index = lock.withLock { () -> Int? in
                    looked += 1
                    guard knocked else { return nil }
                    records.append(Session())
                    return records.count - 1
                }
                guard let index else { continue }
                Task {
                    await self.run(index)
                    await self.end(index)
                }
            }
        }
    }

    func shutdown() async {
        let (listener, count) = lock.withLock { (self.listener, records.count) }
        await listener?.close()
        for index in 0..<count { await end(index) }
    }

    // MARK: 观测

    var sessions: [Session] { lock.withLock { records } }
    var sessionCount: Int { lock.withLock { records.count } }
    var latestFrames: ReceivedFrames? { lock.withLock { records.last?.frames } }
    /// 发现口上接进来、已经看完的连接有几条（算不算敲门都数；车机一条一条按先后看）。
    var connectionsLookedAt: Int { lock.withLock { looked } }

    // MARK: 操作

    func powerOff() async {
        let index = lock.withLock { records.count - 1 }
        if index >= 0 { await end(index) }
    }

    /// 在最新会话的触控通道上发一条原始触控：`action` 0 按下 / 1 抬起 / 2 移动 / 3 取消 /
    /// 5 又一指按下 / 6 一指抬起；`contacts` 是此刻全部触点（编号、视频坐标）。
    func sendTouch(action: Int, contacts: [(id: Int, x: Int, y: Int)]) async {
        guard let link = lock.withLock({ touchLinks[records.count - 1] }) else { return }
        // action 是 4 字节大端：低 8 位是动作，高位是「哪一个触点」的索引。
        var payload = Data([
            UInt8((action >> 24) & 0xFF), UInt8((action >> 16) & 0xFF), UInt8((action >> 8) & 0xFF),
            UInt8(action & 0xFF),
        ])
        for contact in contacts {
            payload += Data([
                UInt8(contact.id), UInt8(contact.x >> 8), UInt8(contact.x & 0xFF), UInt8(contact.y >> 8),
                UInt8(contact.y & 0xFF),
            ])
        }
        guard let wire = try? CarLifeFraming.encode(CarLifeMessage(channel: 6, id: 425_998, payload: payload))
        else { return }
        try? await link.send(wire)
    }

    // MARK: 会话

    /// 一条通道上按序读消息。
    private final class Reader: @unchecked Sendable {
        private var buffer = Data()
        private var iterator: AsyncStream<Data>.AsyncIterator
        private let channel: Int

        init(_ transport: any Transport, channel: Int) {
            iterator = transport.incoming.makeAsyncIterator()
            self.channel = channel
        }

        func next() async -> CarLifeMessage? {
            while true {
                guard let message = try? CarLifeFraming.take(from: &buffer, channel: channel) else {
                    guard let chunk = await iterator.next() else { return nil }
                    buffer.append(chunk)
                    continue
                }
                // 心跳（131074）不是哪一步的回包：手机超过 1 秒没东西可发就会发一条。真车机按消息号分发，这里跳过。
                if message.id == 131_074 { continue }
                return message
            }
        }
    }

    private func update(_ index: Int, _ change: (inout Session) -> Void) {
        lock.withLock { change(&records[index]) }
    }

    private func isEnded(_ index: Int) -> Bool { lock.withLock { records[index].ended } }

    private func end(_ index: Int) async {
        let open = lock.withLock { () -> [any Transport] in
            records[index].ended = true
            touchLinks[index] = nil
            defer { channels[index] = nil }
            return channels[index] ?? []
        }
        for transport in open { await transport.close() }
    }

    private func connect(_ index: Int, _ port: Int) async -> (any Transport)? {
        guard !isEnded(index),
            let transport = try? await fabric.connect(to: TransportEndpoint("\(phoneHost):\(port)"))
        else { return nil }
        lock.withLock { channels[index, default: []].append(transport) }
        return transport
    }

    private func run(_ index: Int) async {
        guard let command = await connect(index, 7240), let video = await connect(index, 8240),
            let touch = await connect(index, 9340)
        else { return }
        update(index) { $0.stage = 1 }
        let commandReader = Reader(command, channel: 1)
        let videoReader = Reader(video, channel: 2)

        func sendCommand(_ id: Int, _ payload: Data = Data()) async {
            guard let wire = try? CarLifeFraming.encode(CarLifeMessage(channel: 1, id: id, payload: payload))
            else { return }
            try? await command.send(wire)
        }

        // 版本（4.x）、设备信息、认证（挑战 → 核对应答 → 结果 → 完成）。
        await sendCommand(98305, CarLifeProtoWriter().number(1, 4).number(2, 0).data)
        guard await commandReader.next() != nil else { return }
        await sendCommand(98307)
        guard await commandReader.next() != nil else { return }
        let challenge = "2.0;fault-challenge"
        await sendCommand(98376, CarLifeProtoWriter().text(1, challenge).data)
        guard let answerMessage = await commandReader.next(),
            let answer = (try? CarLifeProto(parsing: answerMessage.payload))?.text(1),
            answer
                == (try? CarLifeAuth.answer(brand: "CastLink", model: "Relay", sdk: "1", challenge: challenge))
        else { return }
        await sendCommand(98378, CarLifeProtoWriter().number(1, 1).data)
        guard await commandReader.next() != nil else { return }
        await sendCommand(98380)
        guard await commandReader.next() != nil else { return }
        update(index) { $0.stage = 2 }

        // 视频协商（在视频通道上）。
        let display = CarLifeProtoWriter().number(1, Int64(screenWidth)).number(2, Int64(screenHeight))
            .number(3, 30).data
        guard
            let negotiation = try? CarLifeFraming.encode(
                CarLifeMessage(channel: 2, id: 98311, payload: display))
        else { return }
        try? await video.send(negotiation)
        guard let reply = await videoReader.next(), reply.id == 65544 else { return }
        lock.withLock { touchLinks[index] = touch }
        update(index) { $0.stage = 3 }

        // 其余通道在后台读着；哪一条先断，整条会话就拆。
        Task {
            while await commandReader.next() != nil {}
            await self.end(index)
        }
        Task {
            for await _ in touch.incoming {}
            await self.end(index)
        }

        // 开始投屏，之后一直收帧。
        await sendCommand(98313)
        update(index) { $0.stage = 4 }
        while let message = await videoReader.next() {
            guard message.id == 131_073 else { continue }
            update(index) { $0.frames.accept(message.payload) }
        }
    }
}
