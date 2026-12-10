#if canImport(CoreMedia)
import AppleMedia
import CastLinkPorts
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import PortContracts
import XCTest

/// 造系统样式的样本缓冲：画面的包着一块像素缓冲，声音的包着线性 PCM（或故意造成别的格式）。
private enum SampleBuffers {
    static func time(_ nanos: Int64) -> CMTime { CMTime(value: nanos, timescale: 1_000_000_000) }

    static func video(_ image: CVPixelBuffer, ptsNanos: Int64) throws -> CMSampleBuffer {
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: image, formatDescriptionOut: &description)
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: time(ptsNanos), decodeTimeStamp: .invalid)
        var made: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: image, formatDescription: try XCTUnwrap(description),
            sampleTiming: &timing, sampleBufferOut: &made)
        return try XCTUnwrap(made)
    }

    static func linearPCM(
        sampleRate: Double, channels: UInt32, bits: UInt32, bytesPerSample: UInt32, flags: AudioFormatFlags
    ) -> AudioStreamBasicDescription {
        let planar = flags & kAudioFormatFlagIsNonInterleaved != 0
        let bytesPerFrame = planar ? bytesPerSample : bytesPerSample * channels
        return AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0)
    }

    /// 屏幕广播给的「别的 App 放的声音」据公开资料是这个样子：44.1 kHz、立体声、16 位大端、交错。
    static let broadcastStyle = linearPCM(
        sampleRate: 44_100, channels: 2, bits: 16, bytesPerSample: 2,
        flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsPacked)

    /// - Parameter buffers: 交错给一段；每声道一段给 `channels` 段。
    static func audio(_ basic: AudioStreamBasicDescription, frames: Int, ptsNanos: Int64, buffers: [Data])
        throws -> CMSampleBuffer
    {
        var basic = basic
        var description: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &basic, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &description)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(basic.mSampleRate)),
            presentationTimeStamp: time(ptsNanos), decodeTimeStamp: .invalid)
        var made: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: try XCTUnwrap(description), sampleCount: frames, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &made)
        let sample = try XCTUnwrap(made)

        let list = AudioBufferList.allocate(maximumBuffers: buffers.count)
        defer { free(list.unsafeMutablePointer) }
        var copies: [UnsafeMutableRawPointer] = []
        defer { copies.forEach { $0.deallocate() } }
        for (index, data) in buffers.enumerated() {
            let copy = UnsafeMutableRawPointer.allocate(byteCount: max(1, data.count), alignment: 16)
            data.copyBytes(to: copy.assumingMemoryBound(to: UInt8.self), count: data.count)
            copies.append(copy)
            list[index] = AudioBuffer(
                mNumberChannels: buffers.count == 1 ? basic.mChannelsPerFrame : 1,
                mDataByteSize: UInt32(data.count), mData: copy)
        }
        let status = CMSampleBufferSetDataBufferFromAudioBufferList(
            sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0,
            bufferList: list.unsafePointer)
        XCTAssertEqual(status, noErr, "造声音样本缓冲失败")
        return sample
    }

    /// 可辨认的字节：第 n 个字节是 `seed &+ n`。
    static func bytes(_ count: Int, seed: UInt8) -> Data {
        Data((0..<count).map { seed &+ UInt8(truncatingIfNeeded: $0) })
    }
}

private final class NoteLog: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [DiagnosticNote] = []
    func record(_ note: DiagnosticNote) { lock.withLock { recorded.append(note) } }
    func notes(about topic: String) -> [DiagnosticNote] {
        lock.withLock { recorded.filter { $0.topic == topic } }
    }
}

/// 把一条流里现成的元素取出来，直到流结束。
private func drain<Element: Sendable>(_ stream: AsyncStream<Element>) async -> [Element] {
    var all: [Element] = []
    for await element in stream { all.append(element) }
    return all
}

/// 系统交来的画面缓冲 → `VideoCapture`。
final class SampleBufferVideoCaptureTests: XCTestCase {
    private func image(_ width: Int = 64, _ height: Int = 32, format: OSType = kCVPixelFormatType_32BGRA)
        throws -> CVPixelBuffer
    {
        try XCTUnwrap(PixelBufferFixtures.solid(width: width, height: height, format: format, shade: 40))
    }

