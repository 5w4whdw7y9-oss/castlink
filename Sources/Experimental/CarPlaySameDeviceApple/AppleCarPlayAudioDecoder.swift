#if canImport(AVFAudio)
import AVFAudio
import AudioToolbox
import CarPlaySameDevice
import CarPlayScreenStream
import Foundation

/// CarPlay 下行声音的解码器工厂（苹果平台）：`CarPlayAudioDecoderFactory` 的真机实现。
///
/// 每路声音按 SETUP 里谈成的格式建一个解码器，出来的都是 CastLink 约定的 16 位小端交错 PCM，采样率和声道数
/// 不变（这里不重采样）：
/// - AAC-LC、Opus：系统的 `AVAudioConverter`（`AppleCarPlayAudioDecoder`）；
/// - PCM：线上是大端，换成小端——交给纯 Swift 那一层的 `CarPlayWirePCMDecoder`（`CarPlaySameDevice`）。
public struct AppleCarPlayAudioDecoderFactory: CarPlayAudioDecoderFactory {
    public init() {}

    public func makeDecoder(format: CarPlayAudioFormat) throws -> any CarPlayAudioStreamDecoder {
        switch format.codec {
        case .pcm: return CarPlayWirePCMDecoder(sampleRate: format.sampleRate, channels: format.channels)
        case .aacLC, .opus: return try AppleCarPlayAudioDecoder(format: format)
        }
    }
}

/// 一路压缩声音（AAC-LC 或 Opus）的解码器：一包进、一段 16 位小端交错 PCM 出。
///
/// 用的是公开接口 `AVAudioConverter`（[文档](https://developer.apple.com/documentation/avfaudio/avaudioconverter)）：
/// 它一步做完解码和「转成 16 位整数、交错」。压缩格式照 Core Audio 的写法描述
/// （[AudioStreamBasicDescription](https://developer.apple.com/documentation/coreaudiotypes/audiostreambasicdescription)）：
/// 每包的字节数不固定所以 `mBytesPerPacket = 0`，压缩格式没有「每个采样几位」所以 `mBitsPerChannel = 0`。
/// - AAC-LC：`kAudioFormatMPEG4AAC`，`mFormatFlags` 写对象类型（AAC-LC = 2），每包 1024 个采样帧。线上是裸的 AAC 帧，
///   采样率和声道数靠解码器配置（`magicCookie`，见 `CarPlayAACConfiguration`）告诉解码器。
/// - Opus：`kAudioFormatOpus`，每包 20 毫秒。
///
/// 解码器带着跨包的状态（AAC 相邻两帧是叠着的），所以一路声音从头到尾用同一个；丢了包不另外补，下一包照常解。
/// 刚开始的一两包可能不出声音（解码器还在攒），这时返回空数据。某一包解不开：抛错，解码器复位，下一包接着解。
///
/// `@unchecked Sendable`：`AVAudioConverter` 不是线程安全的，这里每次解码都在同一把锁里。
public final class AppleCarPlayAudioDecoder: CarPlayAudioStreamDecoder, @unchecked Sendable {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// PCM 不归它管（不用解码，见 `CarPlayWirePCMDecoder`）。
        case notCompressed
        /// 系统建不出这种格式的解码器。
        case unavailable(String)
        /// 一包的大小不对：空的，或者比一个数据报装得下的还大。
        case payloadSize(Int)
        /// 系统解码器报错。
        case decodeFailed(String)

