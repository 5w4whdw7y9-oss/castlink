import CarPlaySameDevice
import CarPlayScreenStream
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlaySameDeviceApple

/// AAC 的解码器配置不靠系统解码器，Linux 上也跑。线上 PCM 换字节序在 `CarPlaySameDevice` 里，用例也在那边。
final class CarPlayAACConfigurationTests: XCTestCase {
    func testAACConfigurationForTheTwoRatesTheReceiverOffers() {
        // 对象类型 2（5 位）、采样率序号（4 位：48000 是 3、44100 是 4）、声道配置 2（4 位）、3 位 0。
        XCTAssertEqual(
            CarPlayAACConfiguration.audioSpecificConfig(sampleRate: 48000, channels: 2), Data([0x11, 0x90]))
        XCTAssertEqual(
            CarPlayAACConfiguration.audioSpecificConfig(sampleRate: 44100, channels: 2), Data([0x12, 0x10]))
        XCTAssertEqual(
            CarPlayAACConfiguration.audioSpecificConfig(sampleRate: 16000, channels: 1), Data([0x14, 0x08]))
    }

    func testAACConfigurationRefusesWhatTheFormatCannotExpress() {
        XCTAssertNil(CarPlayAACConfiguration.audioSpecificConfig(sampleRate: 44000, channels: 2), "表里没有的采样率")
        XCTAssertNil(CarPlayAACConfiguration.audioSpecificConfig(sampleRate: 48000, channels: 0))
        XCTAssertNil(CarPlayAACConfiguration.audioSpecificConfig(sampleRate: 48000, channels: 8))
    }
}

/// 开始之前试建解码器的那一遍（`CarPlayAudioDecoderProbe`）：试哪几种、记成什么样。不靠系统解码器，Linux 上也跑；
/// 系统的解码器是不是真的都建得出，在下面只在苹果平台跑的那一组里。
final class CarPlayAudioDecoderProbeTests: XCTestCase {
    /// 只建得出指定那几种编码的假工厂；建不出时抛的错里故意带一段文字，看它会不会进记录。
    private struct PickyFactory: CarPlayAudioDecoderFactory {
        struct Refused: Error, CustomStringConvertible {
            let description = "系统说：解码器 com.example.secret-codec 不可用"
        }
        struct Silent: CarPlayAudioStreamDecoder {
            func decode(_ payload: Data) throws -> Data { Data() }
        }
        let builds: [CarPlayAudioFormat.Codec]

        func makeDecoder(format: CarPlayAudioFormat) throws -> any CarPlayAudioStreamDecoder {
            guard builds.contains(format.codec) else { throw Refused() }
            return Silent()
        }
    }

    private final class Notebook: DiagnosticNotes, @unchecked Sendable {
        private let lock = NSLock()
        private var written: [DiagnosticNote] = []
        var notes: [DiagnosticNote] { lock.withLock { written } }
        func record(_ note: DiagnosticNote) { lock.withLock { written.append(note) } }
    }

    /// 试的正好是格式表里全部的压缩格式：表里添了一种压缩格式而这里没跟上，这条就红。
    func testTheProbeCoversExactlyTheCompressedFormatsTheSetupAccepts() throws {
        let compressedInTable = (0..<63).compactMap { bit -> UInt64? in
            let bits = UInt64(1) << UInt64(bit)
            guard let format = try? CarPlayAudioFormat(bits: bits), format.codec != .pcm else { return nil }
            return bits
        }
        XCTAssertEqual(CarPlayAudioDecoderProbe.formats.map(\.bits).sorted(), compressedInTable.sorted())
        for format in CarPlayAudioDecoderProbe.formats {
            XCTAssertNotEqual(try CarPlayAudioFormat(bits: format.bits).codec, .pcm, format.name)
        }
        // 名字属于记录格式，不许悄悄改。
        XCTAssertEqual(
            CarPlayAudioDecoderProbe.formats.map(\.name),
            ["aacLC44", "aacLC48", "opus16", "opus24", "opus48"])
    }

