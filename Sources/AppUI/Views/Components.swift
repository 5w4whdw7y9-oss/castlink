#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import Foundation
import SwiftUI
#if canImport(Charts)
import Charts
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 首页标题旁「在找车机」的标记：一个点向外扩散电波——中心一个点，波纹（点的左右两侧各一段弧）从它那儿生出来，
/// 连续、匀速地往外扩，越远越淡、淡到没有；三道错开，画面上始终有两三道在路上（`HomeTitleLayout.ripple(at:)`）。
/// 不用系统的转圈：那是「正在加载」（等一件事办完）的意思，「一直在找」不是。它只是一个状态、不是按钮，旁白念成
/// 一句「正在搜索车机」。系统开着「减弱动态效果」时停在两道波纹的样子。
struct SearchingMark: View {
    let spoken: String
    /// 整个图形的边长。
    var side: CGFloat = 28
    /// 屏上看不见它的时候（导航栏里的小标题还没露出来）停着不重画。
    var isPaused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Ripples(phase: HomeTitleLayout.rippleStillPhase, side: side)
            } else {
                // 照钟点画，不记状态：从后台回来、这一块被列表或导航栏重新建过，波纹都接着走，不会停住
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: isPaused)) { timeline in
                    Ripples(
                        phase: HomeTitleLayout.ripplePhase(at: timeline.date.timeIntervalSinceReferenceDate),
                        side: side)
                }
            }
        }
        .frame(width: side, height: side)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    /// 那几道波纹和中心的点。`phase` 是一圈里走到哪了（0…1）：每一道照自己错开的那一段算走到哪。
    private struct Ripples: View {
        let phase: Double
        let side: CGFloat

        var body: some View {
            let count = HomeTitleLayout.rippleCount
            ZStack {
                ForEach(0..<count, id: \.self) { index in
                    let ripple = HomeTitleLayout.ripple(
                        at: (phase + Double(index) / Double(count)).truncatingRemainder(dividingBy: 1))
                    Wave(radius: CGFloat(ripple.radius) / 24)
                        .stroke(
                            Color.accentColor, style: StrokeStyle(lineWidth: side * 0.05, lineCap: .round)
                        )
                        .opacity(ripple.opacity)
                }
                Circle().fill(Color.accentColor).frame(width: side * 3.8 / 24, height: side * 3.8 / 24)
            }
        }
    }

    /// 一道波纹：中心左右两侧各一段弧，各张开 `HomeTitleLayout.rippleArcSpan` 度。`radius` 是它的半径占图形边长的
    /// 几分之几。
    struct Wave: Shape {
        let radius: CGFloat

        func path(in rect: CGRect) -> Path {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let radius = radius * min(rect.width, rect.height)
            let half = HomeTitleLayout.rippleArcSpan / 2
            var path = Path()
            for middle in [0.0, 180.0] {
                path.move(
                    to: CGPoint(
                        x: center.x + radius * CGFloat(cos((middle - half) * .pi / 180)),
                        y: center.y + radius * CGFloat(sin((middle - half) * .pi / 180))))
                path.addArc(
                    center: center, radius: radius, startAngle: .degrees(middle - half),
                    endAngle: .degrees(middle + half), clockwise: false)
            }
            return path
        }
    }
}

/// 首页列表顶上的那一行标题：「投屏」两个大字，右边紧跟着「在找车机」的标记（同一行、对着字的中线）。系统自带的
/// 大标题里放不进别的东西，所以这一行自己画，字号、字重照系统的大标题；它跟着内容滚，滚到导航栏底下之后导航栏
/// 中间露出小标题（`HomeSmallTitle`）。
struct HomeLargeTitle: View {
    let title: String
    let isSearching: Bool
    let spoken: String
    @ScaledMetric(relativeTo: .largeTitle) private var markSide: CGFloat = 28

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Text(title)
                .font(.largeTitle.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            if isSearching {
                SearchingMark(spoken: spoken, side: markSide)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 2)
        .padding(.bottom, 4)
    }
}

/// 导航栏中间的小标题：那一行大字滚到导航栏底下之后、手机横放时露出来，标记跟在它右边。字两边各留一块同样大的
/// 位置（右边那一块放标记）：标记出来、不见，字都不挪。不露的时候只是看不见，位置照占。
///
/// 字和标记的大小是定的，不跟着系统字号变：导航栏那一行的高是定的，系统自己的小标题也不跟着放大——字号调到最大
/// 也不撑破导航栏。
struct HomeSmallTitle: View {
    let title: String
    let isSearching: Bool
    let spoken: String
    let isShown: Bool
    private let markSide: CGFloat = 18

