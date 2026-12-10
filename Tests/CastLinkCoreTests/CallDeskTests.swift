import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlayLoopback

/// 接听台（`CallDesk`）的规矩：四个口上进来的连接怎么归到「通话」名下。
/// 这里只有记账，连接是假的（记着自己被关过没有）。
final class CallDeskTests: XCTestCase {
    private final class Line: Transport, @unchecked Sendable {
        let name: String
        let incoming: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private let lock = NSLock()
        private var closes = 0

        init(_ name: String) {
            self.name = name
            (incoming, continuation) = AsyncStream<Data>.makeStream()
        }

        func send(_ data: Data) async throws {}

        func close() async {
            lock.withLock { closes += 1 }
            continuation.finish()
        }

        var isClosed: Bool { lock.withLock { closes > 0 } }
    }

    private func names(_ transports: [any Transport]) -> [String] {
        transports.compactMap { ($0 as? Line)?.name }.sorted()
    }

    /// 在后台去落座，返回拿结果的任务；并等它确实进了门厅（或者已经有了结果）。
    private func admitInBackground(
        _ desk: CallDesk, _ line: Line, on path: CallDesk.Path, waitingBecomes count: Int
    ) async throws -> Task<CallDesk.Seat?, Never> {
        let task = Task { await desk.admit(line, on: path) }
        try await waitUntil("\(line.name) 进了门厅") { desk.census.waiting == count }
        return task
    }

    /// 落座（应当当场坐上）。
    private func seat(_ desk: CallDesk, _ line: Line, on path: CallDesk.Path) async throws -> CallDesk.Seat {
        let seat = await desk.admit(line, on: path)
        return try XCTUnwrap(seat, "\(line.name) 应当当场落座")
    }

    /// 一条验证通过的控制连接：返回它的号和这一通的代次。
    private func verifiedCall(_ desk: CallDesk, _ line: Line, secret: UInt8 = 1) throws -> (
        ticket: Int, call: Int
    ) {
        let ticket = try XCTUnwrap(desk.admitControl(line).ticket)
        let call = try XCTUnwrap(desk.controlVerified(ticket, secret: Data([secret])).call)
        return (ticket, call)
    }

    // MARK: 控制连接与通话

    /// 没验证通过的控制连接不是通话：别的连接不会坐到它名下。验证通过才是。
    func testOnlyAVerifiedControlConnectionIsACall() async throws {
        let desk = CallDesk()
        let control = Line("控制")
        let ticket = try XCTUnwrap(desk.admitControl(control).ticket)
        XCTAssertNil(desk.currentCall)
        XCTAssertEqual(desk.census.unverified, 1)

        let event = Line("事件")
        let waiting = try await admitInBackground(desk, event, on: .event, waitingBecomes: 1)

        let verified = desk.controlVerified(ticket, secret: Data([7]))
        XCTAssertEqual(verified.call, 1)
        XCTAssertEqual(names(verified.toClose), [], "第一通：没有上一通要关")
        XCTAssertEqual(desk.currentCall, 1)
        XCTAssertEqual(desk.census.unverified, 0)
        let seat = await waiting.value
        XCTAssertNil(seat, "通话成立之前就等在门厅里的不是这一通的：放行，由它自己去关")
        XCTAssertEqual(desk.census.waiting, 0)

        // 通话成立之后来的事件连接当场落座（事件通道不用等 SETUP），拿到这一通的密钥。
        let real = Line("事件 2")
        let seated = await desk.admit(real, on: .event)
        XCTAssertEqual(seated?.call, 1)
        XCTAssertEqual(seated?.secret, Data([7]))
        XCTAssertEqual(desk.census.inCall, 2)
    }