    func testEachFormatIsTriedAndReportedInOrder() {
        let onlyAAC = CarPlayAudioDecoderProbe.run(PickyFactory(builds: [.aacLC]))
        XCTAssertEqual(onlyAAC.map(\.format), CarPlayAudioDecoderProbe.formats)
        XCTAssertEqual(onlyAAC.map(\.built), [true, true, false, false, false])
        let onlyOpus = CarPlayAudioDecoderProbe.run(PickyFactory(builds: [.opus]))
        XCTAssertEqual(onlyOpus.map(\.built), [false, false, true, true, true])
        // 没注入系统解码器时（默认的工厂只会 PCM）：压缩格式一种都建不出。
        let none = CarPlayAudioDecoderProbe.run(PassthroughPCMAudioDecoderFactory())
        XCTAssertEqual(none.map(\.built), [false, false, false, false, false])
    }

    /// 记下来的只有名字和 0 / 1：建不出时系统（或工厂）给的错误文字不进记录。
    func testTheNoteCarriesOnlyNamesAndZeroOrOne() {
        let notebook = Notebook()
        let allBuilt = CarPlayAudioDecoderProbe.note(PickyFactory(builds: [.opus]), to: notebook)
        XCTAssertFalse(allBuilt)
        let note = notebook.notes.first
        XCTAssertEqual(notebook.notes.count, 1)
        XCTAssertEqual(note?.topic, "carplay.audio.decoders")
        XCTAssertEqual(note?.fields.map(\.name), ["aacLC44", "aacLC48", "opus16", "opus24", "opus48"])
        XCTAssertEqual(note?.fields.map(\.value), ["0", "0", "1", "1", "1"])
        let everything = "\(String(describing: note))"
        XCTAssertFalse(everything.contains("secret-codec"), everything)
        XCTAssertFalse(everything.contains("系统说"), everything)

        let second = Notebook()
        XCTAssertTrue(CarPlayAudioDecoderProbe.note(PickyFactory(builds: [.aacLC, .opus]), to: second))
        XCTAssertEqual(second.notes.first?.fields.map(\.value), ["1", "1", "1", "1", "1"])
        // 没有记录的地方可记也照样试、照样返回结果。
        XCTAssertFalse(CarPlayAudioDecoderProbe.note(PickyFactory(builds: []), to: nil))
    }
}

#if canImport(AVFAudio)
import AVFAudio
import AudioToolbox

/// 系统解码器那一半：用系统的编码器现造 AAC-LC / Opus 的包（左声道 440 Hz、右声道 880 Hz 的纯音），
/// 一包一包喂给解码器，看出来的 PCM 还是不是那两个音——频率对、声道没串、音量差不多、长度差不多。
/// 只在苹果平台跑；这台机器上没有对应的编码器时跳过（造不出测试数据）。
final class AppleCarPlayAudioDecoderTests: XCTestCase {
    func testAACLCPacketsDecodeBackToTheTonesThatWentIn() throws {
        for (bits, rate) in [(UInt64(0x40_0000), 44100), (UInt64(0x80_0000), 48000)] {
            let format = try CarPlayAudioFormat(bits: bits)
            XCTAssertEqual(format.codec, .aacLC)
            let tone = Tone(sampleRate: rate, channels: 2, seconds: 1)
            let packets = try tone.encoded(
                formatID: kAudioFormatMPEG4AAC, flags: 2, framesPerPacket: 1024)
            XCTAssertGreaterThan(packets.count, rate / 1024 - 2, "\(rate) Hz：一秒的声音大约 \(rate / 1024) 包")
            let pcm = try Self.decodeAll(packets, as: format)
            try tone.assertMatches(pcm, "AAC-LC \(rate) Hz")
        }
    }

