#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import SwiftUI

/// 在预览上操作车载界面的那一页。几时开、几时收、屏上写哪几个字都在展示层
/// （`PreviewOperation`、`CastPresentation.previewOperation`），这里只画：
///
/// - 放在根视图最上面一层，黑底盖住整个屏（标签栏、导航栏都盖住）。
/// - 上面一排控件，下面是画面：按比例放、不拉伸，放不满的地方留黑。控件都在画面外面，不盖画面。
/// - 要横屏而手机竖着拿时，把这一整块转 90°（`PreviewStageLayout`）——用户多半开着方向锁，不靠转手机。收触摸的那一层
///   跟着一起转，系统交来的位置已经是它自己坐标系里的，所以换算那一头不用知道方向。
/// - 画面用的是首页卡片里的同一个显示层（`PreviewDisplayLink`）：换个框装它，不另订一次，进出这一页车机上不糊。
/// - 这一页里没有「停止投屏」（按偏就停了），也没有暂停。
@MainActor
struct PreviewOperationLayer: View {
    @ObservedObject var model: CastViewModel

    var body: some View {
        if let screen = model.previewOperationScreen {
            PreviewOperationView(model: model, screen: screen)
        }
    }
}

@MainActor
struct PreviewOperationView: View {
    @ObservedObject var model: CastViewModel
    let screen: PreviewOperationScreen

    var body: some View {
        // 这个框留在安全区里：`size` 是安全区里的宽高，这一页整个摆在它里面（转过来也是）；铺到屏四边的只有下面
        // 那一层黑底。**别给这个框加 `ignoresSafeArea()`**：加了之后它的 `safeAreaInsets` 四边全是 0（SwiftUI 就是
        // 这样）。原来是那样写的、又拿那四个 0 去让开状态栏，结果竖放时上面那一排落在状态栏和摄像头那一条里，
        // 真机上点不到。
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            let layout = PreviewStageLayout(
                safeWidth: Double(proxy.size.width), safeHeight: Double(proxy.size.height),
                safeArea: PreviewStageLayout.Insets(
                    top: Double(insets.top), leading: Double(insets.leading), bottom: Double(insets.bottom),
                    trailing: Double(insets.trailing)),
                orientation: screen.orientation)
            stage(layout)
                .frame(width: CGFloat(layout.width), height: CGFloat(layout.height))
                .rotationEffect(.degrees(layout.rotationDegrees))
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        // 这一排的字号最多放大到这一档：再大竖放时一排放不下
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { model.closePreviewOperation() }
        // 「车机屏幕正在操作」那一句：每被挡一次从头数两秒
        .task(id: model.previewRefusals) {
            guard model.previewOperation.isBlockedByCar else { return }
            try? await Task.sleep(nanoseconds: UInt64(PreviewOperation.blockedNoticeSeconds * 1_000_000_000))
            if !Task.isCancelled { model.previewBlockedNoticeExpired() }
        }
    }

    private func stage(_ layout: PreviewStageLayout) -> some View {
        VStack(spacing: 0) {
            bar
            picture
        }
        .padding(
            EdgeInsets(
                top: CGFloat(layout.padding.top), leading: CGFloat(layout.padding.leading),
                bottom: CGFloat(layout.padding.bottom), trailing: CGFloat(layout.padding.trailing)))
    }

    // MARK: 上面那一排

    /// 这一排怎么分宽度（真机截图，竖放时「观看 / 操作」两段里的字成了「…」）：一排里有一块
    /// 能伸缩的空白时，SwiftUI 先按平均数给每一样分（竖放 358 点分四份，每份 83 点），「观看 / 操作」两段要 116 点、
    /// 给得不够就缩到最窄（每段 52 点，里面的字只剩 24 点，两个字放不下），多出来的宽度全归了那块空白。所以：
    /// - 两段照自己要的宽度摆、不许缩（`fixedSize`）——这两个词是这一页的开关，看不出哪段是哪段就没法用；
    /// - 那块空白排到最后分（`layoutPriority(-1)`）：按钮先拿够自己的，真不够时缩的是切方向、「完成」里的字和横放时
    ///   车机的名字。
    private var bar: some View {
        HStack(spacing: 8) {
            if screen.orientation == .landscape {
                // 名字前面的点：出着画面是绿的，断了在重连、等网络时是橙的
                Circle().fill(screen.isLive ? Color.green : Color.orange).frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(screen.title).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8).layoutPriority(-1)
            }
            modes.fixedSize(horizontal: true, vertical: false)
            if screen.orientation == .portrait { Spacer(minLength: 8).layoutPriority(-1) }
            Button {
                model.togglePreviewOrientation()
            } label: {
                Label(screen.orientationTitle, systemImage: "rectangle.landscape.rotate")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(StageButtonStyle(prominent: false))
            Button(screen.doneTitle) { model.closePreviewOperation() }
                .buttonStyle(StageButtonStyle(prominent: true))
        }
        .padding(.horizontal, screen.orientation == .portrait ? 16 : 0)
        .frame(minHeight: CGFloat(PreviewStageLayout.barHeight))
    }