    /// 新的一通顶掉上一通：上一通的控制连接和名下坐着的都要关；旧控制连接晚到的「我结束了」不动新的一通。
    func testANewVerifiedCallReplacesThePreviousOne() async throws {
        let desk = CallDesk()
        let (firstControl, firstEvent, firstMedia) = (Line("控制 1"), Line("事件 1"), Line("媒体 1"))
        let first = try verifiedCall(desk, firstControl)
        let firstEventSeat = await desk.admit(firstEvent, on: .event)
        XCTAssertEqual(
            names(desk.streamReady(.media, .init(connectionID: 5), control: first.ticket).toClose), [])
        let firstMediaSeat = await desk.admit(firstMedia, on: .media)
        XCTAssertEqual(firstMediaSeat?.stream.connectionID, 5)

        let secondControl = Line("控制 2")
        let secondTicket = try XCTUnwrap(desk.admitControl(secondControl).ticket)
        XCTAssertEqual(desk.currentCall, 1, "还没验证：上一通照旧")
        let second = desk.controlVerified(secondTicket, secret: Data([2]))
        XCTAssertEqual(second.call, 2)
        XCTAssertEqual(names(second.toClose), ["事件 1", "媒体 1", "控制 1"])

        // 旧通话的连接随后各自结束：对不上现在的这一通，什么都不动。
        let old = desk.controlEnded(first.ticket)
        XCTAssertFalse(old.endedCurrentCall)
        XCTAssertEqual(names(old.toClose), [])
        desk.left(try XCTUnwrap(firstEventSeat), on: .event)
        desk.left(try XCTUnwrap(firstMediaSeat), on: .media)
        XCTAssertFalse(desk.isSeated(try XCTUnwrap(firstMediaSeat), on: .media))
        XCTAssertEqual(desk.currentCall, 2)

        let event = Line("事件 2")
        let seat = await desk.admit(event, on: .event)
        XCTAssertEqual(seat?.call, 2)
        XCTAssertEqual(seat?.secret, Data([2]))
        desk.left(try XCTUnwrap(firstEventSeat), on: .event)
        XCTAssertTrue(desk.isSeated(try XCTUnwrap(seat), on: .event), "旧座位的「我走了」不会把新的那条请走")
    }

    /// 手机一次没打通、放弃了重拨；先前那条控制连接上的验证迟到了，等它通过的时候新的一通已经成立：
    /// 早到的那条不算数，不动当前通话。「顶掉」按连接到达的先后算——比当前通话晚到的那条照样顶得掉。
    func testAConnectionThatArrivedEarlierCannotTakeOverByVerifyingLate() async throws {
        let desk = CallDesk()
        let (abandoned, live) = (Line("放弃了的那一次"), Line("正在通的"))
        let abandonedTicket = try XCTUnwrap(desk.admitControl(abandoned).ticket)
        let liveTicket = try XCTUnwrap(desk.admitControl(live).ticket)
        XCTAssertEqual(desk.controlVerified(liveTicket, secret: Data([2])).call, 1)
        _ = desk.streamReady(.media, .init(connectionID: 5), control: liveTicket)
        let media = try await seat(desk, Line("媒体"), on: .media)

        let late = desk.controlVerified(abandonedTicket, secret: Data([1]))
        XCTAssertNil(late.call, "比当前通话来得早的连接，验证通过也不算数")
        XCTAssertEqual(names(late.toClose), [], "当前通话名下的一条都不关")
        XCTAssertEqual(desk.currentCall, 1)
        XCTAssertTrue(desk.isSeated(media, on: .media))
        XCTAssertEqual(desk.call(ofControl: liveTicket)?.secret, Data([2]))
        XCTAssertNil(desk.call(ofControl: abandonedTicket))
        XCTAssertEqual(desk.census.unverified, 0, "它也不再占没验证的名额")
        XCTAssertFalse(desk.controlEnded(abandonedTicket).endedCurrentCall, "它随后断开，不算通话结束")
        XCTAssertEqual(desk.currentCall, 1)

        // 比当前通话晚到的连接验证通过：照样顶上。
        let newer = try XCTUnwrap(desk.admitControl(Line("再打来的")).ticket)
        let replaced = desk.controlVerified(newer, secret: Data([3]))
        XCTAssertEqual(replaced.call, 2)
        XCTAssertEqual(names(replaced.toClose), ["媒体", "正在通的"])
    }

    /// 没验证通过的控制连接最多留 4 条：第 5 条进来，最早的那条要关；被挤掉的之后再验证通过也不算数。
    func testOnlyAFewUnverifiedControlConnectionsAreKept() throws {
        let desk = CallDesk()
        var tickets: [Int] = []
        for index in 1...CallDesk.unverifiedLimit {
            let admitted = desk.admitControl(Line("探测 \(index)"))
            XCTAssertEqual(names(admitted.toClose), [])
            tickets.append(try XCTUnwrap(admitted.ticket))
        }
        let fifth = desk.admitControl(Line("探测 5"))
        XCTAssertEqual(names(fifth.toClose), ["探测 1"])
        XCTAssertEqual(desk.census.unverified, CallDesk.unverifiedLimit)

        XCTAssertNil(desk.controlVerified(tickets[0], secret: Data([1])).call, "已经被挤掉的不算数")
        XCTAssertNil(desk.currentCall)
        XCTAssertEqual(desk.controlVerified(try XCTUnwrap(fifth.ticket), secret: Data([1])).call, 1)
        XCTAssertEqual(desk.census.unverified, CallDesk.unverifiedLimit - 1, "其余没验证的不受影响")

        // 没验证的连接自己结束了：除名。
        XCTAssertFalse(desk.controlEnded(tickets[1]).endedCurrentCall)
        XCTAssertEqual(desk.census.unverified, CallDesk.unverifiedLimit - 2)
    }

