import CastLinkPresentation
import XCTest

/// 第一次打开的引导：走完之前不找车机，权限说明那一页不能跳过。
final class OnboardingTests: XCTestCase {
    func testOnboardingEndsOnThePermissionPage() {
        var onboarding = Onboarding()
        XCTAssertEqual(onboarding.page, 0)
        XCTAssertTrue(onboarding.canSkip)
        XCTAssertFalse(onboarding.advance())
        XCTAssertFalse(onboarding.advance())
        XCTAssertEqual(onboarding.page, 2)
        XCTAssertTrue(onboarding.isOnPermissionPage)
        XCTAssertFalse(onboarding.canSkip, "权限说明那一页不能跳过")
        XCTAssertTrue(onboarding.advance(), "权限说明那一页上的「开始找车机」结束引导")
        XCTAssertEqual(onboarding.page, 2)

        var skipped = Onboarding()
        skipped.skip()
        XCTAssertTrue(skipped.isOnPermissionPage, "跳过只跳到权限说明")
    }

    func testOnboardingCopyHasEveryPage() {
        for copy in [CastCopy.chineseSimplified, .english] {
            let pages = copy.onboardingPages
            XCTAssertEqual(pages.count, Onboarding.pageCount)
            XCTAssertEqual(pages.map(\.options.count), [0, 3, 0], "第 2 页列头一回使用时的三步")
            XCTAssertEqual(pages.map { $0.note != nil }, [false, true, false], "只有第 2 页在三步下面带一行小字")
        }
        XCTAssertEqual(CastCopy.english.onboardingDone, "Start Searching")
    }

    /// 正路是蓝牙：App 经蓝牙发现车机、向它取热点、自己连上。第 2 页讲这一条，手动去系统设置里连热点只是下面一行
    /// 小字；第 3 页把接下来的两个系统许可（本地网络、蓝牙）一起讲清楚。
    func testTheSecondPageLeadsWithBluetoothAndTheThirdNamesBothPermissions() {
        let zh = CastCopy.chineseSimplified.onboardingPages
        XCTAssertEqual(zh[1].title, "连接车机")
        XCTAssertEqual(zh[1].body, "CastLink 通过蓝牙发现车机，并自动连接车机热点。首次使用时：")
        XCTAssertEqual(zh[1].options, ["在车机上打开投屏应用", "打开手机蓝牙，靠近车机", "车机出现后，轻点「开始投屏」"])
        XCTAssertEqual(zh[1].note, "无法使用蓝牙时，也可在手机的「设置 › 无线局域网」中连接车机热点。")
        XCTAssertEqual(zh[2].title, "允许本地网络和蓝牙")
        XCTAssertEqual(zh[2].body, "CastLink 通过蓝牙发现车机，通过本地网络传输画面。系统将分别请求授权，请允许。")

        let en = CastCopy.english.onboardingPages
        XCTAssertEqual(en[1].title, "Connect to Your Car")
        XCTAssertEqual(
            en[1].options,
            [
                "Open the projection app on the car",
                "Turn on Bluetooth on your iPhone and stay near the car",
                "When the car appears, tap Start Casting",
            ])
        XCTAssertEqual(en[2].title, "Allow Local Network and Bluetooth")

        // 三步里的按钮名就是首页那个按钮上的字；手动那条路的说法和首页蓝牙那一组里的同一句对得上。
        for copy in [CastCopy.chineseSimplified, .english] {
            let page = copy.onboardingPages[1]
            XCTAssertTrue(page.options[2].contains(copy.startCasting), page.options[2])
            let leading = page.options + [page.body]
            XCTAssertFalse(leading.contains { $0.contains("无线局域网") || $0.contains("Wi‑Fi") }, "\(leading)")
        }
        XCTAssertTrue(zh[1].note?.hasSuffix("也可在手机的「设置 › 无线局域网」中连接车机热点。") == true)
    }

    /// 配对不是必经的一步：经蓝牙向车机取热点，多数时候连上就通，没有等人点「配对」的那一段。引导里不把它写成
    /// 一步；车机真要求配对时，首页那一组当场会说。
    func testTheStepsDoNotMakePairingAStepEveryoneTakes() {
        for copy in [CastCopy.chineseSimplified, .english] {
            let page = copy.onboardingPages[1]
            let said = page.options + [page.title, page.body, page.note ?? ""]
            XCTAssertFalse(said.contains { $0.contains("配对") || $0.lowercased().contains("pair") }, "\(said)")
        }
    }
}
