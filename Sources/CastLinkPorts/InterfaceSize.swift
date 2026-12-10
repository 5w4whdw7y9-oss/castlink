import Foundation

/// 用户给一台接收端配的「屏幕 DPI」：一条规则，不是一个毫米数。没选过（nil）是「自动」。
///
/// 车载界面是手机画的。我们按屏幕要像素，再告诉手机这块屏有多大（毫米）；手机拿像素和毫米——也就是屏幕每英寸
/// 多少像素——决定用几倍图、图标画多大（真机日志：1904×672 报宽 200 毫米是 3 倍图、图标大；报 358 毫米是 2 倍图、
/// 图标是前者的 0.71、一屏多放一列）。怎么画、缩不缩是手机的事，我们不管、也不评价。
/// 存的是每英寸像素数，毫米在知道像素的那一刻由 `InterfaceSizing` 现算。
public enum InterfaceSizeChoice: Sendable, Equatable, Codable {
    /// 直接报这么多毫米宽（可以带小数）。调试参数在用，界面不显示。
    case physicalWidth(millimeters: Double)
    /// 屏幕每英寸多少像素。数越小，手机把这块屏当得越大：图标越小、一屏放得越多。
    case dotsPerInch(Double)
}

/// 某个像素尺寸上，按一个选择算出来的结果。
public struct InterfaceSizeResolution: Sendable, Equatable {
    /// 报给手机的屏幕物理宽度（毫米）。
    public let physicalWidthMM: Double
    /// 报给手机的屏幕物理高度（毫米）。nil 是算法不单独定：内容源按像素的宽高比自己折。
    public let physicalHeightMM: Double?
    /// 手机会按多大的画布画界面；没有实测依据、算不出来时为 nil。
    public let canvasWidth: Int?
    public let canvasHeight: Int?
    /// 用户直接填的毫米不在手机认的范围里、没有用上时，这里是他填的那个数（这时上面几样是按没选过算的）。
    public let rejectedPhysicalWidthMM: Double?
    /// 存着的每英寸像素数在这块屏上折出来的毫米手机不认、没有用上时，这里是存着的那个数（上面几样是按
    /// 「自动」算的）。界面填的时候已经拿 `InterfaceSizing.accepts(dotsPerInch:width:height:)` 拦过，走到这里
    /// 的是「存的时候还不知道像素」或者「换了一块屏」。
    public let rejectedDotsPerInch: Double?

    public init(
        physicalWidthMM: Double, physicalHeightMM: Double? = nil, canvasWidth: Int? = nil,
        canvasHeight: Int? = nil, rejectedPhysicalWidthMM: Double? = nil,
        rejectedDotsPerInch: Double? = nil
    ) {
        self.physicalWidthMM = physicalWidthMM
        self.physicalHeightMM = physicalHeightMM
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        self.rejectedPhysicalWidthMM = rejectedPhysicalWidthMM
        self.rejectedDotsPerInch = rejectedDotsPerInch
    }

    /// 画布到编码像素放大（大于 1）或缩小（小于 1）多少倍，按宽算；不知道画布时为 nil。
    public func scale(toPixelWidth width: Int) -> Double? {
        guard let canvasWidth, canvasWidth > 0 else { return nil }
        return Double(width) / Double(canvasWidth)
    }

    /// 画布和像素一个不差（手机不缩放）。差一个像素也不算；不知道画布时为 false。
    public func isPixelExact(width: Int, height: Int) -> Bool {
        canvasWidth == width && canvasHeight == height
    }
}

/// 「屏幕 DPI」的算法，全工程只此一处：展示层问它某块屏上能填多少、「自动」是多少，控制器在知道像素的那一刻
/// 问它该报多少毫米，内容源照着报。
///
/// 做法：像素按屏幕要；用户配的是屏幕每英寸多少像素，按当时的像素折成毫米原样报给手机；
/// 手机拿它用几倍图、怎么画，不归我们管。「自动」取手机正好按像素直接画的那个密度，见 `automatic`。
public enum InterfaceSizing {
    /// 像素不成立、什么都算不了时报的宽度；内容源自己没人告诉它时报的也是这个数。
    public static let defaultPhysicalWidthMM: Double = 200

    /// 一英寸的毫米数。
    public static let millimetersPerInch: Double = 25.4

