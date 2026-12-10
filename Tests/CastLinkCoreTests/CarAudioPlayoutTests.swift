import CastLinkPorts
import Simulation
import XCTest

/// 车机这一头的「声音滞后量」是怎么算的（`CarAudioPlayout`）：照真车的排队规则——来一包就放、按实时放、
/// 不跳过、队列 200 包满了丢新的、放空了就断音。48 千赫立体声 16 位，20 毫秒一包是 3840 字节。
final class CarAudioPlayoutTests: XCTestCase {
    private let packet = 3840

    private func at(_ milliseconds: Int64) -> Instant { Instant(nanos: milliseconds * 1_000_000) }

    private func started() -> CarAudioPlayout {
        var playout = CarAudioPlayout()
        playout.start(sampleRate: 48000, channels: 2, at: at(0))
        return playout
    }

    /// 手机按实时节奏发（每 20 毫秒一包）：滞后量在一个包长以内，不断音，放出来的和流逝的时间一样长。
    func testSendingInRealTimeKeepsTheLagWithinOnePacket() {
        var playout = started()
        for index in 0..<250 {
            XCTAssertTrue(playout.accept(bytes: packet, at: at(Int64(index) * 20)))
            XCTAssertEqual(playout.report(at: at(Int64(index) * 20)).lag, .milliseconds(20))
        }
        let report = playout.report(at: at(4990))
        XCTAssertEqual(report.lag, .milliseconds(10), "最后一包放了一半")
        XCTAssertEqual(report.peakLag, .milliseconds(20))
        XCTAssertEqual(report.played, .milliseconds(4990))
        XCTAssertEqual(report.queuedPackets, 1)
        XCTAssertEqual(report.acceptedPackets, 250)
        XCTAssertEqual(report.underruns, 0)
        XCTAssertEqual(report.silence, .milliseconds(0))
        XCTAssertEqual(report.droppedByFullQueue, 0)
    }

    /// 发送卡了 1 秒，恢复之后把攒着的 50 包一口气补发过去：车机不跳过，这 1 秒永远追不回来——
    /// 之后手机再怎么按实时发，声音都比画面晚 1 秒。
    func testABacklogSentAfterAStallMakesTheSoundLateForGood() {
        var playout = started()
        for index in 0..<50 { _ = playout.accept(bytes: packet, at: at(Int64(index) * 20)) }
        // 第 1 秒到第 2 秒什么都没到；第 2 秒攒着的 50 包一起到。
        for _ in 0..<50 { XCTAssertTrue(playout.accept(bytes: packet, at: at(2000))) }
        var report = playout.report(at: at(2000))
        XCTAssertEqual(report.lag, .seconds(1))
        XCTAssertEqual(report.underruns, 1, "中间断了一次音")
        XCTAssertEqual(report.silence, .seconds(1))
        XCTAssertEqual(report.longestGap, .seconds(1))

        // 之后 10 秒照常按实时发。
        for index in 0..<500 { _ = playout.accept(bytes: packet, at: at(2000 + Int64(index) * 20)) }
        report = playout.report(at: at(11_980))
        XCTAssertEqual(report.lag, .milliseconds(1020), "滞后量再也回不去：还是晚 1 秒（外加刚到的这一包）")
        XCTAssertEqual(report.underruns, 1)
        XCTAssertEqual(report.droppedByFullQueue, 0)
    }

    /// 同样卡 1 秒，但手机把过期的丢了、只补发最近 200 毫秒：滞后量停在 200 毫秒上下。
    func testDroppingStaleAudioOnThePhoneKeepsTheLagSmall() {
        var playout = started()
        for index in 0..<50 { _ = playout.accept(bytes: packet, at: at(Int64(index) * 20)) }
        for _ in 0..<10 { _ = playout.accept(bytes: packet, at: at(2000)) }
        for index in 1..<500 { _ = playout.accept(bytes: packet, at: at(2000 + Int64(index) * 20)) }
        let report = playout.report(at: at(11_980))
        XCTAssertEqual(report.lag, .milliseconds(200))
        XCTAssertEqual(report.peakLag, .milliseconds(200))
    }

