import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 声音切包：来多少算多少的输入，切成固定时长的包。
final class PCMPacketizerTests: XCTestCase {
    /// 合成声音里帧号 `[first, first + frames)` 的一块（已经是 16 位小端交错）。
    private func chunk(first: Int, frames: Int, rate: Int = 44100, channels: Int = 2, pts: Int64) -> PCMChunk
    {
        PCMChunk(
            sampleRate: rate, channels: channels, ptsNanos: pts,
            samples: SyntheticAudioCapture.expectedPCM(firstFrame: first, frames: frames, channels: channels))
    }

    private func nanos(frames: Int, rate: Int) -> Int64 { Int64(frames) * 1_000_000_000 / Int64(rate) }

    func testChunksOf1024FramesBecomePacketsOf882() {
        var packetizer = PCMPacketizer()
        XCTAssertEqual(packetizer.framesPerPacket(sampleRate: 44100), 882)
        let base: Int64 = 5_000_000_000
        var packets: [AudioFrame] = []
        for index in 0..<10 {
            packets += packetizer.append(
                chunk(first: index * 1024, frames: 1024, pts: base + nanos(frames: index * 1024, rate: 44100))
            )
        }
        // 10240 帧里有 11 个整包，余 538 帧。
        XCTAssertEqual(packets.count, 11)
        XCTAssertEqual(packetizer.pendingFrames, 538)
        XCTAssertEqual(packetizer.stats.packets, 11)
        for (index, packet) in packets.enumerated() {
            XCTAssertEqual(packet.encoding, .pcm)
            XCTAssertEqual(packet.sampleRate, 44100)
            XCTAssertEqual(packet.channels, 2)
            XCTAssertEqual(
                packet.payload,
                SyntheticAudioCapture.expectedPCM(firstFrame: index * 882, frames: 882, channels: 2),
                "第 \(index) 包的内容是连续的第 \(index * 882) 帧起的 882 帧")
            XCTAssertEqual(
                packet.ptsNanos, base + Int64(index) * 20_000_000, accuracy: 1, "每包前进 20 毫秒")
        }
        XCTAssertEqual(packetizer.stats.timestampJumps, 0, "首尾相接的块不算跳变")
        XCTAssertEqual(packetizer.stats.discardedFrames, 0)
    }

    func testPacketLengthFollowsTheSampleRate() {
        let packetizer = PCMPacketizer()
        XCTAssertEqual(packetizer.framesPerPacket(sampleRate: 48000), 960)
        XCTAssertEqual(packetizer.framesPerPacket(sampleRate: 16000), 320)
        XCTAssertEqual(packetizer.framesPerPacket(sampleRate: 8000), 160)
        XCTAssertEqual(packetizer.framesPerPacket(sampleRate: 11025), 220, "不是整数帧时向下取整")
        XCTAssertEqual(
            PCMPacketizer(packetDuration: .milliseconds(10)).framesPerPacket(sampleRate: 48000), 480)
        XCTAssertEqual(
            PCMPacketizer(packetDuration: .milliseconds(100)).framesPerPacket(sampleRate: 48000), 4800)
        XCTAssertEqual(
            PCMPacketizer(packetDuration: .milliseconds(0)).framesPerPacket(sampleRate: 48000), 48,
            "包长至少 1 毫秒")
    }

    func testMonoPacketsCarryHalfTheBytes() {
        var packetizer = PCMPacketizer()
        let packets = packetizer.append(chunk(first: 0, frames: 700, rate: 16000, channels: 1, pts: 0))
        XCTAssertEqual(packets.map(\.payload.count), [640, 640])
        XCTAssertEqual(packets.map(\.channels), [1, 1])
        XCTAssertEqual(packets.map(\.ptsNanos), [0, 20_000_000])
        XCTAssertEqual(packetizer.pendingFrames, 60)
    }

