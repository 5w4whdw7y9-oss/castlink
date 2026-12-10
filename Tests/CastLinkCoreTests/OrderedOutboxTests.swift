import Foundation
import XCTest

@testable import Simulation

/// `OrderedOutbox`：在锁里只排先后（`queue`），出了锁再交（`flush`）。交出去的先后就是排进来的先后，几处同时来交
/// 也一样。
final class OrderedOutboxTests: XCTestCase {
    private final class Delivered: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Int] = []
        func take(_ item: Int) { lock.withLock { items.append(item) } }
        var all: [Int] { lock.withLock { items } }
    }

    /// 只排不交；叫了 `flush` 才交，照排进来的先后。没有排着的时候再叫一遍什么都不交。
    func testNothingIsDeliveredUntilItIsFlushedAndThenInTheOrderItWasQueued() {
        let delivered = Delivered()
        let outbox = OrderedOutbox<Int> { delivered.take($0) }
        outbox.queue(1)
        outbox.queue(2)
        outbox.queue(3)
        XCTAssertEqual(delivered.all, [], "只排，不交")
        outbox.flush()
        XCTAssertEqual(delivered.all, [1, 2, 3])
        outbox.flush()
        XCTAssertEqual(delivered.all, [1, 2, 3], "没有排着的")
        outbox.queue(4)
        outbox.flush()
        XCTAssertEqual(delivered.all, [1, 2, 3, 4])
    }

    /// 正交着的时候又排进来一件、还来叫了一遍 `flush`：那一遍当场回来，新的那一件等手上这一批交完再交——不会插到
    /// 这一批中间去。（另一处来交的时候正好碰上这一处在交，就是这个样子；这里让它发生在同一个线程上，好每回都碰上。）
    func testAnItemQueuedWhileABatchIsBeingDeliveredGoesOutAfterThatBatch() {
        let delivered = Delivered()
        let box = Box()
        let outbox = OrderedOutbox<Int> { item in
            delivered.take(item)
            if item == 1 {
                box.outbox?.queue(99)
                box.outbox?.flush()
                XCTAssertEqual(delivered.all, [1], "里面那一遍没有抢着交")
            }
        }
        box.outbox = outbox
        outbox.queue(1)
        outbox.queue(2)
        outbox.queue(3)
        outbox.flush()
        XCTAssertEqual(delivered.all, [1, 2, 3, 99])
        box.outbox = nil
    }

    private final class Box: @unchecked Sendable {
        var outbox: OrderedOutbox<Int>?
    }

    /// 八处同时排、同时交：排的先后是在外面那把锁里定的，交出去的先后和它一样，一件不少、一件不重。
    func testManyQueueingAndFlushingAtOnceDeliverInTheQueuedOrder() {
        let delivered = Delivered()
        let outbox = OrderedOutbox<Int> { delivered.take($0) }
        let outer = NSLock()
        let queued = Delivered()
        let perLane = 500
        DispatchQueue.concurrentPerform(iterations: 8) { lane in
            for step in 0..<perLane {
                let item = lane * perLane + step
                outer.withLock {
                    queued.take(item)
                    outbox.queue(item)
                }
                outbox.flush()
            }
        }
        XCTAssertEqual(delivered.all.count, 8 * perLane)
        XCTAssertEqual(delivered.all, queued.all)
    }
}
