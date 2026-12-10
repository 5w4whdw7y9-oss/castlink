import Foundation

/// WebSocket 协议违例，各自对应一个关闭码（RFC 6455 §7.4.1）。
public enum WebSocketError: Error, Equatable, Sendable {
    /// 帧/握手不合协议 → 1002。
    case protocolViolation(String)
    /// 帧或消息超过上限 → 1009。
    case messageTooBig
    /// 文本消息不是合法 UTF-8 → 1007。
    case invalidPayload

    public var closeCode: UInt16 {
        switch self {
        case .protocolViolation: return 1002
        case .messageTooBig: return 1009
        case .invalidPayload: return 1007
        }
    }
}

/// 一个 WebSocket 帧（RFC 6455 §5.2）。纯数据 + 编码，无 I/O。
public struct WebSocketFrame: Equatable, Sendable {
    public enum Opcode: UInt8, Sendable {
        case continuation = 0x0
        case text = 0x1
        case binary = 0x2
        case close = 0x8
        case ping = 0x9
        case pong = 0xA

        /// 控制帧：操作码最高位为 1（§5.5）。
        public var isControl: Bool { rawValue & 0x8 != 0 }
    }

    public var fin: Bool
    public var opcode: Opcode
    public var payload: Data

    public init(fin: Bool = true, opcode: Opcode, payload: Data = Data()) {
        self.fin = fin
        self.opcode = opcode
        self.payload = payload
    }

    /// 关闭帧：2 字节大端状态码 + UTF-8 原因（§5.5.1）。
    public static func close(code: UInt16, reason: String = "") -> WebSocketFrame {
        var payload = Data([UInt8(code >> 8), UInt8(code & 0xFF)])
        payload.append(contentsOf: Data(reason.utf8).prefix(123))  // 控制帧负载上限 125
        return WebSocketFrame(opcode: .close, payload: payload)
    }

    /// 编码成线上字节。服务端发出的帧**不得**掩码（`maskKey == nil`）；
    /// 客户端发出的帧**必须**掩码（给 4 字节 `maskKey`）（§5.1）。
    public func encoded(maskKey: [UInt8]? = nil) -> Data {
        let length = payload.count
        var out = Data()
        out.reserveCapacity(length + 14)
        out.append((fin ? 0x80 : 0x00) | opcode.rawValue)
        let maskBit: UInt8 = maskKey == nil ? 0x00 : 0x80
        if length <= 125 {
            out.append(maskBit | UInt8(length))
        } else if length <= 0xFFFF {
            out.append(maskBit | 126)
            out.append(UInt8(length >> 8))
            out.append(UInt8(length & 0xFF))
        } else {
            out.append(maskBit | 127)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((UInt64(length) >> UInt64(shift)) & 0xFF))
            }
        }
        guard let maskKey, maskKey.count == 4 else {
            out.append(payload)
            return out
        }
        out.append(contentsOf: maskKey)
        var index = 0
        for byte in payload {
            out.append(byte ^ maskKey[index & 3])
            index += 1
        }
        return out
    }
}

/// 增量帧解码器：喂入任意切块的字节，逐帧取出。
public struct WebSocketFrameDecoder: Sendable {
    /// 本端角色决定入站帧的掩码要求（§5.1）：服务端收到的必须带掩码，客户端收到的必须不带。
    public enum Role: Sendable {
        case server
        case client
    }

    public let role: Role
    public let maxPayload: Int
    private var buffer = Data()
    /// `buffer` 里已经取走的字节数。取一帧只挪这个游标，不搬数据——否则一个数据块里塞满小帧时，
    /// 每取一帧都把剩余部分整体拷一遍，总代价是平方级的（对端只用很小的流量就能占满一个核）。
    private var consumed = 0

    public init(role: Role, maxPayload: Int = 1 << 20) {
        self.role = role
        self.maxPayload = maxPayload
    }