    func testAnySplitOfTheInputGivesTheSamePackets() {
        let total = 9000
        var reference = PCMPacketizer()
        let expected = reference.append(chunk(first: 0, frames: total, pts: 0))
        XCTAssertEqual(expected.count, 10)

        var generator = SeededGenerator()
        for _ in 0..<30 {
            var packetizer = PCMPacketizer()
            var packets: [AudioFrame] = []
            var position = 0
            while position < total {
                let size = min(total - position, Int.random(in: 1...2000, using: &generator))
                packets += packetizer.append(
                    chunk(first: position, frames: size, pts: nanos(frames: position, rate: 44100)))
                position += size
            }
            XCTAssertEqual(packets.map(\.payload), expected.map(\.payload))
            for (packet, reference) in zip(packets, expected) {
                XCTAssertEqual(packet.ptsNanos, reference.ptsNanos, accuracy: 1)
            }
            XCTAssertEqual(packetizer.stats.timestampJumps, 0)
        }
    }

    func testAGapInTimestampsDoesNotCorruptLaterTimestamps() {
        var packetizer = PCMPacketizer()
        // 第一块 500 帧，时间 0。
        XCTAssertEqual(packetizer.append(chunk(first: 0, frames: 500, pts: 0)), [])
        // 第二块隔了 1 秒才来（中间没有声音，平台没给）。声音照常接着切。
        let second: Int64 = 1_000_000_000
        let packets = packetizer.append(chunk(first: 500, frames: 1300, pts: second))
        XCTAssertEqual(packets.count, 2)
        XCTAssertEqual(packets[0].ptsNanos, 0, "第一包的第一帧在第一块里：用第一块的时间")
        XCTAssertEqual(
            packets[0].payload, SyntheticAudioCapture.expectedPCM(firstFrame: 0, frames: 882, channels: 2))
        XCTAssertEqual(
            packets[1].ptsNanos, second + nanos(frames: 382, rate: 44100), "第二包的第一帧是第二块的第 382 帧")
        XCTAssertEqual(packetizer.stats.timestampJumps, 1)

        // 第三块紧接第二块：不再算跳变；余数的时间戳按第二块的算，没有被那 1 秒带歪。
        let third = second + nanos(frames: 1300, rate: 44100)
        let more = packetizer.append(chunk(first: 1800, frames: 900, pts: third))
        XCTAssertEqual(more.count, 1)
        XCTAssertEqual(more[0].ptsNanos, second + nanos(frames: 1264, rate: 44100))
        XCTAssertEqual(packetizer.stats.timestampJumps, 1)
    }

    func testSmallJitterIsNotAJumpButBackwardsOrLargeOnesAre() {
        var packetizer = PCMPacketizer()
        _ = packetizer.append(chunk(first: 0, frames: 1024, pts: 0))
        let next = nanos(frames: 1024, rate: 44100)
        _ = packetizer.append(chunk(first: 1024, frames: 1024, pts: next + 9_000_000))
        XCTAssertEqual(packetizer.stats.timestampJumps, 0, "差 9 毫秒，不到半包")
        let after = next + 9_000_000 + nanos(frames: 1024, rate: 44100)
        _ = packetizer.append(chunk(first: 2048, frames: 1024, pts: after + 11_000_000))
        XCTAssertEqual(packetizer.stats.timestampJumps, 1, "差 11 毫秒，超过半包")
        _ = packetizer.append(chunk(first: 3072, frames: 1024, pts: 0))
        XCTAssertEqual(packetizer.stats.timestampJumps, 2, "往回跳也算")
    }

