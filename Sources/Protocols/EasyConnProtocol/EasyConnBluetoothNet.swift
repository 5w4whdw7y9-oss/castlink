import Foundation

/// 亿连「蓝牙建网」的几条报文：手机报身份（`0x30`）、请车机建网（`0x50`）、把手机热点交给车机（`0x52`），
/// 和车机的回答、它推来的地址（`0x53`）。帧和分片在 `EasyConnBluetoothLink.swift`。
///
/// 读车机的回答一律从宽：字段多了、少了、数字写成了字符串、状态是没见过的数，都读得下去，读到多少算多少；
/// 内容不是一个 JSON 对象才算读不懂。
///
/// 身份那一道（车机回「还在等」「没过」）只认状态，不往里做：怎么让它过，不在这里。
extension EasyConnBluetooth {
    public enum Command {
        /// 手机报身份；车机回它的编号和能力。
        public static let clientInfo: UInt8 = 0x30
        /// 手机请车机建网（空内容）；车机回状态。
        public static let requestBuildNet: UInt8 = 0x50
        /// 建网完成的通知。
        public static let buildNetFinished: UInt8 = 0x51
        /// 车机要用手机的热点时，手机把热点的名称、密码交给它。
        public static let phoneAccessPoint: UInt8 = 0x52
        /// 车机连上网之后推来它自己的地址。
        public static let carAddresses: UInt8 = 0x53
        /// 车机收到手机报的身份（`0x30`）后回的确认帧：发完后车机即就绪，无需手机再回。
        /// **内容不解析、不记录、不输出**，只认命令号。
        public static let helloAcknowledged: UInt8 = 0x59
    }

    // MARK: - 手机发的

    /// `0x30`：`{"phoneType":…,"phoneID":"…"}`。
    ///
    /// - Parameters:
    ///   - phoneType: 手机平台类型编码（0 表示让车机等手机热点，1 表示请求车机开热点；按调用方需求传入）。
    ///   - phoneID: 手机标识，这里只使用随机生成的 UUID。
    /// - Returns: 内容超过一帧放得下的 251 字节时返回 nil。
    public static func clientInfo(phoneType: Int, phoneID: String) -> Frame? {
        frame(Command.clientInfo, ["phoneType": phoneType, "phoneID": phoneID])
    }

    /// `0x50`：请车机建网，内容是空的（整帧 `24 50 04 70 0A`）。
    ///
    /// **这一条不是只读的**：车机收到之后可能自己开热点、开直连，或者等手机开热点。它会不会影响现有热点，
    /// 尚未实测验证。
    public static let requestBuildNet = Frame(command: Command.requestBuildNet)

    /// 手机自己开的热点（车机回「用手机的热点」时交给它）。
    public struct PhoneAccessPoint: Sendable, Equatable {
        public var ssid: String
        public var password: String
        /// 加密方式，如 `WPA` / `WPA2` 一类。
        public var auth: String
        public var mac: String?
        public var ip: String?

        public init(ssid: String, password: String, auth: String, mac: String? = nil, ip: String? = nil) {
            self.ssid = ssid
            self.password = password
            self.auth = auth
            self.mac = mac
            self.ip = ip
        }
    }

    /// `0x52`：`{"ssid","pwd","auth","mac","ip"}`（没给的两项不写）。放不下一帧返回 nil。
    public static func phoneAccessPoint(_ point: PhoneAccessPoint) -> Frame? {
        var object: [String: Any] = ["ssid": point.ssid, "pwd": point.password, "auth": point.auth]
        if let mac = point.mac { object["mac"] = mac }
        if let ip = point.ip { object["ip"] = ip }
        return frame(Command.phoneAccessPoint, object)
    }

    private static func frame(_ command: UInt8, _ object: [String: Any]) -> Frame? {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        guard let payload = try? JSONSerialization.data(withJSONObject: object, options: options),
            payload.count <= maximumPayload
        else { return nil }
        return Frame(command: command, payload: payload)
    }

