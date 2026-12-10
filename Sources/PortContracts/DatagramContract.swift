import CastLinkPorts
import Foundation

/// 数据报端口（`DatagramFabric` / `DatagramSocket`）的契约。每个函数验一条条款，
/// 仿真的虚拟网络与真实的 UDP 套接字共用。
public enum DatagramContract {
    public struct Setup: Sendable {
        /// 通信两端各自的数据报端口。真套接字在回环口上自己发给自己时，两端可以是同一个。
        public var near: any DatagramFabric
        public var far: any DatagramFabric
        /// 对端眼里 near 的地址，以及 near 该往哪个地址发才到 far。
        public var nearAddress: String
        public var farAddress: String
        /// 广播发到哪个地址。
        public var broadcastAddress: String
        /// near 发的广播，far 收不收得到（回环口上的真套接字收不到，只验权限那一半）。
        public var broadcastReachesFar: Bool
        /// 开了广播之后要不要真的发一报。真套接字发往 `255.255.255.255` 的那一报会上局域网——
        /// 在一台真机器上跑契约时给 false：只验「没开广播时被拒」（那一报系统不放行，出不了本机）。
        public var sendsPermittedBroadcast: Bool
        /// 等一个应该到的数据报，最多等多少秒。
        public var patience: Double
        /// 断言「不应该收到」时，观察多少秒。
        public var quiet: Double

        public init(
            near: any DatagramFabric, far: any DatagramFabric, nearAddress: String, farAddress: String,
            broadcastAddress: String = "255.255.255.255", broadcastReachesFar: Bool,
            sendsPermittedBroadcast: Bool = true, patience: Double = 5, quiet: Double = 0.05
        ) {
            self.near = near
            self.far = far
            self.nearAddress = nearAddress
            self.farAddress = farAddress
            self.broadcastAddress = broadcastAddress
            self.broadcastReachesFar = broadcastReachesFar
            self.sendsPermittedBroadcast = sendsPermittedBroadcast
            self.patience = patience
            self.quiet = quiet
        }
    }

    /// 全部条款，带名字；没有测试框架的运行器可以直接遍历。
    public static let clauses: [(name: String, run: @Sendable (Setup) async throws -> Void)] = [
        ("单播保持报文边界，并带上发送方的真实地址与端口", unicastKeepsBoundariesAndSource),
        ("按来源地址回信能送回发送方", replyReachesTheSender),
        ("端口给 0 时分到一个非零端口", portZeroGetsAnEphemeralPort),
        ("占着的端口不能重复绑定，关闭后立刻可以", busyPortCannotBeBoundUntilClosed),
        ("close 可重复；之后流结束、发送报 closed", closeIsFinalAndRepeatable),
        ("发往没人收的端口不报错", sendingToNobodyIsHarmless),
        ("目的地址不合法时发送报 invalidEndpoint", rejectsInvalidDestination),
        ("不开广播就发广播报 permissionDenied", broadcastNeedsPermission),
        ("多个套接字互不串包，关掉一个不影响其余", socketsAreIndependent),
    ]

    /// 绑一个端口号与 `port` 不同的套接字。来源端口与目的端口恰好相同的话，
    /// 把两者弄混的实现就看不出来（各主机端口空间独立的仿真里，两边的临时端口常常相同）。
    private static func bind(
        _ fabric: any DatagramFabric, avoiding port: UInt16, options: DatagramOptions = DatagramOptions()
    ) async throws -> any DatagramSocket {
        let first = try fabric.bind(port: 0, options: options)
        guard first.localPort == port else { return first }
        let second = try fabric.bind(port: 0, options: options)
        await first.close()
        return second
    }

    // MARK: 条款

    public static func unicastKeepsBoundariesAndSource(_ setup: Setup) async throws {
        let receiver = try setup.far.bind(port: 0, options: DatagramOptions())
        let sender = try await bind(setup.near, avoiding: receiver.localPort)
        let log = PacketLog(receiver.incoming)
        let payloads = [
            Data([1]), Data(repeating: 0xAB, count: 100), Data((0..<1400).map { UInt8($0 & 0xFF) }),
        ]
        let destination = DatagramEndpoint(host: setup.farAddress, port: receiver.localPort)
        for payload in payloads { try await sender.send(payload, to: destination) }

        let received = try await log.wait(count: 3, "收到 3 个数据报", patience: setup.patience)
        try require(received.map(\.data) == payloads, "应一报一项、内容原样、顺序不变，实际 \(received.map(\.data.count)) 字节")
        let source = DatagramEndpoint(host: setup.nearAddress, port: sender.localPort)
        try require(received.allSatisfy { $0.from == source }, "来源应是 \(source)，实际 \(received.map(\.from))")
        await sender.close()
        await receiver.close()
    }

