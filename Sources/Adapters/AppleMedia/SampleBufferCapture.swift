#if canImport(CoreMedia)
import CastLinkPorts
import CoreMedia
import CoreVideo
import Foundation
import ImageIO

/// 系统交来的画面缓冲 → `VideoCapture`。
///
/// 调用方每收到一帧画面就调一次 `push`，采集结束时调 `finish()`。当初的调用方是屏幕广播扩展，它已经随屏幕镜像
/// 那条路移除；这个适配器留着，现在 App 里没有调用方，只有用例在用。像素不拷贝：帧里的句柄
/// （`PixelBufferStorage`）包着系统给的那块缓冲，和 `VTVideoEncoder` 配套。消费跟不上时只留最新一帧——
/// 系统的缓冲来自一个容量有限的池子，攒着不放会让系统停止送新画面。
///
/// 这里不引入 ReplayKit（它只在 iOS 上有屏幕广播），朝向由调用方从缓冲的附件里读出来给，
/// 所以在 macOS 上用合成的缓冲就能测。
public final class SampleBufferVideoCapture: VideoCapture, @unchecked Sendable {
    public let frames: AsyncStream<RawVideoFrame>
    private let continuation: AsyncStream<RawVideoFrame>.Continuation
    private let notes: (any DiagnosticNotes)?
    private let lock = NSLock()
    private var noted: String?

    public init(notes: (any DiagnosticNotes)? = nil) {
        var made: AsyncStream<RawVideoFrame>.Continuation!
        frames = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { made = $0 }
        continuation = made
        self.notes = notes
    }

    /// 送进一帧。没有图像、时间戳无效的缓冲丢掉（返回 false）。
    /// - Parameter orientation: 系统挂在缓冲上的画面朝向（屏幕广播里是 `RPVideoSampleOrientationKey` 的值）。
    @discardableResult
    public func push(_ sampleBuffer: CMSampleBuffer, orientation: CGImagePropertyOrientation = .up) -> Bool {
        guard CMSampleBufferIsValid(sampleBuffer), let image = CMSampleBufferGetImageBuffer(sampleBuffer),
            let ptsNanos = SampleBufferTiming.nanos(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        else { return false }
        let rotation = Self.rotation(for: orientation)
        noteFormatIfChanged(image, rotation: rotation)
        continuation.yield(
            RawVideoFrame(
                width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image),
                ptsNanos: ptsNanos, rotation: rotation, pixels: PixelBufferStorage(image)))
        return true
    }

    /// 采集结束：流结束。可重复调用。
    public func finish() { continuation.finish() }

    /// 朝向 → 缓冲里的画面要顺时针转几个 90° 才是正的。镜像的四种按不镜像的算
    /// （屏幕画面不会是镜像的；真遇到了也只能这样，端口没有「镜像」这个概念）。
    public static func rotation(for orientation: CGImagePropertyOrientation) -> QuarterTurns {
        switch orientation {
        case .up, .upMirrored: return .zero
        case .right, .rightMirrored: return .one
        case .down, .downMirrored: return .two
        case .left, .leftMirrored: return .three
        @unknown default: return .zero
        }
    }

    /// 画面的格式（尺寸、像素格式、颜色标记、朝向）第一次出现和每次变化时记一笔：真机上系统到底给什么，
    /// 只有这样才看得到。按帧比的是一行短字符串，不记画面内容。
    private func noteFormatIfChanged(_ image: CVPixelBuffer, rotation: QuarterTurns) {
        guard let notes else { return }
        let fields = Self.describe(image, rotation: rotation)
        let summary = fields.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
        let changed = lock.withLock { () -> Bool in
            guard noted != summary else { return false }
            noted = summary
            return true
        }
        guard changed else { return }
        notes.record(DiagnosticNote(topic: "capture.video.format", fields: fields.map { .init($0.0, $0.1) }))
    }

    static func describe(_ image: CVPixelBuffer, rotation: QuarterTurns) -> [(String, String)] {
        func attachment(_ key: CFString) -> String {
            guard let value = CVBufferCopyAttachment(image, key, nil) else { return "none" }
            return (value as? String) ?? "\(value)"
        }
        return [
            ("size", "\(CVPixelBufferGetWidth(image))x\(CVPixelBufferGetHeight(image))"),
            ("pixelFormat", fourCharacterCode(CVPixelBufferGetPixelFormatType(image))),
            ("matrix", attachment(kCVImageBufferYCbCrMatrixKey)),
            ("primaries", attachment(kCVImageBufferColorPrimariesKey)),
            ("transfer", attachment(kCVImageBufferTransferFunctionKey)),
            ("rotation", "\(rotation.rawValue)"),
        ]
    }