    public mutating func append(_ data: Data) {
        if consumed == buffer.count {
            buffer = data
            consumed = 0
            return
        }
        if consumed > 0 {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed))
            consumed = 0
        }
        buffer.append(data)
    }

    /// 取下一帧。数据不够返回 nil（等更多字节）；协议违例抛 `WebSocketError`（此后不应再用本解码器）。
    public mutating func next() throws -> WebSocketFrame? {
        let available = buffer.count - consumed
        guard available >= 2 else { return nil }
        let base = buffer.startIndex + consumed
        let first = buffer[base]
        let second = buffer[base + 1]
        guard first & 0x70 == 0 else {
            throw WebSocketError.protocolViolation("RSV 位非零（未协商任何扩展）")
        }
        guard let opcode = WebSocketFrame.Opcode(rawValue: first & 0x0F) else {
            throw WebSocketError.protocolViolation("未知操作码 \(first & 0x0F)")
        }
        let fin = first & 0x80 != 0
        let masked = second & 0x80 != 0
        switch role {
        case .server where !masked:
            throw WebSocketError.protocolViolation("客户端帧未掩码")
        case .client where masked:
            throw WebSocketError.protocolViolation("服务端帧带了掩码")
        default:
            break
        }

        var headerSize = 2
        var length = Int(second & 0x7F)
        if length == 126 {
            guard available >= 4 else { return nil }
            length = (Int(buffer[base + 2]) << 8) | Int(buffer[base + 3])
            headerSize = 4
        } else if length == 127 {
            guard available >= 10 else { return nil }
            var wide: UInt64 = 0
            for offset in 2..<10 { wide = (wide << 8) | UInt64(buffer[base + offset]) }
            guard wide & (1 << 63) == 0 else {
                throw WebSocketError.protocolViolation("64 位长度最高位必须为 0")
            }
            guard wide <= UInt64(maxPayload) else { throw WebSocketError.messageTooBig }
            length = Int(wide)
            headerSize = 10
        }
        if opcode.isControl {
            guard fin else { throw WebSocketError.protocolViolation("控制帧不可分片") }
            guard length <= 125 else { throw WebSocketError.protocolViolation("控制帧负载超过 125 字节") }
        }
        guard length <= maxPayload else { throw WebSocketError.messageTooBig }

        let maskSize = masked ? 4 : 0
        let total = headerSize + maskSize + length
        guard available >= total else { return nil }

        let payloadStart = base + headerSize + maskSize
        var payload = Data(buffer[payloadStart..<(payloadStart + length)])
        if masked {
            let key = [UInt8](buffer[(base + headerSize)..<(base + headerSize + 4)])
            payload.withUnsafeMutableBytes { raw in
                for index in 0..<raw.count { raw[index] ^= key[index & 3] }
            }
        }
        consumed += total
        return WebSocketFrame(fin: fin, opcode: opcode, payload: payload)
    }
}

/// 把帧序列组装成消息：处理分片（§5.4）、控制帧穿插、关闭码与 UTF-8 校验。
public struct WebSocketMessageAssembler: Sendable {
    public enum Event: Equatable, Sendable {
        /// 完整文本消息（已校验为合法 UTF-8）。
        case text(Data)
        case binary(Data)
        case ping(Data)
        case pong(Data)
        /// 对端发起/确认关闭。`code == nil` 表示关闭帧没带状态码。
        case close(code: UInt16?, reason: String)
    }

    public let maxMessage: Int
    private var partial: Data?
    private var partialIsText = false

    public init(maxMessage: Int = 4 << 20) {
        self.maxMessage = maxMessage
    }

    /// 接受一帧；凑成完整消息或遇到控制帧时返回事件，否则返回 nil。
    public mutating func accept(_ frame: WebSocketFrame) throws -> Event? {
        switch frame.opcode {
        case .ping:
            return .ping(frame.payload)
        case .pong:
            return .pong(frame.payload)
        case .close:
            return try Self.closeEvent(frame.payload)
        case .text, .binary:
            guard partial == nil else {
                throw WebSocketError.protocolViolation("上一条分片消息未结束就来了新消息")
            }
            guard frame.payload.count <= maxMessage else { throw WebSocketError.messageTooBig }
            if frame.fin { return try Self.message(frame.payload, isText: frame.opcode == .text) }
            partial = frame.payload
            partialIsText = frame.opcode == .text
            return nil
        case .continuation:
            guard let soFar = partial?.count else {
                throw WebSocketError.protocolViolation("没有进行中的消息却收到续帧")
            }
            guard soFar + frame.payload.count <= maxMessage else { throw WebSocketError.messageTooBig }
            partial?.append(frame.payload)  // 就地追加：不能每来一个续帧就把已收的部分拷一遍
            guard frame.fin, let data = partial else { return nil }
            partial = nil
            return try Self.message(data, isText: partialIsText)
        }
    }

    private static func message(_ data: Data, isText: Bool) throws -> Event {
        guard isText else { return .binary(data) }
        guard String(data: data, encoding: .utf8) != nil else { throw WebSocketError.invalidPayload }
        return .text(data)
    }

    private static func closeEvent(_ payload: Data) throws -> Event {
        if payload.isEmpty { return .close(code: nil, reason: "") }
        guard payload.count >= 2 else {
            throw WebSocketError.protocolViolation("关闭帧负载只有 1 字节")
        }
        let code = (UInt16(payload[payload.startIndex]) << 8) | UInt16(payload[payload.startIndex + 1])
        // §7.4：1004/1005/1006/1015 是保留码，不得出现在线上；1000 以下与 5000 以上无定义。
        let reserved: Set<UInt16> = [1004, 1005, 1006, 1015]
        guard (1000..<5000).contains(code), !reserved.contains(code) else {
            throw WebSocketError.protocolViolation("关闭码非法：\(code)")
        }
        guard let reason = String(data: payload.dropFirst(2), encoding: .utf8) else {
            throw WebSocketError.invalidPayload
        }
        return .close(code: code, reason: reason)
    }
}
