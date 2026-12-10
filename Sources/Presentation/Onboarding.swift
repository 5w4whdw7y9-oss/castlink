/// 第一次打开的引导：三页，最后一页是权限的说明（本地网络和蓝牙）。
///
/// 引导走完之前不碰本地网络、也不听蓝牙：iOS 的权限弹窗各只弹一次、被拒后只能去设置里改，所以先讲清楚，
/// 等用户在最后一页点「开始搜索」、App 第一次找车机时它们才出现。与原型的 `onb-*` 操作一一对应。
public struct Onboarding: Sendable, Equatable {
    /// 一页引导。
    public struct Page: Sendable, Equatable {
        public let title: String
        public let body: String
        /// 第 2 页头一回使用时的那几步；别的页为空。
        public let options: [String]
        /// 那几步下面的一行小字：正路走不通时的另一条路。没有为 nil。
        public let note: String?

        public init(title: String, body: String, options: [String] = [], note: String? = nil) {
            self.title = title
            self.body = body
            self.options = options
            self.note = note
        }
    }

    public static let pageCount = 3

    /// 当前是第几页，0 起。
    public private(set) var page = 0

    public init() {}

    /// 最后一页：权限的说明。
    public var isOnPermissionPage: Bool { page == Self.pageCount - 1 }

    /// 权限说明那一页不能跳过：不说明就弹权限，是被拒的主要原因。
    public var canSkip: Bool { !isOnPermissionPage }

    /// 点「继续」。在权限说明那一页上返回 `true`：引导走完，该开始找车机了。
    public mutating func advance() -> Bool {
        guard !isOnPermissionPage else { return true }
        page += 1
        return false
    }

    /// 点「跳过」：直接到权限说明那一页。
    public mutating func skip() {
        page = Self.pageCount - 1
    }
}
