#if canImport(AVFoundation) && canImport(CoreMedia)
import AVFoundation
import CastLinkPorts
import CoreMedia
import Foundation
import VideoFraming

/// 把 `VideoSamplePacket` 组装为 CoreMedia `CMVideoFormatDescription` 与实时 `CMSampleBuffer`（iOS / macOS 共用）。
public enum SampleBufferBuilder {
    public static func makeFormatDescription(
        codec: VideoCodec,
        parameterSets: [Data]
    ) -> CMVideoFormatDescription? {
        guard !parameterSets.isEmpty else { return nil }
        var formatDescription: CMVideoFormatDescription?
        let status: OSStatus = withPinnedBuffers(parameterSets) { pointers, sizes in
            guard pointers.count == parameterSets.count else {
                return kCMFormatDescriptionError_InvalidParameter
            }
            return pointers.withUnsafeBufferPointer { ptrBuf in
                sizes.withUnsafeBufferPointer { sizeBuf in
                    guard let basePtr = ptrBuf.baseAddress, let baseSize = sizeBuf.baseAddress else {
                        return kCMFormatDescriptionError_InvalidParameter
                    }
                    switch codec {
                    case .h264:
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: parameterSets.count,
                            parameterSetPointers: basePtr,
                            parameterSetSizes: baseSize,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &formatDescription)
                    case .h265:
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: parameterSets.count,
                            parameterSetPointers: basePtr,
                            parameterSetSizes: baseSize,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &formatDescription)
                    }
                }
            }
        }
        guard status == noErr else { return nil }
        return formatDescription
    }

    public static func makeSampleBuffer(
        from packet: VideoSamplePacket,
        formatDescription: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        let count = packet.lengthPrefixedData.count
        guard count > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = packet.lengthPrefixedData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: count)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleSize = count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: packet.ptsNanos, timescale: 1_000_000_000),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer)
        guard sampleStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
            CFArrayGetCount(attachments) > 0,
            let rawDict = CFArrayGetValueAtIndex(attachments, 0)
        {
            let dict = unsafeBitCast(rawDict, to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(packet.keyframe ? kCFBooleanFalse : kCFBooleanTrue).toOpaque())
        }
        return sampleBuffer
    }

    private static func withPinnedBuffers<R>(
        _ buffers: [Data],
        _ body: ([UnsafePointer<UInt8>], [Int]) -> R
    ) -> R {
        func step(index: Int, pointers: [UnsafePointer<UInt8>], sizes: [Int]) -> R {
            if index == buffers.count {
                return body(pointers, sizes)
            }
            return buffers[index].withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                    return step(index: index + 1, pointers: pointers, sizes: sizes)
                }
                var nextPointers = pointers
                nextPointers.append(base)
                var nextSizes = sizes
                nextSizes.append(raw.count)
                return step(index: index + 1, pointers: nextPointers, sizes: nextSizes)
            }
        }
        return step(index: 0, pointers: [], sizes: [])
    }
}

/// 显示层里 `SampleBufferVideoDisplay` 用到的那几样。真的那一份包着 `AVSampleBufferDisplayLayer`；用例里换成假的，
/// 才摆得出「系统说要先清一下」「解码层坏了」这些真的层不会听话地进去的状态。
@MainActor
struct SampleBufferDisplaySurface {
    var hasFailed: () -> Bool
    /// 系统说要先清一下才能接着解：App 退到后台再回来、解码会话被系统收走的时候。这时层的状态**不一定**是
    /// 「失败」，直接送进去的帧会被悄悄吞掉。
    var requiresFlush: () -> Bool
    var isReadyForMore: () -> Bool
    var flush: () -> Void
    var flushAndRemoveImage: () -> Void
    var enqueue: (CMSampleBuffer) -> Void

    static func layer(_ layer: AVSampleBufferDisplayLayer) -> SampleBufferDisplaySurface {
        SampleBufferDisplaySurface(
            hasFailed: { layer.status == .failed },
            requiresFlush: { layer.requiresFlushToResumeDecoding },
            isReadyForMore: { layer.isReadyForMoreMediaData },
            flush: { layer.flush() },
            flushAndRemoveImage: { layer.flushAndRemoveImage() },
            enqueue: { layer.enqueue($0) })
    }
}

/// 驱动 `AVSampleBufferDisplayLayer` 实时硬件解码渲染预览画面：
/// - 绝不阻塞投屏主路：显示层来不及（`!isReadyForMoreMediaData`）即丢帧并等下一帧关键帧；
/// - 解码层 `.failed`、或者系统说要先清一下才能接着解（`requiresFlushToResumeDecoding`，App 前后台切换时硬件
///   解码会话被收走，层的状态不一定是 `.failed`）：先 `flush()` 再送，并告诉上层按需补一次关键帧；
/// - 离开屏幕或停投时立刻清屏并重置状态，不再持有旧帧与格式描述。
@MainActor
public final class SampleBufferVideoDisplay {
    public enum EnqueueOutcome: Equatable, Sendable {
        /// 成功送入显示层。
        case enqueued
        /// 尚未等到关键帧/无 VCL 切片/格式非法，静默跳过。
        case skipped
        /// 显示层背压（`isReadyForMoreMediaData == false`），已丢弃并等待下一个关键帧。
        case droppedBackpressure
        /// 显示层处于 `.failed`、或者系统要求先清再解：已 `flush()` 并等待下一个关键帧。
        case recoveredFromFailure
    }

