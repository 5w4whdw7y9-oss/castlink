import Foundation
import XCTest

@testable import PortContracts

/// 契约条款用的限时帮手（`within`）自己的规矩。
final class ContractTimeLimitTests: XCTestCase {
    private final class Token: Sendable {}

    /// 有了结果、时限被撤掉之后，结果不能还被那件到点才做的活拿着：排了点的活撤掉之后，它抓着的东西要到
    /// 那个点才放。时限给 30 秒；结果交出来、这边放手之后，2 秒内就该没人拿着了。
    func testTheResultIsLetGoOnceTheTimeLimitIsCalledOff() async throws {
        weak var held: Token?
        do {
            let token = try await within(30, "交一个结果") { Token() }
            held = token
        }
        for _ in 0..<200 where held != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(held, "时限撤掉 2 秒之后，结果还被拿着")
    }

    /// 只弱抓着结果，到点那一下也不能落空：被限时的操作一直不返回，时限到了照样抛「限时到了」。
    func testTheTimeLimitStillFiresWhenTheWorkNeverReturns() async {
        do {
            try await within(0.2, "不返回的操作") { try await Task.sleep(nanoseconds: 60_000_000_000) }
            XCTFail("时限到了没有抛错")
        } catch is ContractTimeout {
        } catch {
            XCTFail("该抛「限时到了」，实际抛出 \(error)")
        }
    }
}