    /// 当前通话的控制连接结束了：这一通结束，名下坐着的都要关；之后来的连接在门厅里等下一通。
    func testTheControlConnectionEndingEndsTheCall() async throws {
        let desk = CallDesk()
        let call = try verifiedCall(desk, Line("控制"))
        _ = await desk.admit(Line("事件"), on: .event)
        _ = desk.streamReady(.media, .init(connectionID: 1), control: call.ticket)
        _ = await desk.admit(Line("媒体"), on: .media)

        let ended = desk.controlEnded(call.ticket)
        XCTAssertTrue(ended.endedCurrentCall)
        XCTAssertEqual(names(ended.toClose), ["事件", "媒体"])
        XCTAssertNil(desk.currentCall)
        XCTAssertEqual(desk.census.inCall, 0)

        let late = try await admitInBackground(desk, Line("晚到的媒体"), on: .media, waitingBecomes: 1)
        XCTAssertEqual(names(desk.stop()), [])
        let seat = await late.value
        XCTAssertNil(seat)
    }

    // MARK: 事件 / 媒体 / 音频连接

    /// 媒体、音频连接要等这一路的 SETUP 到了才落座，拿到 SETUP 里的参数；先到的在门厅里等。
    func testAStreamConnectionSitsDownOnceItsSetupArrives() async throws {
        let desk = CallDesk()
        let call = try verifiedCall(desk, Line("控制"))
        let media = Line("媒体")
        let waiting = try await admitInBackground(desk, media, on: .media, waitingBecomes: 1)

        XCTAssertEqual(
            names(
                desk.streamReady(.audio, .init(connectionID: 9, formatBits: 3), control: call.ticket).toClose),
            [])
        XCTAssertEqual(desk.census.waiting, 1, "来的是音频的参数：媒体的还等着")
        XCTAssertEqual(
            names(desk.streamReady(.media, .init(connectionID: 77), control: call.ticket).toClose), [])
        let seat = await waiting.value
        XCTAssertEqual(seat?.stream, CallDesk.Stream(connectionID: 77))
        XCTAssertEqual(seat?.call, call.call)
        XCTAssertTrue(desk.isSeated(try XCTUnwrap(seat), on: .media))

        let audio = await desk.admit(Line("音频"), on: .audio)
        XCTAssertEqual(audio?.stream, CallDesk.Stream(connectionID: 9, formatBits: 3))

        // 别的控制连接（没验证的、旧的）发来的 SETUP 不算数。
        let stranger = try XCTUnwrap(desk.admitControl(Line("探测")).ticket)
        XCTAssertEqual(names(desk.streamReady(.media, .init(connectionID: 1), control: stranger).toClose), [])
        XCTAssertTrue(desk.isSeated(try XCTUnwrap(seat), on: .media))
    }

    /// 同一路上后连进来的顶掉原来坐着的那条（接听台当场把旧的关掉）；旧的那条随后说「我走了」不动新的。
    func testANewerConnectionReplacesTheOneSeated() async throws {
        let desk = CallDesk()
        let call = try verifiedCall(desk, Line("控制"))
        _ = desk.streamReady(.media, .init(connectionID: 1), control: call.ticket)
        let (old, new) = (Line("媒体 1"), Line("媒体 2"))
        let oldSeat = try await seat(desk, old, on: .media)
        let newSeat = try await seat(desk, new, on: .media)
        XCTAssertTrue(old.isClosed, "被顶掉的当场关掉")
        XCTAssertFalse(new.isClosed)
        XCTAssertFalse(desk.isSeated(oldSeat, on: .media))
        XCTAssertTrue(desk.isSeated(newSeat, on: .media))
        desk.left(oldSeat, on: .media)
        XCTAssertTrue(desk.isSeated(newSeat, on: .media))
        desk.left(newSeat, on: .media)
        XCTAssertFalse(desk.isSeated(newSeat, on: .media))
        XCTAssertEqual(desk.census.inCall, 1, "位置空出来了，通话还在")
    }

