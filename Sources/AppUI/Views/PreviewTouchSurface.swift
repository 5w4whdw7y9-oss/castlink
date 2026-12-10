#if canImport(SwiftUI)
import CastLinkCore
import CastLinkPresentation
import SwiftUI

#if canImport(UIKit)
import UIKit

/// 整屏操作那一页上收触摸的一层，盖在画面上、和画面一样大。
///
/// 每根手指的每一下（按下、移动、抬起、系统取消）换成画面里的比例位置和槽位（`PreviewTouchMapper`：最多两根，
/// 多出来的不理），当场交出去。这一层被拿掉（切到「观看」、切了横竖、画面清掉了、这一页收起）或者被移出窗口时，
/// 还按着的手指各补一个「取消」，再说一声「不操作了」。
///
/// 这一页转 90° 显示时（`PreviewStageLayout`）这一层跟着一起转：系统给的位置是这一层自己坐标系里的，
/// 换算不用知道转没转。
struct PreviewTouchSurface: UIViewRepresentable {
    let videoWidth: Int
    let videoHeight: Int
    let send: @MainActor (TouchEvent) -> Void
    let stopped: @MainActor () -> Void

    func makeUIView(context: Context) -> PreviewTouchView {
        let view = PreviewTouchView()
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .clear
        configure(view)
        return view
    }

    func updateUIView(_ uiView: PreviewTouchView, context: Context) {
        configure(uiView)
    }

    static func dismantleUIView(_ uiView: PreviewTouchView, coordinator: ()) {
        uiView.releaseAll()
    }

    private func configure(_ view: PreviewTouchView) {
        view.videoWidth = videoWidth
        view.videoHeight = videoHeight
        view.send = send
        view.stopped = stopped
    }
}

final class PreviewTouchView: UIView {
    var videoWidth = 0
    var videoHeight = 0
    var send: (@MainActor (TouchEvent) -> Void)?
    var stopped: (@MainActor () -> Void)?
    private var mapper = PreviewTouchMapper()

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        forward(touches, .began)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        forward(touches, .moved)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        forward(touches, .ended)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        forward(touches, .cancelled)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { releaseAll() }
    }

    /// 这一层上还按着的手指各补一个「取消」，再说一声不操作了。这一层上没有手指按着时什么都不做：
    /// 「不操作了」放开的是预览那一头所有的手指，切横竖时旧的一层拆得稍晚的话，无条件说这一声会把用户刚在新的
    /// 一层上按下的那一根也放掉。切到「观看」、切横竖、收起那几种由视图模型自己说。
    func releaseAll() {
        let cancelled = mapper.cancelAll()
        guard !cancelled.isEmpty else { return }
        for touch in cancelled { send?(touch) }
        stopped?()
    }

    private func forward(_ touches: Set<UITouch>, _ phase: TouchEvent.Phase) {
        let geometry = PreviewGeometry(
            containerWidth: Double(bounds.width), containerHeight: Double(bounds.height),
            videoWidth: Double(videoWidth), videoHeight: Double(videoHeight))
        for touch in touches {
            let place = touch.location(in: self)
            let event = mapper.map(
                fingerID: ObjectIdentifier(touch).hashValue, phase: phase, x: Double(place.x),
                y: Double(place.y), in: geometry)
            if let event { send?(event) }
        }
    }
}
#else
/// 非 UIKit 平台占位：不收触摸。
struct PreviewTouchSurface: View {
    let videoWidth: Int
    let videoHeight: Int
    let send: @MainActor (TouchEvent) -> Void
    let stopped: @MainActor () -> Void

    var body: some View {
        Color.clear
    }
}
#endif
#endif
