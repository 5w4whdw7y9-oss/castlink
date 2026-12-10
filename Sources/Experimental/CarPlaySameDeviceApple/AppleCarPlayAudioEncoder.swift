#if canImport(AVFAudio)
import AVFAudio
import AudioToolbox
import CarPlaySameDevice
import CarPlayScreenStream
import Foundation

/// CarPlay 上行麦克风声音的编码器工厂（苹果平台）：
/// - PCM：纯 Swift 小端转大端 L16（`CarPlayWirePCMEncoder`）；
/// - Opus：系统 `AVAudioConverter`（`AppleCarPlayAudioEncoder`，20 ms 裸包，用于 Siri / 通话上行）。
public struct AppleCarPlayAudioEncoderFactory: CarPlayAudioEncoderFactory {
    public init() {}

    public func makeEncoder(format: CarPlayAudioFormat) throws -> any CarPlayAudioStreamEncoder {
        switch format.codec {
        case .pcm:
            return CarPlayWirePCMEncoder(sampleRate: format.sampleRate, channels: format.channels)
        case .opus:
            return try AppleCarPlayAudioEncoder(format: format)
        case .aacLC:
            throw AppleCarPlayAudioEncoder.Failure.unsupportedCodec("AAC-LC 不用于 CarPlay 麦克风上行")
        }
    }
}

/// CarPlay 上行 Opus 编码器（苹果平台）：16-bit 小端交错 PCM（推荐 20 ms 整块）→ 裸 Opus 包。
public final class AppleCarPlayAudioEncoder: CarPlayAudioStreamEncoder, @unchecked Sendable {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case unsupportedCodec(String)
        case unavailable(String)
        case misalignedPCM(bytes: Int, frameBytes: Int)
        case encodeFailed(String)

        public var description: String {
            switch self {
            case .unsupportedCodec(let detail): return "不支持的上行编码格式：\(detail)"
            case .unavailable(let detail): return "建不出声音编码器：\(detail)"
            case .misalignedPCM(let bytes, let frameBytes):
                return "上行 PCM 长度不对齐：\(bytes) 字节，每帧 \(frameBytes) 字节"
            case .encodeFailed(let detail): return "声音编码失败：\(detail)"
            }
        }
    }

    private let lock = NSLock()
    private let converter: AVAudioConverter
    private let pcmFormat: AVAudioFormat
    private let compressedFormat: AVAudioFormat
    private let frameBytes: Int
    private let maximumOutputPacketSize: Int

    public init(format: CarPlayAudioFormat) throws {
        guard format.codec == .opus else {
            throw Failure.unsupportedCodec("\(format.codec)")
        }
        guard format.channels > 0, format.sampleRate >= 8000 else {
            throw Failure.unavailable("无效采样率或声道数（\(format.sampleRate) Hz, \(format.channels) ch）")
        }
        guard
            let pcm = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: Double(format.sampleRate),
                channels: AVAudioChannelCount(format.channels), interleaved: true)
        else {
            throw Failure.unavailable("系统不认这种 PCM 输入格式（\(format.sampleRate) Hz）")
        }
        var desc = AudioStreamBasicDescription(
            mSampleRate: Double(format.sampleRate), mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(format.sampleRate / 50), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(format.channels), mBitsPerChannel: 0, mReserved: 0)
        guard let target = AVAudioFormat(streamDescription: &desc) else {
            throw Failure.unavailable("系统不认这种 Opus 格式（\(format.sampleRate) Hz）")
        }
        guard let converter = AVAudioConverter(from: pcm, to: target) else {
            throw Failure.unavailable("这台设备上没有 Opus 编码器（\(format.sampleRate) Hz）")
        }
        converter.bitRate = format.sampleRate >= 48000 ? 64_000 : 32_000
        self.converter = converter
        self.pcmFormat = pcm
        self.compressedFormat = target
        self.frameBytes = format.channels * 2
        self.maximumOutputPacketSize = max(512, converter.maximumOutputPacketSize)
    }

    public func encode(_ pcmLE16: Data) throws -> [Data] {
        guard !pcmLE16.isEmpty else { return [] }
        guard pcmLE16.count % frameBytes == 0 else {
            throw Failure.misalignedPCM(bytes: pcmLE16.count, frameBytes: frameBytes)
        }
        let frameCount = AVAudioFrameCount(pcmLE16.count / frameBytes)

        lock.lock()
        defer { lock.unlock() }

        guard let input = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount),
            let samples = input.int16ChannelData
        else {
            throw Failure.encodeFailed("建不出 PCM 输入缓冲区")
        }
        input.frameLength = frameCount
        pcmLE16.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(samples[0], base, pcmLE16.count)
        }

        let feed = OnePCMBuffer(input)
        var packets: [Data] = []
        while true {
            let output = AVAudioCompressedBuffer(
                format: compressedFormat, packetCapacity: 8,
                maximumPacketSize: maximumOutputPacketSize)
            var failure: NSError?
            let status = converter.convert(to: output, error: &failure) { _, inputStatus in
                guard let next = feed.take() else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                inputStatus.pointee = .haveData
                return next
            }
            if status == .error {
                converter.reset()
                throw Failure.encodeFailed(failure?.localizedDescription ?? "没有错误信息")
            }
            let count = Int(output.packetCount)
            if count > 0, let descriptions = output.packetDescriptions {
                for index in 0..<count {
                    let entry = descriptions[index]
                    let size = Int(entry.mDataByteSize)
                    if size > 0 {
                        packets.append(
                            Data(bytes: output.data + Int(entry.mStartOffset), count: size))
                    }
                }
            }
            if status != .haveData || count == 0 { break }
        }
        return packets
    }
}

private final class OnePCMBuffer: @unchecked Sendable {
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
