import Foundation

/// 「什么时候听一段低功耗蓝牙」的规矩，只有规矩，不碰蓝牙。
///
/// **一轮一轮地听；一轮里一段接一段，不歇，也没有时间上限**。车机只在上电后的头 3 分钟（或者它的投屏应用界面
/// 在前台时）广播；人上车、车机上电、点开 App 这三件事谁先谁后说不准。只听起头之后的一小段时间的话，App 先开着、
/// 车机后上电（或者后来才把投屏应用切到前台）的那一种就再也听不到，除非把 App 切出去再切回来；段和段之间歇着
/// 的话，车机开始广播之后最坏要晚一个歇的时间才看得到它，人坐在车里干等。所以：
/// - 一轮从「起头」起一直走下去：听 `seconds`（15 秒）一段，听满紧接着起下一段，直到被打断或者没听上。
///   起头是这几件事：App 回到前台、引导走完、投屏结束、网络上找到的车机不见了。
///   还分成一段一段，是因为「整整一段没听到车机」要按段说（车机不广播了，首页那一组要收起来），记录也按段记。
/// - 一轮怎么完的，这里各答各的（App 照着各记一笔，读记录的人看得出「后面为什么没有下一段了」）：没听上
///   （`Finish.roundAbandoned`）、被打断（`Change.stop` / `Change.roundOver`）、一段听满了回来却听不了（`Answer.over`）。
/// - **什么时候听**：没在投、也没在开投；网络上还没找到车机；没有正在听的；（平常）App 在前台活动状态；不在头一次
///   打开的引导页上（头一次听系统会弹「许不许用蓝牙」，不抢在引导前面）；蓝牙帮得上（选的投屏协议是它帮得上的
///   那一种）。
/// - **什么时候停**：开投了、网络上找到车机了、App 离开前台了——正在听的当场停，这一轮也到此为止，不再起下一段
///   （退到后台之后系统本来就不让接着听；连着车机问到一半的更不能挂在那里）。下一次起头马上能听。
///   别的几样听着的时候不成立了（App 不在前台活动状态可也没退到后台、蓝牙帮不上了）不当场停：这一段听满了
///   回来问下一段时这一轮到此为止。
/// - **没听上的**（蓝牙关着、没许可，或者用户还在看系统那个许可框）这一轮也到此为止，不紧接着再试一遍——
///   用户点了允许、App 回到前台的那一下是新的起头。
///
/// **「网络上找到车机了」这一条 App 眼下不报了**（`carFound` 恒为假）：首页那张车机清单要在局域网上已有车机时
/// 接着找别的车机，所以网络上有车机也照听。这一条规矩和它的用例留着没删——真手机那一头的驱动换成 Linux 上也编
/// 的那一份时一起收。下面几段里凡说到「网络上找到车机就停」的，说的是规矩本身，不是 App 现在的做法。
///
/// **耗电和天线上的考虑（都没有在手机上量过）**：只在 App 在前台（屏幕亮着）、没在投、网络上没有车机的时候听，
/// 这几样有一样不成立就当场停；成立着的时候一直在听。不歇、不设上限有两样代价，轻重都是推的：一是电——推的是
/// 屏幕亮着本身比听蓝牙耗电得多；二是蓝牙和 2.4G 的 Wi‑Fi 共用天线，一直听着可能碍着手机找车机的 Wi‑Fi——App
/// 自己去连车机热点是开投的一步，那时这一头已经停了，系统自己去连存过的热点则和听蓝牙同时发生，天线怎么分由
/// 系统排。真机上出了耗电、连 Wi‑Fi 变慢这两种毛病，先回头看这里：段和段之间歇一阵、给一轮设个时间上限是现成的退路。
/// 只听不连，一个字节都不写（预约了探测的那一段除外，那是另一件事）。
public struct BluetoothSurveyPlanner: Sendable, Equatable {
    /// 自动的那一种一段听多少秒。
    public static let seconds = 15

    public enum Change: Sendable, Equatable {
        case none
        /// 正在听的那一段要停掉；这一轮到此为止。
        case stop
        /// 这一轮到此为止，这时正好在两段之间（上一段收场了、下一段还没来问）：没有要停的。和 `stop` 分开是为了
        /// 记录——这时被打断的不记一笔的话，读记录的人只看得到「后面没有下一段了」，不知道为什么。
        case roundOver
        /// 挡着的那件事过去了（投屏结束了、网络上的车机不见了）：等状态落定之后当成一次起头再问 `mayListen`。
        case listenAgain
    }

    public enum Answer: Sendable, Equatable {
        /// 现在听一段。`ticket` 听完时交回 `finished`；`part` 是这一轮的第几段（从 1 起）。
        case listen(ticket: Int, part: Int)
        /// 不听，也不用再来问：等下一次起头。
        case no
        /// 一段听满了回来问下一段，却听不了：这一轮（已经听过至少一段）到此为止。和 `no` 分开是为了记录——
        /// 这一种不记一笔的话，这一轮就悄悄完了。
        case over(Ending)
    }

    /// 一段听满了回来问下一段时，这一轮为什么到此为止。
    public enum Ending: Sendable, Equatable {
        /// 这一刻在投 / 网络上有车机了，而那一头的通知还没到（到了之后答 `Change.none`，不会再记一笔）。
        case cast
        case carFound
        /// App 不在前台活动状态，又没退到后台（下拉通知栏、盖着横幅）：没走 `leftForeground`。
        case notInFront
        case introducing
        /// 蓝牙帮不上了（听着的时候选的投屏协议换成了别的）。
        case notUseful
    }