    /// 队列到 200 包就满了：新来的丢掉（不是挤掉旧的），所以滞后量最多 4 秒；放掉一些之后又收得下。
    func testAFullQueueDropsTheNewPackets() {
        var playout = started()
        var acceptedFlags: [Bool] = []
        for _ in 0..<250 { acceptedFlags.append(playout.accept(bytes: packet, at: at(0))) }
        XCTAssertEqual(acceptedFlags.filter { $0 }.count, 200)
        XCTAssertEqual(Array(acceptedFlags.suffix(50)), Array(repeating: false, count: 50), "丢的是后来的")
        var report = playout.report(at: at(0))
        XCTAssertEqual(report.lag, .seconds(4))
        XCTAssertEqual(report.droppedByFullQueue, 50)
        XCTAssertEqual(report.queuedPackets, 200)

        report = playout.report(at: at(1000))
        XCTAssertEqual(report.lag, .seconds(3))
        XCTAssertEqual(report.queuedPackets, 150)
        XCTAssertTrue(playout.accept(bytes: packet, at: at(1000)), "放掉 50 包之后又收得下")
        XCTAssertEqual(playout.report(at: at(1000)).droppedByFullQueue, 50)

        var small = CarAudioPlayout(queueLimit: 3)
        small.start(sampleRate: 48000, channels: 2, at: at(0))
        XCTAssertEqual(
            (0..<5).map { _ in small.accept(bytes: packet, at: at(0)) }, [true, true, true, false, false])
    }

    /// 上一包放完到下一包到，中间空了不到 5 毫秒的不算一次断音（只累计时长）；空得久的算。
    func testOnlyAudibleGapsCountAsDropouts() {
        var playout = started()
        _ = playout.accept(bytes: packet, at: at(0))
        _ = playout.accept(bytes: packet, at: at(23))  // 第 20 毫秒放完，空了 3 毫秒
        _ = playout.accept(bytes: packet, at: at(43))  // 正好接上
        var report = playout.report(at: at(43))
        XCTAssertEqual(report.underruns, 0)
        XCTAssertEqual(report.silence, .milliseconds(3))

        _ = playout.accept(bytes: packet, at: at(93))  // 第 63 毫秒放完，空了 30 毫秒
        report = playout.report(at: at(93))
        XCTAssertEqual(report.underruns, 1)
        XCTAssertEqual(report.silence, .milliseconds(33))
        XCTAssertEqual(report.longestGap, .milliseconds(30))
        XCTAssertEqual(report.played, .milliseconds(60))

        // 之后再也没有包来（投屏停了）：最后那一段空着不算断音。
        report = playout.report(at: at(60_000))
        XCTAssertEqual(report.underruns, 1)
        XCTAssertEqual(report.silence, .milliseconds(33))
        XCTAssertEqual(report.lag, .milliseconds(0))
    }

