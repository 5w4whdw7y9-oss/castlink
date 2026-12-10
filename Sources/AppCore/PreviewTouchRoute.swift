import CastLinkCore
import Foundation

/// 预览上的触摸此刻往哪里送：最近开始的那一趟投屏的编排器。
///
/// 界面在触摸回调里直接叫控制器的 `previewTouch(_:)`——不等、不进控制器自己的队（移动时每秒上百次，
/// 先后还不能乱）——所以「往哪一趟送」另放一份在锁后面：控制器开始一趟时指过去，自己叫停一趟时拿掉。
/// 自己结束的那一趟（内容源结束了、失败了、要为换画面格式重来）不用拿：它的编排器收尾时已经不收了
/// （答 `.notCasting`），下一趟开始时这里换成新的。
final class PreviewTouchRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var coordinator: SessionCoordinator?

    var current: SessionCoordinator? { lock.withLock { coordinator } }

    func tripBegan(_ coordinator: SessionCoordinator) {
        lock.withLock { self.coordinator = coordinator }
    }

    func tripEnded() {
        lock.withLock { coordinator = nil }
    }
}
