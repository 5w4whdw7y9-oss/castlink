import CastLinkCore
import Foundation

/// 真机同机 iAP2 链路层数据包（9 字节头 + 可选载荷 + 载荷校验和）。
///
/// 布局（按 CarWithin 已验证的同机流程）：
/// `[0xFF, 0x5A][length:2 BE][control:1][seq:1][ack:1][session:1][headerChecksum:1][payload...][payloadChecksum:1]`
/// 空载荷时整包固定 9 字节（无 payloadChecksum）；非空载荷时整包 `9 + payload.count + 1` 字节。
public struct IAP2LinkPacket: Sendable, Equatable {
    /// iAP2 链路在线探测魔数（Presence）。
    public static let presence = Data([0xFF, 0x55, 0x02, 0x00, 0xEE, 0x10])
    /// 控制位掩码。
    public enum Control {
        public static let syn: UInt8 = 0x80
        public static let ack: UInt8 = 0x40
        public static let eak: UInt8 = 0x20
        public static let rst: UInt8 = 0x10
    }

    public var control: UInt8
    public var sequence: UInt8
    public var acknowledgement: UInt8
    public var session: UInt8
    public var payload: Data

    public init(
        control: UInt8, sequence: UInt8, acknowledgement: UInt8, session: UInt8,
        payload: Data = Data()
    ) {
        self.control = control
        self.sequence = sequence
        self.acknowledgement = acknowledgement
        self.session = session
        self.payload = payload
    }

    /// 二补校验和：使 `sum(bytes) + checksum ≡ 0 (mod 256)`。
    public static func checksum<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        0 &- bytes.reduce(UInt8(0), &+)
    }

    public func encoded() throws -> Data {
        let total = 9 + (payload.isEmpty ? 0 : payload.count + 1)
        guard total <= 65535 else {
            throw ProtocolError.limitExceeded("iAP2 link packet")
        }
        var out = Data(capacity: total)
        out.append(0xFF)
        out.append(0x5A)
        out.append(UInt8((total >> 8) & 0xFF))
        out.append(UInt8(total & 0xFF))
        out.append(control)
        out.append(sequence)
        out.append(acknowledgement)
        out.append(session)
        out.append(Self.checksum(out))
        if !payload.isEmpty {
            out.append(payload)
            out.append(Self.checksum(payload))
        }
        return out
    }
}

/// 链路层增量解析产出的事件。
public enum IAP2LinkEvent: Sendable, Equatable {
    case presence
    case packet(IAP2LinkPacket)
}

/// 有界增量 iAP2 链路层解析器（无 I/O，防不受限内存膨胀）。
public struct IAP2LinkDecoder: Sendable {
    public static let maxBufferBytes = 128 * 1024
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) throws -> [IAP2LinkEvent] {
        guard buffer.count + data.count <= Self.maxBufferBytes else {
            throw ProtocolError.limitExceeded("iAP2 input buffer")
        }
        buffer.append(data)
        var events: [IAP2LinkEvent] = []

        while buffer.count >= 2 {
            let b0 = buffer[buffer.startIndex]
            let b1 = buffer[buffer.startIndex + 1]

            if b0 == 0xFF, b1 == 0x55 {
                guard buffer.count >= 6 else { break }
                guard buffer.prefix(6) == IAP2LinkPacket.presence else {
                    throw ProtocolError.malformed("iAP2 presence signature")
                }
                buffer.removeFirst(6)
                events.append(.presence)
                continue
            }

            guard b0 == 0xFF, b1 == 0x5A else {
                throw ProtocolError.malformed("iAP2 sync word")
            }
            guard buffer.count >= 9 else { break }

            let base = buffer.startIndex
            let total = (Int(buffer[base + 2]) << 8) | Int(buffer[base + 3])
            guard total >= 9, total != 10 else {
                throw ProtocolError.malformed("iAP2 packet length \(total)")
            }
            guard IAP2LinkPacket.checksum(buffer[base..<(base + 9)]) == 0 else {
                throw ProtocolError.malformed("iAP2 header checksum")
            }
            guard buffer.count >= total else { break }

            let payload: Data
            if total > 9 {
                let payloadEnd = base + total - 1
                let slice = buffer[(base + 9)..<payloadEnd]
                guard IAP2LinkPacket.checksum(slice) == buffer[payloadEnd] else {
                    throw ProtocolError.malformed("iAP2 payload checksum")
                }
                payload = Data(slice)
            } else {
                payload = Data()
            }

            events.append(
                .packet(
                    IAP2LinkPacket(
                        control: buffer[base + 4],
                        sequence: buffer[base + 5],
                        acknowledgement: buffer[base + 6],
                        session: buffer[base + 7],
                        payload: payload)))
            buffer.removeFirst(total)
        }
        return events
    }
}