    public static func replyReachesTheSender(_ setup: Setup) async throws {
        let responder = try setup.far.bind(port: 0, options: DatagramOptions())
        let asker = try await bind(setup.near, avoiding: responder.localPort)
        let questions = PacketLog(responder.incoming)
        let answers = PacketLog(asker.incoming)

        try await asker.send(
            Data("问".utf8), to: DatagramEndpoint(host: setup.farAddress, port: responder.localPort))
        let question = try await questions.wait(count: 1, "对端收到询问", patience: setup.patience)[0]
        try await responder.send(Data("答".utf8), to: question.from)
        let answer = try await answers.wait(count: 1, "回信送回发送方", patience: setup.patience)[0]

        try require(answer.data == Data("答".utf8), "回信内容不符")
        try require(
            answer.from == DatagramEndpoint(host: setup.farAddress, port: responder.localPort),
            "回信的来源应是对端绑定的地址与端口，实际 \(answer.from)")
        await asker.close()
        await responder.close()
    }

    public static func portZeroGetsAnEphemeralPort(_ setup: Setup) async throws {
        let first = try setup.near.bind(port: 0, options: DatagramOptions())
        let second = try setup.near.bind(port: 0, options: DatagramOptions())
        try require(first.localPort != 0 && second.localPort != 0, "端口给 0 时应分到非零端口")
        try require(first.localPort != second.localPort, "两个套接字不应分到同一个端口")
        await first.close()
        await second.close()
    }

    public static func busyPortCannotBeBoundUntilClosed(_ setup: Setup) async throws {
        let holder = try setup.near.bind(port: 0, options: DatagramOptions())
        let port = holder.localPort
        do {
            let intruder = try setup.near.bind(port: port, options: DatagramOptions())
            await intruder.close()
            await holder.close()
            throw ContractViolation("端口 \(port) 还被占着，再绑应抛 addressInUse")
        } catch DatagramError.addressInUse {
        }
        await holder.close()
        let successor: any DatagramSocket
        do {
            successor = try setup.near.bind(port: port, options: DatagramOptions())
        } catch {
            throw ContractViolation("close 返回后端口 \(port) 应能立刻重新绑定，实际抛出 \(error)")
        }
        try require(successor.localPort == port, "重新绑定后 localPort 应是 \(port)，实际 \(successor.localPort)")
        await successor.close()
    }

    public static func closeIsFinalAndRepeatable(_ setup: Setup) async throws {
        let peer = try setup.far.bind(port: 0, options: DatagramOptions())
        let socket = try setup.near.bind(port: 0, options: DatagramOptions())
        let log = PacketLog(socket.incoming)
        await socket.close()
        await socket.close()
        try await log.waitUntilFinished("关闭后接收流结束", patience: setup.patience)
        do {
            try await socket.send(
                Data([1]), to: DatagramEndpoint(host: setup.farAddress, port: peer.localPort))
        } catch DatagramError.closed {
            await peer.close()
            return
        }
        await peer.close()
        throw ContractViolation("关闭之后 send 应抛 closed")
    }

    public static func sendingToNobodyIsHarmless(_ setup: Setup) async throws {
        // 先占一个端口再放掉，得到一个此刻没人收的端口号。
        let placeholder = try setup.far.bind(port: 0, options: DatagramOptions())
        let unused = placeholder.localPort
        await placeholder.close()

        let receiver = try setup.far.bind(port: 0, options: DatagramOptions())
        let sender = try setup.near.bind(port: 0, options: DatagramOptions())
        let log = PacketLog(receiver.incoming)
        do {
            try await sender.send(Data([9]), to: DatagramEndpoint(host: setup.farAddress, port: unused))
        } catch {
            throw ContractViolation("发往没人收的端口不应报错（数据报本来就不保证送达），实际抛出 \(error)")
        }
        try await sender.send(
            Data([7]), to: DatagramEndpoint(host: setup.farAddress, port: receiver.localPort))
        let received = try await log.wait(count: 1, "之后发给真有人收的端口照常送达", patience: setup.patience)
        try require(received[0].data == Data([7]), "收到的不是发给它的那个数据报")
        await sender.close()
        await receiver.close()
    }

