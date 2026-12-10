import CastLinkCore
import Foundation

/// 亿连明文封包/解包（纯函数式，无 I/O）。
/// 字节序：小端。两类帧——业务包(16 字节头) / 控制包(8 字节头)。
public enum EasyConnFraming {
    public static let maxPayload = 4 * 1024 * 1024

    public struct Packet: Equatable, Sendable {
        public let command: UInt32
        public let body: Data
        public let extra: UInt32
        public init(command: UInt32, body: Data = Data(), extra: UInt32 = 0) {
            self.command = command
            self.body = body
            self.extra = extra
        }
    }

    // MARK: - 小端读写

    /// 把 `value` 的低 `count` 字节按小端写出。
    public static func le(_ value: UInt32, _ count: Int = 4) -> Data {
        var data = Data(capacity: count)
        appendLE(&data, value, count)
        return data
    }

    /// 把 `value` 的低 `count` 字节按小端追加进 `data`（无中间数组/拼接分配）。
    @inline(__always)
    static func appendLE(_ data: inout Data, _ value: UInt32, _ count: Int) {
        for i in 0..<count { data.append(UInt8(truncatingIfNeeded: value >> (i * 8))) }
    }

    /// 从 `data` 的 `offset` 处按小端读 `count` 字节（相对 startIndex）。
    public static func readLE(_ data: Data, _ offset: Int, _ count: Int = 4) -> UInt32 {
        let base = data.startIndex + offset
        return (0..<count).reduce(UInt32(0)) { $0 | UInt32(data[base + $1]) << ($1 * 8) }
    }

    // MARK: - 封包

    /// 业务包：command(4) + size=len+16(4) + (command^size)(4) + extra(4) + body。
    /// 一次分配、按序追加（避免 5 段 Data 反复 `+` 拼接，每包都在热路径上）。
    public static func business(_ command: UInt32, _ body: Data = Data(), extra: UInt32 = 0) -> Data {
        let size = UInt32(body.count + 16)
        var packet = Data(capacity: 16 + body.count)
        appendLE(&packet, command, 4)
        appendLE(&packet, size, 4)
        appendLE(&packet, command ^ size, 4)
        appendLE(&packet, extra, 4)
        packet.append(body)
        return packet
    }

    /// 视频拉帧响应的线级封帧：4 字节小端长度前缀 + 帧体。
    ///
    /// 车机接收时**先读 4 字节长度 N、再读 N 字节帧体**——长度前缀是独立于帧体的一道外层字段。
    /// 参考工程 DashCast 的手机端也是 `little(UInt32(frame.count)) + frame`。
    /// Wi-Fi 上帧体是裸 Annex-B（`EasyConnMirrorVideo`）；数据线路径帧体才是 Fubs264 容器，其内部 totalLen 恰好等于 N。
    /// 一次分配、按序追加：帧体只复制这一次。
    public static func pullFrame(_ body: Data) -> Data {
        var packet = Data(capacity: 4 + body.count)
        appendLE(&packet, UInt32(truncatingIfNeeded: body.count), 4)
        packet.append(body)
        return packet
    }

    /// 控制/投屏包：command(2) + size(2) + 0(4) + body。
    public static func control(_ command: UInt32, _ body: Data = Data()) -> Data {
        var packet = Data(capacity: 8 + body.count)
        appendLE(&packet, command, 2)
        appendLE(&packet, UInt32(body.count), 2)
        appendLE(&packet, 0, 4)
        packet.append(body)
        return packet
    }

    // MARK: - 增量解析

    /// 从缓冲增量取出一个包；不足一个完整包返回 nil（不消费缓冲）。
    /// 坏包头抛 `ProtocolError.malformed`。
    public static func next(_ buffer: inout Data, business: Bool) throws -> Packet? {
        guard let (packet, consumed) = try peek(buffer, from: 0, business: business) else {
            return nil
        }
        buffer = Data(buffer.dropFirst(consumed))
        return packet
    }

    /// 非消费式解析：从 `buffer` 的 `offset`（相对 startIndex）处尝试解出一个包，
    /// 返回包与其占用字节数；不足一个完整包返回 nil，坏包头抛错。
    /// 供游标式读取器复用（不每包重分配缓冲）。
    public static func peek(_ buffer: Data, from offset: Int, business: Bool) throws
        -> (packet: Packet, consumed: Int)?
    {
        let header = business ? 16 : 8
        let available = buffer.count - offset
        guard available >= header else { return nil }
        let command = readLE(buffer, offset, business ? 4 : 2)
        let size: Int
        let extra: UInt32
        if business {
            let total = readLE(buffer, offset + 4)
            guard total >= 16, total <= UInt32(maxPayload + 16),
                readLE(buffer, offset + 8) == command ^ total
            else {
                throw ProtocolError.malformed("亿连业务包头校验失败")
            }
            extra = readLE(buffer, offset + 12)
            size = Int(total) - 16
        } else {
            // 控制包头的后 4 字节：车机在 0x70、0x72 里回写手机在 0x10011 里报的 `token`。
            // 本端报 0，因此通常读到 0；原样透传不做零值校验，避免非 0 token 时误判坏包。
            extra = readLE(buffer, offset + 4)
            size = Int(readLE(buffer, offset + 2, 2))
        }
        guard available >= header + size else { return nil }
        let bodyStart = buffer.startIndex + offset + header
        // 必须是独立拷贝：游标式读取器会原地改写 buffer（压实/追加），body 要随包存活，
        // 不能与 buffer 共享 CoW 存储（subdata 保证返回全新副本、0 基址）。
        let body = buffer.subdata(in: bodyStart..<(bodyStart + size))
        return (Packet(command: command, body: body, extra: extra), header + size)
    }
}
