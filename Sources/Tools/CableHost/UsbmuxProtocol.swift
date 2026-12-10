import Foundation

/// 主机这一头和系统「复用服务」（usbmuxd）说话用的线上格式。
///
/// 数据线上有一条系统级的复用通道：主机上的程序连本机的复用服务，请它「连到某台设备的某个端口」，应答成功之后
/// 这条连接就原样通到设备上那个端口（设备上只要有程序在本机回环地址上监听着它）。macOS 自带这个服务。
/// 这里只有编解码，没有 I/O。
///
/// 一条消息 = 16 字节的头（四个小端 32 位数：总长度、版本、类型、标签）+ 一段 XML 属性列表。
public enum Usbmux {
    /// macOS 上复用服务的本机套接字。
    public static let defaultSocketPath = "/var/run/usbmuxd"
    /// 头的长度。
    public static let headerLength = 16
    /// 属性列表格式的版本号与消息类型。
    static let propertyListVersion: UInt32 = 1
    static let propertyListMessage: UInt32 = 8
    /// 一条消息最长这么多字节。设备列表也只有几千字节；再长就是对面出了问题，不往内存里攒。
    public static let maximumFrameLength = 1 << 20

    /// 插着的一台设备。
    public struct Device: Equatable, Sendable {
        /// 复用服务给这台设备编的号，连它的时候用；重新插拔会变。
        public var id: Int
        public var serialNumber: String
        /// `USB` 或 `Network`（同一台设备可能两种各列一次）。
        public var connectionType: String
        public var productID: Int?

        public init(id: Int, serialNumber: String, connectionType: String, productID: Int? = nil) {
            self.id = id
            self.serialNumber = serialNumber
            self.connectionType = connectionType
            self.productID = productID
        }
    }

    public enum Request: Equatable, Sendable {
        case listDevices
        /// 连到设备上的一个端口。
        case connect(deviceID: Int, port: UInt16)
    }

    public enum Reply: Equatable, Sendable {
        /// 0 = 成功；其余见 `meaning(ofResult:)`。
        case result(Int)
        case devices([Device])
    }

    public enum ProtocolError: Error, Equatable {
        case frameTooShort(Int)
        case frameTooLarge(Int)
        case unsupportedVersion(UInt32)
        case unsupportedMessageType(UInt32)
        case notAPropertyList
        case unexpectedReply(String)
    }

    /// 一条收到的消息：头里的标签和属性列表那一段。
    public struct Frame: Equatable, Sendable {
        public var tag: UInt32
        public var body: Data
    }

    /// 端口号在请求里是「网络字节序的 16 位数，按本机整数写出来」：10922（0x2AAA）写成 0xAA2A。
    public static func portField(_ port: UInt16) -> Int {
        Int((port << 8) | (port >> 8))
    }

    public static func encode(_ request: Request, tag: UInt32, program: String = "castlink-cable-host") throws
        -> Data
    {
        var fields: [String: Any] = [
            "ClientVersionString": program, "ProgName": program, "kLibUSBMuxVersion": 3,
        ]
        switch request {
        case .listDevices:
            fields["MessageType"] = "ListDevices"
        case .connect(let deviceID, let port):
            fields["MessageType"] = "Connect"
            fields["DeviceID"] = deviceID
            fields["PortNumber"] = portField(port)
        }
        let body = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        return frame(body: body, tag: tag)
    }

    /// 给一段属性列表加上头。
    public static func frame(body: Data, tag: UInt32) -> Data {
        var out = Data(capacity: headerLength + body.count)
        for value in [UInt32(headerLength + body.count), propertyListVersion, propertyListMessage, tag] {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        out.append(body)
        return out
    }

    public static func decodeReply(_ body: Data) throws -> Reply {
        guard
            let any = try? PropertyListSerialization.propertyList(from: body, options: [], format: nil),
            let fields = any as? [String: Any]
        else { throw ProtocolError.notAPropertyList }
        if let list = fields["DeviceList"] as? [Any] {
            return .devices(list.compactMap { ($0 as? [String: Any]).flatMap(device) })
        }
        let type = fields["MessageType"] as? String ?? "（没有 MessageType）"
        guard type == "Result", let number = integer(fields["Number"]) else {
            throw ProtocolError.unexpectedReply(type)
        }
        return .result(number)
    }

    /// 结果码的意思（复用服务自己的编号）。
    public static func meaning(ofResult code: Int) -> String {
        switch code {
        case 0: return "成功"
        case 1: return "复用服务不认识这条命令"
        case 2: return "没有这台设备（拔掉了，或者编号不对）"
        case 3: return "设备上那个端口没有程序在监听（连接被拒绝）"
        case 6: return "复用服务不支持这个协议版本"
        default: return "结果码 \(code)"
        }
    }

    private static func device(_ entry: [String: Any]) -> Device? {
        guard let properties = entry["Properties"] as? [String: Any],
            let id = integer(entry["DeviceID"]) ?? integer(properties["DeviceID"])
        else { return nil }
        return Device(
            id: id, serialNumber: properties["SerialNumber"] as? String ?? "",
            connectionType: properties["ConnectionType"] as? String ?? "",
            productID: integer(properties["ProductID"]))
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }

    /// 把收到的字节流切成一条条消息。字节怎么分块到达都行。
    public struct FrameDecoder: Sendable {
        private var buffer = Data()

        public init() {}

        public mutating func append(_ bytes: Data) { buffer.append(bytes) }

        /// 攒够一条就交出来；不够返回 nil。头不合规矩时抛错（之后这条流不能再用）。
        public mutating func next() throws -> Frame? {
            guard buffer.count >= headerLength else { return nil }
            let header = [UInt8](buffer.prefix(headerLength))
            func field(_ index: Int) -> UInt32 {
                header[(index * 4)..<(index * 4 + 4)].reversed().reduce(0) { $0 << 8 | UInt32($1) }
            }
            let length = Int(field(0))
            guard length >= headerLength else { throw ProtocolError.frameTooShort(length) }
            guard length <= maximumFrameLength else { throw ProtocolError.frameTooLarge(length) }
            guard field(1) == propertyListVersion else { throw ProtocolError.unsupportedVersion(field(1)) }
            guard field(2) == propertyListMessage else {
                throw ProtocolError.unsupportedMessageType(field(2))
            }
            guard buffer.count >= length else { return nil }
            let body = Data(buffer.dropFirst(headerLength).prefix(length - headerLength))
            buffer = Data(buffer.dropFirst(length))
            return Frame(tag: field(3), body: body)
        }

        /// 最后一条消息之后多出来的字节（「连接」成功之后紧跟着到的，就已经是隧道里的数据了）。
        public var leftover: Data { buffer }
    }
}