    static func fourCharacterCode(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return "\(code)" }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// 系统交来的声音缓冲 → `AudioCapture`。
///
/// 调用方每收到一块声音就调一次 `push`，采集结束时调 `finish()`。当初的调用方是屏幕广播扩展，送进来的是
/// 「别的 App 放的声音」；它已经随屏幕镜像那条路移除，这个适配器留着，现在 App 里没有调用方，只有用例在用。
/// 系统的缓冲在回调返回后就被收回，所以当场拷一份；格式照缓冲自己说的原样填，字节一个不改
/// （转换是纯逻辑 `PCMConverter` 的事）。没有人读的时候最多攒约 1 秒，满了丢最旧的。
/// 不是线性 PCM 的、自相矛盾的块丢掉，并各记一笔（每种情况只记一次）。
public final class SampleBufferAudioCapture: AudioCapture, @unchecked Sendable {
    /// 最多攒多少块。系统一块约 1024 帧（44.1 kHz 时 23 ms），48 块约 1.1 秒。
    public static let bufferedChunks = 48

    public let chunks: AsyncStream<CapturedAudio>
    private let continuation: AsyncStream<CapturedAudio>.Continuation
    private let notes: (any DiagnosticNotes)?
    private let lock = NSLock()
    private var notedFormat: PCMFormat?
    private var notedProblems = Set<String>()

    public init(notes: (any DiagnosticNotes)? = nil) {
        var made: AsyncStream<CapturedAudio>.Continuation!
        chunks = AsyncStream(bufferingPolicy: .bufferingNewest(Self.bufferedChunks)) { made = $0 }
        continuation = made
        self.notes = notes
    }

    /// 送进一块。交出去了返回 true；丢掉的（不是线性 PCM、读不出数据、自相矛盾）返回 false。
    @discardableResult
    public func push(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard CMSampleBufferIsValid(sampleBuffer),
            let description = CMSampleBufferGetFormatDescription(sampleBuffer),
            let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        else {
            noteProblem("no-format", [("reason", "缓冲没有声音格式说明")])
            return false
        }
        guard let format = Self.pcmFormat(basic) else {
            noteProblem(
                "format-\(basic.mFormatID)-\(basic.mFormatFlags)-\(basic.mBitsPerChannel)",
                [
                    ("formatID", SampleBufferVideoCapture.fourCharacterCode(basic.mFormatID)),
                    ("flags", "\(basic.mFormatFlags)"), ("bits", "\(basic.mBitsPerChannel)"),
                    ("sampleRate", "\(basic.mSampleRate)"), ("channels", "\(basic.mChannelsPerFrame)"),
                ])
            return false
        }
        guard let ptsNanos = SampleBufferTiming.nanos(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)),
            let buffers = Self.copyBuffers(sampleBuffer)
        else {
            noteProblem("unreadable", [("reason", "读不出时间戳或数据")])
            return false
        }
        let chunk = CapturedAudio(
            format: format, ptsNanos: ptsNanos, frameCount: CMSampleBufferGetNumSamples(sampleBuffer),
            buffers: buffers)
        if let inconsistency = chunk.inconsistency {
            noteProblem("inconsistent", [("reason", inconsistency)])
            return false
        }
        noteFormatIfChanged(format)
        continuation.yield(chunk)
        return true
    }

    /// 采集结束：流结束。可重复调用。
    public func finish() { continuation.finish() }

