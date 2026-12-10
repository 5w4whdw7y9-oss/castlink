import CastLinkPorts
import Foundation

/// 单条通道的串行发送器：同一条 TCP 通道上任一时刻只有一个 `send` 在途。
///
/// `CarLifeSinkSession` 有几个并发写同一通道的来源——媒体 `send(_:)`（视频走通道 2）、各通道读循环产出的
/// 状态机回包（协商也可能走通道 2）、定时的心跳。`await transport.send` 是非隔离 async，两次并发的 send
/// 各自跳到线程池上执行、谁先上线不定，增量帧乱序即车机花屏。这里把每条通道的写入
/// 排成 FIFO，`pumping` 标志保证不重入；写失败立即上报，让会话标记掉线、触发重连。
actor CarLifeChannelWriter {
    private let transport: any Transport
    private let onFailure: @Sendable () -> Void
    private var queue: [Data] = []
    private var pumping = false
    private var broken = false
    /// 已入队、还没写完的字节数（含正在写的那一条）。视频通道上它超过界限时，会话跳到下一个关键帧。
    private(set) var pendingBytes = 0

    init(transport: any Transport, onFailure: @escaping @Sendable () -> Void) {
        self.transport = transport
        self.onFailure = onFailure
    }

    /// 入队一条线级消息并按序发出。已有一轮在发时入队即返回，由在发的那一轮接着发。
    func enqueue(_ data: Data) async {
        guard !broken else { return }
        queue.append(data)
        pendingBytes += data.count
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        while !queue.isEmpty {
            let next = queue.removeFirst()
            do {
                try await transport.send(next)
                pendingBytes -= next.count
            } catch {
                broken = true
                queue.removeAll()
                pendingBytes = 0
                onFailure()
                return
            }
        }
    }
}