    func testOpusPacketsDecodeBackToTheToneThatWentIn() throws {
        for (bits, rate) in [
            (UInt64(0x1000_0000), 16000), (UInt64(0x2000_0000), 24000), (UInt64(0x4000_0000), 48000),
        ] {
            let format = try CarPlayAudioFormat(bits: bits)
            XCTAssertEqual(format.codec, .opus)
            let tone = Tone(sampleRate: rate, channels: 1, seconds: 1)
            let packets = try tone.encoded(
                formatID: kAudioFormatOpus, flags: 0, framesPerPacket: UInt32(rate / 50))
            XCTAssertGreaterThan(packets.count, 45, "\(rate) Hz：一秒的声音 50 包（每包 20 毫秒）")
            let pcm = try Self.decodeAll(packets, as: format)
            try tone.assertMatches(pcm, "Opus \(rate) Hz")
        }
    }

    /// 中间坏了一包（丢包之后收到的半截、被改过的数据）：这一包抛不抛错都行，后面的好包要照常解出声音。
    func testAGarbagePacketDoesNotStopTheOnesAfterIt() throws {
        let format = try CarPlayAudioFormat(bits: 0x80_0000)
        let tone = Tone(sampleRate: 48000, channels: 2, seconds: 1)
        let packets = try tone.encoded(formatID: kAudioFormatMPEG4AAC, flags: 2, framesPerPacket: 1024)
        let decoder = try AppleCarPlayAudioDecoder(format: format)
        let half = packets.count / 2
        for packet in packets[..<half] { _ = try decoder.decode(packet) }
        _ = try? decoder.decode(Data((0..<200).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }))
        var after = Data()
        for packet in packets[half...] { after.append(try decoder.decode(packet)) }
        XCTAssertGreaterThan(after.count, (packets.count - half - 4) * 1024 * 4, "坏包之后的每一包照常出声音")
    }

    func testPacketsOfImpossibleSizeAreRefusedBeforeTheyReachTheSystemDecoder() throws {
        let decoder = try AppleCarPlayAudioDecoder(format: try CarPlayAudioFormat(bits: 0x80_0000))
        XCTAssertThrowsError(try decoder.decode(Data())) {
            XCTAssertEqual($0 as? AppleCarPlayAudioDecoder.Failure, .payloadSize(0))
        }
        XCTAssertThrowsError(try decoder.decode(Data(count: 65_508))) {
            XCTAssertEqual($0 as? AppleCarPlayAudioDecoder.Failure, .payloadSize(65_508))
        }
    }

    func testTheFactoryGivesPCMTheByteSwapAndCompressedFormatsTheSystemDecoder() throws {
        let factory = AppleCarPlayAudioDecoderFactory()
        let pcm = try factory.makeDecoder(format: try CarPlayAudioFormat(bits: 32768))
        XCTAssertTrue(pcm is CarPlayWirePCMDecoder)
        XCTAssertEqual(try pcm.decode(Data([0x01, 0x02, 0x03, 0x04])), Data([0x02, 0x01, 0x04, 0x03]))
        XCTAssertTrue(
            try factory.makeDecoder(format: try CarPlayAudioFormat(bits: 0x80_0000))
                is AppleCarPlayAudioDecoder)
        XCTAssertTrue(
            try factory.makeDecoder(format: try CarPlayAudioFormat(bits: 0x4000_0000))
                is AppleCarPlayAudioDecoder)
        XCTAssertThrowsError(try AppleCarPlayAudioDecoder(format: try CarPlayAudioFormat(bits: 32768))) {
            XCTAssertEqual($0 as? AppleCarPlayAudioDecoder.Failure, .notCompressed)
        }
    }

    /// 开始之前试建的那一遍，用系统的工厂：这台机器上五种压缩格式的解码器都建得出。
    /// （手机的系统上是不是也都建得出，要看真机诊断里的 `carplay.audio.decoders`。）
    func testTheSystemBuildsEveryDecoderTheProbeAsksFor() {
        let results = CarPlayAudioDecoderProbe.run(AppleCarPlayAudioDecoderFactory())
        XCTAssertEqual(results.map(\.format.name), ["aacLC44", "aacLC48", "opus16", "opus24", "opus48"])
        XCTAssertEqual(results.map(\.built), [true, true, true, true, true])
    }

    private static func decodeAll(_ packets: [Data], as format: CarPlayAudioFormat) throws -> Data {
        let decoder = try AppleCarPlayAudioDecoderFactory().makeDecoder(format: format)
        var pcm = Data()
        for packet in packets {
            let decoded = try decoder.decode(packet)
            XCTAssertEqual(decoded.count % (format.channels * 2), 0, "每次出来的都是整数个采样帧")
            pcm.append(decoded)
        }
        return pcm
    }

    /// 苹果上行 Opus 编码器（20 ms 整块 16-bit LE 单声道 PCM → 裸 Opus 包 → 系统解码器解回 PCM）。
    func testAppleAudioEncoderRoundTripsOpusAtAllThreeCarPlayRates() throws {
        let encoderFactory = AppleCarPlayAudioEncoderFactory()
        let decoderFactory = AppleCarPlayAudioDecoderFactory()
        for (bits, rate) in [
            (UInt64(0x1000_0000), 16000), (UInt64(0x2000_0000), 24000), (UInt64(0x4000_0000), 48000),
        ] {
            let format = try CarPlayAudioFormat(bits: bits)
            let encoder = try encoderFactory.makeEncoder(format: format)
            let decoder = try decoderFactory.makeDecoder(format: format)
            let tone = Tone(sampleRate: rate, channels: 1, seconds: 1)
            let step = 2 * Double.pi * tone.frequency(ofChannel: 0) / Double(rate)
            let chunkFrames = rate / 50  // 20 ms
            var encodedPackets: [Data] = []
            for start in stride(from: 0, to: tone.frames, by: chunkFrames) {
                let count = min(chunkFrames, tone.frames - start)
                var pcmLE = Data(capacity: count * 2)
                for i in 0..<count {
                    let rawSample =
                        Double(Tone.amplitude) * 32767.0 * sin(step * Double(start + i))
                    let sample = Int16(clamping: Int(rawSample.rounded()))
                    var le = sample.littleEndian
                    withUnsafeBytes(of: &le) { pcmLE.append(contentsOf: $0) }
                }
                encodedPackets.append(contentsOf: try encoder.encode(pcmLE))
            }
            XCTAssertGreaterThanOrEqual(encodedPackets.count, 48, "\(rate) Hz：1 秒应产出约 50 个 20 ms Opus 包")
            var decodedPCM = Data()
            for packet in encodedPackets {
                decodedPCM.append(try decoder.decode(packet))
            }
            try tone.assertMatches(decodedPCM, "Opus 上行编解回环 \(rate) Hz")
        }

        // PCM 走纯 Swift 字节换序，AAC-LC 拒绝用于上行麦克风。
        let pcmEnc = try encoderFactory.makeEncoder(format: try CarPlayAudioFormat(bits: 0x0000_0040))
        XCTAssertTrue(pcmEnc is CarPlayWirePCMEncoder)
        XCTAssertThrowsError(
            try encoderFactory.makeEncoder(format: try CarPlayAudioFormat(bits: 0x80_0000)))
    }
}

