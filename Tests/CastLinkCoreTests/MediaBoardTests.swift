import BinaryPlist
import CastLinkCore
import Foundation
import XCTest

@testable import CarPlayLoopback

/// `MediaBoard` 的记账规矩：外面给的声音通道、时钟通道归在哪一通名下，什么时候换下来。
/// 通道是假的（只有名字）。
final class MediaBoardTests: XCTestCase {
    private final class Sound: CarPlayAudioChannel, @unchecked Sendable {
        let name: String
        let dataPort: UInt16 = 1
        let controlPort: UInt16 = 2
        init(_ name: String) { self.name = name }
        func start() async -> AsyncStream<AudioFrame> { AsyncStream { $0.finish() } }
        func feedback(ntpTimestamp: UInt64) async -> BinaryPlist.Value? { nil }
        func stop() async {}
    }

    private final class Clock: CarPlayTimingChannel, @unchecked Sendable {
        let name: String
        let localPort: UInt16 = 3
        init(_ name: String) { self.name = name }
        func start() async {}
        func currentNTPTimestamp() async -> UInt64 { 0 }
        func stop() async {}
    }

    private func names(_ retired: [MediaBoard.Retired]) -> [String] {
        retired.compactMap { ($0.channel as? Sound)?.name }.sorted()
    }

    private func names(_ channels: [any CarPlayAudioChannel]) -> [String] {
        channels.compactMap { ($0 as? Sound)?.name }
    }

    private func names(_ channels: [any CarPlayTimingChannel]) -> [String] {
        channels.compactMap { ($0 as? Clock)?.name }.sorted()
    }

    /// 同一通、同一个流类型再记一条：原来那条换下来。别的类型、别的通话的不动。
    func testInstallingTheSameStreamTypeAgainReplacesTheOldChannel() throws {
        let board = MediaBoard()
        let music = board.install(Sound("音乐 1"), call: 1, type: 102)
        XCTAssertEqual(names(music.replaced), [])
        let alerts = board.install(Sound("提示音"), call: 1, type: 101)
        XCTAssertEqual(names(alerts.replaced), [])
        XCTAssertNotEqual(music.id, alerts.id)
        _ = board.install(Sound("另一通的音乐"), call: 2, type: 102)

        let again = board.install(Sound("音乐 2"), call: 1, type: 102)
        XCTAssertEqual(names(again.replaced), ["音乐 1"])
        XCTAssertNotEqual(again.id, music.id, "新的一条有自己的号")
        XCTAssertEqual(names(board.channels(call: 1).audio), ["提示音", "音乐 2"], "按记上的先后")
        XCTAssertEqual(names(board.channels(call: 2).audio), ["另一通的音乐"])
        XCTAssertEqual(board.census.audio, 3)
    }

    /// 「还在册就做」：在册的做、返回 true；换下来、停掉之后不做、返回 false。号各管各的。
    func testWorkRunsOnlyWhileTheChannelIsOnTheBoard() throws {
        let board = MediaBoard()
        let first = try XCTUnwrap(board.install(Sound("音乐 1"), call: 1, type: 102).id)
        let other = try XCTUnwrap(board.install(Sound("提示音"), call: 1, type: 101).id)
        var done: [String] = []
        XCTAssertTrue(board.ifCurrent(first) { done.append("1") })
        let second = try XCTUnwrap(board.install(Sound("音乐 2"), call: 1, type: 102).id)
        XCTAssertFalse(board.ifCurrent(first) { done.append("1-被换掉之后") })
        XCTAssertTrue(board.ifCurrent(second) { done.append("2") })
        XCTAssertTrue(board.ifCurrent(other) { done.append("提示音") })
        _ = board.remove(call: 1, types: [102])
        XCTAssertFalse(board.ifCurrent(second) { done.append("2-停掉之后") })
        XCTAssertTrue(board.ifCurrent(other) { done.append("提示音") })
        _ = board.stop()
        XCTAssertFalse(board.ifCurrent(other) { done.append("提示音-喊停之后") })
        XCTAssertFalse(board.ifCurrent(999) { done.append("没有这个号") })
        XCTAssertEqual(done, ["1", "2", "提示音", "提示音"])
    }

    /// 手机停几路：只停这一通里点到的类型；不点名是这一通的全部声音。时钟不算流，不动。
    func testRemovingStopsOnlyTheNamedTypesOfThatCall() {
        let board = MediaBoard()
        _ = board.install(Sound("主"), call: 1, type: 100)
        _ = board.install(Sound("提示音"), call: 1, type: 101)
        _ = board.install(Sound("音乐"), call: 1, type: 102)
        _ = board.install(Sound("另一通的音乐"), call: 2, type: 102)
        XCTAssertTrue(board.setTiming(Clock("钟 1"), call: 1).accepted)

        XCTAssertEqual(names(board.remove(call: 1, types: [102, 100])), ["主", "音乐"])
        XCTAssertEqual(names(board.remove(call: 1, types: [102])), [], "已经停掉的不会再交出来一遍")
        XCTAssertEqual(names(board.channels(call: 1).audio), ["提示音"])
        XCTAssertEqual(names(board.remove(call: 1, types: nil)), ["提示音"])
        XCTAssertEqual(names(board.channels(call: 2).audio), ["另一通的音乐"], "别的通话的不动")
        XCTAssertNotNil(board.channels(call: 1).timing, "时钟不动")
        XCTAssertEqual(names(board.remove(call: 3, types: nil)), [], "没有这一通")
    }

