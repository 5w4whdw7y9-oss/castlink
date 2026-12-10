import Foundation

/// 命令行怎么写。解析和执行分开，解析这一半不碰 I/O。
struct CableHostInvocation: Equatable {
    enum Command: Equatable {
        case list
        /// 逐个端口连一下就关，只回答「连得上吗」。
        case probe(ports: [UInt16])
        case forward([Mapping])
    }

    struct Mapping: Equatable {
        var localPort: UInt16
        var devicePort: UInt16
    }

    struct UsageError: Error, Equatable, CustomStringConvertible {
        var description: String
    }

    var command: Command
    var device: DeviceChoice = .onlyOne
    var socketPath: String = Usbmux.defaultSocketPath
    /// 转发出来的本机端口监听在哪个地址上。默认只有本机能连。
    var bindHost: String = "127.0.0.1"

    static let usage = """
        用法：
          castlink-cable-host list
              列出系统的复用服务看到的设备。
          castlink-cable-host probe <设备端口>…
              经数据线连设备上的端口，连上就关，逐个报告连得上还是被拒绝。
          castlink-cable-host forward <本机端口>:<设备端口>…
              把设备上的端口转发成本机的端口，直到按 Ctrl-C。只写一个数表示两边同号。

        选项：
          --device <编号或序列号>   插着不止一台时指定；编号是 list 里的那个数。
          --bind <IPv4 地址>        forward 的本机端口监听在哪（默认 127.0.0.1；0.0.0.0 = 局域网里都能连）。
          --socket <路径>           复用服务的套接字（默认 \(Usbmux.defaultSocketPath)）。
        """

    static func parse(_ arguments: [String]) throws -> CableHostInvocation {
        var positional: [String] = []
        var device = DeviceChoice.onlyOne
        var socketPath = Usbmux.defaultSocketPath
        var bindHost = "127.0.0.1"
        var index = 0
        func value(of option: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw UsageError(description: "\(option) 后面要跟一个值") }
            return arguments[index]
        }
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--device":
                let text = try value(of: argument)
                // 编号是服务按插入次序发的小整数；序列号是十六进制串（新机型中间带一道横线）。
                device = text.count <= 9 && Int(text) != nil ? .id(Int(text)!) : .serial(text)
            case "--socket": socketPath = try value(of: argument)
            case "--bind": bindHost = try value(of: argument)
            default:
                guard !argument.hasPrefix("--") else { throw UsageError(description: "不认识的选项 \(argument)") }
                positional.append(argument)
            }
            index += 1
        }
        guard let verb = positional.first else {
            throw UsageError(description: "要说做什么：list、probe 还是 forward")
        }
        let rest = Array(positional.dropFirst())
        let command: Command
        switch verb {
        case "list":
            guard rest.isEmpty else { throw UsageError(description: "list 不带参数") }
            command = .list
        case "probe":
            guard !rest.isEmpty else { throw UsageError(description: "probe 后面要写设备上的端口") }
            command = .probe(ports: try rest.map(port))
        case "forward":
            guard !rest.isEmpty else { throw UsageError(description: "forward 后面要写 <本机端口>:<设备端口>") }
            let mappings = try rest.map(mapping)
            let locals = mappings.map(\.localPort)
            guard Set(locals).count == locals.count else {
                throw UsageError(description: "同一个本机端口写了两次")
            }
            command = .forward(mappings)
        default:
            throw UsageError(description: "不认识的命令 \(verb)")
        }
        return CableHostInvocation(
            command: command, device: device, socketPath: socketPath, bindHost: bindHost)
    }

    private static func port(_ text: String) throws -> UInt16 {
        guard let port = UInt16(text), port != 0 else {
            throw UsageError(description: "「\(text)」不是端口号（1–65535）")
        }
        return port
    }

    private static func mapping(_ text: String) throws -> Mapping {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        switch parts.count {
        case 1:
            let same = try port(parts[0])
            return Mapping(localPort: same, devicePort: same)
        case 2: return Mapping(localPort: try port(parts[0]), devicePort: try port(parts[1]))
        default: throw UsageError(description: "「\(text)」不是 <本机端口>:<设备端口>")
        }
    }
}

/// 给人看的几句话。放在这里是为了测试能看到措辞里该有的东西（比如「被拒绝」和「服务不在」要分得开）。
enum CableHostReport {
    static func deviceLine(_ device: Usbmux.Device) -> String {
        let kind = device.connectionType == "USB" ? "数据线" : "网络配对（不算）"
        return "编号 \(device.id)　\(kind)　序列号 \(device.serialNumber)"
    }

    static func probeLine(port: UInt16, failure: UsbmuxClient.Failure?) -> String {
        switch failure {
        case nil: return "\(port)：连上了（设备上有程序在这个口上监听，经数据线连得到）"
        case .refused(code: 3): return "\(port)：被拒绝（设备上这个口没有程序在监听，或者系统不让经数据线连它）"
        case .some(let failure): return "\(port)：没连成——\(failure)"
        }
    }

    static func line(_ event: PortForwarder.Event, mapping: CableHostInvocation.Mapping) -> String {
        let head = "[\(mapping.localPort) → 设备 \(mapping.devicePort)]"
        switch event {
        case .opened(let connection): return "\(head) #\(connection) 通了"
        case .notOpened(let connection, let reason): return "\(head) #\(connection) 没通：\(reason)"
        case .closed(let connection, let toDevice, let fromDevice, let endedBy):
            let who: String
            switch endedBy {
            case .local: who = "连本机端口的一方先关"
            case .device: who = "设备那头先关"
            case .failure(let detail): who = "出错：\(detail)"
            case .stopped: who = "转发停了"
            }
            return "\(head) #\(connection) 结束（\(who)）：发往设备 \(toDevice) 字节，设备发来 \(fromDevice) 字节"
        }
    }
}