    /// 「观看 / 操作」两段。
    private var modes: some View {
        HStack(spacing: 0) {
            modeButton(.watching, title: screen.watchTitle)
            modeButton(.operating, title: screen.operateTitle)
        }
        .background(Capsule().fill(Color.white.opacity(0.18)))
    }

    private func modeButton(_ mode: PreviewOperation.Mode, title: String) -> some View {
        let selected = screen.mode == mode
        return Button {
            model.selectPreviewMode(mode)
        } label: {
            Text(title).font(.footnote.weight(.semibold)).lineLimit(1)
                .foregroundStyle(selected ? Color.white : Color.white.opacity(0.7))
                .padding(.horizontal, 14)
                .frame(minWidth: 52, minHeight: 40)
                .background(Capsule().fill(selected ? Color.blue : Color.clear))
                .padding(2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: 画面

    private var picture: some View {
        GeometryReader { proxy in
            let geometry = PreviewGeometry(
                containerWidth: Double(proxy.size.width), containerHeight: Double(proxy.size.height),
                videoWidth: Double(screen.width), videoHeight: Double(screen.height))
            if let rect = geometry.contentRect {
                ZStack(alignment: .top) {
                    Color.black
                    PreviewBorrowedDisplay(link: model.previewDisplay)
                    if screen.acceptsTouches {
                        PreviewTouchSurface(videoWidth: screen.width, videoHeight: screen.height) { touch in
                            model.previewTouch(touch)
                        } stopped: {
                            model.previewTouchesReleased()
                        }
                        // 切了横竖：换一层新的，旧的那一层拆掉时把还按着的手指放开
                        .id(screen.orientation == .landscape)
                    }
                    if let notice = screen.notice {
                        Text(notice).font(.footnote).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Capsule().fill(Color.black.opacity(0.7)))
                            .padding(.top, 10)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: CGFloat(rect.width), height: CGFloat(rect.height))
                // 「操作」时画面外面一圈蓝框：一眼看得出现在点下去会动到车载界面
                .overlay {
                    if screen.acceptsTouches {
                        Rectangle().strokeBorder(Color.blue, lineWidth: 2).padding(-2).allowsHitTesting(false)
                    }
                }
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(pictureLabel)
                .accessibilityAddTraits(screen.acceptsTouches ? [.allowsDirectInteraction] : [.isImage])
            }
        }
    }

    /// 旁白读画面那一块：平常只说它是什么；上面挂着一句的时候接着读那一句。
    private var pictureLabel: String {
        screen.notice.map { screen.pictureLabel + model.copy.spokenPause + $0 } ?? screen.pictureLabel
    }
}

/// 整屏那一页上面那一排的按钮：胶囊形，点按区不小于 44 点。
private struct StageButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.semibold)).lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(minWidth: 44, minHeight: 40)
            .background(Capsule().fill(prominent ? Color.blue : Color.white.opacity(0.18)))
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

/// 整屏操作时系统那几样，加在根视图上（这一页自己是根视图里的一层，它说的话系统不一定听）：横放时收起状态栏
/// （它还在竖着的位置上）；底下那一条横条调暗；从屏幕边上划的系统手势要划两次——操作车载界面时手指常到边上。
struct PreviewOperationChrome: ViewModifier {
    /// 整屏那一页此刻的样子；没开着为 nil。
    let screen: PreviewOperationScreen?

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .statusBarHidden(screen?.orientation == .landscape)
            .persistentSystemOverlays(screen == nil ? .automatic : .hidden)
            .defersSystemGestures(on: screen == nil ? [] : .all)
        #else
        content
        #endif
    }
}
#endif