    var body: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: markSide, height: markSide)
            Text(title).font(.headline).lineLimit(1)
            if isSearching {
                SearchingMark(spoken: spoken, side: markSide, isPaused: !isShown)
            } else {
                Color.clear.frame(width: markSide, height: markSide)
            }
        }
        .dynamicTypeSize(.large)
        .opacity(isShown ? 1 : 0)
        .animation(.easeInOut(duration: 0.2), value: isShown)
        .accessibilityHidden(!isShown)
    }
}

/// 首页那一行大字往上报的两样：它多高、它自己量到下沿到没到导航栏底下（`HomeTitleLayout.largeTitleIsUnderBar`）。
/// 位置不往上报——位置滚一下变一回，报上去首页就跟着重算一回；这两样只在跨过导航栏下沿、字号变了的时候才变。
struct HomeLargeTitleReport: Equatable, Sendable {
    let isUnderBar: Bool
    let height: CGFloat
}

/// 那一行不在列表里（滚远了被收走、手机横放不画）时没有人报，为 nil。
struct HomeLargeTitleReportKey: PreferenceKey {
    static let defaultValue: HomeLargeTitleReport? = nil
    static func reduce(value: inout HomeLargeTitleReport?, nextValue: () -> HomeLargeTitleReport?) {
        value = nextValue() ?? value
    }
}

/// 首页导航栏的下沿在哪（全局坐标）：那一行大字拿自己的下沿和它比。
struct HomeBarBottomKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = nextValue() ?? value
    }
}

/// 首页的标题怎么摆。
enum HomeTitleStyle {
    /// 那一行大字自己画在列表顶上、标记紧跟在它右边（`HomeLargeTitle`）。这样摆要知道大字滚没滚到导航栏底下，小标题
    /// 才露得准，靠的是系统给的滚动位置（`ScrolledPastTop`），iOS 18 起才有。更早的系统不这样摆：照系统自带的
    /// 大标题来，标记放在导航栏靠后的那一端——标题由系统管，任何时候都看得到。
    static var drawsOwnTitle: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }
}