    /// 一通的时钟通道只有一条：同一通里再记一条，原来那条换下来；各通各记各的。
    func testEachCallHasOneTimingChannel() {
        let board = MediaBoard()
        let first = board.setTiming(Clock("钟 1"), call: 1)
        XCTAssertTrue(first.accepted)
        XCTAssertEqual(names(first.replaced), [])
        XCTAssertEqual(names(board.setTiming(Clock("钟 2"), call: 2).replaced), [])
        let again = board.setTiming(Clock("钟 1 新"), call: 1)
        XCTAssertEqual(names(again.replaced), ["钟 1"])
        XCTAssertEqual((board.channels(call: 1).timing as? Clock)?.name, "钟 1 新")
        XCTAssertEqual((board.channels(call: 2).timing as? Clock)?.name, "钟 2")
        XCTAssertNil(board.channels(call: 3).timing)
        XCTAssertEqual(board.census.timing, 2)
    }

    /// 一通结束：它名下的声音和时钟都交出来停掉，别的通话的不动。新的一通成立：比它早的每一通的都交出来。
    func testRetiringACallTakesItsChannelsAndOnlyIts() {
        let board = MediaBoard()
        for call in 1...3 {
            _ = board.install(Sound("音乐 \(call)"), call: call, type: 102)
            _ = board.setTiming(Clock("钟 \(call)"), call: call)
        }
        let second = board.retire(call: 2)
        XCTAssertEqual(names(second.audio), ["音乐 2"])
        XCTAssertEqual(names(second.timing), ["钟 2"])
        let secondAgain = board.retire(call: 2)
        XCTAssertEqual(names(secondAgain.audio), [])
        XCTAssertEqual(names(secondAgain.timing), [])

        _ = board.install(Sound("音乐 2 又来"), call: 2, type: 102)
        let older = board.retire(callsBefore: 3)
        XCTAssertEqual(names(older.audio), ["音乐 1", "音乐 2 又来"])
        XCTAssertEqual(names(older.timing), ["钟 1"])
        XCTAssertEqual(names(board.channels(call: 3).audio), ["音乐 3"], "新的这一通自己的不动")
        XCTAssertNotNil(board.channels(call: 3).timing)
        XCTAssertEqual(board.census.audio, 1)
        XCTAssertEqual(board.census.timing, 1)
    }

    /// 搬声音的任务记在通道名下，停它的时候一起交出来；通道已经不在册时记不上（返回 false）。
    func testThePumpIsHandedBackWithItsChannel() async throws {
        let board = MediaBoard()
        let id = try XCTUnwrap(board.install(Sound("音乐"), call: 1, type: 102).id)
        let pump = Task {}
        XCTAssertTrue(board.attach(pump: pump, to: id))
        let retired = board.remove(call: 1, types: nil)
        XCTAssertEqual(retired.count, 1)
        XCTAssertEqual(retired.first?.pump, pump)

        XCTAssertFalse(board.attach(pump: pump, to: id), "已经停掉的记不上")
        let bare = try XCTUnwrap(board.install(Sound("没起任务的"), call: 1, type: 101).id)
        XCTAssertNil(board.remove(call: 1, types: nil).first?.pump)
        XCTAssertFalse(board.attach(pump: pump, to: bare))
        await pump.value
    }

    /// 喊停：全部交出来；之后来的一概不收。
    func testStopHandsEverythingBackAndRefusesWhatComesLater() {
        let board = MediaBoard()
        _ = board.install(Sound("音乐"), call: 1, type: 102)
        _ = board.setTiming(Clock("钟"), call: 1)
        let all = board.stop()
        XCTAssertEqual(names(all.audio), ["音乐"])
        XCTAssertEqual(names(all.timing), ["钟"])

        let late = board.install(Sound("晚到的"), call: 1, type: 102)
        XCTAssertNil(late.id, "喊停之后不收")
        XCTAssertEqual(names(late.replaced), [])
        let lateClock = board.setTiming(Clock("晚到的钟"), call: 1)
        XCTAssertFalse(lateClock.accepted)
        XCTAssertEqual(names(lateClock.replaced), [])
        XCTAssertEqual(board.census.audio, 0)
        XCTAssertEqual(board.census.timing, 0)
        let again = board.stop()
        XCTAssertEqual(names(again.audio), [])
    }

    /// 暂停解码代次单调递增：新音轨在暂停期入册后若紧接着恢复，旧快照的代次严格小于恢复代次。
    func testDecodingSuspendGenerationAdvancesMonotonicallyAcrossTransitions() {
        let board = MediaBoard()
        XCTAssertEqual(board.decodingSuspendState.generation, 0)
        XCTAssertFalse(board.decodingSuspendState.suspended)

        _ = board.install(Sound("音乐"), call: 1, type: 102)
        let firstSuspend = board.setDecodingSuspended(true)
        XCTAssertEqual(firstSuspend.generation, 1)
        XCTAssertEqual(names(firstSuspend.channels), ["音乐"])
        XCTAssertEqual(board.decodingSuspendState.generation, 1)
        XCTAssertTrue(board.decodingSuspendState.suspended)

        // 暂停期间新音轨入册，控制线拍到旧快照 (gen=1, suspended=true)。
        _ = board.install(Sound("新音轨"), call: 1, type: 101)
        let staleSnapshot = board.decodingSuspendState
        XCTAssertEqual(staleSnapshot.generation, 1)
        XCTAssertTrue(staleSnapshot.suspended)

        // 编排器重连恢复：推进到 gen=2 并囊括新音轨。
        let resume = board.setDecodingSuspended(false)
        XCTAssertEqual(resume.generation, 2)
        XCTAssertEqual(names(resume.channels), ["音乐", "新音轨"])
        XCTAssertFalse(board.decodingSuspendState.suspended)
        XCTAssertLessThan(staleSnapshot.generation, resume.generation)
    }
}