    func testAFrameCarriesItsSizeTimeRotationAndTheSameBuffer() async throws {
        let capture = SampleBufferVideoCapture()
        let buffer = try image(886, 1920, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        XCTAssertTrue(
            capture.push(try SampleBuffers.video(buffer, ptsNanos: 1_234_567_890), orientation: .left))
        capture.finish()
        let frames = await drain(capture.frames)
        XCTAssertEqual(frames.count, 1)
        let frame = try XCTUnwrap(frames.first)
        XCTAssertEqual([frame.width, frame.height], [886, 1920], "缓冲的像素宽高，旋转之前的")
        XCTAssertEqual(frame.ptsNanos, 1_234_567_890)
        XCTAssertEqual(frame.rotation, .three)
        let storage = try XCTUnwrap(frame.pixels as? PixelBufferStorage, "句柄要和编码适配器配套")
        XCTAssertTrue(storage.buffer === buffer, "像素不拷贝：句柄里就是系统给的那一块")
    }

    /// 朝向说的是「这样摆才是正的」；换算成缓冲里的画面要顺时针转几个 90°。
    func testOrientationBecomesClockwiseQuarterTurns() {
        let expected: [(CGImagePropertyOrientation, QuarterTurns)] = [
            (.up, .zero), (.right, .one), (.down, .two), (.left, .three),
            (.upMirrored, .zero), (.rightMirrored, .one), (.downMirrored, .two), (.leftMirrored, .three),
        ]
        for (orientation, turns) in expected {
            XCTAssertEqual(
                SampleBufferVideoCapture.rotation(for: orientation), turns, "\(orientation.rawValue)")
        }
    }

    /// 没人取的时候只留最新一帧：系统的缓冲池容量有限，攒着不放它就不再送新画面。
    func testOnlyTheLatestFrameIsKept() async throws {
        let capture = SampleBufferVideoCapture()
        for index in 0..<5 {
            capture.push(try SampleBuffers.video(try image(), ptsNanos: Int64(index) * 33_000_000))
        }
        capture.finish()
        let frames = await drain(capture.frames)
        XCTAssertEqual(frames.map(\.ptsNanos), [4 * 33_000_000])
    }

    func testFramesArriveInOrderWhenTheConsumerKeepsUp() async throws {
        let capture = SampleBufferVideoCapture()
        var iterator = capture.frames.makeAsyncIterator()
        for index in 0..<4 {
            capture.push(try SampleBuffers.video(try image(), ptsNanos: Int64(index) * 1_000))
            let frame = await iterator.next()
            XCTAssertEqual(frame?.ptsNanos, Int64(index) * 1_000)
        }
        capture.finish()
        capture.finish()
        let last = await iterator.next()
        XCTAssertNil(last, "采集结束后流结束")
        // 结束之后再送：不崩，也不会再有东西出来。
        capture.push(try SampleBuffers.video(try image(), ptsNanos: 9))
        let afterEnd = await iterator.next()
        XCTAssertNil(afterEnd)
    }

    /// 不是画面的缓冲（比如声音的）送进来：丢掉，流里什么都没有。
    func testBuffersWithoutAnImageAreDropped() async throws {
        let capture = SampleBufferVideoCapture()
        let audio = try SampleBuffers.audio(
            SampleBuffers.broadcastStyle, frames: 4, ptsNanos: 0, buffers: [SampleBuffers.bytes(16, seed: 1)])
        XCTAssertFalse(capture.push(audio))
        capture.finish()
        let frames = await drain(capture.frames)
        XCTAssertTrue(frames.isEmpty)
    }

    /// 画面的格式第一次出现和每次变化时记一笔，同一种格式不重复记：真机上系统给什么靠它才看得到。
    func testTheFormatIsNotedOnceAndAgainWhenItChanges() throws {
        let notes = NoteLog()
        let capture = SampleBufferVideoCapture(notes: notes)
        let tagged = try image(1170, 2532, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        CVBufferSetAttachment(
            tagged, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        for index in 0..<3 {
            capture.push(try SampleBuffers.video(tagged, ptsNanos: Int64(index)))
        }
        var noted = notes.notes(about: "capture.video.format")
        XCTAssertEqual(noted.count, 1, "同一种格式只记一次")
        XCTAssertEqual(noted.first?["size"], "1170x2532")
        XCTAssertEqual(noted.first?["pixelFormat"], "420f")
        XCTAssertEqual(noted.first?["matrix"], kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
        XCTAssertEqual(noted.first?["primaries"], "none", "没带的标记写 none，不猜")
        XCTAssertEqual(noted.first?["rotation"], "0")

        capture.push(try SampleBuffers.video(tagged, ptsNanos: 10), orientation: .right)
        capture.push(try SampleBuffers.video(try image(), ptsNanos: 11), orientation: .right)
        noted = notes.notes(about: "capture.video.format")
        XCTAssertEqual(noted.count, 3, "朝向变了记一笔，尺寸与像素格式变了再记一笔")
        XCTAssertEqual(noted.map { $0["rotation"] }, ["0", "1", "1"])
        XCTAssertEqual(noted.last?["pixelFormat"], "BGRA")
        capture.finish()
    }

    func testPresentationTimeBecomesNanoseconds() async throws {
        let capture = SampleBufferVideoCapture()
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(value: 1, timescale: 3),
            decodeTimeStamp: .invalid)
        let buffer = try image()
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescriptionOut: &description)
        var made: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: try XCTUnwrap(description),
            sampleTiming: &timing, sampleBufferOut: &made)
        XCTAssertTrue(capture.push(try XCTUnwrap(made)))

        // 没有有效时间戳的缓冲丢掉。
        timing.presentationTimeStamp = .invalid
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: try XCTUnwrap(description),
            sampleTiming: &timing, sampleBufferOut: &made)
        XCTAssertFalse(capture.push(try XCTUnwrap(made)))
        capture.finish()
        let frames = await drain(capture.frames)
        XCTAssertEqual(frames.map(\.ptsNanos), [333_333_333])
    }
}