/// 列表从顶上滚过去的距离到没到 `distance`：跨过那条线的时候改一回 `isPast`，别的时候不惊动谁。
struct ScrolledPastTop: ViewModifier {
    let distance: CGFloat
    @Binding var isPast: Bool

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            let distance = self.distance
            let isPast = self.$isPast
            content.onScrollGeometryChange(for: Bool.self) { geometry in
                // 静止在顶上时列表的位置是「负的上边留白」，两样加起来就是从顶上滚过去多远
                geometry.contentOffset.y + geometry.contentInsets.top >= distance
            } action: { _, now in
                isPast.wrappedValue = now
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// 只有 iOS 有的修饰符：在别的平台（macOS 上做类型检查时）原样返回。
extension View {
    /// 「设置」app 那样的分组列表。
    @ViewBuilder func insetGroupedList() -> some View {
        #if os(iOS)
        listStyle(.insetGrouped)
        #else
        self
        #endif
    }

    /// 内容没有这一屏高时拖不动、不回弹（iOS 16.4 起才有这个修饰符；更早的系统照旧能拖着弹一下）。
    @ViewBuilder func bouncesOnlyWhenTaller() -> some View {
        #if os(iOS)
        if #available(iOS 16.4, *) {
            scrollBounceBehavior(.basedOnSize)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// 首页的导航栏。那一行大字自己画的时候（`HomeTitleStyle.drawsOwnTitle`）：用小标题那一种，中间放自己的小标题
    /// ——大字还在屏上时看不见，滚到导航栏底下、手机横放时露出来，「在找车机」的标记跟在它右边；它只是标题、不是
    /// 按钮，新系统给工具栏项垫的那块底不要。不自己画的时候：系统自带的大标题原样，标记放在导航栏靠后的那一端。
    @ViewBuilder func homeTitleBar(_ title: String, isSearching: Bool, spoken: String, showsSmallTitle: Bool)
        -> some View
    {
        #if os(iOS)
        if !HomeTitleStyle.drawsOwnTitle {
            toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if isSearching {
                        SearchingMark(spoken: spoken, side: 22)
                    }
                }
            }
        } else if #available(iOS 26.0, *) {
            navigationBarTitleDisplayMode(.inline).toolbar {
                ToolbarItem(placement: .principal) {
                    HomeSmallTitle(
                        title: title, isSearching: isSearching, spoken: spoken, isShown: showsSmallTitle)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        } else {
            navigationBarTitleDisplayMode(.inline).toolbar {
                ToolbarItem(placement: .principal) {
                    HomeSmallTitle(
                        title: title, isSearching: isSearching, spoken: spoken, isShown: showsSmallTitle)
                }
            }
        }
        #else
        self
        #endif
    }

    /// 列表顶上不另留一段空：头一行（首页那一行大字）贴着导航栏下面起，和系统的大标题差不多高。只在画着那一行
    /// 大字时这样（`isActive`）；没有它的时候（手机横放）顶上照默认留着，头一组不贴着导航栏。
    @ViewBuilder func startsRightBelowTheBar(_ isActive: Bool) -> some View {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            contentMargins(.top, isActive ? 0 : nil, for: .scrollContent)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// 这一组和上下两组挨得近一些（首页那一行大字和它下面头一组之间）。
    @ViewBuilder func closeToNeighbouringSections() -> some View {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            listSectionSpacing(.custom(8))
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// 推进来的页面用小标题。
    @ViewBuilder func inlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// 地址输入框：不自动大写，用网址键盘。
    @ViewBuilder func addressInput() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never).keyboardType(.URL)
        #else
        self
        #endif
    }

    /// Wi‑Fi 名称和密码：不自动大写、不纠错，照填的原样存。
    @ViewBuilder func credentialInput() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }

    /// 端口输入框：数字键盘。
    @ViewBuilder func numberInput() -> some View {
        #if os(iOS)
        keyboardType(.numberPad)
        #else
        self
        #endif
    }
}

extension EnvironmentValues {
    /// 高度紧凑：iPhone 横放（车里多半横着夹在支架上）。只有 iOS 有尺寸类别；
    /// 别的平台（在 Mac 上做类型检查时）总是 false。
    var isCompactHeight: Bool {
        #if os(iOS)
        return verticalSizeClass == .compact
        #else
        return false
        #endif
    }
}

extension Color {
    /// 分组列表的底色：列表外面自己画的那一块（横放时首页限宽之后两边空出来的地方）和列表一个颜色。
    /// 只有 iOS 有这种颜色；别的平台（在 Mac 上做类型检查时）不画。
    static var groupedBackdrop: Color {
        #if os(iOS)
        return Color(uiColor: .systemGroupedBackground)
        #else
        return Color.clear
        #endif
    }

    /// 分组列表里一格的底色：压在格子上的小标记（车机图示右下角的绿点）拿它描一圈边，和格子分得开。
    static var groupedCell: Color {
        #if os(iOS)
        return Color(uiColor: .secondarySystemGroupedBackground)
        #else
        return Color.clear
        #endif
    }
}

extension View {
    /// 列表行里附带的胶囊按钮的样子：浅灰底、强调色字。手机在车里离手远，点按区域至少 44pt 高——
    /// 系统小号的胶囊按钮只有 28pt 左右。
    func pillButtonLook() -> some View {
        font(.subheadline.weight(.semibold))
            .foregroundStyle(.tint)
            .padding(.horizontal, 16)
            .frame(minWidth: 44, minHeight: 44)
            .background(Color.secondary.opacity(0.2), in: Capsule())
            .contentShape(Capsule())
    }
}

/// 列表里单独一行的操作（开始投屏、停止投屏、重试……）：字在这一行里居中。
struct RowButton: View {
    let title: String
    var role: ButtonRole?
    /// 次要的那一个（同一组里已经有一个主要的操作）：字用次要色，不和主要的抢。
    var quiet = false
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            if quiet {
                Text(title).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            } else {
                Text(title).frame(maxWidth: .infinity)
            }
        }
        // 这一行下面还有一行时，中间那条线从这一行的左边画起。不给的话系统拿按钮上的字（居中的）的左边当线头，
        // 只画出右半截（模拟器截图上横放的那张卡里「停止投屏」下面看到的）
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }
}