    /// 像素的边长最多认这么多：再大的不是屏幕，算范围时也免得溢出。
    static let maxPixels = 100_000

    /// 手机认的物理尺寸上限（毫米）：宽或高超过它，手机当没报物理尺寸。下限是「大于 1」。这个范围我们
    /// 没验过，只用来拦输入、给自动值封顶。
    public static let maxPhysicalMM: Double = 500

    /// 物理宽高比和像素宽高比最多差这么多（1%）：差得多了手机把像素当成不是正方形的，再拉伸一次。
    public static let squarePixelTolerance: Double = 0.01

    /// 这个像素尺寸上，直接报这么多毫米宽行不行：宽和按像素宽高比折出来的高都要大于 1、不超过
    /// `maxPhysicalMM`。不是数的不行。
    public static func accepts(physicalWidthMM millimeters: Double, width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        let tall = squarePixelHeightMM(forWidthMM: millimeters, width: width, height: height)
        return millimeters > 1 && millimeters <= maxPhysicalMM && tall > 1 && tall <= maxPhysicalMM
    }

    /// 让像素正好是正方形的物理高度：宽 × 像素高 ÷ 像素宽，不取整。
    public static func squarePixelHeightMM(forWidthMM millimeters: Double, width: Int, height: Int) -> Double
    {
        millimeters * Double(height) / Double(width)
    }

    /// 这一对物理尺寸配这个像素尺寸，手机会不会还把像素当成正方形的（两个宽高比差在
    /// `squarePixelTolerance` 以内）。单独定高度的值都要过这一条。
    public static func keepsPixelsSquare(
        physicalWidthMM: Double, physicalHeightMM: Double, width: Int, height: Int
    ) -> Bool {
        guard width > 0, height > 0, physicalWidthMM > 0, physicalHeightMM > 0 else { return false }
        let ratio = (physicalWidthMM / physicalHeightMM) / (Double(width) / Double(height))
        return abs(ratio - 1) <= squarePixelTolerance
    }

    // MARK: 每英寸像素数

    /// 这个像素宽配这个密度，折成报给手机的整数毫米宽：像素宽 × 25.4 ÷ 密度，四舍五入（手机只认整数毫米）。
    /// 像素宽或密度不是正数时为 nil。
    public static func physicalWidthMM(forDotsPerInch dotsPerInch: Double, width: Int) -> Double? {
        guard width > 0, dotsPerInch.isFinite, dotsPerInch > 0 else { return nil }
        return (Double(width) * millimetersPerInch / dotsPerInch).rounded()
    }

    /// 能填的密度的上限。只按「毫米大于 1」折，上限是上万，没有意义，统一封在这里。
    public static let maxDotsPerInch: Double = 600

    /// 还不知道这台接收端的像素时（没投过的车机）界面收的范围：宽松的一个固定范围。到开始投屏那一刻这块屏
    /// 用不了，`resolve` 按「自动」算、带 `rejectedDotsPerInch`。
    public static let dotsPerInchRangeWithoutPixels: ClosedRange<Int> = 50...600

    /// 这块屏上这个密度能不能填：不超过 `maxDotsPerInch`；折成整数毫米之后，宽和按像素比例折的高（也取整）
    /// 都大于 1、不超过 `maxPhysicalMM`。界面拿它决定收不收用户填的数。
    public static func accepts(dotsPerInch: Double, width: Int, height: Int) -> Bool {
        // 没有像素高的不用另拦：折出来的高是 0，过不了下面「大于 1」。
        guard dotsPerInch <= maxDotsPerInch,
            let wide = physicalWidthMM(forDotsPerInch: dotsPerInch, width: width)
        else { return false }
        let tall = squarePixelHeightMM(forWidthMM: wide, width: width, height: height).rounded()
        return wide > 1 && wide <= maxPhysicalMM && tall > 1 && tall <= maxPhysicalMM
    }

