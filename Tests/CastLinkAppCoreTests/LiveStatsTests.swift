import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 给人看的实时状态底下的两样小东西：按路记声音的 `AudioLaneMeter`，和记着谁在看的 `LiveStatsHub`。
final class LiveStatsTests: XCTestCase {
    private func sound(
        _ lane: AudioFrame.Lane, _ encoding: AudioFrame.Encoding = .pcm, rate: Int = 44100, channels: Int = 2
    ) -> AudioFrame {
        AudioFrame(
            encoding: encoding, payload: Data([1, 2, 3, 4]), ptsNanos: 0, sampleRate: rate,
            channels: channels,
            lane: lane)
    }

    /// 每一路出过声的各记一条，按 main、alternate、mainHigh 的次序（不按来的先后）；格式是最近一包的；
    /// 最近一秒有数据才算在出声——差 1 毫秒满一秒还算，满了就不算；又来一包又算。没出过声的那一路不列。
    func testEachLaneIsListedWithItsLatestFormatAndWhetherItIsFlowing() {
        let clock = VirtualClock()
        let meter = AudioLaneMeter(clock: clock)
        XCTAssertEqual(meter.reading(), [], "一路都没出过声")

        meter.record(sound(.alternate, .aac, rate: 24000, channels: 1))
        meter.record(sound(.main))
        XCTAssertEqual(
            meter.reading(),
            [
                LiveStats.AudioLane(
                    lane: .main, encoding: .pcm, sampleRate: 44100, channels: 2, flowing: true),
                LiveStats.AudioLane(
                    lane: .alternate, encoding: .aac, sampleRate: 24000, channels: 1, flowing: true),
            ])

        clock.advance(by: .milliseconds(999))
        XCTAssertEqual(meter.reading().map(\.flowing), [true, true], "差 1 毫秒满一秒：还算在出声")
        // 主声音又来一包，换了格式；另一路没再来。
        meter.record(sound(.main, .opus, rate: 48000, channels: 2))
        clock.advance(by: .milliseconds(1))
        let later = meter.reading()
        XCTAssertEqual(
            later,
            [
                LiveStats.AudioLane(
                    lane: .main, encoding: .opus, sampleRate: 48000, channels: 2, flowing: true),
                LiveStats.AudioLane(
                    lane: .alternate, encoding: .aac, sampleRate: 24000, channels: 1, flowing: false),
            ], "主声音是最近一包的格式；另一路满一秒没数据了，还列着，只是没在出声")

        meter.record(sound(.mainHigh, .aac, rate: 48000, channels: 2))
        XCTAssertEqual(meter.reading().map(\.lane), [.main, .alternate, .mainHigh])
        XCTAssertEqual(AudioLaneMeter.quietAfter, .seconds(1))
    }

    /// 订上 = 在看：每订上一位、每走一位各叫一次 `onChange`；发一份，订着的每一位都收到；一位没取走的时候
    /// 又发，他只留最新的那一份；取它的任务被取消、流被丢弃都算走了。
    func testTheHubKnowsWhoIsWatchingAndKeepsOnlyTheNewestForEach() async throws {
        let hub = LiveStatsHub()
        let changes = Counter()
        XCTAssertFalse(hub.hasWatchers)

        let first = hub.subscribe { changes.increment() }
        XCTAssertTrue(hub.hasWatchers)
        XCTAssertEqual(changes.value, 1)
        let second = hub.subscribe { changes.increment() }
        XCTAssertEqual(hub.watcherCount, 2)
        XCTAssertEqual(changes.value, 2)

        func stats(_ frames: Int) -> LiveStats {
            LiveStats(
                video: LiveStats.Video(bitsPerSecond: 1, framesPerSecond: 1),
                transport: LiveStats.Transport(framesSent: frames, framesDropped: 0, queueClears: 0),
                audio: LiveStats.Audio(state: .idle))
        }
        hub.publish(stats(1))
        hub.publish(stats(2))
        hub.publish(stats(3))
        var firstIterator = first.makeAsyncIterator()
        var secondIterator = second.makeAsyncIterator()
        let got = await (firstIterator.next(), secondIterator.next())
        XCTAssertEqual(got.0?.transport?.framesSent, 3, "没取走的时候又来了两份：只留最新的")
        XCTAssertEqual(got.1?.transport?.framesSent, 3)

        // 一位的任务被取消；另一位的流直接丢掉。
        let watching = Task {
            var iterator = first.makeAsyncIterator()
            _ = await iterator.next()
        }
        watching.cancel()
        _ = await watching.value
        try await waitUntil("被取消的那一位走了") { hub.watcherCount == 1 }
        do {
            let unused = hub.subscribe { changes.increment() }
            XCTAssertEqual(hub.watcherCount, 2)
            _ = unused
        }
        try await waitUntil("丢掉的那一条也走了") { hub.watcherCount == 1 }
        XCTAssertEqual(changes.value, 5, "订上三次、走了两位：各叫一次")
        hub.publish(stats(4))
        let last = await secondIterator.next()
        XCTAssertEqual(last?.transport?.framesSent, 4)
        _ = (firstIterator, second)
    }
}

/// 数回调被叫了几次。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