/// 系统交来的声音缓冲 → `AudioCapture`。
final class SampleBufferAudioCaptureTests: XCTestCase {
    /// 公开资料里屏幕广播给的格式：字节原样、不换字节序，格式如实写成「16 位大端、交错」。
    func testBroadcastStyleAudioIsCopiedVerbatim() async throws {
        let capture = SampleBufferAudioCapture()
        let payload = SampleBuffers.bytes(1024 * 4, seed: 7)
        XCTAssertTrue(
            capture.push(
                try SampleBuffers.audio(
                    SampleBuffers.broadcastStyle, frames: 1024, ptsNanos: 5_000_000_000, buffers: [payload])))
        capture.finish()
        let chunks = await drain(capture.chunks)
        XCTAssertEqual(chunks.count, 1)
        let chunk = try XCTUnwrap(chunks.first)
        XCTAssertEqual(chunk.format, .int16(sampleRate: 44_100, channels: 2, byteOrder: .big))
        XCTAssertEqual(chunk.frameCount, 1024)
        XCTAssertEqual(chunk.ptsNanos, 5_000_000_000)
        XCTAssertEqual(chunk.buffers, [payload], "字节一个不改")
        XCTAssertNil(chunk.inconsistency)
    }

    /// 每声道一段的 32 位浮点（整屏采集那条路多半给这种）：两段各自原样。
    func testPlanarFloatKeepsOneBufferPerChannel() async throws {
        let capture = SampleBufferAudioCapture()
        let basic = SampleBuffers.linearPCM(
            sampleRate: 48_000, channels: 2, bits: 32, bytesPerSample: 4,
            flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved)
        let left = SampleBuffers.bytes(480 * 4, seed: 1)
        let right = SampleBuffers.bytes(480 * 4, seed: 101)
        XCTAssertTrue(
            capture.push(try SampleBuffers.audio(basic, frames: 480, ptsNanos: 0, buffers: [left, right])))
        capture.finish()
        let drained = await drain(capture.chunks)
        let chunk = try XCTUnwrap(drained.first)
        XCTAssertEqual(chunk.format, .float32(sampleRate: 48_000, channels: 2))
        XCTAssertEqual(chunk.buffers, [left, right])
        XCTAssertNil(chunk.inconsistency)
    }

