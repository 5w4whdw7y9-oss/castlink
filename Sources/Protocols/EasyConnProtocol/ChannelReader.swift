import CastLinkPorts
import Foundation

/// 单通道顺序读取器：缓冲 `Transport.incoming`，按亿连包/定长读取。
/// 单消费者——每个 ChannelReader 同一时刻只能被一个任务使用（可跨任务移交，
/// 如限时等待的子任务），因此标记 @unchecked Sendable。
public final class ChannelReader: @unchecked Sendable {
    private var buffer = Data()
    /// 已消费前缀的游标（相对 buffer.startIndex）。解包/定长读取只推进它，不每次重分配缓冲；
    /// 仅在下次 fill 且已消费量不小于剩余量时压实一次（摊销到每字节 O(1)）。
    private var offset = 0
    private var iterator: AsyncStream<Data>.AsyncIterator

    public init(_ transport: any Transport) {
        self.iterator = transport.incoming.makeAsyncIterator()
    }

    private func fill() async -> Bool {
        guard let chunk = await iterator.next() else { return false }
        if offset > 0, offset >= buffer.count - offset {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
            offset = 0
        }
        buffer.append(chunk)
        return true
    }

    /// 读下一个业务包（16 字节头）；流结束返回 nil。
    public func nextBusiness() async throws -> EasyConnFraming.Packet? {
        try await nextPacket(business: true)
    }

    /// 读下一个控制包（8 字节头）；流结束返回 nil。
    public func nextControl() async throws -> EasyConnFraming.Packet? {
        try await nextPacket(business: false)
    }

    private func nextPacket(business: Bool) async throws -> EasyConnFraming.Packet? {
        while true {
            if let (packet, consumed) = try EasyConnFraming.peek(
                buffer, from: offset, business: business)
            {
                offset += consumed
                return packet
            }
            if !(await fill()) { return nil }
        }
    }

    /// 读恰好 n 字节（用于视频拉帧的「长度前缀 + 帧」）；流结束返回 nil。
    public func readExact(_ n: Int) async -> Data? {
        while buffer.count - offset < n {
            if !(await fill()) { return nil }
        }
        let start = buffer.startIndex + offset
        // 独立拷贝（见 peek 注释）：buffer 会被原地压实/追加，返回值不能与之共享存储。
        let head = buffer.subdata(in: start..<(start + n))
        offset += n
        return head
    }

    /// 丢弃后续全部入站字节，直到流结束才返回——给只关心「这条连接何时断」的一方用。
    public func drainUntilClosed() async {
        buffer.removeAll(keepingCapacity: true)
        offset = 0
        while await iterator.next() != nil {}
    }

    /// 读一帧拉取响应：4 字节小端长度 + 该长度的帧体。
    public func readPulledFrame() async -> Data? {
        guard let lengthBytes = await readExact(4) else { return nil }
        let length = Int(EasyConnFraming.readLE(lengthBytes, 0))
        if length == 0 { return Data() }
        guard length <= EasyConnFraming.maxPayload else { return nil }
        return await readExact(length)
    }

    /// 读一个视频拉帧响应：
    /// 先读 **4 字节外层长度前缀 N**，再读 N 字节帧体，**返回帧体**（不含前缀）。
    /// N 为 0 表示本次无帧，返回空 Data。帧体即 Fubs264 容器，其内部 totalLen 等于 N。
    ///
    /// 仅 USB 路径使用；Wi-Fi 路径用 `readPulledFrame`。目前产品代码里没有调用方。
    public func readFubsPacket() async -> Data? {
        guard let lengthBytes = await readExact(4) else { return nil }
        let length = Int(EasyConnFraming.readLE(lengthBytes, 0))
        if length == 0 { return Data() }
        guard length <= EasyConnFraming.maxPayload else { return nil }
        return await readExact(length)
    }
}
