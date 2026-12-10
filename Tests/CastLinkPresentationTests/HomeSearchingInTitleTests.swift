import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

/// 首页主标题右边转不转圈（`CastHome.lookingForCars`、`CastPresentation.showsSearchingInTitle`）：「在找」是 App
/// 在前台、没在投时一直都在的状态，不属于哪一台车机——清单里有没有车机都一样。
final class HomeSearchingInTitleTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")

    private func snapshot(at scene: DemoScene) async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: scene)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        return snapshot
    }

    private func home(_ snapshot: CastSnapshot) -> CastHome {
        chinese.castHome(snapshot, receiverProtocol: snapshot.selectedReceiverProtocol)
    }

    /// 组合根接了蓝牙、这会儿什么都没听到（单写 `.none` 会被读成「没接」的 nil）。
    private func spins(_ snapshot: CastSnapshot, _ connection: BluetoothCarConnection? = .some(.none)) -> Bool
    {
        chinese.showsSearchingInTitle(connection, home: home(snapshot))
    }

    /// 在找就转：清单空着、清单里已经有车机、上一次没成停下了，都一样。蓝牙那一头听没听到、没办成也不改这一处。
    func testItSpinsWheneverTheAppIsLookingWhetherOrNotCarsAreListed() async throws {
        let empty = try await snapshot(at: .firstLaunch)
        XCTAssertTrue(home(empty).searching, "前提：清单空着")
        XCTAssertTrue(spins(empty))

        let listed = try await snapshot(at: .carNearby)
        XCTAssertFalse(home(listed).searching, "前提：清单里有车机")
        XCTAssertTrue(spins(listed), "找到了一台，还在找别的")

        let failed = try await snapshot(at: .failedUnreachable)
        XCTAssertNotNil(failed.lastFailure, "前提")
        XCTAssertTrue(spins(failed), "没连成、停下了：照样在找")

        let connections: [BluetoothCarConnection] = [
            .none, .notHeard(stillListening: true), .notHeard(stillListening: false), .heard(name: "试驾车"),
            .failed(.timedOut),
        ]
        for connection in connections {
            XCTAssertTrue(spins(empty, connection), "\(connection)")
            XCTAssertTrue(spins(listed, connection), "\(connection)")
        }
        XCTAssertTrue(spins(empty, nil), "组合根没接蓝牙")
    }

    /// 在连、在投、正等某一台重新出现：那一台自己那一行在转圈，标题右边不转。经蓝牙向车机要热点的那一段也是在连。
    func testItDoesNotSpinWhileConnectingCastingOrWaitingForACar() async throws {
        let connecting = try await snapshot(at: .connecting)
        XCTAssertFalse(spins(connecting))
        let casting = try await snapshot(at: .casting)
        XCTAssertFalse(spins(casting))

        var waiting = try await snapshot(at: .failedUnreachable)
        let failed = try XCTUnwrap(waiting.failedPeer)
        waiting.awaitedReceiver = AwaitedReceiver(peer: failed, state: .waiting)
        XCTAssertFalse(spins(waiting))
        waiting.awaitedReceiver = AwaitedReceiver(peer: failed, state: .timedOut)
        XCTAssertTrue(spins(waiting), "等到点了没等到：回到在找")

        let empty = try await snapshot(at: .firstLaunch)
        let listed = try await snapshot(at: .carNearby)
        for step in BluetoothCarConnection.Step.allCases {
            XCTAssertFalse(spins(empty, .working(step)), "\(step)")
            XCTAssertFalse(spins(listed, .working(step)), "\(step)")
        }
    }

    /// 清单空着时的那一句「正在搜索车机」只在真在找的时候说（它自己不转圈，转的是标题右边那一个）：正经蓝牙向
    /// 车机要热点、找车机出了错时，标题右边不转，这一句也不留着。
    func testTheSearchingLineIsOnlyShownWhileTheTitleSpins() async throws {
        let empty = try await snapshot(at: .firstLaunch)
        XCTAssertTrue(home(empty).searching, "前提：清单空着")
        let line = { (connection: BluetoothCarConnection?, snapshot: CastSnapshot) -> Bool in
            self.chinese.carsAtHome(connection, home: self.home(snapshot), snapshot: snapshot).searching
        }
        XCTAssertTrue(line(.some(.none), empty))
        XCTAssertTrue(line(.heard(name: "试驾车"), empty))
        XCTAssertTrue(line(.failed(.timedOut), empty))
        XCTAssertFalse(line(.working(.asking), empty), "在连")

        struct Broken: Error {}
        var broken = empty
        broken.receivers.discoveryEnded(for: Self.easyConn, error: Broken())
        XCTAssertTrue(home(broken).searching, "前提：清单空着")
        XCTAssertFalse(line(.some(.none), broken), "找车机出了错")
    }

    /// 找不了、不用找的时候不转：没有本地网络权限、找车机出了别的错（上面那一组在说怎么办）；没有证书（一屏只说
    /// 一件事）；选的是车机浏览器。
    func testItDoesNotSpinWhenTheAppCannotOrNeedNotLook() async throws {
        let denied = try await snapshot(at: .localNetworkDenied)
        XCTAssertTrue(home(denied).localNetworkDenied, "前提")
        XCTAssertFalse(spins(denied))

        struct Broken: Error {}
        var broken = try await snapshot(at: .firstLaunch)
        broken.receivers.discoveryEnded(for: Self.easyConn, error: Broken())
        XCTAssertTrue(home(broken).searchFailed, "前提")
        XCTAssertFalse(spins(broken))

        var noCertificate = try await snapshot(at: .firstLaunch)
        noCertificate.accessoryIdentity = .missing
        XCTAssertNotNil(home(noCertificate).certificateIssue, "前提")
        XCTAssertFalse(spins(noCertificate))

        var browser = try await snapshot(at: .firstLaunch)
        browser.selectedReceiverProtocol = SinkID("browser.receiver")
        XCTAssertEqual(home(browser).mode, .browser, "前提")
        XCTAssertFalse(spins(browser))
    }

    // MARK: 摆在哪、画成什么（界面那一半只在 Mac 上编，这里拿源码文字钉着）

    /// 标记紧跟在标题右边：竖放时跟着列表顶上那一行大字，那一行滚到导航栏底下、手机横放时跟着导航栏中间的小标题。
    /// 小标题露不露照展示层那一条算（`HomeTitleLayout.showsSmallTitle`），界面把三样动静交给它：列表从顶上滚过去
    /// 没有（系统给的滚动位置）、那一行大字自己报的（没有人报了就是不在了）、它被列表收走和画回来、手机横过来。
    /// 小标题的字和标记不跟着系统字号放大。系统不给滚动位置的旧系统不这样摆：系统自带的大标题原样，标记放在导航栏
    /// 靠后的那一端。标记不是系统的转圈（那是「正在加载」的意思）：照钟点画波纹，系统开着「减弱动态效果」时停在
    /// 定好的那一刻；旁白念一句「正在搜索车机」。
    func testTheMarkSitsRightAfterTheTitleAndIsNotASpinner() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func text(_ file: String) throws -> String {
            try String(contentsOf: repository.appendingPathComponent(file), encoding: .utf8)
        }
        let home = try text("Sources/AppUI/Views/HomeView.swift")
        for wired in [
            "let searching = model.presentation.showsSearchingInTitle(model.bluetoothCarConnection, home: home)",
            "title: wide || !HomeTitleStyle.drawsOwnTitle ? nil : (model.copy.homeTitle, searching)",
            "HomeLargeTitle(\n                        title: title.text, isSearching: title.isSearching, "
                + "spoken: model.copy.cardSearching\n                    )",
            ".navigationTitle(model.copy.homeTitle)\n        .homeTitleBar(\n            model.copy.homeTitle, "
                + "isSearching: searching, spoken: model.copy.cardSearching,\n"
                + "            showsSmallTitle: HomeTitleLayout.showsSmallTitle(\n"
                + "                isCompactHeight: wide, largeTitle: largeTitleRow, "
                + "hasScrolledPast: hasScrolledPastLargeTitle)",
            "@State private var largeTitleRow = HomeTitleLayout.LargeTitleRow.notYetSeen",
            "value: HomeLargeTitleReport(\n                                    "
                + "isUnderBar: HomeTitleLayout.largeTitleIsUnderBar(\n                                        "
                + "largeTitleBottom: Double(proxy.frame(in: .global).maxY),\n"
                + "                                        barBottom: barBottom.map(Double.init)),\n"
                + "                                    height: proxy.size.height))",
            ".onPreferenceChange(HomeLargeTitleReportKey.self) { report in\n            "
                + "largeTitleRow = largeTitleRow.afterReport(isUnderBar: report?.isUnderBar)\n            "
                + "if let report { largeTitleHeight = report.height }\n        }",
            ".onAppear { largeTitleRow = largeTitleRow.afterAppearing() }\n                    "
                + ".onDisappear { largeTitleRow = largeTitleRow.afterDisappearing() }",
            ".onChange(of: wide) { nowWide in\n            "
                + "if nowWide { largeTitleRow = largeTitleRow.afterTurningSideways() }\n        }\n"
                + "        .onAppear {\n            "
                + "if wide { largeTitleRow = largeTitleRow.afterTurningSideways() }\n        }",
            ".startsRightBelowTheBar(hasLargeTitle)",
            "ScrolledPastTop(\n                distance: CGFloat(\n                    "
                + "HomeTitleLayout.largeTitleHidesAfterScrolling(\n                        "
                + "rowHeight: largeTitleHeight.map(Double.init))),\n                "
                + "isPast: $hasScrolledPastLargeTitle))",
            "value: proxy.frame(in: .global).minY + proxy.safeAreaInsets.top)",
        ] {
            XCTAssertTrue(home.contains(wired), "HomeView.swift 里没有 \(wired)")
        }
        XCTAssertFalse(home.contains("if let measured"), "那一行没有人报了不许「不动」")

        let parts = try text("Sources/AppUI/Views/Components.swift")
        let principal =
            "navigationBarTitleDisplayMode(.inline).toolbar {\n                ToolbarItem(placement: .principal) {\n"
            + "                    HomeSmallTitle(\n                        "
            + "title: title, isSearching: isSearching, spoken: spoken, isShown: showsSmallTitle)"
        XCTAssertEqual(parts.components(separatedBy: principal).count - 1, 2, "新旧系统两处都是导航栏中间的小标题")
        for wired in [
            // 列表从顶上滚过去多远：系统给的滚动位置，跨过那条线才改一回
            "content.onScrollGeometryChange(for: Bool.self) { geometry in\n"
                + "                // 静止在顶上时列表的位置是「负的上边留白」，两样加起来就是从顶上滚过去多远\n"
                + "                geometry.contentOffset.y + geometry.contentInsets.top >= distance\n"
                + "            } action: { _, now in\n                isPast.wrappedValue = now\n            }",
            // 那一行大字自己画，只在系统给滚动位置的系统上；别的系统：系统自带的大标题，标记在导航栏靠后的那一端
            "static var drawsOwnTitle: Bool {\n        if #available(iOS 18.0, *) { return true }\n"
                + "        return false\n    }",
            "if !HomeTitleStyle.drawsOwnTitle {\n            toolbar {\n                "
                + "ToolbarItem(placement: .navigationBarTrailing) {\n                    if isSearching {\n"
                + "                        SearchingMark(spoken: spoken, side: 22)\n                    }",
            // 没有那一行大字的时候（手机横放）列表顶上照默认留白
            "contentMargins(.top, isActive ? 0 : nil, for: .scrollContent)",
        ] {
            XCTAssertTrue(parts.contains(wired), "Components.swift 里没有 \(wired)")
        }
        // 小标题的字和标记定在系统小标题那么大，不跟着系统字号放大
        let smallFrom = try XCTUnwrap(parts.range(of: "struct HomeSmallTitle: View {"))
        let smallTo = try XCTUnwrap(parts.range(of: "struct HomeLargeTitleReport: Equatable, Sendable {"))
        let small = String(parts[smallFrom.lowerBound..<smallTo.lowerBound])
        XCTAssertTrue(small.contains("private let markSide: CGFloat = 18"))
        XCTAssertTrue(
            small.contains("        }\n        .dynamicTypeSize(.large)\n        .opacity(isShown ? 1 : 0)"))
        XCTAssertFalse(small.contains("@ScaledMetric"), "小标题旁的标记不跟着系统字号变")
        for beside in [
            "if isSearching {\n                SearchingMark(spoken: spoken, side: markSide)\n            }",
            "if isSearching {\n                SearchingMark(spoken: spoken, side: markSide, isPaused: !isShown)\n"
                + "            }",
        ] {
            XCTAssertEqual(
                parts.components(separatedBy: beside).count - 1, 1,
                "大字、小标题后面各跟一个；小标题没露出来时它那一个停着不重画")
        }
        XCTAssertEqual(
            parts.components(separatedBy: ".navigationBarTrailing").count - 1, 1,
            "导航栏靠后的那一端只在不自己画标题的旧系统上放它")
        let from = try XCTUnwrap(parts.range(of: "struct SearchingMark: View {"))
        let to = try XCTUnwrap(parts.range(of: "struct HomeLargeTitle: View {"))
        let mark = String(parts[from.lowerBound..<to.lowerBound])
        for wired in [
            "@Environment(\\.accessibilityReduceMotion) private var reduceMotion",
            "if reduceMotion {\n                Ripples(phase: HomeTitleLayout.rippleStillPhase, side: side)",
            "TimelineView(.animation(minimumInterval: 1.0 / 30, paused: isPaused)) { timeline in",
            "phase: HomeTitleLayout.ripplePhase(at: timeline.date.timeIntervalSinceReferenceDate)",
            "HomeTitleLayout.ripple(\n                        at: (phase + Double(index) / Double(count))"
                + ".truncatingRemainder(dividingBy: 1))",
            ".opacity(ripple.opacity)",
            "let half = HomeTitleLayout.rippleArcSpan / 2",
            "startAngle: .degrees(middle - half),\n                    "
                + "endAngle: .degrees(middle + half), clockwise: false)",
            ".accessibilityElement(children: .ignore)\n        .accessibilityLabel(spoken)",
        ] {
            XCTAssertTrue(mark.contains(wired), "SearchingMark 里没有 \(wired)")
        }
        XCTAssertFalse(mark.contains("ProgressView"), "不是系统的转圈")
    }
}