    /// 新的 AudioStart 把队列里的残包清掉；它后面的第一包不算断音之后来的。会话断了也清。
    func testAudioStartAndTheEndOfASessionClearTheQueue() {
        var playout = started()
        for _ in 0..<50 { _ = playout.accept(bytes: packet, at: at(0)) }
        XCTAssertEqual(playout.report(at: at(100)).lag, .milliseconds(900))

        playout.start(sampleRate: 48000, channels: 2, at: at(100))
        XCTAssertEqual(playout.report(at: at(100)).lag, .milliseconds(0))
        XCTAssertEqual(playout.report(at: at(100)).queuedPackets, 0)
        _ = playout.accept(bytes: packet, at: at(5000))
        XCTAssertEqual(playout.report(at: at(5000)).underruns, 0, "重新开始之后的第一包不算断音")
        XCTAssertEqual(playout.report(at: at(5000)).silence, .milliseconds(0))

        for _ in 0..<10 { _ = playout.accept(bytes: packet, at: at(5000)) }
        playout.flush(at: at(5010))
        let report = playout.report(at: at(5010))
        XCTAssertEqual(report.lag, .milliseconds(0))
        XCTAssertEqual(report.played, .milliseconds(110), "清掉的没有放出来")
        _ = playout.accept(bytes: packet, at: at(9000))
        XCTAssertEqual(playout.report(at: at(9000)).underruns, 0, "清空不是断音")

        // 这一包放完、队列空了三秒之后来的是新的 AudioStart：它后面的第一包也不算断音之后来的。
        playout.start(sampleRate: 48000, channels: 2, at: at(12_000))
        _ = playout.accept(bytes: packet, at: at(12_000))
        XCTAssertEqual(playout.report(at: at(12_000)).underruns, 0, "停了一阵重新开始，不是断音")
        XCTAssertEqual(playout.report(at: at(12_000)).silence, .milliseconds(0))
    }

    /// 一包有多长按 AudioStart 里的格式算。
    func testPacketDurationFollowsTheFormat() {
        var mono = CarAudioPlayout()
        mono.start(sampleRate: 16000, channels: 1, at: at(0))
        _ = mono.accept(bytes: 3200, at: at(0))
        XCTAssertEqual(mono.report(at: at(0)).lag, .milliseconds(100))

        var bytes = CarAudioPlayout()
        bytes.start(sampleRate: 8000, channels: 1, bytesPerSample: 1, at: at(0))
        _ = bytes.accept(bytes: 8000, at: at(0))
        XCTAssertEqual(bytes.report(at: at(0)).lag, .seconds(1))

        var floats = CarAudioPlayout()
        floats.start(sampleRate: 48000, channels: 2, bytesPerSample: 4, at: at(0))
        _ = floats.accept(bytes: 3840, at: at(0))
        XCTAssertEqual(floats.report(at: at(0)).lag, .milliseconds(10))
    }

    /// 一次卡顿过去之后重新记最大值：看的是「之后还回不回得来」。
    func testThePeakCanBeRestarted() {
        var playout = started()
        for _ in 0..<50 { _ = playout.accept(bytes: packet, at: at(0)) }
        XCTAssertEqual(playout.report(at: at(900)).peakLag, .seconds(1))
        playout.resetPeak(at: at(900))
        XCTAssertEqual(playout.report(at: at(900)).peakLag, .milliseconds(100), "从现在的滞后量重新记")
        _ = playout.accept(bytes: packet, at: at(1000))
        XCTAssertEqual(playout.report(at: at(1000)).peakLag, .milliseconds(100))
        XCTAssertEqual(playout.report(at: at(1000)).lag, .milliseconds(20))
    }

    /// 还没开始、时间往回给：不出怪数。
    func testOddInputsDoNotProduceNonsense() {
        var playout = CarAudioPlayout()
        XCTAssertEqual(playout.report(at: at(500)).lag, .milliseconds(0))
        XCTAssertTrue(playout.accept(bytes: packet, at: at(1000)), "没有 AudioStart 也按默认格式算")
        XCTAssertEqual(playout.report(at: at(1000)).lag, .milliseconds(20))
        XCTAssertEqual(playout.report(at: at(900)).lag, .milliseconds(20), "时间往回给当成没走")
        playout.resetPeak(at: at(900))
        XCTAssertEqual(playout.report(at: at(1010)).lag, .milliseconds(10), "之后还是从第 1000 毫秒接着算")
        _ = playout.accept(bytes: 0, at: at(1000))
        _ = playout.accept(bytes: -5, at: at(1000))
        XCTAssertEqual(playout.report(at: at(1000)).lag, .milliseconds(20))
        XCTAssertEqual(playout.report(at: at(1000)).underruns, 0)
    }
}
