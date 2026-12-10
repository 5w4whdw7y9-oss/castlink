import Foundation

/// 手机按报给它的像素和物理宽度定画布的那套算法。
///
/// 手机每一遍算出两块画布，用哪一块是它给这台「车」存的设置（车载界面「设置 › 显示 › 智能显示缩放」）：
/// - `original`：像素本身；折成点不到 240 点高的抬到 240 点。那个设置关着时用它，和报的毫米无关。
/// - `optimal`：宽 = 毫米 × 2.655 × 倍图，取最近的偶数；高按像素的宽高比折（不看报的物理高度）；同样不少于
///   240 点高。那个设置开着时用它，新配对的手机默认开着。
///
/// 依据（真机的系统日志）：
/// - `optimal`：像素 1920×1080 报 200 / 241 / 250 / 300 / 361 毫米、像素 1592×896 报 200 毫米、像素 1904×672 报
///   200 毫米，每一遍 2 倍图和 3 倍图各一块，共 14 块，照 2.655 这个系数算都对得上。
/// - 正好夹在两个偶数中间的值往哪边取不固定：200 毫米 3 倍图是 1593，像素 1920×1080 时手机取 1592，像素
///   1592×896 时取 1594。所以这种值这里不给确定的答案（`optimalCanvas` 返回 nil）。
/// - `original`：三种像素各见过，1904×672 的是 2040×720（3 倍图下 672 只有 224 点）。
/// - 倍图：像素 1920×1080 报 200 / 241 / 250 / 300 / 361 毫米都是 3 倍图；1592×896 报 200 毫米是 3 倍图；
///   1904×672 报 200 毫米是 3 倍图、报 358 毫米是 2 倍图。手机怎么挑的没读出来（同样每英寸 135 像素，1920×1080
///   报 361 仍是 3 倍图），所以几倍图由调用的人给。
/// - **2 倍图那一遍和上面两条对不上**：1904×672 报 358 毫米，照 `optimal` 的算法 2 倍图该是 1900×670，手机日志里
///   三块（`original` / `optimal` / `undefined`）都是 1904×672、`allowsSmartZoom: false`。只有这一遍，规律没读
///   出来；这里的两个函数照旧只在 3 倍图上有依据。
/// - 手机只认整数毫米：报 361.6 它记成 361。
enum PhoneCanvasModel {
    static let pointsPerMM = 2.655
    static let minimumHeightPoints = 240.0

    /// 手机不看毫米的那一块画布（它日志里的 `original`）。给的数不成立、或者抬高之后宽正好夹在两个偶数中间
    /// 时为 nil。
    static func originalCanvas(width: Int, height: Int, pointScale: Int) -> (width: Int, height: Int)? {
        guard width > 0, height > 0, pointScale > 0 else { return nil }
        let floor = Int(minimumHeightPoints) * pointScale
        guard height < floor else { return (width, height) }
        let across = nearestEven(Double(floor) * Double(width) / Double(height))
        return across.tied ? nil : (across.value, floor)
    }

    /// 手机按毫米算的那一块画布（它日志里的 `optimal`）。给的数不成立、或者有一边正好夹在两个偶数中间
    /// （手机往哪边取不固定）时为 nil。
    static func optimalCanvas(physicalWidthMM: Double, width: Int, height: Int, pointScale: Int) -> (
        width: Int, height: Int
    )? {
        guard width > 0, height > 0, pointScale > 0, physicalWidthMM.isFinite, physicalWidthMM > 0 else {
            return nil
        }
        var wide = physicalWidthMM * pointsPerMM
        var tall = wide * Double(height) / Double(width)
        if tall < minimumHeightPoints {
            tall = minimumHeightPoints
            wide = tall * Double(width) / Double(height)
        }
        let (across, down) = (nearestEven(wide * Double(pointScale)), nearestEven(tall * Double(pointScale)))
        guard !across.tied, !down.tied else { return nil }
        return (across.value, down.value)
    }

    /// 最近的偶数。`tied`：正好在两个偶数中间（差不到百万分之一），这时 `value` 是小的那个。
    static func nearestEven(_ value: Double) -> (value: Int, tied: Bool) {
        let lower = Int((value / 2).rounded(.down)) * 2
        let past = value - Double(lower)
        if abs(past - 1) < 1e-6 { return (lower, true) }
        return (past < 1 ? lower : lower + 2, false)
    }

    /// 这一倍图下报多少**整数**毫米宽，手机按毫米算的那块画布正好就是这个像素——这时两块画布是同一块
    /// （够高、没被抬的像素，`original` 就是它自己），那个设置开着关着都不缩放。
    ///
    /// 没有这样的整数是 nil（比如 2560×1440：321 是 2556，322 是 2564）；不到 240 点高的像素也是 nil（按毫米算的
    /// 那块不会比 240 点矮，对不上）。
    ///
    /// 有的话是哪些（下面的「正中」是 像素宽 ÷（2.655 × 倍图），一般不是整数）：
    /// - 一般的像素最多一个，在正中两边的两个整数里（相邻两个整数毫米差 2.655 × 倍图 个像素，比 2 大，取到同一个
    ///   偶数上的最多一个，离正中不到半毫米）。
    /// - 正好 240 点高的像素（3 倍图下 720 高，比如 1920×720）是一片：毫米小到按毫米算的高不足 240 点、被抬回
    ///   240 点的都行，也就是比正中小的整数都行，最大的是正中往下取的那个。【照算法推的：抬到 240 点这一条真机上
    ///   只在 1904×672 上见过，正好 240 点高的像素没跑过。】
    ///
    /// 所以先看正中往上取的，再看往下取的（两个都行只会出在 240 点高的像素上，这时往上取的那个离正中近）。
    static func pixelExactPhysicalWidthMM(width: Int, height: Int, pointScale: Int) -> Double? {
        func exact(_ millimeters: Double) -> Bool {
            guard
                let drawn = optimalCanvas(
                    physicalWidthMM: millimeters, width: width, height: height, pointScale: pointScale)
            else { return false }
            return drawn.width == width && drawn.height == height
        }
        let middle = Double(width) / (Double(pointScale) * pointsPerMM)
        return [middle.rounded(.up), middle.rounded(.down)].first(where: exact)
    }
}
