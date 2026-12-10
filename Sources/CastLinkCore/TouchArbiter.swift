/// 触控裁决（纯状态机）：**同一时刻只让一头操作**。
///
/// 「一头」是触摸的一个来处：车机屏、手机上的预览、车机浏览器里的某一位观众。各头的手指编号互不相干、会撞号
/// （都从 0 编起），内容源那边认的手指又少（车载界面的触控屏只有 0、1 两个槽）——两头同时按下时若原样合流，
/// 内容源看到的是「同一根手指」在两处来回跳，或者一个谁也没做的两指手势。
///
/// 规矩：先按下的那一头拿到操作权，直到它的手指全部抬起；这期间别的头的触摸不转发。被挡住的那一段手势整段
/// 作废：被挡住的手指到它抬起为止都不转发，而且这一头被挡住的手指全抬起之前，它新按下的也不算——哪怕握着
/// 操作权的那一头这时已经放手。不然内容源只看到这一段手势的后一半（两指捏合，头一指被挡、第二指放行，成了
/// 单指拖动），比不理更糟。要操作，全抬起再按。（被挡着的那根手指自己又报一次按下，算它抬起过再按的：
/// 抬起会丢，丢了不能让这一头从此一直被挡。）
///
/// 一头要是不声不响地没了（预览收起、连接断开），调 `releaseAll`：它握着操作权的话，不替它放开，内容源那边
/// 这几根手指一直按着，操作权也让不出来；它正被挡着的话，那几根手指的抬起不会再来，不销账它下次来永远被挡。
///
/// 只管裁决，不管次序：几头的事件要先排成一个先后（同一把锁、同一个任务）再一条一条问它，放行的照问的
/// 次序送进内容源。
public struct TouchArbiter<Owner: Hashable & Sendable>: Sendable {
    /// 此刻握着操作权的那一头；谁都没按着是 nil。
    public private(set) var owner: Owner?
    /// 操作权持有者当前按着的手指：槽位 → 最后一次报的位置。
    private var held: [Int: NormalizedPoint] = [:]
    /// 被挡住、还没抬起的手指：哪一头的哪几根。握着操作权的那一头不在这里面。
    private var refused: [Owner: Set<Int>] = [:]

    public init() {}

    /// 此刻有没有哪一头按着。
    public var isHolding: Bool { owner != nil }

    /// 这张表是空的：谁都没握着操作权，也没有哪一头还有被挡着没抬起的手指。各头的手指都抬起（或者被放开）
    /// 之后就该是这样——还留着账的那一头，下次来会被挡。
    public var isIdle: Bool { owner == nil && refused.isEmpty }

    /// 这个事件该不该转给内容源。非触控事件一律放行。
    public mutating func admit(_ event: InputEvent, from source: Owner) -> Bool {
        guard case .touch(let touch) = event else { return true }
        switch touch.phase {
        case .began:
            // 被挡着的那根手指又报了一次按下：上一次的抬起没传到，当它抬起过。
            lift(touch.pointerID, of: source)
            if owner == nil, refused[source] == nil { owner = source }
            guard owner == source else {
                refused[source, default: []].insert(touch.pointerID)
                return false
            }
            held[touch.pointerID] = touch.point
            return true
        case .moved:
            guard owner == source, held[touch.pointerID] != nil else { return false }
            held[touch.pointerID] = touch.point
            return true
        case .ended, .cancelled:
            if owner == source, held.removeValue(forKey: touch.pointerID) != nil {
                if held.isEmpty { owner = nil }
                return true
            }
            lift(touch.pointerID, of: source)
            return false
        }
    }

    /// 这一头被挡着的这根手指抬起了：销账。
    private mutating func lift(_ finger: Int, of source: Owner) {
        guard var fingers = refused[source] else { return }
        fingers.remove(finger)
        refused[source] = fingers.isEmpty ? nil : fingers
    }

    /// 这一头不再操作了：它按着的手指各补一个「取消」（位置是各自最后一次报的，槽位从小到大），操作权让出来；
    /// 它被挡着还没抬起的手指也不再等。
    /// 返回要补进内容源的触摸——它们已经算放行过，不要再拿去问 `admit`。这一头没握着操作权时是空的。
    public mutating func releaseAll(from source: Owner) -> [TouchEvent] {
        refused[source] = nil
        guard owner == source else { return [] }
        var cancels: [TouchEvent] = []
        for slot in held.keys.sorted() {
            guard let point = held[slot] else { continue }
            cancels.append(TouchEvent(phase: .cancelled, point: point, pointerID: slot))
        }
        held.removeAll()
        owner = nil
        return cancels
    }
}