    public static func rejectsInvalidDestination(_ setup: Setup) async throws {
        let socket = try setup.near.bind(port: 0, options: DatagramOptions())
        for host in ["", "car.local", "192.168.43", "256.1.1.1"] {
            do {
                try await socket.send(Data([1]), to: DatagramEndpoint(host: host, port: 7999))
            } catch DatagramError.invalidEndpoint {
                continue
            }
            await socket.close()
            throw ContractViolation("目的地址「\(host)」不是 IPv4 地址，send 应抛 invalidEndpoint")
        }
        await socket.close()
    }

    public static func broadcastNeedsPermission(_ setup: Setup) async throws {
        let listener = try setup.far.bind(port: 0, options: DatagramOptions())
        let log = PacketLog(listener.incoming)
        let destination = DatagramEndpoint(host: setup.broadcastAddress, port: listener.localPort)

        let plain = try setup.near.bind(port: 0, options: DatagramOptions(allowBroadcast: false))
        var refused = false
        do { try await plain.send(Data([1]), to: destination) } catch DatagramError.permissionDenied {
            refused = true
        }
        try require(refused, "没开广播就向广播地址发送，应抛 permissionDenied")
        await plain.close()
        guard setup.sendsPermittedBroadcast else {
            await listener.close()
            return
        }

        let allowed = try await bind(
            setup.near, avoiding: listener.localPort, options: DatagramOptions(allowBroadcast: true))
        try await allowed.send(Data([2]), to: destination)
        if setup.broadcastReachesFar {
            let received = try await log.wait(count: 1, "同网段的对端收到广播", patience: setup.patience)
            try require(received[0].data == Data([2]), "收到的广播内容不符")
            try require(
                received[0].from == DatagramEndpoint(host: setup.nearAddress, port: allowed.localPort),
                "广播的来源应是发送方，实际 \(received[0].from)")
        }
        await allowed.close()
        await listener.close()
    }

    public static func socketsAreIndependent(_ setup: Setup) async throws {
        let first = try setup.far.bind(port: 0, options: DatagramOptions())
        let second = try setup.far.bind(port: 0, options: DatagramOptions())
        let sender = try setup.near.bind(port: 0, options: DatagramOptions())
        let firstLog = PacketLog(first.incoming)
        let secondLog = PacketLog(second.incoming)

        try await sender.send(
            Data("甲".utf8), to: DatagramEndpoint(host: setup.farAddress, port: first.localPort))
        try await sender.send(
            Data("乙".utf8), to: DatagramEndpoint(host: setup.farAddress, port: second.localPort))
        let toFirst = try await firstLog.wait(count: 1, "第一个套接字收到它的报", patience: setup.patience)
        let toSecond = try await secondLog.wait(count: 1, "第二个套接字收到它的报", patience: setup.patience)
        try require(toFirst[0].data == Data("甲".utf8) && toSecond[0].data == Data("乙".utf8), "各收各的，不串")

        await first.close()
        try await sender.send(
            Data("丙".utf8), to: DatagramEndpoint(host: setup.farAddress, port: second.localPort))
        let later = try await secondLog.wait(count: 2, "关掉一个之后另一个照常收", patience: setup.patience)
        try require(later[1].data == Data("丙".utf8), "收到的不是后发的那个报")
        try await Task.sleep(nanoseconds: UInt64(setup.quiet * 1_000_000_000))
        try require(firstLog.packets.count == 1, "第一个套接字不应收到别人的报")
        await second.close()
        await sender.close()
    }
}

/// 在后台收一个套接字的数据报并记下来，供契约函数轮询断言。
final class PacketLog: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [DatagramPacket] = []
    private var finished = false
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<DatagramPacket>) {
        task = Task { [weak self] in
            for await packet in stream {
                guard let self else { return }
                self.lock.withLock { self.received.append(packet) }
            }
            self?.lock.withLock { self?.finished = true }
        }
    }

    deinit { task?.cancel() }

    var packets: [DatagramPacket] { lock.withLock { received } }
    var isFinished: Bool { lock.withLock { finished } }

    func wait(count: Int, _ what: String, patience: Double) async throws -> [DatagramPacket] {
        let deadline = Date().addingTimeInterval(patience)
        while true {
            let snapshot = packets
            if snapshot.count >= count { return snapshot }
            if Date() >= deadline {
                throw ContractViolation("等了 \(patience) 秒仍未满足：\(what)。已收到 \(snapshot.count) 个")
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func waitUntilFinished(_ what: String, patience: Double) async throws {
        let deadline = Date().addingTimeInterval(patience)
        while !isFinished {
            if Date() >= deadline { throw ContractViolation("等了 \(patience) 秒仍未满足：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
