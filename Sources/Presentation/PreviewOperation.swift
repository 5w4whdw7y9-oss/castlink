import CastLinkAppCore
import CastLinkCore

/// 在手机的预览上操作车载界面的那一页：从首页卡片预览右上角的「操作」点开，
/// 整屏显示同一幅画面，上面一排「观看 / 操作」、切横竖、「完成」。
///
/// 这里只管这一页此刻是什么样、几时该替用户把还按着的手指放开、几时自己收起。画它的是 `CastLinkAppUI`
/// （`PreviewOperationView`），把触摸换成画面里的位置的是 `PreviewTouchMapper`，送进车载界面的是控制器。
///
/// 几条定下来的规矩：
/// - 卡片里的预览照旧只管显示 / 暂停，不接触摸；要操作就点开这一页（卡片里按钮只有十几点大、和首页的滚动抢手势）。
/// - 这一页里不放「停止投屏」（按偏就停了），也没有暂停：「观看」时轻点画面什么都不做。
/// - 点「完成」回到卡片，预览接着显示。
/// - 预览停了（退到后台、锁屏、连着恢复不过来）或者这一次投屏收场了：这一页跟着收起，不记着「刚才在操作」。
/// - 断了在重连、等网络、在请手机回来时**不收**：断的是车机那一头，内容源多半还在出画面，手机上照样看得到、点得了
///   （控制器照收）；这时收起等于把正在输目的地的人赶回首页。那一会儿画面上写首页那一行的那一句，名字前面的点不是绿的。
public struct PreviewOperation: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        /// 只看：触摸不送进车载界面。
        case watching
        /// 画面上的触摸送进车载界面。
        case operating
    }

    /// 画面按哪个方向摆。和手机此刻怎么拿着无关：用户多半开着方向锁，所以靠按钮切，不靠转手机。
    public enum Orientation: Sendable, Equatable {
        case landscape
        case portrait
    }

    public private(set) var isOpen = false
    public private(set) var mode: Mode = .operating
    /// 头一次点开是横屏（车载界面是宽的，竖着放按钮只有十几点大）；之后留着用户上一次选的，这个进程里一直记着。
    public private(set) var orientation: Orientation = .landscape
    /// 最近一次按下被车机那一头挡掉了（车机屏幕上有人正在操作，同一时刻只让先按下的一头操作）：屏上说一句。
    /// 下一次按下成了、过了 `blockedNoticeSeconds`、不在操作了，都撤掉。
    public private(set) var isBlockedByCar = false

    /// 「车机屏幕正在操作」那一句留多久（计时在 `CastViewModel`）。
    public static let blockedNoticeSeconds = 2.0

    public init() {}

    /// 从卡片预览右上角点「操作」：整屏打开，直接就是「操作」。预览没在播的话由点的那一头先让它播起来。
    public mutating func open() {
        isOpen = true
        mode = .operating
        isBlockedByCar = false
    }

    /// 「观看 / 操作」两段。
    /// - Returns: 要不要替用户把还按着的手指放开（从「操作」切走的那一下）。
    @discardableResult
    public mutating func select(_ mode: Mode) -> Bool {
        guard isOpen, self.mode != mode else { return false }
        let releases = self.mode == .operating
        self.mode = mode
        isBlockedByCar = false
        return releases
    }

    /// 切横竖。画面那一块要转过去，转的那一下手指底下的东西全变了。
    /// - Returns: 要不要把还按着的手指放开（正在操作时）。
    @discardableResult
    public mutating func toggleOrientation() -> Bool {
        guard isOpen else { return false }
        orientation = orientation == .landscape ? .portrait : .landscape
        return mode == .operating
    }

    /// 收起：点了「完成」；预览停了；这一次投屏收场了。没开着就什么都不做。
    /// - Returns: 要不要把还按着的手指放开（收起的那一刻正在操作）。
    @discardableResult
    public mutating func close() -> Bool {
        guard isOpen else { return false }
        let releases = mode == .operating
        isOpen = false
        isBlockedByCar = false
        return releases
    }

    /// 这一次按下没拿到操作权：车机屏幕上有人正按着。
    public mutating func pressRefused() {
        guard isOpen, mode == .operating else { return }
        isBlockedByCar = true
    }

    /// 这一次按下送进去了。
    public mutating func pressAccepted() {
        isBlockedByCar = false
    }

    /// 「车机屏幕正在操作」那一句到点了。
    public mutating func blockedNoticeExpired() {
        isBlockedByCar = false
    }

    /// 此刻画面上的触摸送不送进车载界面：这一页开着、选的是「操作」、预览上正显示着画面（人看不到当前的画面就不该让他点）。
    public func acceptsTouches(hasPicture: Bool) -> Bool {
        isOpen && mode == .operating && hasPicture
    }
}

