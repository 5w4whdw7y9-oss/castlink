#if canImport(SwiftUI)
import CastLinkPresentation
import SwiftUI

/// 第一次打开的引导，盖住整个界面。走完之前不找车机，见 `Onboarding`。
///
/// 用按钮翻页、不用左右滑：权限说明那一页不能被滑过去。
@MainActor
struct OnboardingView: View {
    @ObservedObject var model: CastViewModel
    let onboarding: Onboarding
    @Environment(\.isCompactHeight) private var isCompactHeight

    /// 三页顶上的大图标。图标是按名字向系统要的，名字写错了编译不报、屏上那一格是空的：用例逐个问系统有没有。
    static let symbols = ["airplayvideo", "car.fill", "antenna.radiowaves.left.and.right"]
    /// 第 2 页三步：车机上打开投屏应用、手机开着蓝牙靠近车机、车机出现后点开始投屏。
    static let optionSymbols = ["car.fill", "iphone.radiowaves.left.and.right", "airplayvideo"]

    var body: some View {
        VStack(spacing: 0) {
            skipBar
            if isCompactHeight {
                // 横放：图在左、字在右，「继续」在右下，不用滚就点得到。
                HStack(alignment: .top, spacing: 28) {
                    art(side: 96, symbolSize: 44)
                    ScrollView { pageText(leading: true) }
                }
                HStack(spacing: 16) {
                    pageDots
                    Spacer()
                    nextButton.frame(maxWidth: 320)
                }
                .padding(.top, 8)
            } else {
                ScrollView {
                    VStack(spacing: 16) {
                        art(side: 120, symbolSize: 56).padding(.vertical, 12)
                        pageText(leading: false)
                    }
                    .frame(maxWidth: .infinity)
                }
                VStack(spacing: 16) {
                    pageDots
                    nextButton
                }
                .padding(.top, 12)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
        .animation(.default, value: onboarding.page)
    }

    private var skipBar: some View {
        HStack {
            Spacer()
            if onboarding.canSkip {
                Button {
                    model.skipOnboarding()
                } label: {
                    Text(model.copy.onboardingSkip)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
        }
        .frame(minHeight: 44)
    }

    private func art(side: CGFloat, symbolSize: CGFloat) -> some View {
        Image(systemName: Self.symbols[onboarding.page])
            .font(.system(size: symbolSize))
            .foregroundStyle(.tint)
            .frame(width: side, height: side)
            .background(
                Color.accentColor.opacity(0.14),
                in: RoundedRectangle(cornerRadius: side / 4, style: .continuous)
            )
            .accessibilityHidden(true)
    }

    private func pageText(leading: Bool) -> some View {
        let page = model.copy.onboardingPages[onboarding.page]
        let alignment: TextAlignment = leading ? .leading : .center
        return VStack(alignment: leading ? .leading : .center, spacing: 16) {
            Text(page.title)
                .font(leading ? .title.bold() : .largeTitle.bold())
                .multilineTextAlignment(alignment)
            Text(page.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(alignment)
            if !page.options.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(Array(page.options.enumerated()), id: \.offset) { index, option in
                            Label(
                                option,
                                systemImage: Self.optionSymbols[min(index, Self.optionSymbols.count - 1)])
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 8)
            }
            // 另一条路只是备着的：小一号、次要色，跟在那几步下面，和它们一样靠左
            if let note = page.note {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: leading ? .leading : .center)
    }

    private var pageDots: some View {
        HStack(spacing: 8) {
            ForEach(0..<Onboarding.pageCount, id: \.self) { index in
                Circle()
                    .fill(index == onboarding.page ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: 7, height: 7)
            }
        }
        .accessibilityHidden(true)
    }

    private var nextButton: some View {
        Button {
            model.advanceOnboarding()
        } label: {
            Text(onboarding.isOnPermissionPage ? model.copy.onboardingDone : model.copy.onboardingNext)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
}
#endif
