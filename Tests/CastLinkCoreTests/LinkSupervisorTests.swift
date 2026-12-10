import CastLinkPorts
import XCTest

@testable import CastLinkCore

/// `LinkSupervisor` 纯重连状态机：把重连从「只听 send 报错」升级为显式状态机，
/// 主动响应链路通断、并处理重连时「旧监听端口未释放」的竞态。纯函数，无 I/O 无时钟。
final class LinkSupervisorTests: XCTestCase {
    private func make(maxAttempts: Int = 3) -> LinkSupervisor {
        LinkSupervisor(maxAttempts: maxAttempts, backoff: .milliseconds(200))
    }

    func testStartConnects() {
        var s = make()
        XCTAssertEqual(s.handle(.start), [.connect])
        XCTAssertEqual(s.state, .connecting(attempt: 1))
    }

    func testConnectedStartsStreaming() {
        var s = make()
        _ = s.handle(.start)
        XCTAssertEqual(s.handle(.connected), [])
        XCTAssertEqual(s.state, .streaming)
    }

    func testNormalEndTearsDownToIdle() {
        var s = make()
        _ = s.handle(.start)
        _ = s.handle(.connected)
        XCTAssertEqual(s.handle(.sessionEnded), [.teardown])
        XCTAssertEqual(s.state, .idle)
    }

    func testStreamingFailureSchedulesRetryThenReconnects() {
        var s = make()
        _ = s.handle(.start)
        _ = s.handle(.connected)
        XCTAssertEqual(s.handle(.sessionFailed("boom")), [.teardown, .scheduleRetry(.milliseconds(200))])
        XCTAssertEqual(s.state, .retrying(attempt: 1))
        XCTAssertEqual(s.handle(.retryElapsed), [.connect])
        XCTAssertEqual(s.state, .connecting(attempt: 2))
    }

    func testGivesUpAfterMaxAttempts() {
        var s = make(maxAttempts: 2)
        _ = s.handle(.start)  // connecting(1)
        XCTAssertEqual(s.handle(.sessionFailed("e1")), [.scheduleRetry(.milliseconds(200))])
        _ = s.handle(.retryElapsed)  // connecting(2)
        XCTAssertEqual(s.state, .connecting(attempt: 2))
        // 第 2 次失败已达上限 → 放弃。
        XCTAssertEqual(s.handle(.sessionFailed("e2")), [.giveUp("e2")])
        XCTAssertEqual(s.state, .failed("e2"))
    }

    func testLinkDownWhileConnectingParksUntilLinkUp() {
        var s = make()
        _ = s.handle(.start)  // connecting(1)
        XCTAssertEqual(s.handle(.linkDown), [.teardown])
        XCTAssertEqual(s.state, .waitingForLink)
        // 链路恢复 → 重新从第 1 次连接起（不消耗重连额度）。
        XCTAssertEqual(s.handle(.linkUp), [.connect])
        XCTAssertEqual(s.state, .connecting(attempt: 1))
    }

    func testListenerReleaseRaceBacksOffThenRetries() {
        var s = make()
        _ = s.handle(.start)  // connecting(1)
        // 重连时旧监听端口未释放 → 退避等待，不直接判失败。
        XCTAssertEqual(s.handle(.listenerRefused), [.scheduleRetry(.milliseconds(200))])
        XCTAssertEqual(s.state, .waitingListenerRelease(attempt: 1))
        XCTAssertEqual(s.handle(.retryElapsed), [.connect])
        XCTAssertEqual(s.state, .connecting(attempt: 2))
    }

    func testLinkDownWhileRetryingDoesNotBurnAttempts() {
        var s = make()
        _ = s.handle(.start)
        _ = s.handle(.connected)
        _ = s.handle(.sessionFailed("boom"))  // retrying(1)
        XCTAssertEqual(s.handle(.linkDown), [])
        XCTAssertEqual(s.state, .waitingForLink)
        XCTAssertEqual(s.handle(.linkUp), [.connect])
        XCTAssertEqual(s.state, .connecting(attempt: 1), "链路恢复后重置重连额度")
    }

    func testFailedCanRestart() {
        var s = make(maxAttempts: 1)
        _ = s.handle(.start)
        _ = s.handle(.sessionFailed("e"))  // failed
        XCTAssertEqual(s.state, .failed("e"))
        XCTAssertEqual(s.handle(.start), [.connect])
        XCTAssertEqual(s.state, .connecting(attempt: 1))
    }

    func testStreamingLinkDownTearsDown() {
        var s = make()
        _ = s.handle(.start)
        _ = s.handle(.connected)
        XCTAssertEqual(s.handle(.linkDown), [.teardown])
        XCTAssertEqual(s.state, .waitingForLink)
    }

    func testIdleIgnoresSpuriousEvents() {
        var s = make()
        XCTAssertEqual(s.handle(.connected), [])
        XCTAssertEqual(s.handle(.retryElapsed), [])
        XCTAssertEqual(s.state, .idle)
    }
}
