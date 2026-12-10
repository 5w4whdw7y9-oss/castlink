#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppUI

/// 仿真里那台车机的投屏协议。写在类外面：用例类隔离在主线程上，等待用的闭包不在。
private let easyConn = SinkID("easyconn.reverse")

/// 设置页「关于」里的源代码仓库一行：显示简短地址、轻点把完整仓库地址交给系统浏览器打开，投屏进行中也不拦截。
@MainActor
final class SettingsAboutRepositoryInAppTests: XCTestCase {
    func testTappingRepositoryLinkOpensTheRepositoryURLInBothLanguages() async {
        let world = DemoWorld(clock: VirtualClock())
        let snapshot = await world.controller.snapshot

        for (copy, expectedTitle, expectedHint) in [
            (CastCopy.chineseSimplified, "源代码", "在浏览器中打开"),
            (CastCopy.english, "Source Code", "Opens in browser"),
        ] {
            let model = CastViewModel(controller: world.controller, initial: snapshot, copy: copy)
            var opened: [URL] = []
            let row = RepositoryLinkRow(link: model.presentation.repositoryLink) { opened.append($0) }

            XCTAssertEqual(row.link.title, expectedTitle)
            XCTAssertEqual(row.link.display, "github.com/nononc/castlink")
            XCTAssertEqual(row.link.accessibilityHint, expectedHint)

            row.tap()
            XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/nononc/castlink"])
        }
    }

    func testRepositoryLinkRemainsActionableWhileCasting() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == easyConn }
        }
        let listed = await world.controller.snapshot
        let car = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == easyConn })
        let model = CastViewModel(controller: world.controller, initial: listed, copy: .chineseSimplified)
        model.start()
        defer { model.stop() }

        await world.controller.cast(to: car)
        try await world.waitUntil("控制器已开始投屏") { $0.session != nil }
        let deadline = Date().addingTimeInterval(10)
        while model.snapshot.session == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertNotNil(model.snapshot.session)

        var opened: [URL] = []
        let row = RepositoryLinkRow(link: model.presentation.repositoryLink) { opened.append($0) }
        row.tap()
        XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/nononc/castlink"])

        // 同步守住设置页接线与所有通往「关于」的路径：无论加在 body、trailingSections、aboutSection 还是行定义上都不允许置灰。
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let rawSource = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/SettingsView.swift"), encoding: .utf8
        )
        let uncommented =
            rawSource
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                return trimmed.hasPrefix("//") ? "" : String(line)
            }
            .joined(separator: "\n")
        func extractBlock(startingWith header: String, in text: String) -> String? {
            guard let start = text.range(of: header)?.lowerBound,
                let open = text[start...].firstIndex(of: "{")
            else { return nil }
            var depth = 0
            var index = open
            while index < text.endIndex {
                let c = text[index]
                if c == "{" {
                    depth += 1
                } else if c == "}" {
                    depth -= 1
                    if depth == 0 { return String(text[start...index]) }
                }
                index = text.index(after: index)
            }
            return nil
        }
        let settingsView = try XCTUnwrap(
            extractBlock(startingWith: "struct SettingsView: View {", in: uncommented))
        let bodyBlock = try XCTUnwrap(extractBlock(startingWith: "var body: some View {", in: settingsView))
        let trailingBlock = try XCTUnwrap(
            extractBlock(startingWith: "private func trailingSections(", in: settingsView))
        let aboutBlock = try XCTUnwrap(
            extractBlock(startingWith: "private var aboutSection: some View {", in: settingsView))
        let rowBlock = try XCTUnwrap(
            extractBlock(startingWith: "struct RepositoryLinkRow: View {", in: uncommented))
        XCTAssertTrue(
            aboutBlock.contains("RepositoryLinkRow(link: model.presentation.repositoryLink) { openURL($0) }"))
        for (name, block) in [
            ("SettingsView.body", bodyBlock),
            ("SettingsView.trailingSections", trailingBlock),
            ("SettingsView.aboutSection", aboutBlock),
            ("RepositoryLinkRow", rowBlock),
        ] {
            XCTAssertFalse(block.contains(".disabled("), "\(name) 在投屏中不得置灰仓库行")
        }

        await world.controller.stopCasting()
    }
}
#endif