    // MARK: - 车机发的

    /// 读出来的一条车机报文。
    public struct Message: Sendable, Equatable {
        public var command: UInt8
        public var content: Content
        /// 内容里每个字段叫什么、值占多少字节，**不带值**：记录用。嵌套的写成 `a.b`、`a[0].b`，按名字排好。
        public var fields: [FieldSize]
        /// 有内容，但不是一个 JSON 对象：读不懂。
        public var unreadable: Bool
    }

    public struct FieldSize: Sendable, Equatable {
        public var name: String
        public var bytes: Int

        public init(name: String, bytes: Int) {
            self.name = name
            self.bytes = bytes
        }
    }

    public enum Content: Sendable, Equatable {
        case carInfo(CarInfo)
        case buildNet(BuildNet)
        case carAddresses([CarAddress])
        /// 别的命令号，或者认得的命令号但内容读不懂。
        case other
    }

    /// `0x30` 的回答：车机的编号和能力。
    public struct CarInfo: Sendable, Equatable {
        /// 车机的编号（`uuid`）。
        public var identifier: String?
        /// 能力位：`0x01` 导航小图标，`0x02` 建网。
        public var supportFunction: Int?
        /// 蓝牙那一层的版本号（`blesdk`）。
        public var sdk: Int?

        /// 车机说了它支持建网。没说（没有这一项、读不出数）当作不支持：不该再向它发建网请求。
        public var supportsBuildNet: Bool { (supportFunction ?? 0) & 0x02 != 0 }
    }

    /// `0x50` 的回答。
    public struct BuildNet: Sendable, Equatable {
        public enum Status: Int, Sendable, Equatable {
            /// 网已经通了，去 Wi‑Fi 上找车机就行。
            case succeeded = 0
            /// 车机开热点（或直连），要手机连它。
            case needsPhoneToJoin = 1
            /// 车机要连手机的热点。
            case usesPhoneAccessPoint = 2
            /// 身份那一道还在等。
            case authPending = -1
            /// 身份那一道没过。
            case authFailed = -2
        }

        /// 认得的状态；没有这一项、或者是没见过的数时是 nil（原数在 `rawStatus`）。
        public var status: Status?
        public var rawStatus: Int?
        public var phoneApFrequency: Int?
        /// 车机的热点（`carNetDeviceInfo`）；车机在 `0x50` 应答里带了就读。
        public var network: CarNetwork?
    }

    /// 车机的热点。
    public struct CarNetwork: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
        public var ssid: String?
        public var password: String?
        public var auth: String?
        public var mac: String?
        public var name: String?
        /// 1、2 是热点，8 是直连。
        public var mode: Int?

