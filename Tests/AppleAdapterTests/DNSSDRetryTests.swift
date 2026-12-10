import XCTest

@testable import AppleNetworking

/// `DNSSDRetry`：系统的服务发现里一步出了错之后还试不试。
final class DNSSDRetryTests: XCTestCase {
    func testItRetriesAFewTimesAndThenGivesUp() {
        var retry = DNSSDRetry()
        for _ in 0..<DNSSDRetry.limit {
            XCTAssertEqual(retry.failed(), DNSSDRetry.delayMillis)
        }
        XCTAssertNil(retry.failed(), "接连试够了就不试了，等它下一次被报上来")
        XCTAssertNil(retry.failed())
    }

    func testASuccessOrAFreshStartForgetsEarlierFailures() {
        var retry = DNSSDRetry()
        for _ in 0...DNSSDRetry.limit { _ = retry.failed() }
        retry.reset()
        XCTAssertEqual(retry, DNSSDRetry())
        XCTAssertEqual(retry.failed(), DNSSDRetry.delayMillis)
    }

    func testTheNumbersAreTheOnesTheRecordsAreReadWith() {
        // 一台实例一步最多记 limit + 1 笔 `stage=error`；隔一秒一试，五次是五秒出头。
        XCTAssertEqual(DNSSDRetry.limit, 5)
        XCTAssertEqual(DNSSDRetry.delayMillis, 1_000)
    }
}
