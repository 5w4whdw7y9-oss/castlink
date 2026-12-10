#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkPorts
import SwiftUI

#if canImport(UIKit) && canImport(AVFoundation) && canImport(CoreMedia)
import AVFoundation
import AppleMedia
import UIKit

/// 首页实时投屏预览视图（硬件解码直接上屏）：
/// - 仅在视图在屏、`isPlaying == true` 且 `scenePhase == .active` 时订阅 `model.previewEvents()`；
///   暂停、切标签、滚出屏幕、短暂不活动、进后台或熄屏立刻退订且不清空图层（`pause()` 仅 `flush()` 保留最后一帧）；
/// - 进后台 / 锁屏（`.background`）或离开屏幕（`onDisappear`）时将 `isPlaying` 置 `false`，回来停在暂停态不自动要关键帧；
///   进后台时系统会收回硬解，停住的那一帧留不住：清掉图层、`hasPicture` 复位，回来是灰色占位，不是黑底；
///   退后台、锁屏都先经过「不活动」：那一下照记 `inactive`，接着进了后台再补记 `background`；
/// - 换了显示层、或者还没挂上图层就来了头一幅：新的那一层要从关键帧起，正在订的话重订一次（取帧口照闸口的规矩要关键帧）；
///   短暂不活动（`.inactive`，如系统权限弹窗、控制中心、来电横幅）只退订不改 `isPlaying`，回到 `.active` 时自动接着播；
/// - 真正把首帧送入 `AVSampleBufferDisplayLayer` 时置 `hasPicture = true`，收到 `.cleared` 或图层重建为空时复位 `false`；
/// - 不响应触控（外层按钮管点按），按 `videoGravity = .resizeAspect` 保持比例不拉伸。
/// - 显示层装在一个可以借走的宿主视图里（`PreviewDisplayLink`）：整屏操作那一页开着时宿主在它的框里，订画面、
///   送帧的还是这里，收起时宿主回到卡片。
@MainActor
public struct LivePreviewView: View {
    /// 预览显示层连续恢复失败的上限：超过即停回暂停态，避免持续重订引发手机编码器 1 Hz 拆建拖累车机主路。
    private static let maxConsecutiveRecoveries = 3

    @ObservedObject private var model: CastViewModel
    @Binding private var hasPicture: Bool
    /// 本次活跃订阅期间是否已向显示层送入过新帧：暂停、不活动、离屏、清屏或恢复重订时复位 `false`，
    /// 供整屏「操作」页与暂停残留的静态封面（`hasPicture`）区分，防止在恢复关键帧到达前对旧图放行触控。
    @Binding private var hasLivePicture: Bool
    @Binding private var isPlaying: Bool
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var bridge = DisplayBridge()
    @State private var recoveryEpoch = 0
    @State private var consecutiveRecoveries = 0
    @State private var subscribed = false
    /// 这一回不活动的时候退订过：接着进了后台就补记 `background`。
    @State private var hidSinceActive = false

    public init(
        model: CastViewModel,
        hasPicture: Binding<Bool>,
        hasLivePicture: Binding<Bool> = .constant(false),
        isPlaying: Binding<Bool> = .constant(true)
    ) {
        self.model = model
        _hasPicture = hasPicture
        _hasLivePicture = hasLivePicture
        _isPlaying = isPlaying
    }

