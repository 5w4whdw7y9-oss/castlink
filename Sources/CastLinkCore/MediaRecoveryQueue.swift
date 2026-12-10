import CastLinkPorts
import Foundation

/// 待发帧队列的纯背压/恢复内核（无 I/O、无时钟，时间由调用方以 `nowNanos` 注入）。
///
/// 积压到一定程度，再把旧帧发出去只会让画面越来越晚，要丢。但增量帧不能挑着丢——少了中间一帧，
/// 后面的都解不出来。所以丢帧只有两种合法的做法：
/// - 队里**有更新的关键帧**：从最新的那个关键帧接上，它前面的全丢。不用向源要任何东西。
/// - 没有：整队清空，进入「等关键帧」，并请源补一个；补来之前不再供帧。
///
/// 触发丢帧的三种情形：
/// - **深度**：帧数到 `maxDepth`（接收端拉取跟不上或停拉）。
/// - **字节**：`maxBytes` 非空时，排着的字节数超过它（内存有上限的环境按字节封顶才封得住）。
/// - **时间**：`maximumFrameAge` 非空时，队头滞留超过它。
///   只在出队时检查。队头如果是关键帧、而且队里没有更新的关键帧，它再旧也照发——它是唯一能解的起点。
///
/// 泛型化是为了让排的东西不一样的几家共用同一套经过测试的策略。现在用它的只有 EasyConn（线级 `Data`）；
/// 原来写的还有屏幕镜像，那条路已经移除。
public struct MediaRecoveryQueue<Element> {
    /// 运行期诊断计数（喂给将来的诊断页，而非散落的字符串日志）。
    public struct Stats: Equatable, Sendable {
        public var droppedByDepth = 0
        public var droppedByBytes = 0
        public var droppedByAge = 0
        /// 向源要关键帧的次数（整队清空、进入等关键帧时加一）。
        public var keyframeRequests = 0
        /// 从队里更新的关键帧接上的次数（丢了帧，但没有向源要关键帧）。
        public var resumedFromQueuedKeyframe = 0
        /// 等关键帧的时候到了又用不上、当场扔掉的增量帧数（触发整队清空的那一帧也算）。它们没进过队，
        /// 不算在上面三种「丢」里。给过队列的每一帧：出去了、还排着、三种丢、这一种，加起来一帧不差。
        public var skippedAwaitingKeyframe = 0
        public init() {}
    }

    fileprivate struct Item {
        let element: Element
        let keyframe: Bool
        let enqueuedNanos: Int64
        let bytes: Int
    }

    private enum Cause {
        case depth, bytes, age
    }

    private let maxDepth: Int
    private let maxBytes: Int?
    private let maximumFrameAgeNanos: Int64?
    private var items: [Item] = []
    private var waitingForKeyframe = false

    public private(set) var stats = Stats()
    /// 排着的字节数（入队时没报大小的帧按 0 算）。
    public private(set) var queuedBytes = 0

    /// - Parameters:
    ///   - maxDepth: 最多排多少帧。
    ///   - maxBytes: 最多排多少字节；`nil` 不限。只有一帧时不受它限制（否则比上限还大的帧永远发不出去）。
    ///   - maximumFrameAge: 队头最多滞留多久；`nil` 不限。
    public init(maxDepth: Int = 8, maxBytes: Int? = nil, maximumFrameAge: TimeSpan? = nil) {
        self.maxDepth = max(1, maxDepth)
        self.maxBytes = maxBytes
        self.maximumFrameAgeNanos = maximumFrameAge?.nanos
    }

    public var depth: Int { items.count }
    /// 队里最旧的一帧是什么时刻入队的（入队时给的 `nowNanos`）；队空着是 nil。
    public var oldestEnqueuedNanos: Int64? { items.first?.enqueuedNanos }
    public var isWaitingForKeyframe: Bool { waitingForKeyframe }

    /// 显式进入「等关键帧」态：丢掉随后的增量帧直到下一个关键帧。
    /// 用于重连补帧——先塞一个独立可解的关键帧，再丢掉引用了缺失参考帧的增量，直到源补新 IDR。
    public mutating func beginWaitingForKeyframe() {
        waitingForKeyframe = true
    }

