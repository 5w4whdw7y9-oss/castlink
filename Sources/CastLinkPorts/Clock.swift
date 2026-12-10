import Foundation

/// 单调时间点（相对某个起点的纳秒数），不依赖墙钟。
public struct Instant: Comparable, Hashable, Sendable {
    public let nanos: Int64
    public init(nanos: Int64) { self.nanos = nanos }
    public static func < (a: Instant, b: Instant) -> Bool { a.nanos < b.nanos }
}

extension Instant {
    public func adding(_ d: TimeSpan) -> Instant { Instant(nanos: nanos &+ d.nanos) }
}

/// 时长（纳秒）。命名避开标准库 `Duration`，防止跨模块歧义。
public struct TimeSpan: Comparable, Hashable, Sendable {
    public let nanos: Int64
    public init(nanos: Int64) { self.nanos = nanos }
    public static func milliseconds(_ ms: Int64) -> TimeSpan { TimeSpan(nanos: ms &* 1_000_000) }
    public static func seconds(_ s: Int64) -> TimeSpan { TimeSpan(nanos: s &* 1_000_000_000) }
    public static func < (a: TimeSpan, b: TimeSpan) -> Bool { a.nanos < b.nanos }
}

/// 取消句柄：调用 `cancel()` 撤销一个已排期的任务。
/// 命名避开 `Combine.Cancellable`。
public protocol CancelToken: Sendable {
    func cancel()
}

/// 时间抽象：真实实现用系统单调时钟；仿真实现用可推进的虚拟时间。
/// 命名避开标准库 `Clock` 协议。内核/插件只依赖它，让超时/重连/心跳在测试里确定性可控。
public protocol TimeSource: Sendable {
    func now() -> Instant
    /// 在指定时长后回调（一次）。返回可取消句柄。
    func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken
}