    /// 系统的格式说明 → 端口的排法，逐项如实；端口描述不了的不猜。
    func testFormatDescriptionsMapFieldByField() {
        func mapped(
            _ rate: Double, _ channels: UInt32, _ bits: UInt32, _ bytes: UInt32, _ flags: AudioFormatFlags
        ) -> PCMFormat? {
            SampleBufferAudioCapture.pcmFormat(
                SampleBuffers.linearPCM(
                    sampleRate: rate, channels: channels, bits: bits, bytesPerSample: bytes, flags: flags))
        }
        let signed = kAudioFormatFlagIsSignedInteger
        XCTAssertEqual(
            mapped(48_000, 1, 16, 2, signed | kAudioFormatFlagIsPacked),
            .int16(sampleRate: 48_000, channels: 1))
        // 24 位装在 4 字节里，靠高位 / 靠低位。
        XCTAssertEqual(
            mapped(48_000, 2, 24, 4, signed | kAudioFormatFlagIsAlignedHigh),
            PCMFormat(
                sampleRate: 48_000, channels: 2, kind: .signedInteger, validBits: 24, bytesPerSample: 4,
                alignedHigh: true, byteOrder: .little, layout: .interleaved))
        XCTAssertEqual(mapped(48_000, 2, 24, 4, signed)?.alignedHigh, false)
        XCTAssertEqual(
            mapped(44_100, 6, 16, 2, signed | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian),
            .int16(sampleRate: 44_100, channels: 6, byteOrder: .big, layout: .planar))
        XCTAssertEqual(
            mapped(96_000, 2, 64, 8, kAudioFormatFlagIsFloat)?.validBits, 64)

        XCTAssertNil(mapped(48_000, 2, 8, 1, 0), "无符号整数：端口描述不了")
        XCTAssertNil(mapped(48_000, 2, 16, 2, kAudioFormatFlagIsFloat), "16 位浮点：没有这种东西")
        XCTAssertNil(mapped(48_000, 2, 32, 2, signed), "有效位数比容器还多")
        XCTAssertNil(mapped(44_100.5, 2, 16, 2, signed), "采样率不是整数")
        XCTAssertNil(mapped(0, 2, 16, 2, signed))
        XCTAssertNil(mapped(48_000, 0, 16, 2, signed | kAudioFormatFlagIsNonInterleaved))
        var compressed = SampleBuffers.broadcastStyle
        compressed.mFormatID = kAudioFormatMPEG4AAC
        XCTAssertNil(SampleBufferAudioCapture.pcmFormat(compressed), "压缩格式")
    }

    /// 不是线性 PCM 的块丢掉，并记一笔；同一种只记一次。
    func testUnsupportedAudioIsDroppedAndNotedOnce() async throws {
        let notes = NoteLog()
        let capture = SampleBufferAudioCapture(notes: notes)
        var unsigned = SampleBuffers.linearPCM(
            sampleRate: 48_000, channels: 2, bits: 8, bytesPerSample: 1, flags: kAudioFormatFlagIsPacked)
        for index in 0..<3 {
            XCTAssertFalse(
                capture.push(
                    try SampleBuffers.audio(
                        unsigned, frames: 8, ptsNanos: Int64(index),
                        buffers: [SampleBuffers.bytes(16, seed: 0)])
                ))
        }
        XCTAssertEqual(notes.notes(about: "audio.unsupported").count, 1)
        XCTAssertEqual(notes.notes(about: "audio.unsupported").first?["bits"], "8")
        XCTAssertEqual(notes.notes(about: "audio.unsupported").first?["formatID"], "lpcm")

        // 另一种不认识的格式：再记一笔。
        unsigned.mBitsPerChannel = 4
        XCTAssertFalse(
            capture.push(
                try SampleBuffers.audio(
                    unsigned, frames: 8, ptsNanos: 9, buffers: [SampleBuffers.bytes(16, seed: 0)])
            ))
        XCTAssertEqual(notes.notes(about: "audio.unsupported").count, 2)

        // 之后来了认识的，照常交出去，并记下它的格式。
        XCTAssertTrue(
            capture.push(
                try SampleBuffers.audio(
                    SampleBuffers.broadcastStyle, frames: 4, ptsNanos: 10,
                    buffers: [SampleBuffers.bytes(16, seed: 3)])
            ))
        capture.finish()
        let chunks = await drain(capture.chunks)
        XCTAssertEqual(chunks.count, 1)
        let noted = notes.notes(about: "capture.audio.format")
        XCTAssertEqual(noted.count, 1)
        XCTAssertEqual(noted.first?["sampleRate"], "44100")
        XCTAssertEqual(noted.first?["byteOrder"], "big")
        XCTAssertEqual(noted.first?["layout"], "interleaved")
    }