    /// 这块屏上能填的整数密度，从最小到最大（1904×672 是 97…600）。像素不成立、或者一个整数都填不了的（长宽差
    /// 几百倍的屏、宽过一万像素的屏）为 nil。
    ///
    /// 密度越大毫米越小，所以「不超过上限」从某个数往上都成立、「取整后还大于 1」到某个数为止都成立：两头各
    /// 折半找一次，上头再封到 `maxDotsPerInch`。
    public static func dotsPerInchRange(width: Int, height: Int) -> ClosedRange<Int>? {
        // 像素要是正数：不然下面找上头的那一遍一个都不成立、却停在 1 上（很窄又没有高的会被当成「1…1」），
        // 负得厉害的还会在算起点时溢出。
        guard width > 0, height > 0, max(width, height) <= maxPixels else { return nil }
        func size(_ density: Int) -> (wide: Double, tall: Double) {
            let wide = (Double(width) * millimetersPerInch / Double(density)).rounded()
            return (wide, squarePixelHeightMM(forWidthMM: wide, width: width, height: height).rounded())
        }
        func fits(_ density: Int) -> Bool {
            let (wide, tall) = size(density)
            return wide <= maxPhysicalMM && tall <= maxPhysicalMM
        }
        func shows(_ density: Int) -> Bool {
            let (wide, tall) = size(density)
            return wide > 1 && tall > 1
        }
        let top = Int(Double(max(width, height)) * millimetersPerInch) + 2
        var (lowest, upper) = (1, top)
        while lowest < upper {
            let middle = (lowest + upper) / 2
            if fits(middle) { upper = middle } else { lowest = middle + 1 }
        }
        var (lower, highest) = (1, top)
        while lower < highest {
            let middle = (lower + highest + 1) / 2
            if shows(middle) { lower = middle } else { highest = middle - 1 }
        }
        // 两头都一定找得到（密度大到头毫米是 0，小到 1 时毫米比像素还多），只可能对不上。
        let capped = min(highest, Int(maxDotsPerInch))
        guard lowest <= capped else { return nil }
        return lowest...capped
    }

    /// 「自动」实际报出去的密度：像素宽 × 25.4 ÷ 自动的毫米宽（1920×1080 是 202.4，1904×672 是 135.1）。界面
    /// 取整了显示。像素不成立时是 3 倍图那一种的名义值（202.3）。
    public static func automaticDPI(width: Int, height: Int) -> Double {
        guard width > 0, height > 0 else { return 3 * PhoneCanvasModel.pointsPerMM * millimetersPerInch }
        return Double(width) * millimetersPerInch / automatic(width: width, height: height).physicalWidthMM
    }

    // MARK: 报多少毫米

    /// 按选择算报给手机多少毫米。
    /// - Parameter choice: nil 是「自动」。
    ///
    /// - 每英寸像素数：过得了 `accepts(dotsPerInch:width:height:)` 的，宽照 `physicalWidthMM(forDotsPerInch:width:)`
    ///   折，高按像素比例折、取整。折出来正好是「自动」的那个毫米时，结果就是自动的那一份（带画布）；别的不说
    ///   画布——手机怎么画是它的事。过不了的不用，按自动算，存着的数原样留在 `rejectedDotsPerInch` 里。
    /// - 直接填的毫米（调试参数）：过不了 `accepts(physicalWidthMM:width:height:)` 的不用，按自动算，填的数原样
    ///   留在 `rejectedPhysicalWidthMM` 里；认的取成整数再报——手机只认整数，带小数的它丢掉小数，我们自己四舍
    ///   五入，记下来的和手机用的才是同一个数；取不出一个手机认的整数的（屏的长宽差几百倍才会）也按没用上算。
    ///   不单独定高、不说画布。
    public static func resolve(_ choice: InterfaceSizeChoice?, width: Int, height: Int)
        -> InterfaceSizeResolution
    {
        let usual = automatic(width: width, height: height)
        switch choice {
        case .dotsPerInch(let density)?:
            guard accepts(dotsPerInch: density, width: width, height: height),
                let wide = physicalWidthMM(forDotsPerInch: density, width: width)
            else {
                return InterfaceSizeResolution(
                    physicalWidthMM: usual.physicalWidthMM, physicalHeightMM: usual.physicalHeightMM,
                    canvasWidth: usual.canvasWidth, canvasHeight: usual.canvasHeight,
                    rejectedDotsPerInch: density)
            }
            if wide == usual.physicalWidthMM { return usual }
            return InterfaceSizeResolution(
                physicalWidthMM: wide,
                physicalHeightMM: wholeHeightMM(forWidthMM: wide, width: width, height: height))
        case .physicalWidth(let millimeters)?:
            guard accepts(physicalWidthMM: millimeters, width: width, height: height),
                let whole = wholeMillimeters(millimeters, width: width, height: height)
            else {
                return InterfaceSizeResolution(
                    physicalWidthMM: usual.physicalWidthMM, physicalHeightMM: usual.physicalHeightMM,
                    canvasWidth: usual.canvasWidth, canvasHeight: usual.canvasHeight,
                    rejectedPhysicalWidthMM: millimeters)
            }
            return InterfaceSizeResolution(physicalWidthMM: whole)
        case nil:
            return usual
        }
    }