    func testAFormatChangeDropsTheRemainderAndStartsOver() {
        var packetizer = PCMPacketizer()
        // 44.1 kHz 立体声：1000 帧出一包，余 118 帧。
        XCTAssertEqual(packetizer.append(chunk(first: 0, frames: 1000, pts: 0)).count, 1)
        XCTAssertEqual(packetizer.pendingFrames, 118)
        // 换成 48 kHz 单声道：两种格式的样本不能拼进同一个包。
        let packets = packetizer.append(chunk(first: 5000, frames: 1000, rate: 48000, channels: 1, pts: 777))
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(packets[0].sampleRate, 48000)
        XCTAssertEqual(packets[0].channels, 1)
        XCTAssertEqual(packets[0].ptsNanos, 777, "从新格式的第一帧重新算")
        XCTAssertEqual(
            packets[0].payload, SyntheticAudioCapture.expectedPCM(firstFrame: 5000, frames: 960, channels: 1))
        XCTAssertEqual(packetizer.pendingFrames, 40)
        XCTAssertEqual(packetizer.stats.formatChanges, 1)
        XCTAssertEqual(packetizer.stats.discardedFrames, 118)
        XCTAssertEqual(packetizer.stats.timestampJumps, 0, "换格式不算时间戳跳变")
    }

    func testOnlyTheChannelCountChangingIsAlsoAFormatChange() {
        var packetizer = PCMPacketizer()
        _ = packetizer.append(chunk(first: 0, frames: 100, rate: 48000, channels: 2, pts: 0))
        let packets = packetizer.append(chunk(first: 100, frames: 960, rate: 48000, channels: 1, pts: 5))
        XCTAssertEqual(packets.map(\.channels), [1])
        XCTAssertEqual(packets.map(\.payload.count), [1920])
        XCTAssertEqual(packetizer.stats.formatChanges, 1)
        XCTAssertEqual(packetizer.stats.discardedFrames, 100)
    }

    func testResetDropsTheRemainder() {
        var packetizer = PCMPacketizer()
        _ = packetizer.append(chunk(first: 0, frames: 1000, pts: 0))
        packetizer.reset()
        XCTAssertEqual(packetizer.pendingFrames, 0)
        XCTAssertEqual(packetizer.stats.discardedFrames, 118)
        // 之后来的从头切，时间戳按新来的算；隔了很久也不算跳变。
        let packets = packetizer.append(chunk(first: 3000, frames: 882, pts: 60_000_000_000))
        XCTAssertEqual(packets.map(\.ptsNanos), [60_000_000_000])
        XCTAssertEqual(
            packets.first?.payload,
            SyntheticAudioCapture.expectedPCM(firstFrame: 3000, frames: 882, channels: 2))
        XCTAssertEqual(packetizer.stats.timestampJumps, 0)
        XCTAssertEqual(packetizer.stats.formatChanges, 0)
    }

    func testEmptyOrNonsenseChunksAreIgnored() {
        var packetizer = PCMPacketizer()
        XCTAssertEqual(
            packetizer.append(PCMChunk(sampleRate: 44100, channels: 2, ptsNanos: 0, samples: Data())), [])
        XCTAssertEqual(
            packetizer.append(PCMChunk(sampleRate: 0, channels: 2, ptsNanos: 0, samples: Data(count: 8))), [])
        XCTAssertEqual(
            packetizer.append(PCMChunk(sampleRate: 44100, channels: 0, ptsNanos: 0, samples: Data(count: 8))),
            [])
        XCTAssertEqual(packetizer.stats, PCMPacketizer.Stats())
        XCTAssertEqual(packetizer.pendingFrames, 0)
    }

    func testAStrayHalfFrameAtTheEndOfAChunkIsNotCarriedOver() {
        var packetizer = PCMPacketizer()
        var samples = SyntheticAudioCapture.expectedPCM(firstFrame: 0, frames: 500, channels: 2)
        samples.append(contentsOf: [0xAA, 0xBB, 0xCC])
        _ = packetizer.append(PCMChunk(sampleRate: 44100, channels: 2, ptsNanos: 0, samples: samples))
        XCTAssertEqual(packetizer.pendingFrames, 500)
        let packets = packetizer.append(chunk(first: 500, frames: 382, pts: nanos(frames: 500, rate: 44100)))
        XCTAssertEqual(
            packets.first?.payload,
            SyntheticAudioCapture.expectedPCM(firstFrame: 0, frames: 882, channels: 2),
            "零头的 3 个字节没有混进去")
    }
}