    public var body: some View {
        let active = isPlaying && scenePhase == .active
        SampleBufferLayerView(
            bridge: bridge,
            link: model.previewDisplay,
            onLayerReplaced: {
                Task { @MainActor in
                    if !bridge.hasRenderedFrame {
                        if hasPicture { hasPicture = false }
                        if hasLivePicture { hasLivePicture = false }
                    }
                    if subscribed {
                        subscribed = false
                        if hasLivePicture { hasLivePicture = false }
                        recoveryEpoch &+= 1
                    }
                }
            }
        )
        .allowsHitTesting(false)
        .task(id: FeedKey(active: active, epoch: recoveryEpoch)) {
            guard active else {
                bridge.pause()
                if hasLivePicture { hasLivePicture = false }
                return
            }
            bridge.recoverIfFailed()
            subscribed = true
            for await event in model.previewEvents() {
                if Task.isCancelled { break }
                switch event {
                case .frame(let frame):
                    let outcome = bridge.enqueue(frame)
                    if outcome == .enqueued {
                        consecutiveRecoveries = 0
                        if !hasPicture { hasPicture = true }
                        if !hasLivePicture { hasLivePicture = true }
                    } else if outcome == .droppedBackpressure {
                        model.previewFellBehind()
                    } else if outcome == .recoveredFromFailure {
                        consecutiveRecoveries += 1
                        if hasLivePicture { hasLivePicture = false }
                        if consecutiveRecoveries >= Self.maxConsecutiveRecoveries {
                            consecutiveRecoveries = 0
                            bridge.pause()
                            if subscribed {
                                subscribed = false
                                model.previewWillHide(.paused)
                            }
                            if isPlaying { isPlaying = false }
                            return
                        }
                        subscribed = false
                        recoveryEpoch &+= 1
                        return
                    }
                case .cleared:
                    consecutiveRecoveries = 0
                    bridge.clear()
                    if hasPicture { hasPicture = false }
                    if hasLivePicture { hasLivePicture = false }
                }
            }
        }
        .onChange(of: isPlaying) { nowPlaying in
            consecutiveRecoveries = 0
            guard !nowPlaying else { return }
            bridge.pause()
            if hasLivePicture { hasLivePicture = false }
            guard subscribed else { return }
            subscribed = false
            model.previewWillHide(.paused)
        }
        .onChange(of: scenePhase) { newPhase in
            guard newPhase != .active else {
                hidSinceActive = false
                return
            }
            if hasLivePicture { hasLivePicture = false }
            if subscribed {
                subscribed = false
                hidSinceActive = true
                model.previewWillHide(newPhase == .background ? .background : .inactive)
            } else if newPhase == .background, hidSinceActive {
                model.previewWillHide(.background)
            }
            guard newPhase == .background else { return }
            hidSinceActive = false
            if isPlaying { isPlaying = false }
            bridge.clear()
            if hasPicture { hasPicture = false }
        }
        .onDisappear {
            bridge.pause()
            if hasLivePicture { hasLivePicture = false }
            if subscribed {
                subscribed = false
                if model.snapshot.session != nil, model.showsPreview {
                    if scenePhase == .background {
                        model.previewWillHide(.background)
                    } else if scenePhase == .inactive {
                        model.previewWillHide(.inactive)
                    } else {
                        model.previewWillHide(.offscreen)
                    }
                }
            }
            if isPlaying { isPlaying = false }
        }
    }

    private struct FeedKey: Equatable {
        let active: Bool
        let epoch: Int
    }
}

@MainActor
private final class DisplayBridge: ObservableObject {
    private var display: SampleBufferVideoDisplay?
    private(set) var hasRenderedFrame = false
    /// 还没挂上图层就来了画面（`.task` 抢在 `makeUIView` 前收帧）：挂上时当成换了一层，好重订要关键帧。
    private var missedBeforeAttach = false

    func attach(layer: AVSampleBufferDisplayLayer, onLayerReplaced: (() -> Void)? = nil) {
        if display?.layer === layer { return }
        let replaced = display != nil || missedBeforeAttach
        missedBeforeAttach = false
        display = SampleBufferVideoDisplay(layer: layer)
        hasRenderedFrame = false
        if replaced { onLayerReplaced?() }
    }

    func enqueue(_ frame: VideoFrame) -> SampleBufferVideoDisplay.EnqueueOutcome {
        guard let display else {
            missedBeforeAttach = true
            return .skipped
        }
        let outcome = display.enqueue(frame)
        if outcome == .enqueued {
            hasRenderedFrame = true
        }
        return outcome
    }

    func pause() {
        display?.pause()
    }

    func recoverIfFailed() {
        display?.recoverIfFailed()
    }

    func clear() {
        hasRenderedFrame = false
        display?.clear()
    }
}

private struct SampleBufferLayerView: UIViewRepresentable {
    let bridge: DisplayBridge
    let link: PreviewDisplayLink
    let onLayerReplaced: @MainActor () -> Void

    func makeCoordinator() -> PreviewDisplayLink { link }

    func makeUIView(context: Context) -> PreviewLayerContainer {
        let view = PreviewLayerContainer()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.host.isUserInteractionEnabled = false
        view.host.backgroundColor = .clear
        bridge.attach(layer: view.host.displayLayer, onLayerReplaced: onLayerReplaced)
        link.cardAppeared(view)
        return view
    }