        public var description: String {
            switch self {
            case .notCompressed: return "PCM 不用解码"
            case .unavailable(let detail): return "建不出声音解码器：\(detail)"
            case .payloadSize(let bytes): return "声音一包 \(bytes) 字节，大小不对"
            case .decodeFailed(let detail): return "声音解码失败：\(detail)"
            }
        }
    }

    /// 一包最多多少字节：一个 UDP 数据报装得下的。
    static let maximumPayloadSize = 65_507

    private let lock = NSLock()
    private let converter: AVAudioConverter
    private let compressed: AVAudioFormat
    private let pcm: AVAudioFormat
    private let channels: Int
    /// 一次要多大的输出缓冲区。一包解出来的比它多时分几次取（见 `decode`）。
    private let outputCapacity: AVAudioFrameCount

    public init(format: CarPlayAudioFormat) throws {
        let framesPerPacket: UInt32
        let formatID: AudioFormatID
        let flags: AudioFormatFlags
        switch format.codec {
        case .pcm:
            throw Failure.notCompressed
        case .aacLC:
            formatID = kAudioFormatMPEG4AAC
            flags = 2  // kMPEG4Object_AAC_LC
            framesPerPacket = 1024
            outputCapacity = 2048
        case .opus:
            formatID = kAudioFormatOpus
            flags = 0
            framesPerPacket = UInt32(format.sampleRate / 50)
            // Opus 一包最长 120 毫秒。
            outputCapacity = AVAudioFrameCount(format.sampleRate * 120 / 1000)
        }
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(format.sampleRate), mFormatID: formatID, mFormatFlags: flags,
            mBytesPerPacket: 0, mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(format.channels), mBitsPerChannel: 0, mReserved: 0)
        guard let compressed = AVAudioFormat(streamDescription: &description) else {
            throw Failure.unavailable("系统不认这种压缩格式（\(format.codec) \(format.sampleRate) Hz）")
        }
        guard
            let pcm = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: Double(format.sampleRate),
                channels: AVAudioChannelCount(format.channels), interleaved: true)
        else {
            throw Failure.unavailable("系统不认这种 PCM 格式（\(format.sampleRate) Hz、\(format.channels) 声道）")
        }
        guard let converter = AVAudioConverter(from: compressed, to: pcm) else {
            throw Failure.unavailable("这台设备上没有 \(format.codec) 的解码器")
        }
        if format.codec == .aacLC {
            guard
                let configuration = CarPlayAACConfiguration.audioSpecificConfig(
                    sampleRate: format.sampleRate, channels: format.channels)
            else {
                throw Failure.unavailable("AAC 不支持 \(format.sampleRate) Hz、\(format.channels) 声道")
            }
            converter.magicCookie = configuration
        }
        // 不预读：照参考实现在真机上用着的配置。这里不重采样，它多半不起作用；两种设法没有单独比过。
        converter.primeMethod = .none
        self.converter = converter
        self.compressed = compressed
        self.pcm = pcm
        self.channels = format.channels
    }

    public func decode(_ payload: Data) throws -> Data {
        guard !payload.isEmpty, payload.count <= Self.maximumPayloadSize else {
            throw Failure.payloadSize(payload.count)
        }
        lock.lock()
        defer { lock.unlock() }

        let packet = AVAudioCompressedBuffer(
            format: compressed, packetCapacity: 1, maximumPacketSize: payload.count)
        payload.copyBytes(to: packet.data.assumingMemoryBound(to: UInt8.self), count: payload.count)
        packet.byteLength = UInt32(payload.count)
        packet.packetCount = 1
        // 每包的采样帧数是固定的（写在格式描述里），这里按文档填 0。
        packet.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(payload.count))
        let feed = OnePacket(packet)

        var decoded = Data()
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: outputCapacity) else {
                throw Failure.decodeFailed("建不出输出缓冲区")
            }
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
                throw Failure.decodeFailed(failure?.localizedDescription ?? "没有错误信息")
            }
            let frames = Int(output.frameLength)
            if frames > 0, let samples = output.int16ChannelData {
                // 苹果平台都是小端：内存里的 16 位整数原样就是约定的小端字节。
                decoded.append(
                    UnsafeBufferPointer(start: samples[0], count: frames * channels))
            }
            // 输出缓冲区装满了：解码器里可能还有，再取一次；没装满就是取完了。
            if status != .haveData || frames < Int(outputCapacity) { break }
        }
        return decoded
    }
}

/// 交给解码器的那一包：只给一次，再要就说「现在没有了」。
/// `@unchecked Sendable`：只在 `decode` 里、拿着那把锁、同一个线程上用。
private final class OnePacket: @unchecked Sendable {
    private var packet: AVAudioCompressedBuffer?

    init(_ packet: AVAudioCompressedBuffer) {
        self.packet = packet
    }

    func take() -> AVAudioCompressedBuffer? {
        defer { packet = nil }
        return packet
    }
}
#endif