/// 测试用的纯音：第一个声道 440 Hz，第二个声道（有的话）880 Hz，幅度是满幅的一半。
private struct Tone {
    let sampleRate: Int
    let channels: Int
    let seconds: Int
    static let amplitude: Float = 0.5

    var frames: Int { sampleRate * seconds }

    func frequency(ofChannel channel: Int) -> Double { channel == 0 ? 440 : 880 }

    private func buffer() throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(
            AVAudioFormat(
                standardFormatWithSampleRate: Double(sampleRate), channels: AVAudioChannelCount(channels)))
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let planes = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<channels {
            let step = 2 * Double.pi * frequency(ofChannel: channel) / Double(sampleRate)
            for frame in 0..<frames {
                planes[channel][frame] = Self.amplitude * Float(sin(step * Double(frame)))
            }
        }
        return buffer
    }

    /// 用系统的编码器把这段音编成一包一包的压缩数据（就是线上每个 RTP 包里装的那种：裸的一帧）。
    func encoded(formatID: AudioFormatID, flags: AudioFormatFlags, framesPerPacket: UInt32) throws -> [Data] {
        let source = try buffer()
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: formatID, mFormatFlags: flags, mBytesPerPacket: 0,
            mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0, mReserved: 0)
        guard let target = AVAudioFormat(streamDescription: &description),
            let encoder = AVAudioConverter(from: source.format, to: target)
        else {
            throw XCTSkip("这台机器上没有这种格式（\(formatID)）的编码器，造不出测试数据")
        }
        let feed = OneBuffer(source)
        var packets: [Data] = []
        while true {
            let output = AVAudioCompressedBuffer(
                format: target, packetCapacity: 16, maximumPacketSize: encoder.maximumOutputPacketSize)
            var failure: NSError?
            let status = encoder.convert(to: output, error: &failure) { _, inputStatus in
                guard let next = feed.take() else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return next
            }
            if status == .error {
                throw try XCTUnwrap(failure, "编码器报错但没给错误信息")
            }
            let entries = try XCTUnwrap(output.packetDescriptions, "压缩格式的输出带每包的位置和长度")
            for index in 0..<Int(output.packetCount) {
                let entry = entries[index]
                packets.append(
                    Data(bytes: output.data + Int(entry.mStartOffset), count: Int(entry.mDataByteSize)))
            }
            if status != .haveData { break }
        }
        return packets
    }

    /// 解出来的 16 位小端交错 PCM 还是不是这段音。编解码有损，开头结尾还有编码器补的、解码器攒的，所以：
    /// 长度允许差 4096 个采样帧；只看中间一半；频率用过零点数（允许差 3%）；峰值允许在原来的 0.7–1.3 倍。
    func assertMatches(_ pcm: Data, _ label: String, file: StaticString = #filePath, line: UInt = #line)
        throws
    {
        let decodedFrames = pcm.count / (channels * 2)
        XCTAssertLessThanOrEqual(
            abs(decodedFrames - frames), 4096, "\(label)：进去 \(frames) 帧，出来 \(decodedFrames) 帧",
            file: file, line: line)
        let samples: [Int16] = pcm.withUnsafeBytes { raw in
            (0..<raw.count / 2).map {
                Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))
            }
        }
        let middle = (decodedFrames / 4)..<(decodedFrames * 3 / 4)
        guard middle.count > sampleRate / 4 else {
            return XCTFail("\(label)：出来的声音太短（\(decodedFrames) 帧）", file: file, line: line)
        }
        for channel in 0..<channels {
            var crossings = 0
            var peak = 0
            var previous = Int(samples[middle.lowerBound * channels + channel])
            for frame in middle.dropFirst() {
                let value = Int(samples[frame * channels + channel])
                if previous < 0, value >= 0 { crossings += 1 }
                peak = max(peak, abs(value))
                previous = value
            }
            let measured = Double(crossings) * Double(sampleRate) / Double(middle.count)
            let expected = frequency(ofChannel: channel)
            XCTAssertEqual(
                measured, expected, accuracy: expected * 0.03,
                "\(label)：第 \(channel) 声道应是 \(expected) Hz", file: file, line: line)
            let full = Double(Self.amplitude) * 32768
            XCTAssertGreaterThan(
                Double(peak), full * 0.7, "\(label)：第 \(channel) 声道的音量", file: file, line: line)
            XCTAssertLessThan(Double(peak), full * 1.3, "\(label)：第 \(channel) 声道的音量", file: file, line: line)
        }
    }
}

/// 交给编码器的那一段：只给一次，再要就说「到头了」。只在一个线程上用。
private final class OneBuffer: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}
#endif