/// iAP2 控制会话参数（TLV：`[length:2 BE][id:2 BE][value...]`）。
public struct IAP2ControlParam: Sendable, Equatable {
    public let id: UInt16
    public let value: Data

    public init(id: UInt16, value: Data) {
        self.id = id
        self.value = value
    }

    public func encoded() throws -> Data {
        guard value.count <= 65531 else {
            throw ProtocolError.limitExceeded("iAP2 control parameter")
        }
        let total = value.count + 4
        var out = Data(capacity: total)
        out.append(UInt8((total >> 8) & 0xFF))
        out.append(UInt8(total & 0xFF))
        out.append(UInt8((id >> 8) & 0xFF))
        out.append(UInt8(id & 0xFF))
        out.append(value)
        return out
    }

    public static func decodeAll(_ data: Data) throws -> [IAP2ControlParam] {
        var cursor = data.startIndex
        let end = data.endIndex
        var params: [IAP2ControlParam] = []
        while cursor < end {
            guard end - cursor >= 4 else {
                throw ProtocolError.malformed("iAP2 parameter header")
            }
            let length = (Int(data[cursor]) << 8) | Int(data[cursor + 1])
            guard length >= 4, length <= end - cursor else {
                throw ProtocolError.malformed("iAP2 parameter length \(length)")
            }
            let id = (UInt16(data[cursor + 2]) << 8) | UInt16(data[cursor + 3])
            let value = Data(data[(cursor + 4)..<(cursor + length)])
            params.append(IAP2ControlParam(id: id, value: value))
            cursor += length
        }
        return params
    }
}

/// iAP2 控制会话消息（`[0x40, 0x40][length:2 BE][messageID:2 BE][params...]`）。
public struct IAP2ControlMessage: Sendable, Equatable {
    public let id: UInt16
    public let parameters: [IAP2ControlParam]

    public init(id: UInt16, parameters: [IAP2ControlParam] = []) {
        self.id = id
        self.parameters = parameters
    }

    public func encoded() throws -> Data {
        var body = Data()
        for param in parameters {
            body.append(try param.encoded())
        }
        guard body.count <= 65529 else {
            throw ProtocolError.limitExceeded("iAP2 control message")
        }
        let total = body.count + 6
        var out = Data(capacity: total)
        out.append(0x40)
        out.append(0x40)
        out.append(UInt8((total >> 8) & 0xFF))
        out.append(UInt8(total & 0xFF))
        out.append(UInt8((id >> 8) & 0xFF))
        out.append(UInt8(id & 0xFF))
        out.append(body)
        return out
    }

    public static func decode(_ data: Data) throws -> IAP2ControlMessage {
        guard data.count >= 6 else {
            throw ProtocolError.malformed("iAP2 control message too short")
        }
        let base = data.startIndex
        guard data[base] == 0x40, data[base + 1] == 0x40 else {
            throw ProtocolError.malformed("iAP2 control message start bytes")
        }
        let length = (Int(data[base + 2]) << 8) | Int(data[base + 3])
        guard length == data.count else {
            throw ProtocolError.malformed("iAP2 control message length mismatch")
        }
        let id = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
        let params = try IAP2ControlParam.decodeAll(Data(data[(base + 6)..<data.endIndex]))
        return IAP2ControlMessage(id: id, parameters: params)
    }
}

