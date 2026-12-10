import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 真手机的媒体声音是成批来的，车机收到就放：垫不垫那一小段，车机那头断不断音。
///
/// 真手机（车载界面的音乐）：0.4 秒一批、一批 17 包（44.1 千赫立体声，每包 1024 帧）一起到。车机
/// 没有预缓冲，上一批刚好放完下一批才到，晚到几毫秒就断几毫秒——真接收端上三遍断音 2.7%–4.8%。这里真的
/// 亿连宿把声音发给虚拟车机，车机照真车的排队规则放（`CarAudioPlayout`），数它断了几次、断了多久。时间走
/// 虚拟时钟。
final class PhoneAudioBatchesOnTheCarTests: XCTestCase {
    /// 一包 1024 帧在 44.1 千赫下的时长（纳秒，和车机的算法一样按整数除）。
    private static let packetNanos: Int64 = 4096 * 1_000_000_000 / (44100 * 4)
    private static let batchNanos = 17 * packetNanos
    /// 垫的 250 毫秒静音在车机那头算出来的时长：44100 字节切成 10 块 4096 字节加 1 块 3140 字节，车机一块一块
    /// 按整数除，比 250 毫秒少 7 纳秒。
    private static let cushionNanos = 10 * packetNanos + 3140 * 1_000_000_000 / (44100 * 4)
    /// 只垫 250 毫秒、起播不另外多垫：下面看「垫的那一段怎么起作用」的几条用它，数好算。产品的默认值起播那一次
    /// 垫得更多（见最后两条）。
    private static let plain = EasyConnAudioCushion(music: .milliseconds(250), prompts: .milliseconds(80))

    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let car: VirtualEasyConnCar
        let sink: EasyConnReverseSink

