import CastLinkPorts

/// 界面这一头导入配件证书的几步记在这里，`CastViewModel` 照它做。
///
/// 导入的那一头（`AccessoryIdentityImporting`）暂存着选了一半的东西，里面可能已经有私钥：App 退到后台、在文件选择里
/// 点取消、离开发起导入的那一页，都要叫它丢掉；文件选择盖着的时候不算离开——一个个选就是选一个、回来、再选一个。
///
/// 交文件、丢、移除在界面那一头排在同一条队列里按先后做，结果回来得晚：丢过之后才回来的那一次结果不作数
/// （`epoch` 对不上），免得刚撤掉的「已选择…」又冒出来。
public struct CertificateImportFlow: Sendable, Equatable {
    /// 给界面看的：最近一次选文件之后的情形（还差哪样、哪里不对）。没在选、导入成了、丢掉了为 nil。
    public private(set) var outcome: AccessoryIdentityImportOutcome?
    /// 丢一次、移除一次加一：交文件时记下当时的数，结果回来时拿它对。
    public private(set) var epoch = 0
    /// 交出去、还没答的有几次。
    private var pending = 0
    /// 其中这一轮（最近一次丢之后）交出去的有几次：界面上「正在读取」说的是它们。
    private var awaited = 0
    /// 最近一次作数的回答是「收下了、还没存」：导入的那一头暂存着东西。
    private var holdsPartial = false
    /// 从哪一台的失败点进来换证书的（首页那一行的标识）：存好了接着投它。
    /// 一个个选的时候跨几次选文件都记着；丢了、移除了、改从设置里选了、用户自己点了开始或停止投屏，就忘。
    public private(set) var castsAfterStoring: String?

    public init() {}

    /// 导入的那一头可能暂存着东西：有交出去还没答的，或者上一次答的是还没凑齐。该丢的时候要叫它丢。
    public var mayHoldDraft: Bool { pending > 0 || holdsPartial }

    /// 交出去的文件那一头还没答（读文件可能要现去云盘下载，多久没准）：界面说一句「正在读取所选文件」，这段工夫
    /// 不能再点导入。丢过之后还没答的那一次不算——那一句已经撤了，结果也不作数。
    public var isReading: Bool { awaited > 0 }

    /// 要弹文件选择了。从失败的那一行、详情里点的，给那一行的标识：存好了接着投它；从设置、首页顶上那一组点的给 nil
    /// ——不替用户投，先前记着的那一台也忘掉（这一回不是从失败那里来的）。
    public mutating func willChoose(thenCast row: String?) {
        castsAfterStoring = row
    }

    /// 用户自己点了开始或停止投屏（哪一台都算）：从失败那里记着的「存好了接着投它」作废——他已经另有打算。
    /// 读文件的那一段可能很久（云盘上的要现去下载），这期间他要是投了另一台、或者点了停止，存好之后不该再被换成
    /// 投原来失败的那一台。别的都不动：选了一半的照旧在，
    /// 证书照样导、照样存，只是不替他投。
    public mutating func userStartedOrStoppedCasting() {
        castsAfterStoring = nil
    }

    /// 文件选择交回了这么多个文件：要交给导入的那一头就返回此刻的 `epoch`（结果回来时带上）；一个都没有不交。
    public mutating func picked(fileCount: Int) -> Int? {
        guard fileCount > 0 else { return nil }
        pending += 1
        awaited += 1
        return epoch
    }

    /// 导入的那一头答了。存好了：那一句撤掉（状态那一行自己会变），它那一头的暂存也清了。
    /// 交出去之后丢过（`epoch` 对不上）：这个结果不作数，那一头的暂存由排在它后面的那一次丢清掉。
    ///
    /// - Returns: 存好了、而且是从失败的那一行点进来的：那一行的标识，接着投它（只交这一次，随即忘掉）。别的为 nil。
    @discardableResult
    public mutating func added(_ outcome: AccessoryIdentityImportOutcome, epoch: Int) -> String? {
        pending = max(0, pending - 1)
        guard epoch == self.epoch else { return nil }
        awaited = max(0, awaited - 1)
        holdsPartial = !outcome.stored
        self.outcome = outcome.stored ? nil : outcome
        guard outcome.stored else { return nil }
        defer { castsAfterStoring = nil }
        return castsAfterStoring
    }

    /// 系统的文件选择自己出了错（没交回文件）：说一句通用的，先前选的照样在。
    public mutating func pickerFailed() {
        outcome = AccessoryIdentityImportOutcome(chosen: outcome?.chosen ?? [], problem: .other)
    }

    /// 该丢了（App 退到后台、在文件选择里点取消）：界面上那一句撤掉，返回要不要叫导入的那一头丢。
    /// 没交过文件的不用叫。
    public mutating func discard() -> Bool {
        defer { holdsPartial = false }
        castsAfterStoring = nil
        outcome = nil
        epoch += 1
        awaited = 0
        return mayHoldDraft
    }

    /// 发起导入的那一页（首页、设置）消失了：文件选择正盖着不算离开，别的照 `discard()`。
    public mutating func pageDisappeared(pickerShown: Bool) -> Bool {
        pickerShown ? false : discard()
    }

    /// 要移除了：选了一半的一并不要（界面那一头先叫丢、再叫移除）。返回此刻的 `epoch`。
    public mutating func willRemove() -> Int {
        _ = discard()
        return epoch
    }

    /// 移除做完了。没成说一句；这中间又丢过、又移除过的不说。
    public mutating func removed(_ removed: Bool, epoch: Int) {
        guard !removed, epoch == self.epoch else { return }
        outcome = AccessoryIdentityImportOutcome(problem: .notRemoved)
    }
}