/// 同机无线 CarPlay 启动消息中的 Wi-Fi 凭证参数（个人热点模式下传 nil）。
public struct IAP2WiFiParameters: Sendable, Equatable {
    public let ssid: String
    public let password: String
    public let channel: UInt8
    /// 可选覆盖 `0x4301` 里的 Wi‑Fi 安全类型（`nil` 时按参考默认：空密码 0、有密码 2）。
    public let securityType: UInt8?

    public init(
        ssid: String, password: String, channel: UInt8 = 36, securityType: UInt8? = nil
    ) throws {
        guard (1...32).contains(ssid.utf8.count), !ssid.contains("\0") else {
            throw ProtocolError.malformed("Wi-Fi SSID invalid")
        }
        let validPassword =
            password.isEmpty || ((8...63).contains(password.utf8.count) && !password.contains("\0"))
        guard validPassword else {
            throw ProtocolError.malformed("Wi-Fi password invalid")
        }
        guard (0...196).contains(channel) else {
            throw ProtocolError.malformed("Wi-Fi channel invalid")
        }
        self.ssid = ssid
        self.password = password
        self.channel = channel
        self.securityType = securityType
    }

    /// 「不带凭据、只请手机来连」的那一次试投往 `0x4301` 的 Wi‑Fi 那一组里填的名称。
    /// 已知系统会忽略该组、不切换 Wi‑Fi 且照常发起连接的写法是名称非空、密码空、安全类型 0
    /// （前提是手机已在车机热点上）；名称留空没有验证先例，不采用。
    /// **只在手机已在这台车机的网段上时发；绝不配上密码发**——带密码的假名字系统会当真，把手机从车机热点上踢下去。
    public static let probeNetworkName = "CastLink"

    /// 那一次试投的 Wi‑Fi 组：`probeNetworkName`、密码空、安全类型 0（回连地址照带 Wi‑Fi 组的规矩是 `127.0.0.1`）。
    /// 造这一次内容源时还要：不自动重关联（`Timings.forSameDevice(autoReassociate: false, …)`）、不给上次报过的
    /// Wi‑Fi 那份记录（`lastReportedWiFi: nil`——跨网段的护栏不拦它，这个名称也不记进网段表）、不先连 Wi‑Fi。
    public static func probe(channel: UInt8 = 36) -> IAP2WiFiParameters? {
        try? IAP2WiFiParameters(ssid: probeNetworkName, password: "", channel: channel, securityType: 0)
    }
}

/// 同机 iAP2 控制消息号与消息构造辅助函数（只含流程结构，不涉认证密码学）。
public enum IAP2AccessoryMessages {
    public static let requestCertificate: UInt16 = 0xAA00
    public static let certificateResponse: UInt16 = 0xAA01
    public static let requestChallenge: UInt16 = 0xAA02
    public static let challengeResponse: UInt16 = 0xAA03
    public static let authenticationFailed: UInt16 = 0xAA04
    public static let authenticationSucceeded: UInt16 = 0xAA05

    public static let startIdentification: UInt16 = 0x1D00
    public static let identificationInformation: UInt16 = 0x1D01
    public static let identificationAccepted: UInt16 = 0x1D02
    public static let identificationRejected: UInt16 = 0x1D03

    public static let carPlayAvailable: UInt16 = 0x4300
    public static let startCarPlaySession: UInt16 = 0x4301

    /// iAP2 初始 SYN 协商载荷（版本 1，窗口 5，最大包长 2000，重传/累计 ACK 参数，控制会话 1）。
    public static let initialSYNPayload = Data([
        1, 5, 8, 0, 7, 0xD0, 0, 0xFA, 3, 3, 1, 0, 1,
    ])

    private static func cStringParam(_ id: UInt16, _ text: String) -> IAP2ControlParam {
        IAP2ControlParam(id: id, value: Data(text.utf8) + Data([0]))
    }