        /// - Parameter cushion: 起播前垫多少；不给就是产品的默认值。
        init(cushion: EasyConnAudioCushion? = EasyConnReverseSink.defaultAudioCushion) {
            // 这里只看声音：判活关掉（车机不发心跳，钟一走就是好几秒）。
            sink = EasyConnReverseSink(audioCushion: cushion, livenessTimeout: nil)
            car = VirtualEasyConnCar(width: 1908, height: 672, pullCount: 1_000_000)
            car.start(
                env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric.host("car")))
        }

        func connect() async throws -> any SinkSession {
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
            let (sink, peer) = (sink, DiscoveredPeer(id: "car:10930", name: "车机", sinkID: sink.id))
            return try await withTimeout("连上虚拟车机", seconds: 10) { try await sink.connect(to: peer, env: env) }
        }
    }

    private func packet(_ mark: Int) -> MediaFrame {
        .audio(
            AudioFrame(
                encoding: .pcm, payload: Data(repeating: UInt8(truncatingIfNeeded: mark + 1), count: 4096),
                ptsNanos: 0, sampleRate: 44100, channels: 2))
    }

    /// 照真手机的样子发：第 k 批本该在第 k 个批长那一刻到，实际晚 `late[k]` 毫秒；一批 17 包一起发。
    /// 每一批等车机都收下了再拨钟。返回车机最后的读数。
    private func play(
        _ rig: Rig, lateMillis: [Int64], file: StaticString = #filePath, line: UInt = #line
    ) async throws -> CarAudioPlayout.Report {
        let session = try await rig.connect()
        let car = rig.car
        var now: Int64 = 0
        var sent = 0
        for (index, late) in lateMillis.enumerated() {
            let arrival = Int64(index) * Self.batchNanos + late * 1_000_000
            rig.clock.advance(by: TimeSpan(nanos: arrival - now))
            now = arrival
            for _ in 0..<17 { try await session.send(packet(index)) }
            sent += 17
            let expected = sent
            try await waitUntil("第 \(index) 批车机都收下了", timeoutSeconds: 10, file: file, line: line) {
                // 垫的静音也是车机收下的包：数「带内容的」那些。
                await car.recorder.frames.reduce(0) { count, frame in
                    if case .audio(let audio) = frame, audio.payload.first != 0 { return count + 1 }
                    return count
                } == expected
            }
        }
        let report = car.audioPlayout()
        await session.teardown()
        return report
    }

    /// 十二批里各批晚到的毫秒数：多数只晚一点，偶尔晚一两百毫秒（都不超过垫的 250 毫秒）。
    private static let ordinaryLateness: [Int64] = [0, 12, 30, 5, 80, 0, 150, 20, 0, 200, 10, 0]

    /// 不垫：每来一批比以往都更晚的，车机就断一次——断的总时长正好是最晚的那一批晚了多久。
    func testWithoutACushionEveryBatchLaterThanAnyBeforeBreaksTheSound() async throws {
        let report = try await play(Rig(cushion: nil), lateMillis: Self.ordinaryLateness)
        // 比以往都更晚的是第 1、2、4、6、9 批（12、30、80、150、200 毫秒）。
        XCTAssertEqual(report.underruns, 5)
        XCTAssertEqual(report.silence, .milliseconds(200))
        XCTAssertEqual(report.longestGap, .milliseconds(70), "150 比 80 又晚了 70 毫秒的那一次")
        XCTAssertEqual(report.droppedByFullQueue, 0)
    }

    /// 垫了 250 毫秒：同样的十二批，一次都不断。
    func testWithTheCushionTheSameBatchesPlayWithoutABreak() async throws {
        let report = try await play(Rig(cushion: Self.plain), lateMillis: Self.ordinaryLateness)
        XCTAssertEqual(report.underruns, 0)
        XCTAssertEqual(report.silence, .milliseconds(0))
        XCTAssertEqual(report.droppedByFullQueue, 0, "起播那一下是 11 块静音加 17 包，离车机队列的 200 包上限很远")
        // 代价：声音整体晚垫的那一段。最后一批按时到，这时车机手里还压着的是 250 毫秒加刚到的这一批。
        XCTAssertEqual(report.lag, TimeSpan(nanos: Self.cushionNanos + Self.batchNanos))
    }

    /// 有一批晚得比垫的还久（400 毫秒）：断一次，断的是多出来的那 150 毫秒；之后车机的进度整体晚了，
    /// 再来的几批晚一两百毫秒、甚至也晚 400 毫秒，都不再断。手机这头没有因此再垫一次。
    func testABatchLaterThanTheCushionBreaksOnceAndOnlyByWhatTheCushionCouldNotCover() async throws {
        let report = try await play(Rig(cushion: Self.plain), lateMillis: [0, 20, 400, 150, 0, 400, 200, 0])
        XCTAssertEqual(report.underruns, 1)
        XCTAssertEqual(report.silence, TimeSpan(nanos: 400_000_000 - Self.cushionNanos))
        // 起播垫的 250 毫秒，加上断掉的那 150 毫秒，都成了余量；最后一批按时到。
        XCTAssertEqual(report.lag, TimeSpan(nanos: 400_000_000 + Self.batchNanos))
    }

    /// 这一路停了一下重新起的（切歌、很短的暂停）：从第 2 批起整体晚了 450 毫秒左右，之后各批在这个新节拍上
    /// 晚 0–40 毫秒。头一下（晚 450）断的是垫不住的 200 毫秒；这一下之后车机里没有余量了，下一批晚 10 毫秒
    /// 又断——手机这头这时发现余量没回来，重新垫；再往后不断。不这样的话，之后每来一批更晚的都要断一次。
    func testARestartThatLeftNoCushionIsCaughtAtTheSecondBreakAndCushionedAgain() async throws {
        let report = try await play(
            Rig(cushion: Self.plain), lateMillis: [0, 0, 450, 460, 480, 455, 490, 450, 470])
        XCTAssertEqual(report.underruns, 2)
        XCTAssertEqual(report.silence, TimeSpan(nanos: 450_000_000 - Self.cushionNanos + 10_000_000))
        XCTAssertEqual(report.droppedByFullQueue, 0)
    }

    /// 停了很久再响（暂停之后继续放）：车机的队列早放空了，重新起播时再垫一次，之后的几批照样不断。
    func testAfterALongPauseTheCushionIsLaidAgainAndTheBatchesThatFollowDoNotBreak() async throws {
        let rig = Rig(cushion: Self.plain)
        let session = try await rig.connect()
        let car = rig.car
        var sent = 0
        func batch(_ mark: Int) async throws {
            for _ in 0..<17 { try await session.send(packet(mark)) }
            sent += 17
            let expected = sent
            try await waitUntil("这一批车机都收下了", timeoutSeconds: 10) {
                await car.recorder.frames.reduce(0) { count, frame in
                    if case .audio(let audio) = frame, audio.payload.first != 0 { return count + 1 }
                    return count
                } == expected
            }
        }
        try await batch(0)
        rig.clock.advance(by: .seconds(10))
        let before = car.audioPlayout()
        XCTAssertEqual(before.lag, .milliseconds(0), "停了 10 秒，车机早放空了")
        // 继续放：三批，第二批晚 120 毫秒、第三批晚 200 毫秒。
        try await batch(1)
        rig.clock.advance(by: TimeSpan(nanos: Self.batchNanos + 120_000_000))
        try await batch(2)
        rig.clock.advance(by: TimeSpan(nanos: Self.batchNanos + 80_000_000))
        try await batch(3)
        let report = car.audioPlayout()
        // 停的那 10 秒车机记成一次断音（它分不出是停了还是断了）；继续放之后没有再断。
        XCTAssertEqual(report.underruns, 1)
        XCTAssertEqual(
            report.silence.nanos, 10_000_000_000 - Self.cushionNanos - Self.batchNanos, "只有停着的那一段")
        await session.teardown()
    }

    // MARK: - 真手机起播的那一下

    /// 真手机每次起播（投亿连的 5 次无一例外）：头一批到了之后，第二批隔 0.77 秒才到，之后才是 0.4 秒
    /// 一批——从第二批起整体比「头一批放完就接上」晚约 375 毫秒。这里照这个样子发：第 1 批起晚 375 毫秒，
    /// 再各自晚 0–30 毫秒。
    private static let realStart: [Int64] = [0, 375, 380, 375, 405, 375, 390, 375, 380, 375]

    /// 起播只垫 250 毫秒（改之前）：头一批放完时第二批还差 125 毫秒没到，断一下；断过之后余量是零，下一批晚
    /// 5 毫秒又断，这才再垫——每次起播头一秒半里断两下。
    func testWithOnlyTheOrdinaryCushionTheRealPhoneStartBreaksTwice() async throws {
        let report = try await play(Rig(cushion: Self.plain), lateMillis: Self.realStart)
        XCTAssertEqual(report.underruns, 2)
        XCTAssertEqual(report.silence, TimeSpan(nanos: 375_000_000 - Self.cushionNanos + 5_000_000))
    }

    /// 产品的默认值：起播那一次垫 625 毫秒（那 375 毫秒加 250 毫秒的余量），同样的到法一次都不断；稳下来之后
    /// 手里压着的余量是 250 毫秒上下——和「断两下之后」到头来晚的一样多。
    func testWithTheStartCushionTheRealPhoneStartPlaysWithoutABreak() async throws {
        let report = try await play(Rig(), lateMillis: Self.realStart)
        XCTAssertEqual(report.underruns, 0)
        XCTAssertEqual(report.silence, .milliseconds(0))
        XCTAssertEqual(report.droppedByFullQueue, 0, "起播那一下是 27 块静音加 17 包，离车机队列的 200 包上限还远")
        // 最后一批晚 375 毫秒到，这时车机手里：垫的 625 毫秒减掉这 375 毫秒，加刚到的这一批。
        XCTAssertEqual(report.lag.nanos, 250_000_000 + Self.batchNanos, accuracy: 1_000_000)
    }
}