    /// 「还坐着就把这一帧交出去」是一步（`ifSeated`）：坐着的时候做、返回 true；被后来的顶掉、自己走了、
    /// 这一路被停掉、通话结束或换了之后不做、返回 false——旧连接解出来的东西落不到新连接的后面。
    /// 一路上的座位各管各的：媒体的座位不能拿去交音频的帧。
    func testAFrameIsHandedOnOnlyWhileItsConnectionIsSeated() async throws {
        let desk = CallDesk()
        let call = try verifiedCall(desk, Line("控制"))
        _ = desk.streamReady(.media, .init(connectionID: 1), control: call.ticket)
        _ = desk.streamReady(.audio, .init(connectionID: 2), control: call.ticket)
        var handed: [String] = []
        func hand(_ seat: CallDesk.Seat, on path: CallDesk.Path, _ what: String) -> Bool {
            desk.ifSeated(seat, on: path) { handed.append(what) }
        }

        let first = try await seat(desk, Line("媒体 1"), on: .media)
        XCTAssertTrue(hand(first, on: .media, "1-a"))
        XCTAssertFalse(hand(first, on: .audio, "1-拿媒体的座位交音频"))

        // 被后来的顶掉。
        let second = try await seat(desk, Line("媒体 2"), on: .media)
        XCTAssertFalse(hand(first, on: .media, "1-被顶掉之后"))
        XCTAssertTrue(hand(second, on: .media, "2-a"))

        // 自己走了。
        desk.left(second, on: .media)
        XCTAssertFalse(hand(second, on: .media, "2-走了之后"))

        // 这一路被停掉（TEARDOWN）。
        _ = desk.streamReady(.media, .init(connectionID: 3), control: call.ticket)
        let third = try await seat(desk, Line("媒体 3"), on: .media)
        XCTAssertTrue(hand(third, on: .media, "3-a"))
        _ = desk.streamsStopped([.media], control: call.ticket)
        XCTAssertFalse(hand(third, on: .media, "3-停掉之后"))

        // 通话换了：上一通的座位作废，哪怕新的一通在同一路上也坐着人。
        let audio = try await seat(desk, Line("音频"), on: .audio)
        XCTAssertTrue(hand(audio, on: .audio, "音频-a"))
        let next = try verifiedCall(desk, Line("控制 2"), secret: 2)
        _ = desk.streamReady(.audio, .init(connectionID: 2), control: next.ticket)
        let nextAudio = try await seat(desk, Line("音频 2"), on: .audio)
        XCTAssertFalse(hand(audio, on: .audio, "音频-换了通话之后"))
        XCTAssertTrue(hand(nextAudio, on: .audio, "音频 2-a"))

        // 通话结束、喊停。
        _ = desk.controlEnded(next.ticket)
        XCTAssertFalse(hand(nextAudio, on: .audio, "音频 2-通话结束之后"))
        _ = desk.stop()
        XCTAssertFalse(hand(nextAudio, on: .audio, "音频 2-喊停之后"))

        XCTAssertEqual(handed, ["1-a", "2-a", "3-a", "音频-a", "音频 2-a"])
    }

    /// 同一通电话里手机重新 SETUP（换了流号）：原来坐着的用不了新参数，要关；之后连进来的拿新参数。
    /// 同一个流号再说一遍则不动。
    func testANewSetupOnTheSameCallReplacesTheStream() async throws {
        let desk = CallDesk()
        let call = try verifiedCall(desk, Line("控制"))
        _ = desk.streamReady(.media, .init(connectionID: 1), control: call.ticket)
        let first = try await seat(desk, Line("媒体 1"), on: .media)
        let same = desk.streamReady(.media, .init(connectionID: 1), control: call.ticket)
        XCTAssertEqual(names(same.toClose), [], "同一个流号")
        XCTAssertFalse(same.unseated)
        XCTAssertTrue(desk.isSeated(first, on: .media))

        let replaced = desk.streamReady(.media, .init(connectionID: 2), control: call.ticket)
        XCTAssertEqual(names(replaced.toClose), ["媒体 1"])
        XCTAssertTrue(replaced.unseated, "这一路因此空出来了")
        XCTAssertFalse(desk.isSeated(first, on: .media))
        XCTAssertFalse(desk.hasSeat(on: .media))
        let second = await desk.admit(Line("媒体 2"), on: .media)
        XCTAssertEqual(second?.stream.connectionID, 2)
        XCTAssertEqual(second?.call, call.call, "还是同一通")
    }

