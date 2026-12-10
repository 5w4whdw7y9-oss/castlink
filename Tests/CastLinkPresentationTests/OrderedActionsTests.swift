import CastLinkPresentation
import XCTest

/// 用户操作按起的先后到控制器。
final class OrderedActionsTests: XCTestCase {
    private actor Log {
        private(set) var entries: [Int] = []
        func append(_ value: Int) { entries.append(value) }
    }

    /// 开始要让出好几次执行权才落定的「控制器」：各起一个任务时，紧跟着的停止最容易抢在它前面。
    private actor FakeController {
        private(set) var casting = false
        private(set) var calls: [String] = []

        func cast() async {
            calls.append("cast")
            for _ in 0..<5 { await Task.yield() }
            casting = true
        }

        func stop() {
            calls.append("stop")
            casting = false
        }
    }

    func testActionsRunInTheOrderTheyWereSent() async {
        let actions = OrderedActions()
        let log = Log()
        for value in 0..<500 { actions.send { await log.append(value) } }
        await actions.run {}
        let entries = await log.entries
        XCTAssertEqual(entries, Array(0..<500))
    }

    /// 「点开始、紧接着点停止」：停止在开始做完之后才到，最后是停着的。
    func testStartThenStopRightAwayEndsStopped() async {
        for _ in 0..<50 {
            let actions = OrderedActions()
            let controller = FakeController()
            actions.send { await controller.cast() }
            actions.send { await controller.stop() }
            await actions.run {}
            let casting = await controller.casting
            let calls = await controller.calls
            XCTAssertFalse(casting)
            XCTAssertEqual(calls, ["cast", "stop"])
        }
    }

    func testRunWaitsForEverythingSentBeforeIt() async {
        let actions = OrderedActions()
        let log = Log()
        actions.send {
            for _ in 0..<10 { await Task.yield() }
            await log.append(1)
        }
        let seen = await actions.run { await log.entries }
        XCTAssertEqual(seen, [1])
    }

    func testRunStillAnswersAfterTheQueueIsFinished() async {
        let actions = OrderedActions()
        actions.finish()
        let value = await actions.run { 42 }
        XCTAssertEqual(value, 42)
    }
}