    /// 同一条流中途换了格式：换了的那一块如实写新格式，并再记一笔。
    func testAFormatChangeMidStreamIsReportedOnThatChunk() async throws {
        let notes = NoteLog()
        let capture = SampleBufferAudioCapture(notes: notes)
        let other = SampleBuffers.linearPCM(
            sampleRate: 48_000, channels: 2, bits: 16, bytesPerSample: 2,
            flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked)
        capture.push(
            try SampleBuffers.audio(
                SampleBuffers.broadcastStyle, frames: 4, ptsNanos: 0,
                buffers: [SampleBuffers.bytes(16, seed: 0)]))
        capture.push(
            try SampleBuffers.audio(
                SampleBuffers.broadcastStyle, frames: 4, ptsNanos: 1,
                buffers: [SampleBuffers.bytes(16, seed: 0)]))
        capture.push(
            try SampleBuffers.audio(
                other, frames: 4, ptsNanos: 2, buffers: [SampleBuffers.bytes(16, seed: 0)]))
        capture.finish()
        let chunks = await drain(capture.chunks)
        XCTAssertEqual(chunks.map(\.format.sampleRate), [44_100, 44_100, 48_000])
        XCTAssertEqual(chunks.map(\.format.byteOrder), [.big, .big, .little])
        XCTAssertEqual(
            notes.notes(about: "capture.audio.format").map { $0["sampleRate"] }, ["44100", "48000"])
    }

    /// 没有人读的时候不能无限攒：最多留最近的若干块（约 1 秒），更早的丢掉。
    func testUnreadAudioIsCappedAtAboutASecond() async throws {
        let capture = SampleBufferAudioCapture()
        let total = SampleBufferAudioCapture.bufferedChunks + 12
        for index in 0..<total {
            capture.push(
                try SampleBuffers.audio(
                    SampleBuffers.broadcastStyle, frames: 1024, ptsNanos: Int64(index) * 23_219_955,
                    buffers: [SampleBuffers.bytes(1024 * 4, seed: UInt8(truncatingIfNeeded: index))]))
        }
        capture.finish()
        let chunks = await drain(capture.chunks)
        XCTAssertEqual(chunks.count, SampleBufferAudioCapture.bufferedChunks)
        XCTAssertEqual(chunks.first?.ptsNanos, 12 * 23_219_955, "丢的是最旧的")
        XCTAssertEqual(chunks.last?.ptsNanos, Int64(total - 1) * 23_219_955)
        let seconds = Double(chunks.reduce(0) { $0 + $1.frameCount }) / 44_100
        XCTAssertTrue((0.9...1.3).contains(seconds), "攒着的约 1 秒，实际 \(seconds) 秒")
    }

    /// 真适配器过声音采集契约（和仿真采集共用的那三条）。
    func testPassesTheAudioCaptureContract() async throws {
        XCTAssertEqual(AudioCaptureContract.clauses.count, 3, "契约加了条款，这里跟着跑")
        for clause in AudioCaptureContract.clauses {
            let capture = SampleBufferAudioCapture()
            let setup = AudioCaptureContract.Setup(capture: capture, minimumChunks: 6) {
                for index in 0..<6 {
                    let planar = index >= 3
                    let basic =
                        planar
                        ? SampleBuffers.linearPCM(
                            sampleRate: 48_000, channels: 2, bits: 32, bytesPerSample: 4,
                            flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved)
                        : SampleBuffers.broadcastStyle
                    let buffers =
                        planar
                        ? [SampleBuffers.bytes(256 * 4, seed: 1), SampleBuffers.bytes(256 * 4, seed: 2)]
                        : [SampleBuffers.bytes(256 * 4, seed: 3)]
                    if let sample = try? SampleBuffers.audio(
                        basic, frames: 256, ptsNanos: Int64(index) * 5_000_000, buffers: buffers)
                    {
                        capture.push(sample)
                    }
                }
                capture.finish()
            }
            do {
                try await clause.run(setup)
            } catch {
                XCTFail("条款「\(clause.name)」：\(error)")
            }
        }
    }

    func testTheFeedEndsBothStreamsTogether() async throws {
        let feed = BroadcastSampleFeed()
        feed.audio.push(
            try SampleBuffers.audio(
                SampleBuffers.broadcastStyle, frames: 4, ptsNanos: 0,
                buffers: [SampleBuffers.bytes(16, seed: 0)]))
        feed.finish()
        feed.finish()
        let chunks = await drain(feed.audio.chunks)
        let frames = await drain(feed.video.frames)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertTrue(frames.isEmpty)
    }
}
#endif
