import CastLinkCore
import CastLinkPorts
import XCTest

@testable import CastLinkAppCore

/// 首页那张车机清单的类型（`CastSnapshot.cars`、`CastSnapshot.carSearch`）：现在只有类型和几条算得出的判断，
/// 清单的内容还没人填。
final class CarListTests: XCTestCase {
    private let easyConn = SinkID("easyconn.reverse")

    private func car(_ found: CarFound) -> CarEntry {
        CarEntry(
            id: "easyconn.reverse|HU-0001", name: "试驾车", sinkID: easyConn, remembered: true, found: found)
    }

    private func path(_ state: CarSearch.State, listened: Bool) -> CarSearch.Path {
        CarSearch.Path(state: state, hasCompletedAWindow: listened)
    }

    /// 还没人说过两路的情形时（快照里的初值）：两路都是「还没开始」——不是「在搜」，也说不了哪一台「未发现」。
    func testBeforeAnythingIsKnownNeitherPathHasStarted() {
        let search = CarSearch()
        XCTAssertEqual(search.network, path(.paused(.notStarted), listened: false))
        XCTAssertEqual(search.bluetooth, path(.paused(.notStarted), listened: false))
        XCTAssertFalse(search.isSearching)
        XCTAssertFalse(car([]).isLookedForAndNotFound(search, viaBluetooth: false))
    }

    /// 怎么搜到的：网络、蓝牙，可以两样都有；一样都没有就是没搜到。
    func testFoundSaysWhichWaysACarWasFound() {
        XCTAssertFalse(car([]).isFound)
        XCTAssertTrue(car(.network).isFound)
        XCTAssertTrue(car(.bluetooth).isFound)
        let both = car([.network, .bluetooth])
        XCTAssertTrue(both.found.contains(.network) && both.found.contains(.bluetooth))
        XCTAssertNotEqual(CarFound.network, CarFound.bluetooth)
        XCTAssertEqual(car(.network).id, "easyconn.reverse|HU-0001", "行标识就是 id")
    }

    /// 一路说得了「找过了、没找到」：它在搜，而且听满过一个窗口。停着、用不了的不行；刚起头、一个窗口还没
    /// 听满的也不行。
    func testAPathCanOnlySayNotFoundWhileItIsListeningAndHasListenedAWholeWindow() {
        XCTAssertTrue(path(.searching, listened: true).canSayNotFound)
        XCTAssertFalse(path(.searching, listened: false).canSayNotFound, "一个窗口还没听满")
        for state in [
            CarSearch.State.paused(.notStarted), .paused(.casting), .paused(.notInFront),
            .unavailable(.notWired), .unavailable(.otherProtocol), .unavailable(.bluetoothOff),
            .unavailable(.bluetoothUnauthorized), .unavailable(.bluetoothUnsupported),
            .unavailable(.discoveryIssue), .unavailable(.noLocalNetwork),
        ] {
            XCTAssertFalse(path(state, listened: true).canSayNotFound, "\(state)：我们自己没在听")
        }
    }

    /// 「未发现」只在听了、没听到的时候说：没搜到，而且够得着这台车的每一路都说得了。有一路我们自己没在听，
    /// 就不说——哪怕另一路听满了也没听到。
    func testACarIsOnlyCalledNotFoundWhenEveryWayToReachItHasListenedAndNotFoundIt() {
        let heard = path(.searching, listened: true)
        let early = path(.searching, listened: false)
        let off = path(.unavailable(.bluetoothOff), listened: true)
        let casting = path(.paused(.casting), listened: true)

        let both = CarSearch(network: heard, bluetooth: heard)
        XCTAssertTrue(car([]).isLookedForAndNotFound(both, viaBluetooth: true))
        XCTAssertFalse(car(.network).isLookedForAndNotFound(both, viaBluetooth: true), "搜到了")
        XCTAssertFalse(car(.bluetooth).isLookedForAndNotFound(both, viaBluetooth: true), "搜到了")

        for bluetooth in [early, off, casting] {
            let search = CarSearch(network: heard, bluetooth: bluetooth)
            XCTAssertFalse(
                car([]).isLookedForAndNotFound(search, viaBluetooth: true), "蓝牙那一路没在听：\(bluetooth.state)")
            XCTAssertTrue(car([]).isLookedForAndNotFound(search, viaBluetooth: false), "走不了蓝牙的车机只看网络那一路")
        }
        for network in [
            early, path(.paused(.notInFront), listened: true),
            path(.unavailable(.noLocalNetwork), listened: true),
        ] {
            let search = CarSearch(network: network, bluetooth: heard)
            XCTAssertFalse(
                car([]).isLookedForAndNotFound(search, viaBluetooth: true), "网络那一路没在听：\(network.state)")
            XCTAssertFalse(car([]).isLookedForAndNotFound(search, viaBluetooth: false))
        }
    }

