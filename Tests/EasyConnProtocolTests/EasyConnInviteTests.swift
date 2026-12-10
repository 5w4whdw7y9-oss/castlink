import Foundation
import XCTest

@testable import EasyConnProtocol

/// 邀请 phoneType → 车机传输类型分类。
final class EasyConnInviteTests: XCTestCase {
    /// 我们声明的就是正好 3 字符的 "iOS"——这是唯一能被判成 iOS WiFi App 的值之一。
    func testWeAdvertiseIOS() {
        XCTAssertEqual(EasyConnInvite.phoneType, "iOS")
        XCTAssertEqual(EasyConnInvite.phoneType.utf8.count, 3)
        XCTAssertEqual(EasyConnInvite.classify(phoneType: EasyConnInvite.phoneType), .iosWifiApp)
    }

    /// `phoneType` 须为正好 3 字符的 "IOS"/"iOS" 才按 iOS WiFi App 处理；其余均按安卓处理。
    func testClassificationMatchesWireRules() {
        XCTAssertEqual(EasyConnInvite.classify(phoneType: "iOS"), .iosWifiApp)
        XCTAssertEqual(EasyConnInvite.classify(phoneType: "IOS"), .iosWifiApp)
        // "iPhone"（6 字符）正是本仓库早期的 bug：长度不是 3 → 被判成安卓。
        XCTAssertEqual(EasyConnInvite.classify(phoneType: "iPhone"), .androidWifi)
        XCTAssertEqual(EasyConnInvite.classify(phoneType: "ios"), .androidWifi, "大小写敏感")
        XCTAssertEqual(EasyConnInvite.classify(phoneType: "Android"), .androidWifi)
        XCTAssertEqual(EasyConnInvite.classify(phoneType: ""), .androidWifi)
        XCTAssertEqual(EasyConnInvite.classify(phoneType: "iOS "), .androidWifi, "尾随空格=4 字符")
    }

    /// 从邀请 JSON 体分类；取不到 phoneType 按安卓。
    func testClassifyFromInviteBody() {
        let ios = Data(#"{"phoneType":"iOS","packageName":"castlink"}"#.utf8)
        XCTAssertEqual(EasyConnInvite.classify(inviteBody: ios), .iosWifiApp)
        let iphone = Data(#"{"phoneType":"iPhone"}"#.utf8)
        XCTAssertEqual(EasyConnInvite.classify(inviteBody: iphone), .androidWifi)
        XCTAssertEqual(EasyConnInvite.classify(inviteBody: Data(#"{}"#.utf8)), .androidWifi)
        XCTAssertEqual(EasyConnInvite.classify(inviteBody: Data("not json".utf8)), .androidWifi)
    }
}
