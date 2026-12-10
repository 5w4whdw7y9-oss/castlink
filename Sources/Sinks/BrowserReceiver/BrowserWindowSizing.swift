import CastLinkCore
import CastLinkPorts
import Foundation

/// 画面编多大：固定用接收端配置的尺寸，还是跟着观众的窗口走。
public enum BrowserSizing: Sendable, Equatable {
    /// 固定用配置的尺寸（分辨率上限收紧之后的）。窗口多大都由网页自己等比缩放。
    case fixed
    /// 跟着在线观众里最大的那个窗口走：窗口比画面小，多编的像素谁也看不见，白费码率和手机的电；
    /// 窗口比画面大，画面被放大发虚。
    ///
    /// 内容源得能在投屏中途换尺寸（`ProjectionSource.reformat(to:)`）才能开：换不了的源，
    /// 编排器会在第一次改尺寸时以「协商失败」结束这次投屏。
    ///
    /// - Parameters:
    ///   - minimumChange: 宽或高和现在的比差出这个比例才改（拖动窗口的一点点变化不值得重新编码）。
    ///   - settle: 目标尺寸稳定这么久才改（拖动过程中不反复重编）。第一次知道窗口大小时不等。
    case followsLargestWindow(minimumChange: Double = 0.2, settle: TimeSpan = .seconds(1))
    /// 跟着「该听的那位观众」的屏幕走：它的窗口是多少屏幕像素就报多少（各边封在配置的上限以内、取偶数），
    /// 不保比例、不缩放、差一个像素也报。给换尺寸要整条重来的内容源用——车载界面：手机按报的像素原样画，
    /// 页面按一比一物理像素显示，不缩放。这里只管经 `formatChanges` 报，认不认、
    /// 换不换由上层定（上层会把报上来的像素规整成手机画得了的，和现在一样就压下）。
    ///
    /// - 听谁的：最先连上的那一位；页面地址带 `follow=0` 的（只是来看的、自动跑的）不算。它走了、过了
    ///   `settle` 还没回来，轮到剩下的人里最早的。会话拆了重来之后各位重新连上的先后是乱的，所以「上一次
    ///   听的是谁」跨会话记着（按页面自己起的编号）：它回来就还听它，别人先到也得等过 `settle`。
    /// - 什么时候报：这一次投屏头一次知道该听的那位的窗口，不等；之后变了，稳定 `settle` 才报，而且离上一次
    ///   报至少隔 `minimumInterval`（拖窗口的人不会让画面一直黑着）。和现在的画面一样大就不报；同一个像素
    ///   不报第二次（上一次报的跨会话记着——上层规整之后可能和报的差几个像素，新会话上再报一遍没有用）。
    case followsLeadViewer(settle: TimeSpan = .milliseconds(2500), minimumInterval: TimeSpan = .seconds(10))
}

/// 「按观众窗口定编码尺寸」的算法部分（纯计算）。
enum BrowserWindowSizing {
    /// 一边最小编到这么多像素：再小的窗口也照这个编，免得编码器不认。
    static let minimumSide = 64

    /// 给定各在线观众的窗口（屏幕像素），该把画面编成多大；没有人报过窗口时为 nil（维持现状）。
    ///
    /// 取面积最大的窗口，等比缩进上限的框里（只缩不放），宽高取偶数。画面比例由窗口定：内容源会把手机画面
    /// 等比放进这个尺寸、四周留黑，所以给它窗口的形状，手机画面在窗口里能放到最大。
    /// 上限不分横竖：配置的是 1920×1080 的话，竖着的窗口最大给到 1080×1920。
    static func target(windows: [BrowserWire.ViewPixels], ceilingWidth: Int, ceilingHeight: Int) -> (
        width: Int, height: Int
    )? {
        guard
            let largest = windows.filter({ $0.width > 0 && $0.height > 0 })
                .max(by: { $0.width * $0.height < $1.width * $1.height })
        else { return nil }
        let (long, short) = (max(ceilingWidth, ceilingHeight), min(ceilingWidth, ceilingHeight))
        let portrait = largest.height > largest.width
        let fitted = VideoGeometry.fit(
            width: largest.width, height: largest.height, maxWidth: portrait ? short : long,
            maxHeight: portrait ? long : short)
        return (max(minimumSide, fitted.width / 2 * 2), max(minimumSide, fitted.height / 2 * 2))
    }

    /// 「跟着该听的那位的屏幕」报多少像素：窗口的屏幕像素各边封在上限以内、取偶数，不保比例——内容源按这个
    /// 像素原样画，画面不大于窗口，页面就摆得下一比一。上限不分横竖：竖着的窗口拿横竖对调的上限去封，报出去的
    /// 仍然是竖的（上层看得出来，它不为竖窗口重来）。窗口大小不对（没报、报 0）时为 nil。
    static func screenTarget(window: BrowserWire.ViewPixels, ceilingWidth: Int, ceilingHeight: Int) -> (
        width: Int, height: Int
    )? {
        guard window.width > 0, window.height > 0 else { return nil }
        let (long, short) = (max(ceilingWidth, ceilingHeight), min(ceilingWidth, ceilingHeight))
        let portrait = window.height > window.width
        let width = min(window.width, portrait ? short : long)
        let height = min(window.height, portrait ? long : short)
        return (max(minimumSide, width / 2 * 2), max(minimumSide, height / 2 * 2))
    }

    /// 新尺寸和现在的比，变化够不够大（宽或高有一个差出 `minimumChange`）。
    static func differsEnough(
        _ candidate: (width: Int, height: Int), from current: (width: Int, height: Int), minimumChange: Double
    ) -> Bool {
        func changed(_ new: Int, _ old: Int) -> Bool {
            guard old > 0 else { return new != old }
            return abs(Double(new - old)) > minimumChange * Double(old)
        }
        return changed(candidate.width, current.width) || changed(candidate.height, current.height)
    }
}