    /// 入队。返回 `true` 表示这次调用刚把积压整队清空并进入等关键帧状态
    /// （调用方应据此向源请求关键帧）。
    ///
    /// - Parameter bytes: 这一帧的大小，供 `maxBytes` 用；不关心字节上限时不用传。
    @discardableResult
    public mutating func enqueue(
        _ element: Element, keyframe: Bool, bytes: Int = 0, nowNanos: Int64 = 0
    ) -> Bool {
        if waitingForKeyframe {
            guard keyframe else {
                stats.skippedAwaitingKeyframe += 1
                return false
            }
            waitingForKeyframe = false
        }
        if let cause = overflow(adding: bytes) {
            if keyframe {
                // 新来的就是关键帧：前面的都不要了，从它重新开始。
                drop(first: items.count, because: cause)
            } else if !resumeFromNewestKeyframe(because: cause) || overflow(adding: bytes) != nil {
                // 队里没有可以接上的关键帧（或者接上之后仍然放不下）：整队清空，等源补关键帧。
                // 新来的这一帧是增量帧，前面的都没了它也用不上：算作等关键帧时扔掉的第一帧。
                drop(first: items.count, because: cause)
                waitingForKeyframe = true
                stats.keyframeRequests += 1
                stats.skippedAwaitingKeyframe += 1
                return true
            }
        }
        items.append(Item(element: element, keyframe: keyframe, enqueuedNanos: nowNanos, bytes: bytes))
        queuedBytes += bytes
        return false
    }

    /// 出队最旧一帧。启用 `maximumFrameAge` 时先看队头有没有超龄，超龄就按类型说明里的规则丢帧；
    /// 这一轮没有可供的帧返回 `nil`。
    public mutating func dequeue(nowNanos: Int64 = 0) -> Element? {
        dequeueTimed(nowNanos: nowNanos)?.element
    }

    /// 同 `dequeue`，另外返回这一帧在队里等了多久（码率调节据此判断链路跟不跟得上）。
    public mutating func dequeueTimed(nowNanos: Int64 = 0) -> (element: Element, waitedNanos: Int64)? {
        if let maxAge = maximumFrameAgeNanos, let head = items.first, nowNanos - head.enqueuedNanos > maxAge {
            if resumeFromNewestKeyframe(because: .age) {
                // 接上了更新的关键帧，下面照常出队。
            } else if !head.keyframe {
                // 队头是超龄的增量帧，后面又没有关键帧：全都解不出来了。
                drop(first: items.count, because: .age)
                if !waitingForKeyframe {
                    waitingForKeyframe = true
                    stats.keyframeRequests += 1
                }
                return nil
            }
        }
        guard !items.isEmpty else { return nil }
        let item = items.removeFirst()
        queuedBytes -= item.bytes
        return (item.element, nowNanos - item.enqueuedNanos)
    }

    // MARK: - 私有

    /// 再放进一帧 `bytes` 字节会不会超限；超了返回是哪一种上限。
    private func overflow(adding bytes: Int) -> Cause? {
        if items.count >= maxDepth { return .depth }
        if let maxBytes, !items.isEmpty, queuedBytes + bytes > maxBytes { return .bytes }
        return nil
    }

    /// 队里有比队头更新的关键帧时，从最新的那个接上（它前面的全丢）。返回是否接上了。
    private mutating func resumeFromNewestKeyframe(because cause: Cause) -> Bool {
        guard let newest = items.lastIndex(where: \.keyframe), newest > 0 else { return false }
        drop(first: newest, because: cause)
        stats.resumedFromQueuedKeyframe += 1
        return true
    }

    private mutating func drop(first count: Int, because cause: Cause) {
        guard count > 0 else { return }
        queuedBytes -= items.prefix(count).reduce(0) { $0 + $1.bytes }
        items.removeFirst(count)
        switch cause {
        case .depth: stats.droppedByDepth += count
        case .bytes: stats.droppedByBytes += count
        case .age: stats.droppedByAge += count
        }
    }
}

extension MediaRecoveryQueue: Sendable where Element: Sendable {}
extension MediaRecoveryQueue.Item: Sendable where Element: Sendable {}
