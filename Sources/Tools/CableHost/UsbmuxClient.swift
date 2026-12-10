import Foundation

/// 向复用服务问一句、等一句应答。每个请求用一条新的连接（「连到端口」成功之后那条连接就变成隧道了）。
public struct UsbmuxClient: Sendable {
    public var socketPath: String
    /// 等一条应答最多这么久。服务不回话时不能把工具挂死。
    public var replyTimeout: Double

    public init(socketPath: String = Usbmux.defaultSocketPath, replyTimeout: Double = 5) {
        self.socketPath = socketPath
        self.replyTimeout = replyTimeout
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// 连不上复用服务本身（和「设备上那个口没人监听」是两回事）。
        case serviceUnavailable(String)
        /// 服务明确回了一个非 0 的结果码。
        case refused(code: Int)
        case noReply(seconds: Double)
        case closedBeforeReply
        case malformed(Usbmux.ProtocolError)
        case wrongReply(String)
        case io(String)

        public var description: String {
            switch self {
            case .serviceUnavailable(let detail):
                return "连不上系统的复用服务：\(detail)。macOS 自带这个服务；别的系统要另装。"
            case .refused(let code): return Usbmux.meaning(ofResult: code)
            case .noReply(let seconds): return "复用服务 \(seconds) 秒没有应答"
            case .closedBeforeReply: return "复用服务没应答就把连接关了"
            case .malformed(let error): return "复用服务的应答不合格式：\(error)"
            case .wrongReply(let detail): return "复用服务的应答对不上：\(detail)"
            case .io(let detail): return detail
            }
        }
    }

    /// 通到设备某个端口的一条隧道。描述符归拿到它的人关。
    public struct Tunnel: Sendable {
        public let descriptor: Int32
        /// 和应答挤在同一次读里到的、已经属于隧道的字节；要先交给使用方，再读描述符。
        public let early: Data
    }

    public func listDevices() throws -> [Usbmux.Device] {
        let (descriptor, reply, _) = try exchange(.listDevices)
        HostSocket.closeDescriptor(descriptor)
        switch reply {
        case .devices(let devices): return devices
        case .result(let code) where code != 0: throw Failure.refused(code: code)
        case .result: throw Failure.wrongReply("问的是设备列表，回的是「成功」而没有列表")
        }
    }

    public func openTunnel(deviceID: Int, port: UInt16) throws -> Tunnel {
        let (descriptor, reply, early) = try exchange(.connect(deviceID: deviceID, port: port))
        switch reply {
        case .result(0):
            HostSocket.setReceiveTimeout(descriptor, seconds: 0)
            return Tunnel(descriptor: descriptor, early: early)
        case .result(let code):
            HostSocket.closeDescriptor(descriptor)
            throw Failure.refused(code: code)
        case .devices:
            HostSocket.closeDescriptor(descriptor)
            throw Failure.wrongReply("问的是连端口，回的是设备列表")
        }
    }

    private func exchange(_ request: Usbmux.Request) throws -> (Int32, Usbmux.Reply, Data) {
        let descriptor: Int32
        do {
            descriptor = try HostSocket.connectUnix(path: socketPath)
        } catch {
            throw Failure.serviceUnavailable("\(error)")
        }
        do {
            let tag = UInt32.random(in: 1...UInt32.max)
            try HostSocket.writeAll(descriptor, Usbmux.encode(request, tag: tag))
            HostSocket.setReceiveTimeout(descriptor, seconds: replyTimeout)
            var decoder = Usbmux.FrameDecoder()
            while true {
                if let frame = try decoder.next() {
                    guard frame.tag == tag else {
                        throw Failure.wrongReply("发出去的标签是 \(tag)，应答里是 \(frame.tag)")
                    }
                    return (descriptor, try Usbmux.decodeReply(frame.body), decoder.leftover)
                }
                let chunk = try HostSocket.read(descriptor)
                if chunk.isEmpty { throw Failure.closedBeforeReply }
                decoder.append(chunk)
            }
        } catch {
            HostSocket.closeDescriptor(descriptor)
            if HostSocket.isTimeout(error) { throw Failure.noReply(seconds: replyTimeout) }
            if let failure = error as? Failure { throw failure }
            if let error = error as? Usbmux.ProtocolError { throw Failure.malformed(error) }
            throw Failure.io("\(error)")
        }
    }
}

/// 用哪台设备。
public enum DeviceChoice: Equatable, Sendable {
    /// 没指定：数据线上恰好插着一台时就是它。
    case onlyOne
    case id(Int)
    case serial(String)

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case nothingOnTheCable(pairedOverNetwork: Int)
        case ambiguous([Usbmux.Device])
        case notFound(String)

        public var description: String {
            switch self {
            case .nothingOnTheCable(0): return "数据线上没有设备（插上、解锁、点过「信任」之后再试）"
            case .nothingOnTheCable(let count):
                return "数据线上没有设备；只看到 \(count) 台经网络配对的，不算（要验的是数据线这条路）"
            case .ambiguous(let devices):
                return "数据线上有 \(devices.count) 台设备，用 --device 指定："
                    + devices.map { "\($0.id)（\($0.serialNumber)）" }.joined(separator: "、")
            case .notFound(let what): return "没有这台设备：\(what)"
            }
        }
    }

    public func pick(from devices: [Usbmux.Device]) throws -> Usbmux.Device {
        let cabled = devices.filter { $0.connectionType == "USB" }
        switch self {
        case .onlyOne:
            guard let first = cabled.first else {
                throw Failure.nothingOnTheCable(pairedOverNetwork: devices.count)
            }
            guard cabled.count == 1 else { throw Failure.ambiguous(cabled) }
            return first
        case .id(let id):
            guard let device = devices.first(where: { $0.id == id }) else {
                throw Failure.notFound("编号 \(id)")
            }
            return device
        case .serial(let serial):
            func normal(_ text: String) -> String { text.lowercased().filter { $0 != "-" } }
            let matches = devices.filter { normal($0.serialNumber) == normal(serial) }
            guard let device = matches.first(where: { $0.connectionType == "USB" }) ?? matches.first else {
                throw Failure.notFound("序列号 \(serial)")
            }
            return device
        }
    }
}
