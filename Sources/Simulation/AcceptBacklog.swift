import CastLinkPorts
import Foundation

/// 监听口的等待队列（相当于内核里接进来、还没被 accept 的那一列）。内存网络的监听口和带故障的监听口都用它。
///
/// 监听口关的时候，还排在这里、没被取走的连接由监听口关掉——真套接字上是内核和适配器做这件事（传输契约
/// 「listener.close() 时没被取走的连接由监听口关掉」）。不关的话那条连接两头都没人管：对面等「关连接」
/// 会一直等下去（在很忙的机器上撞到过：关监听口的那一下正好有一条连接刚交进来）。
///
/// 等待队列：`offer` 放进一条连接，`next` 取走一条（没有就等），`close` 之后 `next` 返回 nil。
/// 等待中的 `next` 响应任务取消（与普通 `AsyncStream` 一样），取消即返回 nil。
final class AcceptBacklog: @unchecked Sendable {
    private typealias Taker = CheckedContinuation<(any Transport)?, Never>
    private let lock = NSLock()
    private var waiting: [any Transport] = []
    private var takers: [(id: Int, taker: Taker)] = []
    private var cancelledBeforeParking: Set<Int> = []
    private var nextID = 0
    private var closed = false

    /// 返回 false 表示监听器已关，这条连接没人要了。
    func offer(_ transport: any Transport) -> Bool {
        let (accepted, taker) = lock.withLock { () -> (Bool, Taker?) in
            if closed { return (false, nil) }
            if takers.isEmpty {
                waiting.append(transport)
                return (true, nil)
            }
            return (true, takers.removeFirst().taker)
        }
        taker?.resume(returning: transport)
        return accepted
    }

    func next() async -> (any Transport)? {
        let id = lock.withLock { () -> Int in
            nextID += 1
            return nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (taker: Taker) in
                let ready = lock.withLock { () -> (any Transport)?? in
                    if cancelledBeforeParking.remove(id) != nil { return .some(nil) }
                    if !waiting.isEmpty { return .some(waiting.removeFirst()) }
                    if closed { return .some(nil) }
                    takers.append((id, taker))
                    return nil
                }
                if let ready { taker.resume(returning: ready) }
            }
        } onCancel: {
            let parked = lock.withLock { () -> Taker? in
                if let index = takers.firstIndex(where: { $0.id == id }) {
                    return takers.remove(at: index).taker
                }
                cancelledBeforeParking.insert(id)
                return nil
            }
            parked?.resume(returning: nil)
        }
    }

    /// 关闭。返回还没被取走的连接；已经关过返回 nil。
    func close() -> [any Transport]? {
        let (left, parked) = lock.withLock { () -> ([any Transport]?, [Taker]) in
            guard !closed else { return (nil, []) }
            closed = true
            defer {
                waiting.removeAll()
                takers.removeAll()
            }
            return (waiting, takers.map(\.taker))
        }
        parked.forEach { $0.resume(returning: nil) }
        return left
    }
}