    private static func groupParam(_ id: UInt16, _ children: [IAP2ControlParam]) throws
        -> IAP2ControlParam
    {
        var body = Data()
        for child in children {
            body.append(try child.encoded())
        }
        return IAP2ControlParam(id: id, value: body)
    }

    /// 构造配件识别响应（`0x1D01`），声明本机 Wi-Fi CarPlay 接收组件。
    public static func buildIdentification(name: String, deviceID: String) throws -> IAP2ControlMessage {
        let mac = deviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard mac.count == 6 else {
            throw ProtocolError.malformed("accessory deviceID must be 6-byte MAC")
        }
        var params: [IAP2ControlParam] = [
            cStringParam(0, name),
            // 第 1、2 项（型号与厂商）按参考 CarWithin 保持通用值，避免无理由差异。
            cStringParam(1, "CP-Receiver-1"),
            cStringParam(2, "OEM"),
            cStringParam(3, "SN000001"),
            cStringParam(4, "1.0.0"),
            cStringParam(5, "1.0.0"),
            IAP2ControlParam(id: 6, value: Data([0x43, 0x01])),
            IAP2ControlParam(id: 7, value: Data([0x43, 0x00])),
            IAP2ControlParam(id: 8, value: Data([0x00])),
            IAP2ControlParam(id: 9, value: Data([0x00, 0x00])),
            cStringParam(12, "en"),
            cStringParam(13, "en"),
        ]
        params.append(
            try groupParam(
                16,
                [
                    IAP2ControlParam(id: 0, value: Data([0x00, 0x01])),
                    cStringParam(1, "USBHost"),
                    IAP2ControlParam(id: 2, value: Data()),
                    IAP2ControlParam(id: 3, value: Data([0x01])),
                    IAP2ControlParam(id: 4, value: Data()),
                ]))
        params.append(
            try groupParam(
                17,
                [
                    IAP2ControlParam(id: 0, value: Data([0x00, 0x02])),
                    cStringParam(1, "Bluetooth"),
                    IAP2ControlParam(id: 2, value: Data()),
                    IAP2ControlParam(id: 3, value: Data(mac)),
                ]))
        params.append(
            try groupParam(
                24,
                [
                    IAP2ControlParam(id: 0, value: Data([0x00, 0x03])),
                    cStringParam(1, "WiFiCarPlay"),
                    IAP2ControlParam(id: 2, value: Data()),
                    IAP2ControlParam(id: 4, value: Data()),
                ]))
        return IAP2ControlMessage(id: identificationInformation, parameters: params)
    }

    /// 构造无线 CarPlay 会话启动请求（`0x4301`）；个人热点模式下 `wifi` 传 `nil`。
    public static func buildStartSession(
        address: String, port: UInt16, deviceID: String, wifi: IAP2WiFiParameters? = nil
    ) throws -> IAP2ControlMessage {
        guard !address.isEmpty else {
            throw ProtocolError.malformed("local address is empty")
        }
        let portBytes = Data([0, 0, UInt8((port >> 8) & 0xFF), UInt8(port & 0xFF)])
        var params: [IAP2ControlParam] = [
            try groupParam(0, [cStringParam(0, address)])
        ]
        if let wifi {
            let security: UInt8 = wifi.securityType ?? (wifi.password.isEmpty ? 0 : 2)
            params.append(
                try groupParam(
                    1,
                    [
                        cStringParam(0, wifi.ssid),
                        cStringParam(1, wifi.password),
                        IAP2ControlParam(id: 2, value: Data([wifi.channel])),
                        cStringParam(3, address),
                        IAP2ControlParam(id: 4, value: Data([security])),
                    ]))
        }
        params.append(IAP2ControlParam(id: 2, value: portBytes))
        params.append(cStringParam(3, deviceID))
        params.append(cStringParam(4, ""))
        params.append(cStringParam(5, "509.11"))
        return IAP2ControlMessage(id: startCarPlaySession, parameters: params)
    }
}
