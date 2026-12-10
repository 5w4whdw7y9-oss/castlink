import CarPlayReceiverControl
import Foundation

/// 我们报给手机的「这块屏」里，像素尺寸和帧率之外的那几样。像素和帧率跟着下游的接收端走（车机要多大报多大），
/// 这里的几样是我们自己定的。
///
/// 手机不是按像素直接画界面的：它先按这块屏**物理上多大**定界面画多少个点、用几倍图，在那块画布上画好，
/// 再拉到我们要的像素去编码。真机的系统日志里读到过：报 1920×1080、
/// 宽 200 毫米时它定成 3 倍图、画布 1592×896，拉伸 1.2 倍——画面发糊，图标按钮也特别大。所以毫米数不是
/// 摆设：报大了界面元素变小，报得「画布正好等于像素」画面才不被拉伸。
public struct CarPlayDisplayDeclaration: Sendable, Equatable {
    /// 屏幕物理上多宽（毫米）；高按像素的宽高比算。大于 1、不超过 500 的才报得出去
    /// （`CarPlayReceiverInfo.acceptsPhysicalWidthMM`），报不出去的不夹——那一通按默认的 200 报，并在
    /// `carplay.receiver.display` 里记下没照办的那个数。
    ///
    /// 报出去的是**整数毫米**：手机只认整数，带小数的它把小数直接丢掉（真机系统日志里读到的）。
    /// 所以带小数的在这里四舍五入了再报，记录里另记给的是多少（`askedMM`）。
    public var widthPhysicalMM: Double
    /// 屏幕物理上多高（毫米）。不给（默认）就按像素的宽高比从报出去的那个整数宽算。给它是为了让物理的宽高
    /// 比和像素的宽高比对得上：差得多了手机会把像素当成不是方的、再拉伸一次（公开资料说差在 1% 以内才
    /// 不拉，没验过）。报出去的也是四舍五入后的整数；报不出去的值当没给，并记下来。
    public var heightPhysicalMM: Double?
    /// 显示区域里带不带「安全区」那一项。公开资料说 `cornerMasks` 这个功能和它不能并存（没验过）。
    public var declaresSafeArea: Bool
    /// 这块屏带不带「角上遮罩」的开关（`/info` 里屏幕那一项顶层的 `cornerMasks`）。公开资料说要三处
    /// 一起才成：这一项、第一段 SETUP `enabledFeatures` 里答应 `cornerMasks`、显示区域里没有安全区；
    /// 所以开了它既自动不报安全区（不管 `declaresSafeArea` 给的是什么），也会在未显式覆写 `enabledFeatures` 时
    /// 自动往默认答应列表里追加 `"cornerMasks"`（不覆盖 `hevc` / `h.264Level5.1`，且仍与手机提议取交集）。
    public var cornerMasks: Bool
    /// 第一段 SETUP 里想答应手机启用的功能。nil 是平时的答法：分屏区（`viewAreas`），谈成 H.265 时前面再加
    /// 一项 `hevc`。给了就按给的这几项答——手机按 H.265 出画面要靠 `hevc` 那一项，自己记得带。
    /// 不管哪一种，手机在它那一段 SETUP 里列了自己提议的功能的话，只答两边都有的（手机没提的答了也白答，
    /// 老一点的系统还可能因此不认）；手机没列，就照想答的答。
    public var enabledFeatures: [String]?
    /// `/info` 的 `displays[0]` 是否写入 `widthPhysical`/`heightPhysical`（默认 true；false 供调试探测 `-CastLinkNoPhysicalSize`）。
    public var declaresPhysicalSize: Bool

    public init(
        widthPhysicalMM: Double = 200, declaresSafeArea: Bool = true, enabledFeatures: [String]? = nil,
        heightPhysicalMM: Double? = nil, cornerMasks: Bool = false,
        declaresPhysicalSize: Bool = true
    ) {
        self.widthPhysicalMM = widthPhysicalMM
        self.declaresSafeArea = declaresSafeArea
        self.enabledFeatures = enabledFeatures
        self.heightPhysicalMM = heightPhysicalMM
        self.cornerMasks = cornerMasks
        self.declaresPhysicalSize = declaresPhysicalSize
    }
}
