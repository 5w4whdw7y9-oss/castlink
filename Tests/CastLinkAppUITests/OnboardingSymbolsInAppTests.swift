#if canImport(SwiftUI)
import CastLinkPresentation
import XCTest

@testable import CastLinkAppUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// 引导页上的图标是按名字向系统要的：名字写错了编译不报，屏上那一格是空的。这里逐个问系统有没有这个名字，
/// 并钉住第 2 页三步各配哪一个——步子的意思变了，图标要跟着换。
@MainActor
final class OnboardingSymbolsInAppTests: XCTestCase {
    func testEveryPageAndEveryStepHasASymbolTheSystemKnows() {
        XCTAssertEqual(OnboardingView.symbols.count, Onboarding.pageCount, "每一页顶上一个")
        XCTAssertEqual(
            OnboardingView.optionSymbols, ["car.fill", "iphone.radiowaves.left.and.right", "airplayvideo"],
            "车机上打开投屏应用、手机开着蓝牙靠近车机、车机出现后点开始投屏")
        for copy in [CastCopy.chineseSimplified, .english] {
            XCTAssertEqual(copy.onboardingPages[1].options.count, OnboardingView.optionSymbols.count)
        }

        XCTAssertFalse(systemHas(symbol: "castlink.no.such.symbol"), "问法要分得出有和没有")
        for name in OnboardingView.symbols + OnboardingView.optionSymbols {
            XCTAssertTrue(systemHas(symbol: name), "系统里没有叫 \(name) 的图标")
        }
    }

    private func systemHas(symbol name: String) -> Bool {
        #if canImport(AppKit)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        #elseif canImport(UIKit)
        return UIImage(systemName: name) != nil
        #else
        return true
        #endif
    }
}
#endif