    /// TEARDOWN 只停点到的那几路（不点名是全部的流）：坐着的要关、参数作废；事件通道和控制连接不动。
    func testTeardownStopsOnlyTheNamedStreams() async throws {
        let desk = CallDesk()
        let call = try verifiedCall(desk, Line("控制"))
        let event = try await seat(desk, Line("事件"), on: .event)
        _ = desk.streamReady(.media, .init(connectionID: 1), control: call.ticket)
        _ = desk.streamReady(.audio, .init(connectionID: 2), control: call.ticket)
        let media = try await seat(desk, Line("媒体"), on: .media)
        let audio = try await seat(desk, Line("音频"), on: .audio)

        let stopped = desk.streamsStopped([.media], control: call.ticket)
        XCTAssertEqual(names(stopped.toClose), ["媒体"])
        XCTAssertEqual(stopped.unseated, [.media])
        XCTAssertFalse(desk.hasSeat(on: .media))
        XCTAssertTrue(desk.hasSeat(on: .audio))
        XCTAssertFalse(desk.isSeated(media, on: .media))
        XCTAssertTrue(desk.isSeated(audio, on: .audio))
        // 参数作废了：这时连进来的媒体连接得等下一次 SETUP。
        let waiting = try await admitInBackground(desk, Line("媒体 2"), on: .media, waitingBecomes: 1)
        _ = desk.streamReady(.media, .init(connectionID: 3), control: call.ticket)
        let again = await waiting.value
        XCTAssertEqual(again?.stream.connectionID, 3)

        let all = desk.streamsStopped(nil, control: call.ticket)
        XCTAssertEqual(names(all.toClose), ["媒体 2", "音频"])
        XCTAssertEqual(Set(all.unseated), [.media, .audio])
        XCTAssertEqual(desk.streamsStopped(nil, control: call.ticket).unseated, [], "已经空着的再停一遍没有可报的")
        XCTAssertTrue(desk.isSeated(event, on: .event), "事件通道不是流")
        XCTAssertEqual(desk.currentCall, call.call, "通话还在")
        XCTAssertEqual(names(desk.streamsStopped([.event], control: call.ticket).toClose), [], "点名事件通道也不停它")
        XCTAssertTrue(desk.isSeated(event, on: .event))

        let stranger = try XCTUnwrap(desk.admitControl(Line("探测")).ticket)
        _ = desk.streamReady(.media, .init(connectionID: 4), control: call.ticket)
        let third = try await seat(desk, Line("媒体 3"), on: .media)
        XCTAssertEqual(names(desk.streamsStopped(nil, control: stranger).toClose), [], "别的控制连接说的不算")
        XCTAssertTrue(desk.isSeated(third, on: .media))
    }

    /// 门厅里每一路最多等两条：第三条进来，最早的那条放行（拿到 nil）。SETUP 到了，最新的那条落座，另一条放行。
    func testTheLobbyKeepsOnlyTheNewestFewPerStream() async throws {
        let desk = CallDesk()
        let call = try verifiedCall(desk, Line("控制"))
        let first = try await admitInBackground(desk, Line("媒体 1"), on: .media, waitingBecomes: 1)
        let second = try await admitInBackground(desk, Line("媒体 2"), on: .media, waitingBecomes: 2)
        let audio = try await admitInBackground(desk, Line("音频"), on: .audio, waitingBecomes: 3)
        let third = try await admitInBackground(desk, Line("媒体 3"), on: .media, waitingBecomes: 3)
        let evicted = await first.value
        XCTAssertNil(evicted, "最早等的那条被挤掉")

        _ = desk.streamReady(.media, .init(connectionID: 8), control: call.ticket)
        let (older, newest) = (await second.value, await third.value)
        XCTAssertNil(older)
        XCTAssertEqual(newest?.stream.connectionID, 8, "最新来的那条落座")
        XCTAssertEqual(desk.census.waiting, 1, "音频的还在等")
        _ = desk.stop()
        let dismissed = await audio.value
        XCTAssertNil(dismissed)
    }

    /// 等的那个任务被取消：从门厅除名，拿到 nil。
    func testCancellingAWaitRemovesTheVisitor() async throws {
        let desk = CallDesk()
        _ = try verifiedCall(desk, Line("控制"))
        let waiting = try await admitInBackground(desk, Line("媒体"), on: .media, waitingBecomes: 1)
        waiting.cancel()
        let seat = await waiting.value
        XCTAssertNil(seat)
        XCTAssertEqual(desk.census.waiting, 0)
    }

