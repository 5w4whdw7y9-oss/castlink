/// 按号排队：东西各领了一个号（从 0 起，一个不跳），到的先后不一定照号；这里照号的次序一个不落地交出去。
///
/// 用在「号在锁里领、东西出了锁才送」的地方：两头同时送的时候后领号的可能先到，先到的要等前面的。
struct InNumberOrder<Element> {
    private var next = 0
    private var early: [Int: Element] = [:]

    /// 到了一个。返回这一下轮得到的那几个（照号的次序）；前面的号还没到的话什么都不返回，先存着。
    mutating func arrived(_ number: Int, _ element: Element) -> [Element] {
        early[number] = element
        var ready: [Element] = []
        while let element = early.removeValue(forKey: next) {
            ready.append(element)
            next += 1
        }
        return ready
    }
}