    /// 列表顶上画不画「正在搜索」：有一路在搜就画；两路都停着、用不了就不画。
    func testSearchingMeansAtLeastOnePathIsListening() {
        let idle = path(.paused(.notInFront), listened: true)
        XCTAssertTrue(CarSearch(network: path(.searching, listened: false), bluetooth: idle).isSearching)
        XCTAssertTrue(CarSearch(network: idle, bluetooth: path(.searching, listened: true)).isSearching)
        XCTAssertFalse(
            CarSearch(network: idle, bluetooth: path(.unavailable(.bluetoothOff), listened: false))
                .isSearching)
    }

    /// 上一次怎么收的场、这一次在办什么，都挂在那一台车上；两种收场（投屏的、蓝牙那一段没成的）分得开。
    func testActivityHangsOnTheCarAndTheTwoKindsOfEndingAreToldApart() {
        var entry = car(.bluetooth)
        XCTAssertEqual(entry.activity, .none)
        entry.activity = .bluetooth(.reaching)
        XCTAssertNotEqual(entry.activity, .bluetooth(.asking), "办到哪一步分得开")
        entry.activity = .joiningHotspot(elapsedSeconds: 12, limitSeconds: 30, hotspot: .fromBluetooth)
        XCTAssertNotEqual(
            entry.activity, .joiningHotspot(elapsedSeconds: 12, limitSeconds: 30, hotspot: .saved))
        let notReached = CarEnding(cause: .bluetooth(.carNotReached))
        XCTAssertNil(notReached.route, "蓝牙那一段没成的还没走到哪条路上")
        let stopped = CarEnding(cause: .cast(.stoppedInApp), route: .hotspotFromBluetooth)
        XCTAssertNotEqual(CarActivity.ended(notReached), .ended(stopped))
        XCTAssertNotEqual(CarActivity.session(.presentNetwork), .session(.savedHotspot))
    }

    /// 主干后来多出来的三段也挂在那一台车上：连上车机的网之后在上面找它；没成之后自己接着办（等几秒再试、等它
    /// 出现、换到蓝牙去要）；存好热点等它重新出现。收场带着「之前自己再试过几次」。正在删的那一台有记号。
    func testLocatingRetryingAndAwaitingAreActivitiesOfTheCarToo() {
        var entry = car([])
        XCTAssertFalse(entry.isBeingDeleted)
        entry.activity = .locating(hotspot: .fromBluetooth)
        XCTAssertNotEqual(entry.activity, .locating(hotspot: .saved))
        XCTAssertNotEqual(
            entry.activity, .joiningHotspot(elapsedSeconds: 30, limitSeconds: 30, hotspot: .fromBluetooth),
            "连上了、在找它，和还在请系统去连分得开")
        entry.activity = .retrying(.waiting(secondsLeft: 5), retriesDone: 1, limit: 3)
        XCTAssertNotEqual(entry.activity, .retrying(.searchingForCar, retriesDone: 1, limit: 3))
        XCTAssertNotEqual(entry.activity, .retrying(.waiting(secondsLeft: 5), retriesDone: 2, limit: 3))
        XCTAssertNotEqual(CarActivity.awaited(.waiting), .awaited(.timedOut))
        let failed = CastFailure(stage: .link, reason: .receiverUnreachable, detail: "")
        XCTAssertEqual(CarEnding(cause: .cast(.failed(failed))).automaticRetries, 0)
        XCTAssertNotEqual(
            CarEnding(cause: .cast(.failed(failed)), route: .savedHotspot, automaticRetries: 3),
            CarEnding(cause: .cast(.failed(failed)), route: .savedHotspot))
        entry.isBeingDeleted = true
        XCTAssertNotEqual(entry, car([]))
    }

}