        /// 打印出来不带密码（只有长度）：这个值会出现在断言失败的消息、调试输出里。
        public var description: String {
            "CarNetwork(ssid: \(ssid ?? "-"), password: \(password.map { "\($0.utf8.count) 字节" } ?? "-"), "
                + "auth: \(auth ?? "-"), mode: \(mode.map(String.init) ?? "-"))"
        }
        public var debugDescription: String { description }
    }

    /// `0x53` 里车机的一个地址。
    public struct CarAddress: Sendable, Equatable {
        public var name: String?
        public var ip: String?
        public var mask: String?

        /// 是点分十进制的 IPv4 地址时，车机的邀请端点（`地址:10930`）。
        public var inviteEndpoint: String? {
            guard let ip else { return nil }
            let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return nil }
            return "\(ip):\(EasyConnDiscovery.defaultInvitePort)"
        }
    }

    /// 读一帧车机发来的报文。从宽：见本文件开头。
    public static func read(_ frame: Frame) -> Message {
        var message = Message(command: frame.command, content: .other, fields: [], unreadable: false)
        guard !frame.payload.isEmpty else { return message }
        guard case .object(let object)? = try? JSONDecoder().decode(JSON.self, from: frame.payload) else {
            message.unreadable = true
            return message
        }
        message.fields = sizes(of: .object(object), under: "").sorted { $0.name < $1.name }
        switch frame.command {
        case Command.clientInfo:
            message.content = .carInfo(
                CarInfo(
                    identifier: object["uuid"]?.text, supportFunction: object["supportFunction"]?.integer,
                    sdk: object["blesdk"]?.integer))
        case Command.requestBuildNet:
            let raw = object["status"]?.integer
            message.content = .buildNet(
                BuildNet(
                    status: raw.flatMap(BuildNet.Status.init(rawValue:)), rawStatus: raw,
                    phoneApFrequency: object["phoneApFrequency"]?.integer,
                    network: network(object["carNetDeviceInfo"])))
        case Command.carAddresses:
            message.content = .carAddresses(addresses(object["data"]))
        default:
            break
        }
        return message
    }

    private static func network(_ value: JSON?) -> CarNetwork? {
        guard let object = value?.dictionary else { return nil }
        return CarNetwork(
            ssid: object["ssid"]?.text, password: object["pwd"]?.text, auth: object["auth"]?.text,
            mac: object["mac"]?.text, name: object["name"]?.text, mode: object["mode"]?.integer)
    }

    private static func addresses(_ value: JSON?) -> [CarAddress] {
        let items: [JSON]
        if case .array(let list)? = value {
            items = list
        } else if let value, value.dictionary != nil {
            items = [value]
        } else {
            return []
        }
        return items.compactMap { item in
            guard let object = item.dictionary else { return nil }
            return CarAddress(name: object["name"]?.text, ip: object["ip"]?.text, mask: object["mask"]?.text)
        }
    }

    /// 每个叶子字段的名字和值占的字节数。数组只看头 8 项，嵌套最多 4 层：记录里放得下。
    private static func sizes(of value: JSON, under prefix: String, depth: Int = 0) -> [FieldSize] {
        switch value {
        case .object(let object) where depth < 4:
            return object.flatMap { key, inner in
                sizes(of: inner, under: prefix.isEmpty ? key : "\(prefix).\(key)", depth: depth + 1)
            }
        case .array(let list) where depth < 4:
            return list.prefix(8).enumerated().flatMap { index, inner in
                sizes(of: inner, under: "\(prefix)[\(index)]", depth: depth + 1)
            }
        default:
            return [FieldSize(name: prefix, bytes: value.text?.utf8.count ?? 0)]
        }
    }

    /// 一段 JSON。布尔值和数字分得开（`true` 不当成 1）。
    private indirect enum JSON: Decodable {
        case null
        case bool(Bool)
        case number(Double)
        case string(String)
        case array([JSON])
        case object([String: JSON])

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let value = try? container.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? container.decode(Double.self) {
                self = .number(value)
            } else if let value = try? container.decode(String.self) {
                self = .string(value)
            } else if let value = try? container.decode([JSON].self) {
                self = .array(value)
            } else {
                self = .object(try container.decode([String: JSON].self))
            }
        }

        /// 字符串原样；数字写成十进制（整数不带小数点）；别的（布尔、对象、数组、空）不算。
        var text: String? {
            switch self {
            case .string(let value): return value
            case .number(let value): return Int(exactly: value).map(String.init) ?? String(value)
            default: return nil
            }
        }

        /// 整数：数字、写成字符串的数字都认（`1`、`1.0`、`"1"`、`" -2 "`）；带小数的、太大的、布尔值不认。
        var integer: Int? {
            switch self {
            case .number(let value): return Int(exactly: value)
            case .string(let value):
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                return Int(trimmed) ?? Double(trimmed).flatMap { Int(exactly: $0) }
            default: return nil
            }
        }

        /// 一个对象，或者写成了字符串的一个对象。
        var dictionary: [String: JSON]? {
            switch self {
            case .object(let value): return value
            case .string(let value):
                guard let data = value.data(using: .utf8),
                    case .object(let inner)? = try? JSONDecoder().decode(JSON.self, from: data)
                else { return nil }
                return inner
            default: return nil
            }
        }
    }
}
