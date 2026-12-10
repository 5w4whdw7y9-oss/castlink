import CastLinkCore
import Foundation

/// 手机整屏预览的方向（支持不依赖系统方向锁、由按钮在竖屏与横屏间切换）。
public enum PreviewRotation: Sendable, Equatable {
    /// 竖屏正显（画面未旋转，上下留黑边）。
    case upright
    /// 顺时针旋转 90°（宽屏画面铺满手机长边，左右或上下留黑边）。
    case clockwise90
    /// 逆时针旋转 90°。
    case counterclockwise90
}

/// 预览容器内的二维矩形（与容器坐标系一致，左上角为原点）。
public struct PreviewRect: Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// 预览画面在容器中的几何摆放（等比居中、不拉伸、超出部分留黑边）。
public struct PreviewGeometry: Sendable, Equatable {
    public let containerWidth: Double
    public let containerHeight: Double
    public let videoWidth: Double
    public let videoHeight: Double
    public let rotation: PreviewRotation

    public init(
        containerWidth: Double, containerHeight: Double, videoWidth: Double, videoHeight: Double,
        rotation: PreviewRotation = .upright
    ) {
        self.containerWidth = containerWidth
        self.containerHeight = containerHeight
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.rotation = rotation
    }

    /// 视频画面经 `rotation` 后按比例居中放进容器的实际可见矩形（黑边之外）；任一边非正则返回 nil。
    public var contentRect: PreviewRect? {
        guard containerWidth.isFinite, containerHeight.isFinite, videoWidth.isFinite, videoHeight.isFinite,
            containerWidth > 0, containerHeight > 0, videoWidth > 0, videoHeight > 0
        else { return nil }
        let displayedW: Double
        let displayedH: Double
        switch rotation {
        case .upright:
            displayedW = videoWidth
            displayedH = videoHeight
        case .clockwise90, .counterclockwise90:
            displayedW = videoHeight
            displayedH = videoWidth
        }
        let scale = min(containerWidth / displayedW, containerHeight / displayedH)
        let width = displayedW * scale
        let height = displayedH * scale
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return PreviewRect(
            x: (containerWidth - width) / 2,
            y: (containerHeight - height) / 2,
            width: width,
            height: height)
    }
}

/// 手机预览区触摸坐标换算与多指槽位分配（纯值类型，零界面框架依赖）。
///
/// 规矩对齐车机浏览器（`BrowserReceiverPage`）：
/// - 按下（`.began`）落在黑边上不触发触摸，该手指后续移动/抬起亦整段忽略；
/// - 画内按下后拖入黑边，坐标贴边夹紧到 `0…1` 继续上报；
/// - 旋转 90° 显示时自动做逆变换，还原为原视频画面的归一化坐标（左上 `(0, 0)`、右下 `(1, 1)`）；
/// - 为底层触摸标识分配最小空闲槽位 `0..<maxContacts`（默认 2 指，对齐 CarPlay HID 描述符），超出槽数时忽略至抬起；
/// - 退出操作、预览隐藏或切换横竖屏时调 `cancelAll()` 产出所有未抬手指的 `.cancelled` 事件并清空状态。
public struct PreviewTouchMapper: Sendable {
    public let maxContacts: Int

    private struct ActiveContact: Sendable {
        let slot: Int
        var lastPoint: NormalizedPoint
    }

    private var active: [Int: ActiveContact] = [:]

    public init(maxContacts: Int = 2) {
        self.maxContacts = max(1, maxContacts)
    }

    /// 当前正按着的手指数。
    public var activeContactCount: Int { active.count }

    /// 把容器坐标 `(x, y)` 换算成原视频画面归一化 `TouchEvent`；落在黑边按下或超槽位时返回 nil。
    ///
    /// 在册手指收到 `.ended` / `.cancelled` 时，即便此刻视图退化（`contentRect == nil`）或坐标非有限，
    /// 仍必释放槽位并沿用该指最后一次已知坐标回报，避免槽位泄漏或远端手指粘连。
    public mutating func map(
        fingerID: Int, phase: TouchEvent.Phase, x: Double, y: Double, in geometry: PreviewGeometry
    ) -> TouchEvent? {
        switch phase {
        case .ended, .cancelled:
            guard let contact = active.removeValue(forKey: fingerID) else { return nil }
            let point: NormalizedPoint
            if x.isFinite, y.isFinite, let rect = geometry.contentRect {
                let rawU = (x - rect.x) / rect.width
                let rawV = (y - rect.y) / rect.height
                point = Self.videoPoint(
                    u: min(1, max(0, rawU)), v: min(1, max(0, rawV)), rotation: geometry.rotation)
            } else {
                point = contact.lastPoint
            }
            return TouchEvent(phase: phase, point: point, pointerID: contact.slot)

        case .began:
            guard x.isFinite, y.isFinite, let rect = geometry.contentRect else { return nil }
            let rawU = (x - rect.x) / rect.width
            let rawV = (y - rect.y) / rect.height
            // 按下落在黑边上：不响应，也不登记此手指。
            guard rawU >= 0, rawU <= 1, rawV >= 0, rawV <= 1 else { return nil }
            // 同一根手指已在册时忽略重复按下（不向内容源连发两次 `.began`）。
            guard active[fingerID] == nil, let slot = firstFreeSlot() else { return nil }
            let point = Self.videoPoint(u: rawU, v: rawV, rotation: geometry.rotation)
            active[fingerID] = ActiveContact(slot: slot, lastPoint: point)
            return TouchEvent(phase: .began, point: point, pointerID: slot)

        case .moved:
            guard x.isFinite, y.isFinite, let rect = geometry.contentRect, var contact = active[fingerID]
            else { return nil }
            let rawU = (x - rect.x) / rect.width
            let rawV = (y - rect.y) / rect.height
            let point = Self.videoPoint(
                u: min(1, max(0, rawU)), v: min(1, max(0, rawV)), rotation: geometry.rotation)
            contact.lastPoint = point
            active[fingerID] = contact
            return TouchEvent(phase: .moved, point: point, pointerID: contact.slot)
        }
    }

    /// 退出操作、预览隐藏或切旋转时，把所有仍按着的手指按槽位升序生成 `.cancelled` 事件并清空状态。
    public mutating func cancelAll() -> [TouchEvent] {
        let cancelled = active.values
            .sorted { $0.slot < $1.slot }
            .map { TouchEvent(phase: .cancelled, point: $0.lastPoint, pointerID: $0.slot) }
        active.removeAll()
        return cancelled
    }

    private func firstFreeSlot() -> Int? {
        let used = Set(active.values.map(\.slot))
        return (0..<maxContacts).first { !used.contains($0) }
    }

    private static func videoPoint(u: Double, v: Double, rotation: PreviewRotation) -> NormalizedPoint {
        switch rotation {
        case .upright:
            return NormalizedPoint(x: u, y: v)
        case .clockwise90:
            // 顺时针转 90°：原左上(0,0)在右上(u=1,v=0)，原右上(1,0)在右下(u=1,v=1)。
            return NormalizedPoint(x: v, y: 1 - u)
        case .counterclockwise90:
            // 逆时针转 90°：原左上(0,0)在左下(u=0,v=1)，原右上(1,0)在左上(u=0,v=0)。
            return NormalizedPoint(x: 1 - v, y: u)
        }
    }
}
