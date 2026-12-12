import CastLinkPresentation
import Foundation
import XCTest

/// 认「快捷指令」那两条链接：`castlink://start` / `castlink://stop`。
/// 认错一条的后果很实在——自动化会在不该投的时候投、该停的时候不停，所以多写了几个「不该认」的样子。
final class ShortcutLinkTests: XCTestCase {
    /// 解析不出来的（`castlink://` 这种空主机名在 corelibs 上就是 nil）自然也算不认，不当成用例失败。
    private func command(_ text: String) -> CastShortcutLink.Command? {
        guard let url = URL(string: text) else { return nil }
        return CastShortcutLink.command(for: url)
    }

    func testTheTwoLinksAreTheOnesShownInSettings() {
        XCTAssertEqual(CastShortcutLink.start, "castlink://start")
        XCTAssertEqual(CastShortcutLink.stop, "castlink://stop")
        // 设置页显示的和解析用的是同一个字符串：改了其中一个不会只剩另一半对
        XCTAssertEqual(command(CastShortcutLink.start), .start)
        XCTAssertEqual(command(CastShortcutLink.stop), .stop)
    }

    func testStartAndStop() {
        XCTAssertEqual(command("castlink://start"), .start)
        XCTAssertEqual(command("castlink://stop"), .stop)
    }

    /// 大小写、结尾的斜杠、查询串都不影响：自动化里手写链接的人不会正好写成一个样子。
    func testToleratedShapes() {
        for text in ["castlink://START", "castlink://Start/", "castlink://start?from=shortcut"] {
            XCTAssertEqual(command(text), .start, text)
        }
        XCTAssertEqual(command("castlink://Stop/"), .stop)
    }

    /// 别的 scheme、别的主机、只有 scheme 都没有的：不认（App 可能因为别的原因被拎起来）。
    func testUnknownLinks() {
        for text in [
            "casтlink://start", "castlinks://start", "https://castlink/start", "castlink://",
            "castlink://begin", "castlink://", "castlink://start/stop"
        ] {
            XCTAssertNil(command(text), text)
        }
    }
}