    /// 认了的毫米取成整数：四舍五入。取完之后手机不认的（成了 1，或者宽、折出来的高出了范围——填的正好贴着
    /// 下限或上限），换往下取、再换往上取；都不行为 nil。
    private static func wholeMillimeters(_ millimeters: Double, width: Int, height: Int) -> Double? {
        [millimeters.rounded(), millimeters.rounded(.down), millimeters.rounded(.up)]
            .first { accepts(physicalWidthMM: $0, width: width, height: height) }
    }

    /// 照「自动」的毫米报出去时，指望手机用几倍图：高不少于 720 像素的 3 倍图，不到的 2 倍图。
    ///
    /// 720 这条线是 3 倍图下的 240 点——手机的界面最少要这么高，不够高的屏它在 3 倍图下得另画一块更大的画布
    /// 再缩。【量】只有这几组（真机）：1920×1080 报 200–361 毫米都是 3 倍图；1592×896 报
    /// 200 毫米是 3 倍图；1904×672 报 358 毫米是 2 倍图、按 1904×672 原样画，报 200 毫米时是 3 倍图、画 2040×720
    /// 再缩——所以几倍图不只看像素，还看毫米。别的像素都是照这条线推的。
    static func automaticPointScale(height: Int) -> Int {
        height >= Int(PhoneCanvasModel.minimumHeightPoints) * 3 ? 3 : 2
    }

    /// 「自动」：报手机正好按像素直接画的那个毫米。
    ///
    /// - 3 倍图那一种（高不少于 720）：先找让手机按毫米算的画布正好等于像素的整数毫米（1920×1080 是 241——真机
    ///   上两块画布都是 1920×1080）；没有这样的整数（2560×1440）就取最近的整数，差不到半毫米，这时画布不说。
    /// - 2 倍图那一种（高不到 720）：像素宽 ÷（2 × 2.655）往下取整——按毫米算出来的界面不比像素大。1904×672 是
    ///   358：真机上手机这时用 2 倍图、按 1904×672 画（那一遍它日志里两块画布都是 1904×672）。画布只在宽高都是
    ///   偶数、又不少于 480 高（2 倍图下的 240 点）时说；更矮的没见过。
    /// - 高也报整数（手机只认整数毫米）。很扁的屏折出来的高不成样子时不单独报高（内容源自己按比例折），这时
    ///   画布也不说。
    /// - 算出来超过手机认的上限的（宽过 3982 像素的屏；竖着的屏按高算）报贴着上限的那个数，画布不说；像素不
    ///   成立、或者这块屏上连这个数都过不了 `accepts(physicalWidthMM:width:height:)` 的（扁到高不足 1 毫米），
    ///   报 `defaultPhysicalWidthMM`。
    ///
    /// 【量】的只有点到的两组（1920×1080 报 241、1904×672 报 358），而且都是手机上「智能显示缩放」关着时；那两遍
    /// 手机日志里两块画布相同，按这个推开着也一样，没看过。别的像素上的数都是照同一条线算的，真机上没跑过。
    private static func automatic(width: Int, height: Int) -> InterfaceSizeResolution {
        guard width > 0, height > 0 else {
            return InterfaceSizeResolution(physicalWidthMM: defaultPhysicalWidthMM)
        }
        let scale = automaticPointScale(height: height)
        let middle = Double(width) / (Double(scale) * PhoneCanvasModel.pointsPerMM)
        let exact =
            scale == 3
            ? PhoneCanvasModel.pixelExactPhysicalWidthMM(width: width, height: height, pointScale: scale)
            : nil
        let wanted = exact ?? (scale == 3 ? middle.rounded() : middle.rounded(.down))
        // 上限：宽不过 `maxPhysicalMM`，竖着的屏还要让折出来的高也不过。
        let ceiling = min(maxPhysicalMM, (maxPhysicalMM * Double(width) / Double(height)).rounded(.down))
        let wide = min(max(wanted, 2), ceiling)
        guard accepts(physicalWidthMM: wide, width: width, height: height) else {
            return InterfaceSizeResolution(physicalWidthMM: defaultPhysicalWidthMM)
        }
        let tall = wholeHeightMM(forWidthMM: wide, width: width, height: height)
        // 说画布的两种情形里屏都不矮（不少于 480 高），折出来的高总是成样子的，不用再看 `tall`。
        let evenAndTallEnough =
            width % 2 == 0 && height % 2 == 0 && height >= Int(PhoneCanvasModel.minimumHeightPoints) * 2
        let drawsPixels = wide == wanted && (exact != nil || (scale == 2 && evenAndTallEnough))
        return InterfaceSizeResolution(
            physicalWidthMM: wide, physicalHeightMM: tall, canvasWidth: drawsPixels ? width : nil,
            canvasHeight: drawsPixels ? height : nil)
    }

