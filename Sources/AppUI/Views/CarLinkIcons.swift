#if canImport(SwiftUI)
import CastLinkPresentation
import SwiftUI

/// 首页那张车机表里紧跟在车机名字后面的小图标：这台车是哪一路搜到的（蓝牙、Wi‑Fi），此刻正在用的是哪一路。
///
/// 一个图标是一个正方形的色块，图形在中间镂空（透出底下那一格的颜色，不是白色的图形盖在色块上），色块外面
/// 没有框。正在用的那一路色块是强调色，没在用的是灰色。旁白不念它们，怎么搜到的并在那一行的一整句里
/// （`CastPresentation.spokenHowFound`）。
struct CarLinkIcons: View {
    let links: [CarLink]
    let inUse: CarLink?

    var body: some View {
        HStack(spacing: 5) {
            ForEach(links, id: \.self) { link in
                CarLinkIcon(link: link, lit: link == inUse)
            }
        }
        .accessibilityHidden(true)
    }
}

/// 一个小图标。两种一样大、一样的角；蓝牙那一个系统图标库里没有，照同一个样子自己画（色块里把那一笔折线挖掉）。
struct CarLinkIcon: View {
    let link: CarLink
    let lit: Bool
    /// 跟着字号放大：和名字差不多高，不撑高那一行。
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 18

    var body: some View {
        RoundedRectangle(cornerRadius: side * 0.25, style: .continuous)
            .fill(lit ? Color.accentColor : Color.gray)
            .overlay {
                // 图形那一块从色块里挖掉：先画成不透明的，再叫它把底下的色块擦掉。
                glyph.foregroundStyle(Color.black).blendMode(.destinationOut)
            }
            .compositingGroup()
            .frame(width: side, height: side)
    }

    @ViewBuilder private var glyph: some View {
        switch link {
        case .bluetooth:
            BluetoothMark().frame(width: side * 0.34, height: side * 0.58)
        case .wifi:
            Image(systemName: "wifi").font(.system(size: side * 0.58, weight: .bold))
        }
    }
}

/// 蓝牙的标记，一笔折线画成：系统图标库里没有它。
struct BluetoothMark: View {
    var body: some View {
        GeometryReader { box in
            let (width, height) = (box.size.width, box.size.height)
            Path { path in
                path.move(to: CGPoint(x: 0, y: height * 0.25))
                path.addLine(to: CGPoint(x: width, y: height * 0.75))
                path.addLine(to: CGPoint(x: width * 0.5, y: height))
                path.addLine(to: CGPoint(x: width * 0.5, y: 0))
                path.addLine(to: CGPoint(x: width, y: height * 0.25))
                path.addLine(to: CGPoint(x: 0, y: height * 0.75))
            }
            .stroke(style: StrokeStyle(lineWidth: max(1.4, width * 0.2), lineCap: .round, lineJoin: .round))
        }
    }
}
#endif