    /// 「等的任务被取消」和「这一路的参数到了、它落座」撞在同一刻：要么它拿到座位、位置上是它；要么它拿到 nil、
    /// 位置空着。不能是「拿到 nil 走了、位置上还记着它」——接它进来的任务拿到 nil 就把连接关掉走了，没人再来空
    /// 这个位置，之后问「这一路有没有连接」一直答有。
    ///
    /// 撞上的那一下是这样的：取消把等的任务叫醒（它得知「被取消了」），它回来拿接听台的锁、把自己从门厅除名
    /// 之前，参数先到了——它还在门厅里，于是被安排落座。这里把这一下摆出来：借「还坐着就在锁里做」把接听台的
    /// 锁拿在手里，先让送参数的那边堵在锁上，再取消等的任务（它也堵到锁上），然后放手。放手之后两边谁先拿到锁
    /// 说不准，所以多摆几轮：每一轮都核对上面那句话，并数真撞上了几轮——一轮都没撞上的话这条用例什么都没查。
    func testAWaitCancelledJustAsItIsSeatedGivesTheSeatBack() async throws {
        var collided = 0
        var rounds = 0
        while collided < 5, rounds < 400 {
            rounds += 1
            let desk = CallDesk()
            let call = try verifiedCall(desk, Line("控制"))
            let event = try await seat(desk, Line("事件"), on: .event)
            let arrival = desk.arrive(Line("媒体"), on: .media)
            let waiting = Task { await desk.settle(arrival) }

            let ready = OneShotSignal()
            let seenSeated = Flag()
            let held = desk.ifSeated(event, on: .event) {
                // 锁在手里。送参数的那边：堵在锁上；拿到之后安排门厅里那条落座，回来马上看一眼位置上有没有人。
                DispatchQueue.global().async {
                    _ = desk.streamReady(.media, .init(connectionID: 7), control: call.ticket)
                    if desk.hasSeat(on: .media) { seenSeated.raise() }
                    ready.fire()
                }
                Thread.sleep(forTimeInterval: 0.001)
                waiting.cancel()
                Thread.sleep(forTimeInterval: 0.001)
            }
            XCTAssertTrue(held)

            _ = await ready.wait()
            let result = await waiting.value
            XCTAssertEqual(
                desk.hasSeat(on: .media), result != nil, "第 \(rounds) 轮：拿到座位的才占着位置，拿到 nil 的不能还占着")
            XCTAssertEqual(desk.census.waiting, 0, "第 \(rounds) 轮：门厅里不该还留着它")
            if result == nil, seenSeated.isRaised { collided += 1 }
        }
        XCTAssertGreaterThan(collided, 0, "\(rounds) 轮里一轮都没撞上「落了座又被取消」：这条用例没查到要查的那一步")
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false

        func raise() { lock.withLock { raised = true } }
        var isRaised: Bool { lock.withLock { raised } }
    }

    // MARK: 喊停

    /// 喊停：控制连接和坐着的都要关，门厅里等着的放行；之后来的一概不收。
    func testStopClosesEverythingAndRefusesWhatComesLater() async throws {
        let desk = CallDesk()
        _ = desk.admitControl(Line("探测"))
        let call = try verifiedCall(desk, Line("控制"))
        _ = await desk.admit(Line("事件"), on: .event)
        let waiting = try await admitInBackground(desk, Line("媒体"), on: .media, waitingBecomes: 1)

        XCTAssertEqual(names(desk.stop()), ["事件", "探测", "控制"])
        let seat = await waiting.value
        XCTAssertNil(seat)
        XCTAssertNil(desk.currentCall)
        XCTAssertEqual(desk.census.unverified, 0)
        XCTAssertEqual(desk.census.inCall, 0)
        XCTAssertEqual(desk.census.waiting, 0)

        let late = Line("喊停之后的控制")
        let admitted = desk.admitControl(late)
        XCTAssertNil(admitted.ticket)
        XCTAssertEqual(names(admitted.toClose), ["喊停之后的控制"])
        let refused = await desk.admit(Line("喊停之后的事件"), on: .event)
        XCTAssertNil(refused)
        XCTAssertNil(desk.controlVerified(call.ticket, secret: Data([1])).call)
        XCTAssertEqual(
            names(desk.streamReady(.media, .init(connectionID: 1), control: call.ticket).toClose), [])
        XCTAssertEqual(names(desk.stop()), [], "再喊一遍没有东西可关")
    }
}
