import Foundation

/// 首页标题那一行的摆法。系统自带的大标题里放不进别的东西，所以「投屏」两个大字和紧跟在它右边的「在找车机」的标记
/// 画在列表顶上、跟着内容滚；滚到导航栏底下之后，导航栏中间露出小标题（标记跟在它右边）——和系统的大标题收起来是
/// 同一个样子。手机横放（高度紧）时系统本来就只有小标题，那一行大字不画。
///
/// 规矩：屏上任何时候都看得到标题。那一行大字看不见、或者拿不准看不看得见，小标题就露着——宁可两个都在，不许两个
/// 都不在。
public enum HomeTitleLayout {
    /// 列表顶上那一行大字此刻的情形：界面照它的动静一步一步记着。
    public enum LargeTitleRow: Equatable, Sendable {
        /// 还没听它说过话：刚打开的头一下。
        case notYetSeen
        /// 在列表里画着。`isUnderBar`：它自己量到下沿到没到导航栏底下；还没量到为 nil。
        case onScreen(isUnderBar: Bool?)
        /// 不在了：滚远了被列表收走，或者手机横放不画。
        case gone

        /// 那一行往上报了一回。量到了：在屏上，连同它在不在导航栏底下。量不到（没有人报了）：它不在了——不照上一回
        /// 的算，因为它被列表收走之前不一定来得及报一声「到了导航栏底下」（一甩就过去了）。
        public func afterReport(isUnderBar: Bool?) -> LargeTitleRow {
            isUnderBar.map { .onScreen(isUnderBar: $0) } ?? .gone
        }

        /// 那一行被列表收走了。
        public func afterDisappearing() -> LargeTitleRow { .gone }

        /// 那一行又被列表画出来了。在不在导航栏底下还不知道（它多半是从导航栏底下那一头回来的）：等它自己报、
        /// 等滚动位置说。
        public func afterAppearing() -> LargeTitleRow {
            self == .gone ? .onScreen(isUnderBar: nil) : self
        }

        /// 手机横过来了：那一行不画。转回竖放时它不一定在屏上（列表可能正滚在下面），所以先照「不在」记着，
        /// 等它被画出来、自己报。
        public func afterTurningSideways() -> LargeTitleRow { .gone }
    }

    /// 列表顶上那一行大字滚没滚到导航栏底下，照它自己量到的位置：它的下沿到了导航栏的下沿、再往上，就算。
    /// - Parameters:
    ///   - largeTitleBottom: 那一行大字的下沿（全局坐标）。
    ///   - barBottom: 导航栏的下沿（全局坐标）；还没量到为 nil，照「没有」算。
    public static func largeTitleIsUnderBar(largeTitleBottom: Double, barBottom: Double?) -> Bool {
        guard let barBottom else { return false }
        return largeTitleBottom <= barBottom
    }

    /// 列表从顶上滚过去多远，就算那一行大字看不见了：进去一半就算——字的上半截已经被导航栏切掉、快认不出了。
    /// 不等它整行进去：小标题早露一点、两个标题同时在一下不要紧，中间不能有一段哪个都认不出。`rowHeight` 是那一行
    /// 的高；还没量到为 nil，照平常字号下的高度算。
    public static func largeTitleHidesAfterScrolling(rowHeight: Double?) -> Double {
        max((rowHeight ?? 47) / 2, 8)
    }

    /// 导航栏里的小标题露不露。
    /// - Parameters:
    ///   - isCompactHeight: 手机横放：没有那一行大字，小标题一直露着。
    ///   - largeTitle: 那一行大字此刻的情形。
    ///   - hasScrolledPast: 列表从顶上滚过去的距离到没到 `largeTitleHidesAfterScrolling`（照系统给的滚动位置）。
    ///     到了就露，不管那一行自己怎么说：它自己量的位置在滚动的时候不一定跟得上。
    public static func showsSmallTitle(
        isCompactHeight: Bool, largeTitle: LargeTitleRow, hasScrolledPast: Bool
    ) -> Bool {
        if isCompactHeight || hasScrolledPast { return true }
        switch largeTitle {
        case .notYetSeen:
            // 刚打开：列表在顶上，那一行这就画出来；先露出小标题再收回去会闪一下
            return false
        case .onScreen(let isUnderBar):
            return isUnderBar == true
        case .gone:
            return true
        }
    }

    /// 「在找车机」的标记里一道波纹走到 `progress`（0 刚从中心那个点生出来，1 到最外面）时画多大、多实。
    /// 半径照边长 24 的格子算：从 2 匀速扩到 11；刚生出来的头一小段由淡到实，之后越远越淡、到头淡到没有——
    /// 没有「亮 / 灭」的台阶。
    public static func ripple(at progress: Double) -> (radius: Double, opacity: Double) {
        let p = min(max(progress, 0), 1)
        let radius = 4 * (0.5 + 2.25 * p)
        let opacity =
            p < rippleFadeIn
            ? rippleStrength * p / rippleFadeIn : rippleStrength * (1 - p) / (1 - rippleFadeIn)
        return (radius, opacity)
    }

    /// 钟点（秒）落在一圈里的哪一处（0…1）。照钟点算、不记状态：几时开始画都接得上。
    public static func ripplePhase(at seconds: Double) -> Double {
        let phase = (seconds / ripplePeriod).truncatingRemainder(dividingBy: 1)
        return phase < 0 ? phase + 1 : phase
    }

    /// 一道波纹从生出来到淡没走多久（秒）。
    public static let ripplePeriod: Double = 1.8
    /// 同时在路上的波纹有几道（错开等分的一段）。
    public static let rippleCount = 3
    /// 一道波纹在中心那个点的左右两侧各张开多少度（上下留着空）；到 180 就连成整圈。
    public static let rippleArcSpan: Double = 100
    /// 系统开着「减弱动态效果」时停在哪一刻（一圈里的几分之几）：两道看得清的波纹，第三道刚要淡没。
    public static let rippleStillPhase: Double = 0.3
    private static let rippleFadeIn = 0.14
    private static let rippleStrength = 0.9
}