/// 整屏操作那一页要画的东西。
public struct PreviewOperationScreen: Sendable, Equatable {
    /// 车机的名字。不带分辨率，也不写「操作中」。
    public let title: String
    public let watchTitle: String
    public let operateTitle: String
    public let mode: PreviewOperation.Mode
    public let orientation: PreviewOperation.Orientation
    /// 切方向的那个按钮：写的是点了之后变成什么（横放时写「竖屏」）。
    public let orientationTitle: String
    public let doneTitle: String
    /// 画面那一块上的一句：还没出画时「正在接收画面」；不在出画面时（断了在重连、等网络）首页那一行的那一句；
    /// 按下被车机挡掉时「车机屏幕正在操作」；平时没有。
    public let notice: String?
    /// 此刻在出画面：名字前面的点是绿色的。断了在重连、等网络、在请手机回来时不是。
    public let isLive: Bool
    /// 画面上的触摸此刻送不送进车载界面。
    public let acceptsTouches: Bool
    /// 画面的宽高（像素），只用来定比例；按比例放、不拉伸，放不满的地方留黑。
    public let width: Int
    public let height: Int
    /// 旁白读画面那一块的话。
    public let pictureLabel: String
}

/// 整屏操作那一页怎么摆在屏上：要的方向和手机此刻的方向不一样时，把这一整块（上面那一排 + 画面）转 90°。
///
/// 用户多半开着方向锁，所以横屏不靠转手机：手机竖着拿、要横屏，整块顺时针转 90°——画面的上边落在手机的右边，
/// 人把手机逆时针放倒来看，和系统自己横过来时是同一个朝向（摄像头在左手边）。这样上面那一排里的按钮落在手机
/// 底下那一头，离摄像头最远。手机本来就横着（没开方向锁）时不转；这时要竖屏，整块逆时针转回去。
///
/// **这一页整个摆在安全区里面，转过来也是。** 给进来的宽高是安全区里的（系统替界面让开摄像头、状态栏、底下
/// 横条之后剩下的那一块），这一页的宽高就是它（转了就对调）、中心摆在它的中心，所以上面那一排的每个按钮都在
/// 状态栏和摄像头下面、底下横条上面。再往里只让两样（`padding`）：
/// - 上面那一排离安全区的边再让开 `barMargin`——系统在屏边上、状态栏那一条附近会吃掉点按；
/// - 横放时把画面摆在屏的正中：两头外面系统占的不一样多（摄像头那一头多），少的那一头补到一样多。
///
/// 真机上竖放时那一排落在状态栏和摄像头那一条里，点不到。原来这里要的是
/// 整个屏的宽高和「安全区四边各占多少」，自己把四边让出来；可界面那一头读到的四边全是 0（见
/// `PreviewOperationView`），等于一点没让。现在出不出安全区不靠那四个数：没给、给成 0，只是横放时画面不在屏的
/// 正中。
public struct PreviewStageLayout: Sendable, Equatable {
    public struct Insets: Sendable, Equatable {
        public var top: Double
        public var leading: Double
        public var bottom: Double
        public var trailing: Double

        public init(top: Double = 0, leading: Double = 0, bottom: Double = 0, trailing: Double = 0) {
            self.top = top
            self.leading = leading
            self.bottom = bottom
            self.trailing = trailing
        }
    }

    /// 上面那一排离安全区的边再让开多少。
    public static let barMargin = 8.0
    /// 上面那一排占多高（里面的按钮点按区 44 点，上下居中）。
    public static let barHeight = 56.0