    /// 配这个宽报的整数物理高度：手机只认整数毫米（带小数的它丢掉小数），高也自己取整、不留给它去截。
    /// 取整之后不大于 1、或者像素不再是正方形的（很扁的屏，高只有几毫米）为 nil。
    static func wholeHeightMM(forWidthMM millimeters: Double, width: Int, height: Int) -> Double? {
        let tall = squarePixelHeightMM(forWidthMM: millimeters, width: width, height: height).rounded()
        guard tall > 1,
            keepsPixelsSquare(
                physicalWidthMM: millimeters, physicalHeightMM: tall, width: width, height: height)
        else { return nil }
        return tall
    }

    /// 像素自己能挑的接收端（跟着看的那块屏的大小要画面的那一种）在「自动」下该要多大的画面：不超过给的尺寸、
    /// 手机又正好按它直接画的最大的那一个。
    ///
    /// 怎么挑【照 `automatic` 那条线算的；真机上跑过的只有 1920×1080 和 1904×672】：
    /// - 宽、高先取成偶数（往下）。这个尺寸自己就行的原样用：3 倍图那一种里是 1920×1080、3840×2160、正好 720
    ///   高的；2 倍图那一种（480 到 718 高）偶数的都行。
    /// - 不行的，宽往下挪到最近的「某个整数毫米对应的宽」（3 倍图下相邻两个差 8 像素上下，所以最多窄 8 像素）；
    ///   高不动——横着的屏上，宽对上了，高是多少都对得上。
    /// - 给不出来的原样返回：配了每英寸像素数或者直接填了毫米的（那时屏幕多少像素就要多少，手机怎么画是它的
    ///   事）、不到 480 高的、挪了也对不上的（竖着的屏多半是）、宽到要报 500 毫米以上的。
    ///   原样返回的尺寸不保证手机按它直接画，用的人拿 `resolve(…).isPixelExact` 看。
    ///
    /// 现在还没有人调它。
    public static func pixelSize(
        near width: Int, height: Int, for choice: InterfaceSizeChoice?
    ) -> (width: Int, height: Int) {
        guard choice == nil else { return (width, height) }
        let wide = width - width % 2
        let tall = height - height % 2
        func exact(_ across: Int) -> Bool {
            automatic(width: across, height: tall).isPixelExact(width: across, height: tall)
        }
        if exact(wide) { return (wide, tall) }
        // 往下挪只在 3 倍图那一种里做：2 倍图那一种取成偶数还不行的，是屏太矮或者宽到要报 500 毫米以上，原样返回
        // （不拦的话，宽刚过 2660 像素的会被下面按 3 倍图的步子碰巧挪到 2660，再宽一点的又不挪，说不通）。
        guard automaticPointScale(height: tall) == 3 else { return (width, height) }
        let perMM = 3 * PhoneCanvasModel.pointsPerMM
        let narrower = PhoneCanvasModel.nearestEven((Double(wide) / perMM).rounded(.down) * perMM).value
        return exact(narrower) ? (narrower, tall) : (width, height)
    }
}
