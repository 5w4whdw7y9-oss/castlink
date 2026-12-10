import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import Simulation
import XCTest

/// 失败页点名、重试投给谁、页头的「协议 · 源」：直接使用 `failedPeer` 与 `session.source`。
final class FailurePresentationTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")

    // MARK: 重试投给谁

    func testRetryReconnectsAManualAddressAsTyped() {
        let ipv4 = DiscoveredPeer(id: "10.0.0.8:5000", name: "10.0.0.8:5000", sinkID: Self.easyConn)
        XCTAssertEqual(
            CastPresentation.retryTarget(failedPeer: ipv4, receivers: ReceiverList()),
            .address(host: "10.0.0.8", port: "5000", via: Self.easyConn))
        let ipv6 = DiscoveredPeer(id: "[fe80::1%en0]:10930", name: "", sinkID: Self.easyConn)
        XCTAssertEqual(
            CastPresentation.retryTarget(failedPeer: ipv6, receivers: ReceiverList()),
            .address(host: "fe80::1%en0", port: "10930", via: Self.easyConn), "方括号去掉，再连时会加回去")
        let host = DiscoveredPeer(id: "car.local:8080", name: "", sinkID: Self.easyConn)
        XCTAssertEqual(
            CastPresentation.retryTarget(failedPeer: host, receivers: ReceiverList()),
            .address(host: "car.local", port: "8080", via: Self.easyConn))
    }

    func testNoRetryWhenTheCarIsGoneOrUnknown() {
        let gone = DiscoveredPeer(
            id: "192.168.43.77:10930", name: "我的车", sinkID: Self.easyConn, identity: "HU-0001")
        XCTAssertNil(
            CastPresentation.retryTarget(failedPeer: gone, receivers: ReceiverList()), "发现到的车机已经不在列表里了")
        let browser = DiscoveredPeer(id: "0.0.0.0:8080", name: "", sinkID: SinkID("browser.receiver"))
        XCTAssertNil(CastPresentation.retryTarget(failedPeer: browser, receivers: ReceiverList()))
        for id in ["no-port", "10.0.0.8:", ":5000", "10.0.0.8:http", "[fe80::1]"] {
            let odd = DiscoveredPeer(id: id, name: "", sinkID: Self.easyConn)
            XCTAssertNil(CastPresentation.retryTarget(failedPeer: odd, receivers: ReceiverList()), id)
        }
        XCTAssertNil(CastPresentation.retryTarget(failedPeer: nil, receivers: ReceiverList()))
    }

    // MARK: 真控制器跑出来的快照

    func testFailureNamesTheCarAndRetriesTheRowInTheList() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let snapshot = await world.controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastFailure)
        let peer = try XCTUnwrap(snapshot.failedPeer)
        XCTAssertEqual(chinese.failure(failure, receiver: peer).title, "无法连接“我的车”")
        XCTAssertEqual(
            CastPresentation(copy: .english).failure(failure, receiver: peer).title,
            "Unable to Connect to “我的车”")
        guard
            case .receiver(let row)? = CastPresentation.retryTarget(
                failedPeer: peer, receivers: snapshot.receivers)
        else {
            return XCTFail("车机还在列表里，重试照列表里那一行投")
        }
        XCTAssertEqual(row.peer.name, "我的车")
    }

    func testAFailedManualAddressComesBackForRetry() async throws {
        let world = DemoWorld(clock: VirtualClock())
        await world.controller.startDiscovery()
        try await world.controller.cast(toHost: "10.0.0.9", port: 5000, via: Self.easyConn)
        try await world.waitUntil("手填的地址连不上") { $0.lastFailure != nil }
        let snapshot = await world.controller.snapshot
        XCTAssertEqual(snapshot.failedPeer?.id, "10.0.0.9:5000")
        XCTAssertEqual(
            CastPresentation.retryTarget(failedPeer: snapshot.failedPeer, receivers: snapshot.receivers),
            .address(host: "10.0.0.9", port: "5000", via: Self.easyConn))
    }

    func testSessionHeaderNamesProtocolAndSource() async throws {
        let casting = try await DemoWorld.freeze(at: .casting)
        let carSession = await casting.controller.snapshot.session
        let toCar = try XCTUnwrap(carSession)
        XCTAssertEqual(chinese.meta(of: toCar), "车载界面", "默认的车机连接方式不写协议名")
        XCTAssertEqual(CastPresentation(copy: .english).meta(of: toCar), "In-Car Interface")

        let browser = try await DemoWorld.freeze(at: .castingToBrowser)
        let browserSession = await browser.controller.snapshot.session
        let toBrowser = try XCTUnwrap(browserSession)
        XCTAssertEqual(chinese.meta(of: toBrowser), "车载界面", "车机浏览器的协议名就是页头的名字，不重复")
    }

    /// 车机的投屏软件没有激活：说清这是车机自己的授权状态，建议和排查里那一项是同一句——
    /// 不是「请在车机上确认提示后重试」（照那句做，每试一次车机再弹一次框，永远试不好）。
    func testACarThatIsNotActivatedGetsItsOwnWords() {
        let failure = CastFailure(stage: .handshake, reason: .receiverNotActivated, detail: "")
        let summary = chinese.failure(failure, receiver: nil)
        XCTAssertEqual(summary.message, "车机的投屏应用尚未激活。")
        XCTAssertEqual(
            summary.suggestion,
            "此授权属于车机上的投屏应用，CastLink 无法代为激活。请用已联网的安卓手机安装其配套的手机应用，向此车机投屏一次即可激活。")
        for claim in ["就能投", "即可投屏"] {
            XCTAssertFalse(summary.suggestion.contains(claim), "不说激活了就能投：\(claim)")
        }
        XCTAssertEqual(summary.suggestion, CastCopy.chineseSimplified.carNotActivatedHow)
        let english = CastPresentation(copy: .english).failure(failure, receiver: nil)
        XCTAssertEqual(english.message, "The car’s projection app isn’t activated.")
        XCTAssertEqual(
            english.suggestion,
            "This license belongs to the projection app on the car, and CastLink can’t activate it. Use an Android phone that’s online: install the phone app that pairs with the car’s projection app and cast to this car once to activate it."
        )
    }
}