    /// 系统的格式说明 → 端口的排法。不是线性 PCM、或者是端口描述不了的排法（无符号整数、位数或字节数对不上）
    /// 时是 nil。
    public static func pcmFormat(_ basic: AudioStreamBasicDescription) -> PCMFormat? {
        guard basic.mFormatID == kAudioFormatLinearPCM else { return nil }
        let flags = basic.mFormatFlags
        let isFloat = flags & kAudioFormatFlagIsFloat != 0
        let isSigned = flags & kAudioFormatFlagIsSignedInteger != 0
        guard isFloat || isSigned else { return nil }
        let channels = Int(basic.mChannelsPerFrame)
        let planar = flags & kAudioFormatFlagIsNonInterleaved != 0
        let rate = basic.mSampleRate
        guard channels > 0, rate > 0, rate == rate.rounded() else { return nil }
        // 每声道一段时 mBytesPerFrame 是一个声道的；交错时是全部声道的。
        let bytesPerFrame = Int(basic.mBytesPerFrame)
        let bytesPerSample = planar ? bytesPerFrame : bytesPerFrame / channels
        let bits = Int(basic.mBitsPerChannel)
        guard bytesPerSample > 0, planar || bytesPerFrame % channels == 0, bits > 0,
            bits <= bytesPerSample * 8
        else { return nil }
        if isFloat, !(bits == 32 || bits == 64) || bits != bytesPerSample * 8 { return nil }
        // 「靠高位还是靠低位」只在有效位数少于容器位数时有意义；装满的时候系统不设这个标志，端口约定写 true
        // （`PCMFormat.int16` 等也是这样），否则同一种排法会被当成两种。
        let filled = bits == bytesPerSample * 8
        return PCMFormat(
            sampleRate: Int(rate), channels: channels, kind: isFloat ? .float : .signedInteger,
            validBits: bits, bytesPerSample: bytesPerSample,
            alignedHigh: filled || flags & kAudioFormatFlagIsAlignedHigh != 0,
            byteOrder: flags & kAudioFormatFlagIsBigEndian != 0 ? .big : .little,
            layout: planar ? .planar : .interleaved)
    }

    /// 把缓冲里的每一段数据各拷一份。
    private static func copyBuffers(_ sampleBuffer: CMSampleBuffer) -> [Data]? {
        var needed = 0
        guard
            CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer, bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0,
                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
                == noErr, needed >= MemoryLayout<AudioBufferList>.size
        else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: needed, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard
            CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: needed,
                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block)
                == noErr
        else { return nil }
        var copies: [Data] = []
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            guard let data = buffer.mData else { return nil }
            copies.append(Data(bytes: data, count: Int(buffer.mDataByteSize)))
        }
        // `block` 留到这里：它托着上面那几段内存。
        _ = block
        return copies
    }

    private func noteFormatIfChanged(_ format: PCMFormat) {
        guard let notes else { return }
        let changed = lock.withLock { () -> Bool in
            guard notedFormat != format else { return false }
            notedFormat = format
            return true
        }
        guard changed else { return }
        notes.note(
            "capture.audio.format",
            [
                "sampleRate": "\(format.sampleRate)", "channels": "\(format.channels)",
                "kind": format.kind == .float ? "float" : "int", "bits": "\(format.validBits)",
                "bytesPerSample": "\(format.bytesPerSample)",
                "byteOrder": format.byteOrder == .big ? "big" : "little",
                "layout": format.layout == .planar ? "planar" : "interleaved",
            ])
    }

    private func noteProblem(_ key: String, _ fields: [(String, String)]) {
        guard let notes else { return }
        let first = lock.withLock { notedProblems.insert(key).inserted }
        guard first else { return }
        notes.record(DiagnosticNote(topic: "audio.unsupported", fields: fields.map { .init($0.0, $0.1) }))
    }
}

/// 画面与声音两条采集合在一起。当初是广播扩展的组合根造一个，把两条流交给屏幕镜像源，把它自己交给
/// 收缓冲的那层薄壳；广播扩展和屏幕镜像源都已经移除，现在只有用例在用。
public struct BroadcastSampleFeed: Sendable {
    public let video: SampleBufferVideoCapture
    public let audio: SampleBufferAudioCapture

    public init(notes: (any DiagnosticNotes)? = nil) {
        video = SampleBufferVideoCapture(notes: notes)
        audio = SampleBufferAudioCapture(notes: notes)
    }

    /// 广播结束：两条流一起结束。
    public func finish() {
        video.finish()
        audio.finish()
    }
}

enum SampleBufferTiming {
    /// 呈现时间 → 纳秒。无效、无穷、负的时间戳是 nil。
    static func nanos(_ time: CMTime) -> Int64? {
        guard time.isNumeric, time.timescale > 0, time.value >= 0 else { return nil }
        let scaled = CMTimeConvertScale(time, timescale: 1_000_000_000, method: .roundHalfAwayFromZero)
        guard scaled.isNumeric else { return nil }
        return scaled.value
    }
}
#endif
