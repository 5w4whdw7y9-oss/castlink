import CastLinkPorts
import Foundation

/// 一个 UDP 端口给几个使用者合用。
///
/// CarLife 的 8999 同时有两个用处：设备列表要听「谁在找手机」，正在进行的连接要回答查询。
/// 一个端口只能绑一次，所以由它绑、由它把收到的每个报分给所有使用者；第一个使用者来时绑定，
/// 最后一个走时放掉。每个使用者拿到的仍是一个 `DatagramSocket`，用法与独占时一样。
final class SharedDatagramPort: @unchecked Sendable {
    private let port: UInt16
    private let lock = NSLock()
    private var socket: (any DatagramSocket)?
    private var pump: Task<Void, Never>?
    private var members: [Int: AsyncStream<DatagramPacket>.Continuation] = [:]
    private var nextMember = 0
    /// 正在放掉端口；这期间来的使用者等它放完再重新绑。
    private var closing: Task<Void, Never>?

    init(port: UInt16) { self.port = port }

    /// 此刻有几个使用者。
    var memberCount: Int { lock.withLock { members.count } }

    /// 加入合用。端口绑不上（被别的 App 占着）时返回 nil。
    func join(_ datagrams: any DatagramFabric) async -> (any DatagramSocket)? {
        while true {
            let step: Step = lock.withLock {
                if let closing { return .wait(closing) }
                if socket == nil {
                    guard let opened = try? datagrams.bind(port: port, options: DatagramOptions()) else {
                        return .failed
                    }
                    socket = opened
                    pump = Task { [weak self] in
                        for await packet in opened.incoming { self?.distribute(packet) }
                    }
                }
                let id = nextMember
                nextMember += 1
                let (stream, continuation) = AsyncStream<DatagramPacket>.makeStream()
                members[id] = continuation
                return .joined(Member(shared: self, id: id, localPort: port, incoming: stream))
            }
            switch step {
            case .wait(let closing): await closing.value
            case .joined(let member): return member
            case .failed: return nil
            }
        }
    }

    private enum Step {
        case wait(Task<Void, Never>)
        case joined(Member)
        case failed
    }

    private func distribute(_ packet: DatagramPacket) {
        let everyone = lock.withLock { Array(members.values) }
        for member in everyone { member.yield(packet) }
    }

    fileprivate func send(_ data: Data, to destination: DatagramEndpoint, from member: Int) async throws {
        guard let open = lock.withLock({ members[member] != nil ? socket : nil }) else {
            throw DatagramError.closed
        }
        try await open.send(data, to: destination)
    }

    /// 使用者离开。最后一个离开时放掉端口，放完才返回。
    fileprivate func leave(_ member: Int) async {
        let (leaving, release) = lock.withLock {
            () -> (AsyncStream<DatagramPacket>.Continuation?, Task<Void, Never>?) in
            guard let continuation = members.removeValue(forKey: member) else { return (nil, closing) }
            guard members.isEmpty, let open = socket else { return (continuation, nil) }
            let pump = self.pump
            socket = nil
            self.pump = nil
            let task = Task {
                await open.close()
                await pump?.value
                self.lock.withLock { self.closing = nil }
            }
            closing = task
            return (continuation, task)
        }
        // 结束这位使用者的接收流放在锁外（并发约定：持锁时不去叫醒等在流上的任务）。
        leaving?.finish()
        await release?.value
    }

    private final class Member: DatagramSocket, @unchecked Sendable {
        let localPort: UInt16
        let incoming: AsyncStream<DatagramPacket>
        private let shared: SharedDatagramPort
        private let id: Int

        init(shared: SharedDatagramPort, id: Int, localPort: UInt16, incoming: AsyncStream<DatagramPacket>) {
            self.shared = shared
            self.id = id
            self.localPort = localPort
            self.incoming = incoming
        }

        func send(_ data: Data, to destination: DatagramEndpoint) async throws {
            try await shared.send(data, to: destination, from: id)
        }

        func close() async { await shared.leave(id) }
    }
}
