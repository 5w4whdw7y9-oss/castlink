import CarLifeProtocol
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 仿真件里「等对面的一件事、没有时限」的地方登记在 `StallWatch` 上：对面不答的时候，用例等不到时的失败信息
/// 和整个卡住时的现场里说得出**谁在等谁的什么**；等完（答了、连接断了）就销掉。
///
/// 每个仿真件一条：把对面摆成「连得上、不答话」，看那一处等待登记上了；再让对面把连接关掉，看它销了。
/// 虚拟亿连车机那十几处是拿真的挂住验的（见 `StallWatchTests` 开头），不在这里。
final class FixtureWaitsInTheSceneTests: XCTestCase {
    func testTheWrapperRegistersTheWaitWhileItRunsAndClearsItEitherWay() async throws {
        struct Refused: Error {}
        let what = "用例等一件事 \(UUID().uuidString)"

        let answer = await StallWatch.shared.waiting(what) { () -> Int in
            XCTAssertEqual(openWaits(what), 1, "等的当中登记着")
            return 7
        }
        XCTAssertEqual(answer, 7)
        XCTAssertEqual(openWaits(what), 0, "返回了就销掉")

        do {
            try await StallWatch.shared.waiting(what) { () async throws -> Void in
                XCTAssertEqual(openWaits(what), 1)
                throw Refused()
            }
            XCTFail("该把里面的错抛出来")
        } catch is Refused {
            XCTAssertEqual(openWaits(what), 0, "抛错出来也销掉")
        }
    }

    func testTheCarLifeCarSaysWhatItIsWaitingForFromThePhone() async throws {
        let fabric = InMemoryFabric()
        let listeners = try ["7240", "8240", "9340"].map {
            try fabric.listen(on: TransportEndpoint("phone:\($0)"))
        }
        // 别的用例留下的车机也可能正停在同一步：数的是这一条用例多出来的那一处。
        let what = "CarLife 车机等手机答版本（发了 98305，等 65538）"
        let before = openWaits(what)
        // 收画面那一步同理：前面哪条用例败了、它的车机还停在那儿等画面的话，这里不跟着红。
        let pictureWaitsBefore = openWaits(containing: "CarLife 车机等手机的画面")

        let car = VirtualCarLifeCar()
        let session = Task { await car.run(fabric: fabric, phoneHost: "phone") }
        // 手机这头：三条都接进来，一句不答。
        var phoneSides: [any Transport] = []
        for listener in listeners {
            for await transport in listener.connections {
                phoneSides.append(transport)
                break
            }
        }
        try await waitUntil("车机发了版本、登记着在等手机答") { openWaits(what) == before + 1 }

        // 手机把连接都关了：这一等到头，后面每一步读到的都是「连接结束」，会话收场，一处不留。
        for side in phoneSides { await side.close() }
        try await withTimeout("车机这一趟收场", seconds: 10) { await session.value }
        XCTAssertEqual(openWaits(what), before)
        XCTAssertEqual(
            openWaits(containing: "CarLife 车机等手机的画面"), pictureWaitsBefore, "没走到收画面那一步")
        for listener in listeners { await listener.close() }
    }

    func testTheVirtualPhoneSaysWhichAnswerItIsWaitingForFromTheReceiver() async throws {
        let (phoneSide, receiverSide, listener) = try await connectedPair("receiver:7000")
        let asked = "GET /info \(UUID().uuidString)"
        let what = "假手机等接收端答「\(asked)」"

        let reading = Task { () -> Bool in
            var reader = ResponseReader(transport: phoneSide)
            do {
                _ = try await reader.next("答「\(asked)」")
                return false
            } catch {
                return true
            }
        }
        try await waitUntil("假手机登记着在等接收端的应答") { openWaits(what) == 1 }

        await receiverSide.close()
        let ended = try await withTimeout("连接断了，这一等到头", seconds: 10) { await reading.value }
        XCTAssertTrue(ended, "读到的是「连接结束」")
        XCTAssertEqual(openWaits(what), 0)
        await listener.close()
    }

    func testTheVirtualBrowserSaysItIsWaitingForTheUpgradeAnswer() async throws {
        let (browserSide, pageSide, listener) = try await connectedPair("receiver:8080")
        let path = "/stream-\(UUID().uuidString)"
        let what = "假浏览器等接收页那头答 WebSocket 升级（\(path)）"

        let connecting = Task { () -> Bool in
            do {
                _ = try await WebSocketClientChannel.connect(
                    over: browserSide, host: "receiver", path: path, random: DeterministicRandom())
                return false
            } catch {
                return true
            }
        }
        try await waitUntil("假浏览器登记着在等升级的应答") { openWaits(what) == 1 }

        await pageSide.close()
        let refused = try await withTimeout("连接断了，握手到头", seconds: 10) { await connecting.value }
        XCTAssertTrue(refused, "没等到 101，连接先断了")
        XCTAssertEqual(openWaits(what), 0)
        await listener.close()
    }

    func testTheVirtualBrowserSaysWhichPageItIsWaitingFor() async throws {
        let (browserSide, pageSide, listener) = try await connectedPair("receiver:8081")
        let target = "/probe-\(UUID().uuidString)"
        let what = "假浏览器等接收页那头答完「GET \(target) HTTP/1.1」并关连接"

        let asking = Task { () -> Bool in
            do {
                _ = try await VirtualHTTPClient.get(target, host: "receiver", over: browserSide)
                return false
            } catch {
                return true
            }
        }
        try await waitUntil("假浏览器登记着在等这一页") { openWaits(what) == 1 }

        await pageSide.close()
        let empty = try await withTimeout("连接关了，这一问到头", seconds: 10) { await asking.value }
        XCTAssertTrue(empty, "一个字没答就关了")
        XCTAssertEqual(openWaits(what), 0)
        await listener.close()
    }

    func testWaitingForANewTimerShowsWhichClockAndWhichTimer() async throws {
        let clock = VirtualClock()
        let mark = clock.scheduledCount
        // 时长挑一个别处不会有的，认得出是这一条用例的那一处。
        let lasting = TimeSpan.milliseconds(7_321)
        let tail = "上新挂一只还剩 7.321 秒的闹钟（记号 \(mark) 之后挂的；最多等 20.0 秒）"

        let waiting = Task { await clock.newTimer(since: mark, lasting: lasting, withinSeconds: 20) }
        try await waitUntil("等闹钟的那一处登记上了") { openWaits(containing: tail) == 1 }

        let armed = clock.schedule(after: lasting) {}
        let found = try await withTimeout("闹钟挂上了，等的人拿到结果", seconds: 10) { await waiting.value }
        XCTAssertTrue(found)
        XCTAssertEqual(openWaits(containing: tail), 0)
        armed.cancel()
    }

    /// 一条内存里的连接的两头，和接它的那个监听口。
    private func connectedPair(
        _ endpoint: String
    ) async throws -> (dialing: any Transport, accepting: any Transport, listener: any TransportListener) {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: TransportEndpoint(endpoint))
        let dialing = try await fabric.connect(to: TransportEndpoint(endpoint))
        var accepted: (any Transport)?
        for await transport in listener.connections {
            accepted = transport
            break
        }
        return (dialing, try XCTUnwrap(accepted), listener)
    }
}

/// 此刻登记着的等待里，正好是这一句的有几处。
private func openWaits(_ what: String) -> Int {
    StallWatch.shared.openWaits.filter { $0 == what }.count
}

/// 此刻登记着的等待里，带着这几个字的有几处。
private func openWaits(containing part: String) -> Int {
    StallWatch.shared.openWaits.filter { $0.contains(part) }.count
}
