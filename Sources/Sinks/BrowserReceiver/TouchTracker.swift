import CastLinkCore
import Foundation

/// 把浏览器每帧上报的**全量触点集合**转成**带相位、按槽位编号的输入事件流**（纯状态机，无 I/O）。
///
/// 浏览器 `{type:'touches', points:[…]}` 每次变化都发完整触点列表。
/// 这里做两件事：
///
/// 1. **触点 id → 槽位**（本类型自己做）。浏览器的触点 id 不是小整数——实测 Chrome 鼠标是 1，触摸从 2 起
///    **每按一次递增**（2、3、4…永不回头）。而内容源一侧要的是「第几根手指」（CarPlay 的 HID 触控只有
///    0、1 两个槽位）。所以给每根按下的手指分配**当前空闲的最小槽位**，抬起后槽位回收：单指永远是 0，
///    第二根同时按下的手指是 1。事件里的 `pointerID` 就是槽位。
/// 2. **相位推导**（began / moved / ended）交给与 CarLife 共用的 `CastLinkCore.TouchSetTracker`：
///    把换成槽位编号后的快照喂给它即可，两条线不各留一套推导逻辑。
public struct TouchTracker: Sendable {
    /// 同时跟踪的触点上限（十指）。满了以后新按下的手指不理会。
    static let maxContacts = 10

    private var core = TouchSetTracker()
    /// 还按着的手指：浏览器触点 id → 槽位。
    private var slots: [Int: Int] = [:]

    public init() {}

    /// 送入一帧触点集合，返回本次应派发的事件：先 ended，再留存手指的 moved，最后新手指的 began
    /// （各自按槽位升序）。同一帧里重复的 id 以最后一个为准。
    public mutating func update(_ points: [BrowserWire.Touch]) -> [InputEvent] {
        var latest: [Int: NormalizedPoint] = [:]
        for point in points {
            latest[point.id] = NormalizedPoint(x: point.x, y: point.y)
        }
        // 分两步喂给相位推导。先只给「留存的手指」：抬起的那些得到 ended、交还槽位。
        // 不能一步到位——同一帧里一根抬起、另一根按下并复用了它的槽位时，一步喂进去会被看成
        // 「同一根手指挪了位置」，把两次触摸连成一次拖动。
        slots = slots.filter { latest[$0.key] != nil }
        var events = core.update(snapshot(of: latest))

        var pressed = false
        for id in latest.keys.sorted() where slots[id] == nil {
            guard let slot = lowestFreeSlot() else { continue }
            slots[id] = slot
            pressed = true
        }
        if pressed { events += core.update(snapshot(of: latest)) }
        return events
    }

    /// 当前有槽位的手指，换成槽位编号后的快照。
    private func snapshot(of latest: [Int: NormalizedPoint]) -> [(id: Int, point: NormalizedPoint)] {
        var out: [(id: Int, point: NormalizedPoint)] = []
        for (id, slot) in slots {
            if let point = latest[id] { out.append((id: slot, point: point)) }
        }
        return out
    }

    /// 连接断开时清空：对所有还按着的手指补发 ended（按槽位升序）。不补的话内容源那边手指就一直按着。
    public mutating func reset() -> [InputEvent] {
        slots = [:]
        return core.reset()
    }

    private func lowestFreeSlot() -> Int? {
        let used = Set(slots.values)
        return (0..<Self.maxContacts).first { !used.contains($0) }
    }
}
