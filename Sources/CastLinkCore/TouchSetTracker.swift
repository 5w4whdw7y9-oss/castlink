import Foundation

/// 把「全量触点集合」的逐次快照转成带相位、带手指编号的触控事件流（纯状态机，无 I/O）。
///
/// 有些协议（浏览器接收端、CarLife）每次变化都上报当前**全部**触点；统一输入模型要的是
/// 每根手指各自的 began / moved / ended。对比前后两次快照即可推导：
/// 新增 id → began；消失 id → ended（落在它最后的位置）；留存且坐标变 → moved。
public struct TouchSetTracker: Sendable {
    private var previous: [Int: NormalizedPoint] = [:]

    public init() {}

    /// 送入一次快照，返回应派发的事件（先 ended，再按 id 升序的 began/moved）。
    /// 同一快照里重复的 id 以最后一个为准。
    public mutating func update(_ points: [(id: Int, point: NormalizedPoint)]) -> [InputEvent] {
        var current: [Int: NormalizedPoint] = [:]
        for entry in points { current[entry.id] = entry.point }

        var events: [InputEvent] = []
        for id in previous.keys.sorted() where current[id] == nil {
            if let point = previous[id] {
                events.append(.touch(TouchEvent(phase: .ended, point: point, pointerID: id)))
            }
        }
        for id in current.keys.sorted() {
            guard let point = current[id] else { continue }
            if let old = previous[id] {
                if old != point {
                    events.append(.touch(TouchEvent(phase: .moved, point: point, pointerID: id)))
                }
            } else {
                events.append(.touch(TouchEvent(phase: .began, point: point, pointerID: id)))
            }
        }
        previous = current
        return events
    }

    /// 连接断开/会话结束时清空：对所有仍按着的手指补发 ended，避免对端残留「粘住」的触点。
    public mutating func reset() -> [InputEvent] {
        update([])
    }
}