    /// 通知的登记。跟着显示对象一起没了的时候自己注销（预览的层会重建，每个层一个显示对象）。
    private final class Observation: @unchecked Sendable {
        var token: (any NSObjectProtocol)?
        deinit {
            if let token { NotificationCenter.default.removeObserver(token) }
        }
    }

    public let layer: AVSampleBufferDisplayLayer
    private let surface: SampleBufferDisplaySurface
    private var packetizer = VideoSamplePacketizer()
    private var formatDescription: CMVideoFormatDescription?
    private let onNeedsRecovery: (() -> Void)?
    private let observation = Observation()
    /// 系统发通知说要先清、当场清过了，上层还不知道：下一帧到的时候要照「恢复过」报一次，上层才会去要关键帧
    /// （光清不说的话，后面的非关键帧只会被悄悄跳过，画面停在「正在接收」）。
    private var flushedOnNotice = false

    public convenience init(
        layer: AVSampleBufferDisplayLayer = AVSampleBufferDisplayLayer(),
        onNeedsRecovery: (() -> Void)? = nil
    ) {
        self.init(layer: layer, surface: .layer(layer), onNeedsRecovery: onNeedsRecovery)
    }

    init(
        layer: AVSampleBufferDisplayLayer, surface: SampleBufferDisplaySurface,
        onNeedsRecovery: (() -> Void)? = nil
    ) {
        self.layer = layer
        self.surface = surface
        self.onNeedsRecovery = onNeedsRecovery
        self.layer.videoGravity = .resizeAspect
        observation.token = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferDisplayLayerRequiresFlushToResumeDecodingDidChange, object: layer,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemAskedForFlush() }
        }
    }

    /// 送进去之前得先清：解码层坏了，或者系统说要先清一下才能接着解。
    private var needsFlush: Bool { surface.hasFailed() || surface.requiresFlush() }

    /// 回前台/重新订阅前预先冲掉因后台回收而要先清的解码层，避免吞掉刚要来的第一帧关键帧。
    /// 叫它的人接着就会重新订、按闸口的规矩拿关键帧，所以这里不再另报「恢复过」。
    public func recoverIfFailed() {
        flushedOnNotice = false
        guard needsFlush else { return }
        surface.flush()
        packetizer.markDropped()
    }

    @discardableResult
    public func enqueue(_ frame: VideoFrame) -> EnqueueOutcome {
        var recovered = false
        if needsFlush || flushedOnNotice {
            if needsFlush {
                surface.flush()
                packetizer.markDropped()
            }
            flushedOnNotice = false
            onNeedsRecovery?()
            guard !needsFlush else { return .recoveredFromFailure }
            recovered = true
        }
        guard surface.isReadyForMore() else {
            let wasWaiting = packetizer.awaitingKeyframe
            packetizer.markDropped()
            return (!wasWaiting || frame.keyframe) ? .droppedBackpressure : .skipped
        }
        guard let packet = packetizer.feed(frame) else {
            return recovered ? .recoveredFromFailure : .skipped
        }
        if let parameterSets = packet.parameterSets {
            guard
                let built = SampleBufferBuilder.makeFormatDescription(
                    codec: packet.codec, parameterSets: parameterSets)
            else {
                packetizer.reset()
                formatDescription = nil
                return .skipped
            }
            formatDescription = built
        }
        guard let formatDescription,
            let sampleBuffer = SampleBufferBuilder.makeSampleBuffer(
                from: packet, formatDescription: formatDescription)
        else {
            packetizer.markDropped()
            return .skipped
        }
        surface.enqueue(sampleBuffer)
        return .enqueued
    }

    /// 系统的通知：「要不要先清」变了。变成要清的那一下当场清掉，层马上就能接着收；记下「上层还不知道」。
    private func systemAskedForFlush() {
        guard surface.requiresFlush() else { return }
        surface.flush()
        packetizer.markDropped()
        flushedOnNotice = true
    }

    /// 暂停显示（滚出屏幕/退后台）：清队列、保留最后一帧或等恢复后从关键帧接上。
    public func pause() {
        surface.flush()
        packetizer.markDropped()
        flushedOnNotice = false
    }

    /// 清屏并彻底重置（投屏停止/切换会话）。
    public func clear() {
        surface.flushAndRemoveImage()
        packetizer.reset()
        formatDescription = nil
        flushedOnNotice = false
    }
}
#endif