    /// 一段自己收场之后怎么办。
    public enum Finish: Sendable, Equatable {
        /// 这一段听满了：马上来问下一段（`mayListen(opens: false, …)`）。
        case again
        /// 没听上（蓝牙关着、没许可、许可框还开着）：这一轮不再起下一段，回到前台是新的起头。
        case roundAbandoned
        /// 号对不上——早先被停掉的那一段迟到的收场：不理。
        case stale
    }

    private var listening: Int?
    private var tickets = 0
    private var casting: Bool
    private var carFound = false
    /// 是不是在一轮里：起头那一下起听了就是，直到被打断、没听上、或者一段听满了回来却听不了。在一轮里 App 就
    /// 记过一笔起头（`param=scan`），这一轮完的时候要有一笔收尾和它对上。
    /// 不拿 `part > 0` 当这个：正听着的时候来了新的起头，`part` 从 0 重新数，可前面那一笔起头还悬着。
    private var inRound = false
    /// 最近起听的那一段是这一轮的第几段。
    private var part = 0
    /// 来了新的起头：下一段从第 1 段数。不当场把 `part` 清掉——正听着的那一段还算在原来那一轮里，它被打断时
    /// 收尾那一笔要说原来那一轮听了几段。
    private var renumbers = false

    /// - casting: 建的时候是不是已经在投（连接中也算）。
    public init(casting: Bool) {
        self.casting = casting
    }

    /// 现在能不能听一段。
    ///
    /// - opens: 这一问是不是一次起头。是：条件都成立的话从现在起算新的一轮。不是（一段听满了回来问的）：只在这一轮
    ///   还在时才听；条件不成立了，这一轮到此为止。
    /// - casting: 此刻是不是在投（连接中也算）。
    /// - inFront: App 此刻是不是在前台活动状态。
    /// - introducing: 是不是还在头一次打开的引导页上。
    /// - carFound: 网络上是不是已经找到车机了。
    /// - mustBeInFront: 要不要求在前台（启动参数点名要听的那一次不要求）。
    /// - useful: 蓝牙此刻帮不帮得上（选的投屏协议是不是它帮得上的那一种）。一轮没有时间上限，起头时帮得上、
    ///   听着的时候帮不上了的，不在这里收住就会一直听下去。
    public mutating func mayListen(
        opens: Bool, casting: Bool, inFront: Bool, introducing: Bool = false, carFound: Bool = false,
        mustBeInFront: Bool = true, useful: Bool = true
    ) -> Answer {
        guard !casting, !introducing, !carFound, useful, inFront || !mustBeInFront else {
            guard !opens, listening == nil else { return .no }
            let wasInRound = inRound
            inRound = false
            guard wasInRound else { return .no }
            if casting { return .over(.cast) }
            if carFound { return .over(.carFound) }
            if introducing { return .over(.introducing) }
            return .over(useful ? .notInFront : .notUseful)
        }
        // 起头：从这一段起重新数（正听着的话不另起一段，那一段听满了接下来的算第 1 段）。
        if opens { renumbers = true }
        // 正听着的那一段听满了自己会来问下一段。
        guard listening == nil else { return .no }
        // 不是起头的问法，只接着已经在走的一轮：被打断过、没听上的那一轮不接着走。
        guard opens || inRound else { return .no }
        tickets += 1
        listening = tickets
        part = renumbers ? 1 : part + 1
        renumbers = false
        inRound = true
        return .listen(ticket: tickets, part: part)
    }

    /// 投没投变了（连接中也算在投）。
    public mutating func castingChanged(to casting: Bool) -> Change {
        let was = self.casting
        self.casting = casting
        if casting { return interrupted() }
        return was ? .listenAgain : .none
    }

    /// 网络上找没找到车机变了。
    public mutating func carFoundChanged(to found: Bool) -> Change {
        let was = carFound
        carFound = found
        if found { return interrupted() }
        return was ? .listenAgain : .none
    }

    /// App 离开前台了。这一轮到此为止：正在听的那一段要停掉是 `.stop`；正好在两段之间是 `.roundOver`；
    /// 本来就不在一轮里是 `.none`。
    public mutating func leftForeground() -> Change {
        interrupted()
    }

    /// 这一轮到此为止。
    private mutating func interrupted() -> Change {
        let wasInRound = inRound
        inRound = false
        guard listening != nil else { return wasInRound ? .roundOver : .none }
        listening = nil
        return .stop
    }

    /// 那一段自己收场了。号对不上的（早先被停掉的那一段迟到的收场）不理。
    ///
    /// - listened: 听上了没有。没听上的（蓝牙关着、没许可、状态一直没定下来——用户还在看系统的许可框）这一轮
    ///   不再起下一段：用户点了允许、App 回到前台的那一下是新的起头，马上能听。
    @discardableResult
    public mutating func finished(_ ticket: Int, listened: Bool = true) -> Finish {
        guard listening == ticket else { return .stale }
        listening = nil
        guard listened else {
            inRound = false
            part -= 1
            return .roundAbandoned
        }
        return .again
    }

    public var isListening: Bool { listening != nil }

    /// 这一轮起听过几段：正在听的、被当场停掉的那一段也算，没听上的那一段不算。一轮完了之后还是那一轮的数，
    /// 直到下一轮的头一段起听——收尾那一笔记录带着它（一轮里大多数段不逐笔记，没有它就不知道这一轮听了多久）。
    public var partsThisRound: Int { part }
}