    func updateUIView(_ uiView: PreviewLayerContainer, context: Context) {
        bridge.attach(layer: uiView.host.displayLayer, onLayerReplaced: onLayerReplaced)
        link.cardAppeared(uiView)
    }

    static func dismantleUIView(_ uiView: PreviewLayerContainer, coordinator: PreviewDisplayLink) {
        coordinator.cardGone(uiView)
    }
}

/// 卡片里装显示层的框。显示层的宿主是它的子视图、不是它自己：整屏操作那一页要把宿主借走，SwiftUI 管着的这个框
/// 得留在原地。
private final class PreviewLayerContainer: UIView {
    let host = LayerHostView()
}

private final class LayerHostView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        guard let typed = layer as? AVSampleBufferDisplayLayer else {
            preconditionFailure("LayerHostView.layer 必须是 AVSampleBufferDisplayLayer")
        }
        return typed
    }
}

extension UIView {
    /// 把显示层的宿主放进这个框里、撑满；已经在里面就不动。框里先前装着的别的宿主拿走。
    fileprivate func hold(_ host: UIView) {
        guard host.superview !== self else { return }
        for other in subviews { other.removeFromSuperview() }
        host.frame = bounds
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(host)
    }
}

/// 卡片里的预览和整屏操作那一页轮流装的同一个显示层。
///
/// 订画面、解码、往显示层里送的始终是卡片里那一个 `LivePreviewView`。整屏那一页不另订一次——另订一次手机要
/// 重发一幅完整画面，车机上会糊一下——只把装着显示层的那个视图借过去放进自己的框，收起时还给卡片。
/// 借和还都是把一个视图换个父视图，不经 SwiftUI 的状态。
@MainActor
public final class PreviewDisplayLink {
    /// 卡片里的那个框（显示层的宿主是它的）。
    private weak var card: PreviewLayerContainer?
    /// 整屏那一页的框；有它的时候显示层在它里面。
    private weak var borrower: UIView?

    public nonisolated init() {}

    /// 卡片的框建好了、或者 SwiftUI 又更新了它一次：显示层没借出去就在它里面，借出去了就把（可能是新的）宿主
    /// 交给借的那一头。
    fileprivate func cardAppeared(_ container: PreviewLayerContainer) {
        card = container
        (borrower ?? container).hold(container.host)
    }

    fileprivate func cardGone(_ container: PreviewLayerContainer) {
        if card === container { card = nil }
    }

    /// 整屏那一页的框建好了、或者又更新了一次：显示层借过来。
    fileprivate func borrow(into container: UIView) {
        borrower = container
        if let host = card?.host { container.hold(host) }
    }

    /// 整屏那一页的框拆了：显示层还给卡片。
    fileprivate func giveBack(from container: UIView) {
        guard borrower === container else { return }
        borrower = nil
        if let card { card.hold(card.host) }
    }
}

/// 整屏操作那一页里的画面：卡片的显示层借过来放在这个框里，不响应触控（触摸归盖在上面的 `PreviewTouchSurface`）。
struct PreviewBorrowedDisplay: UIViewRepresentable {
    let link: PreviewDisplayLink

    func makeCoordinator() -> PreviewDisplayLink { link }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        link.borrow(into: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        link.borrow(into: uiView)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: PreviewDisplayLink) {
        coordinator.giveBack(from: uiView)
    }
}
#else
/// 非 UIKit 平台占位（保证 macOS SwiftPM 编译通过）。
@MainActor
public struct LivePreviewView: View {
    public init(
        model: CastViewModel,
        hasPicture: Binding<Bool>,
        hasLivePicture: Binding<Bool> = .constant(false),
        isPlaying: Binding<Bool> = .constant(true)
    ) {
        _ = (model, hasPicture, hasLivePicture, isPlaying)
    }

    public var body: some View {
        Color.clear
    }
}

/// 非 UIKit 平台占位：没有显示层可借。
@MainActor
public final class PreviewDisplayLink {
    public nonisolated init() {}
}

struct PreviewBorrowedDisplay: View {
    let link: PreviewDisplayLink

    var body: some View {
        Color.clear
    }
}
#endif
#endif