    /// 这一页自己的宽高（转之前的）：横屏时宽的那一边是安全区的长边。
    public let width: Double
    public let height: Double
    /// 顺时针转多少度：0、90（手机竖着、要横屏）、−90（手机横着、要竖屏）。
    public let rotationDegrees: Double
    /// 这一页自己坐标系里，在安全区里面四边各再让开多少。
    public let padding: Insets

    /// - Parameters:
    ///   - safeWidth / safeHeight: 安全区里此刻的宽高（界面坐标）。
    ///   - safeArea: 安全区外面四边系统各占了多少（界面坐标）。只拿来判断界面此刻横着还是竖着、横放时把画面
    ///     摆在屏的正中；全给 0 这一页也不出安全区。
    public init(
        safeWidth: Double, safeHeight: Double, safeArea: Insets = Insets(),
        orientation: PreviewOperation.Orientation
    ) {
        let interfaceIsLandscape =
            safeWidth + safeArea.leading + safeArea.trailing > safeHeight + safeArea.top + safeArea.bottom
        let wantsLandscape = orientation == .landscape
        // 这一页自己坐标系里，四边外面系统各占了多少
        let outside: Insets
        if wantsLandscape == interfaceIsLandscape {
            width = safeWidth
            height = safeHeight
            rotationDegrees = 0
            outside = safeArea
        } else {
            width = safeHeight
            height = safeWidth
            if interfaceIsLandscape {
                // 逆时针转：这一页的上边落在界面的左边
                rotationDegrees = -90
                outside = Insets(
                    top: safeArea.leading, leading: safeArea.bottom, bottom: safeArea.trailing,
                    trailing: safeArea.top)
            } else {
                // 顺时针转：这一页的上边落在界面的右边，左边落在界面的上边（摄像头那一边）
                rotationDegrees = 90
                outside = Insets(
                    top: safeArea.trailing, leading: safeArea.top, bottom: safeArea.leading,
                    trailing: safeArea.bottom)
            }
        }
        var padding = Insets(top: Self.barMargin)
        if wantsLandscape {
            let side = max(outside.leading, outside.trailing)
            padding.leading = side - outside.leading
            padding.trailing = side - outside.trailing
        }
        self.padding = padding
    }
}

extension CastPresentation {
    /// 卡片预览右上角那个「操作」此刻点不点得了：正在出画面时才行。连接中、断了在重连时那一块留着（布局不跳），
    /// 可没有当前的画面，点进去也没东西可操作。已经点开的那一页不看它：断了在重连时留着（见 `PreviewOperation`）。
    public static func canOperatePreview(_ snapshot: CastSnapshot) -> Bool {
        guard let session = snapshot.session, case .streaming = session.phase else { return false }
        return true
    }

    /// 整屏操作那一页。没开着、没有预览那一块（没在投、设置里关了）时为 nil——开着的要收起。
    public func previewOperation(
        _ operation: PreviewOperation, preview: CastPreview?, snapshot: CastSnapshot, hasPicture: Bool
    ) -> PreviewOperationScreen? {
        guard operation.isOpen, let preview, let session = snapshot.session else { return nil }
        let accepts = operation.acceptsTouches(hasPicture: hasPicture)
        let live = Self.canOperatePreview(snapshot)
        let notice: String?
        if !hasPicture {
            notice = copy.previewWaiting
        } else if !live {
            notice = status(of: session).title
        } else if operation.isBlockedByCar, operation.mode == .operating {
            notice = copy.previewBlockedByCar
        } else {
            notice = nil
        }
        return PreviewOperationScreen(
            title: displayName(of: session.peer), watchTitle: copy.previewWatch,
            operateTitle: copy.previewOperate, mode: operation.mode, orientation: operation.orientation,
            orientationTitle: operation.orientation == .landscape
                ? copy.previewPortrait : copy.previewLandscape,
            doneTitle: copy.previewDone, notice: notice, isLive: live, acceptsTouches: accepts,
            width: preview.width, height: preview.height,
            pictureLabel: accepts ? copy.previewOperatingLabel : copy.previewLabel)
    }
}