/// 列表行里附带的按钮（拷贝、打开设置……），见 `pillButtonLook()`。
struct PillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .pillButtonLook()
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { PillButtonStyle() }
}

extension ReceiverStyle.Tint {
    var color: Color {
        switch self {
        case .blue: return .blue
        case .indigo: return .indigo
        case .teal: return .teal
        case .gray: return .gray
        }
    }
}

/// 「设置」app 风格的圆角色块图标，随动态字体缩放。
struct SymbolTile: View {
    let symbol: String
    let tint: Color
    @ScaledMetric private var side: CGFloat

    init(symbol: String, tint: Color, side: CGFloat = 29) {
        self.symbol = symbol
        self.tint = tint
        _side = ScaledMetric(wrappedValue: side, relativeTo: .body)
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(tint, in: RoundedRectangle(cornerRadius: side * 0.225, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct CopyButton<Label: View>: View {
    let text: String
    let copied: String
    let label: () -> Label
    @State private var justCopied = false

    var body: some View {
        Button {
            Pasteboard.copy(text)
            justCopied = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                justCopied = false
            }
        } label: {
            if justCopied {
                SwiftUI.Label(copied, systemImage: "checkmark")
            } else {
                label()
            }
        }
    }
}

/// 系统设置里本 App 的那一页（「本地网络」开关在那里）。只有 iOS 有。
/// 没允许这个 App 用蓝牙时去系统设置的那一行（`CastPresentation.bluetoothPermissionRow`）：车机那一页的页顶、
/// 「设置」页最上面各摆一行，样子和别的「左边名字、右边现状、点了进去」的行一样。
@MainActor
struct BluetoothPermissionSection: View {
    let row: BluetoothPermissionRow
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let url = SystemSettings.url {
            Section {
                Button {
                    openURL(url)
                } label: {
                    LabeledContent {
                        HStack(spacing: 6) {
                            Text(row.value).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    } label: {
                        Text(row.title)
                    }
                }
                .foregroundStyle(.primary)
            }
        }
    }
}

/// 没允许这个 App 用蓝牙时首页上那一句（`BluetoothCarHome.bluetoothPermission`）：整行可点、右端一个箭头，点了去
/// 系统设置里这个 App 的那一页。没有「前往设置」字样的按钮——点那个箭头就是进设置。
@MainActor
struct BluetoothSettingsLine: View {
    let text: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let url = SystemSettings.url {
            Button {
                openURL(url)
            } label: {
                HStack(spacing: 6) {
                    Text(text).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(.primary)
        } else {
            Text(text).foregroundStyle(.secondary)
        }
    }
}

enum SystemSettings {
    static var url: URL? {
        #if canImport(UIKit)
        return URL(string: UIApplication.openSettingsURLString)
        #else
        return nil
        #endif
    }
}

enum Pasteboard {
    @MainActor static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// 「标题　值」一行；旁白念的值照 `CastCopy.spoken(_:)`（「 · 」停顿、单位写全）。
struct SpokenLabeledContent: View {
    let title: String
    let value: String
    let copy: CastCopy

    var body: some View {
        LabeledContent(title, value: value)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(copy.spoken(value))
    }
}

#if canImport(Charts)
/// 发送情况的一张图：最近 60 秒，每秒一个点，右对齐（刚开始投时点从右边长出来）。
struct ThroughputChart: View {
    let label: String
    let value: String
    let points: [Double]
    let scale: Double
    let scaleText: String
    let tint: Color
    let copy: CastCopy

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            }
            Chart {
                ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                    AreaMark(x: .value("t", leading + index), y: .value("v", min(point, scale)))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [tint.opacity(0.3), tint.opacity(0)], startPoint: .top,
                                endPoint: .bottom)
                        )
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("t", leading + index), y: .value("v", min(point, scale)))
                        .foregroundStyle(tint)
                        .interpolationMethod(.monotone)
                }
            }
            .chartXScale(domain: 0...(ThroughputHistory.capacity - 1))
            .chartYScale(domain: 0...scale)
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(values: [scale / 2, scale]) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 4]))
                }
            }
            .frame(height: 64)
            HStack {
                Text(copy.lastMinute)
                Spacer()
                Text(copy.scaleTop(scaleText))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(copy.spoken(value))
    }

    private var leading: Int { ThroughputHistory.capacity - points.count }
}
#endif
#endif
