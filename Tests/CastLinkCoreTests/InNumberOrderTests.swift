import XCTest

@testable import EasyConnSink

/// 领了号的东西照号的次序交出去，不管到的先后。
final class InNumberOrderTests: XCTestCase {
    func testThingsThatArriveInOrderComeOutAtOnce() {
        var order = InNumberOrder<String>()
        XCTAssertEqual(order.arrived(0, "a"), ["a"])
        XCTAssertEqual(order.arrived(1, "b"), ["b"])
        XCTAssertEqual(order.arrived(2, "c"), ["c"])
    }

    func testOneThatArrivesEarlyWaitsForTheOnesBeforeIt() {
        var order = InNumberOrder<String>()
        XCTAssertEqual(order.arrived(1, "b"), [], "0 号还没到")
        XCTAssertEqual(order.arrived(0, "a"), ["a", "b"], "0 号到了，等着的 1 号跟着出来")
        XCTAssertEqual(order.arrived(2, "c"), ["c"])
    }

    func testSeveralEarlyOnesComeOutInNumberOrderOnceTheGapIsFilled() {
        var order = InNumberOrder<Int>()
        XCTAssertEqual(order.arrived(3, 3), [])
        XCTAssertEqual(order.arrived(1, 1), [])
        XCTAssertEqual(order.arrived(2, 2), [])
        XCTAssertEqual(order.arrived(0, 0), [0, 1, 2, 3])
        XCTAssertEqual(order.arrived(5, 5), [], "4 号没到，5 号等着")
        XCTAssertEqual(order.arrived(4, 4), [4, 5])
    }
}
