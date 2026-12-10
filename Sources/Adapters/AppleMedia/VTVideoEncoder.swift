#if canImport(VideoToolbox)
import Accelerate
import CastLinkPorts
import CoreMedia
import CoreVideo
import Foundation
import VideoFraming
import VideoToolbox

/// `RawVideoFrame.pixels` 在 Apple 平台上的载体：一块 `CVPixelBuffer`（ReplayKit / 相机给的就是它）。
public struct PixelBufferStorage: PixelStorage, @unchecked Sendable {
    public let buffer: CVPixelBuffer
    public init(_ buffer: CVPixelBuffer) { self.buffer = buffer }

    /// 顺时针转 `turns` 个 90° 后的新缓冲（在 CPU 上转）。支持 BGRA / ARGB 与双平面 4:2:0（ReplayKit 给的格式）。
    /// 给了 `pool` 就从池里拿目标缓冲，每帧都要转的调用方（编码器）应当给。
    public func rotated(clockwise turns: QuarterTurns, from pool: RotationBufferPool? = nil) throws
        -> PixelBufferStorage
    {
        guard turns != .zero else { return self }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let targetWidth = turns.swapsDimensions ? height : width
        let targetHeight = turns.swapsDimensions ? width : height
        var created = pool?.buffer(width: targetWidth, height: targetHeight, format: format)
        var status = kCVReturnSuccess
        if created == nil {
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
            status = CVPixelBufferCreate(nil, targetWidth, targetHeight, format, attributes, &created)
        }
        guard status == kCVReturnSuccess, let target = created else {
            throw VideoEncoderError.failed("建不出旋转后的像素缓冲（\(status)）")
        }
        try Self.rotate(buffer, clockwise: turns, into: target)
        // 颜色矩阵、基色、传递函数这些标记挂在缓冲上；不带过去，编码器就按没有标记的画面处理。
        // 池里拿来的缓冲可能还挂着上一帧的标记，先清掉。
        CVBufferRemoveAllAttachments(target)
        CVBufferPropagateAttachments(buffer, target)
        return PixelBufferStorage(target)
    }

    /// 把 `source` 顺时针转 `turns` 之后写进 `target` 里以 (x, y) 为左上角的那一块。`target` 的其余部分
    /// 默认不动，`blackenRest` 为真时涂黑。两块缓冲的像素格式相同，x、y 是偶数，那一块不能超出 `target`。
    static func rotate(
        _ source: CVPixelBuffer, clockwise turns: QuarterTurns, into target: CVPixelBuffer, x: Int = 0,
        y: Int = 0, blackenRest: Bool = false
    ) throws {
        let format = CVPixelBufferGetPixelFormatType(source)
        let width = turns.swapsDimensions ? CVPixelBufferGetHeight(source) : CVPixelBufferGetWidth(source)
        let height = turns.swapsDimensions ? CVPixelBufferGetWidth(source) : CVPixelBufferGetHeight(source)
        guard CVPixelBufferGetPixelFormatType(target) == format, x >= 0, y >= 0,
            x + width <= CVPixelBufferGetWidth(target), y + height <= CVPixelBufferGetHeight(target)
        else { throw VideoEncoderError.failed("旋转的目标缓冲放不下这幅画面") }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(target, [])
        defer {
            CVPixelBufferUnlockBaseAddress(target, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        // vImage 的旋转常数按逆时针数，这里要顺时针。
        let constant = UInt8((4 - turns.rawValue) % 4)
        let flags = vImage_Flags(kvImageNoFlags)
        var failed = false
        switch format {
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB:
            var input = Self.plane(source, nil)
            var output = Self.region(target, nil, x: x, y: y, width: width, height: height)
            var background: [UInt8] = [0, 0, 0, 0]
            failed = vImageRotate90_ARGB8888(&input, &output, constant, &background, flags) != kvImageNoError
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            var luma = Self.plane(source, 0)
            var lumaOut = Self.region(target, 0, x: x, y: y, width: width, height: height)
            // 色度平面是 Cb、Cr 交错的一对字节，当成 16 位像素整对搬。
            var chroma = Self.plane(source, 1)
            var chromaOut = Self.region(target, 1, x: x, y: y, width: width, height: height)
            failed =
                vImageRotate90_Planar8(&luma, &lumaOut, constant, 0, flags) != kvImageNoError
                || vImageRotate90_Planar16U(&chroma, &chromaOut, constant, 0, flags) != kvImageNoError
        default:
            throw VideoEncoderError.failed("这种像素格式的旋转还没有实现（\(format)）")
        }
        guard !failed else { throw VideoEncoderError.failed("旋转像素缓冲失败") }
        if blackenRest { blackenOutside(target, x: x, y: y, width: width, height: height) }
    }

    /// 把 `target` 里那一块（左上角 (x, y)、宽高 width×height，都按亮度平面的像素数）以外的地方涂黑。
    /// 调用时 `target` 已经锁住。
    private static func blackenOutside(_ target: CVPixelBuffer, x: Int, y: Int, width: Int, height: Int) {
        func fill(
            _ base: UnsafeMutableRawPointer?, rowBytes: Int, rows: Int, columns: Int, bytesPerPixel: Int,
            value: Int32, left: Int, top: Int, innerColumns: Int, innerRows: Int
        ) {
            guard let base else { return }
            // 上下两条整块涂（行尾的填充字节一起涂掉无妨）；左右两条只在有的时候逐行涂。
            memset(base, value, top * rowBytes)
            let below = top + innerRows
            memset(base + below * rowBytes, value, (rows - below) * rowBytes)
            let right = left + innerColumns
            guard left > 0 || right < columns else { return }
            for row in top..<below {
                let line = base + row * rowBytes
                memset(line, value, left * bytesPerPixel)
                memset(line + right * bytesPerPixel, value, (columns - right) * bytesPerPixel)
            }
        }
        switch CVPixelBufferGetPixelFormatType(target) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            // 视频范围的黑是 16，全范围的黑是 0；色度的中性值是 128。
            let videoRange =
                CVPixelBufferGetPixelFormatType(target) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            fill(
                CVPixelBufferGetBaseAddressOfPlane(target, 0),
                rowBytes: CVPixelBufferGetBytesPerRowOfPlane(target, 0),
                rows: CVPixelBufferGetHeightOfPlane(target, 0),
                columns: CVPixelBufferGetWidthOfPlane(target, 0),
                bytesPerPixel: 1, value: videoRange ? 16 : 0, left: x, top: y, innerColumns: width,
                innerRows: height)
            fill(
                CVPixelBufferGetBaseAddressOfPlane(target, 1),
                rowBytes: CVPixelBufferGetBytesPerRowOfPlane(target, 1),
                rows: CVPixelBufferGetHeightOfPlane(target, 1),
                columns: CVPixelBufferGetWidthOfPlane(target, 1),
                bytesPerPixel: 2, value: 128, left: x / 2, top: y / 2, innerColumns: width / 2,
                innerRows: height / 2)
        default:
            fill(
                CVPixelBufferGetBaseAddress(target), rowBytes: CVPixelBufferGetBytesPerRow(target),
                rows: CVPixelBufferGetHeight(target), columns: CVPixelBufferGetWidth(target),
                bytesPerPixel: 4,
                value: 0, left: x, top: y, innerColumns: width, innerRows: height)
        }
    }

    /// `pixels` 的第 `index` 个平面（非平面格式传 nil）里的一块，位置与大小按亮度平面的像素数给。
    private static func region(
        _ pixels: CVPixelBuffer, _ index: Int?, x: Int, y: Int, width: Int, height: Int
    )
        -> vImage_Buffer
    {
        guard let index else {
            let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
            return vImage_Buffer(
                data: CVPixelBufferGetBaseAddress(pixels).map { $0 + y * rowBytes + x * 4 },
                height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        }
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixels, index)
        let base = CVPixelBufferGetBaseAddressOfPlane(pixels, index)
        if index == 0 {
            return vImage_Buffer(
                data: base.map { $0 + y * rowBytes + x }, height: vImagePixelCount(height),
                width: vImagePixelCount(width), rowBytes: rowBytes)
        }
        // 色度平面横竖都是一半，每个像素两个字节。
        return vImage_Buffer(
            data: base.map { $0 + (y / 2) * rowBytes + (x / 2) * 2 }, height: vImagePixelCount(height / 2),
            width: vImagePixelCount(width / 2), rowBytes: rowBytes)
    }

    private static func plane(_ pixels: CVPixelBuffer, _ index: Int?) -> vImage_Buffer {
        guard let index else {
            return vImage_Buffer(
                data: CVPixelBufferGetBaseAddress(pixels),
                height: vImagePixelCount(CVPixelBufferGetHeight(pixels)),
                width: vImagePixelCount(CVPixelBufferGetWidth(pixels)),
                rowBytes: CVPixelBufferGetBytesPerRow(pixels))
        }
        return vImage_Buffer(
            data: CVPixelBufferGetBaseAddressOfPlane(pixels, index),
            height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(pixels, index)),
            width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(pixels, index)),
            rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pixels, index))
    }
}

/// 旋转后的画面用的缓冲池：每帧新建一块缓冲太贵，从池里拿，编码器用完自动回到池里。
/// 尺寸或格式变了（屏幕转向）就换一个池。
public final class RotationBufferPool: @unchecked Sendable {
    private let lock = NSLock()
    private var pool: CVPixelBufferPool?
    private var width = 0
    private var height = 0
    private var format: OSType = 0

    public init() {}

    /// 池里拿不出来时返回 nil，调用方自己新建一块。
    func buffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        lock.withLock {
            if pool == nil || self.width != width || self.height != height || self.format != format {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width,
                    kCVPixelBufferHeightKey: height,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                ]
                var created: CVPixelBufferPool?
                CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created)
                pool = created
                self.width = width
                self.height = height
                self.format = format
            }
            guard let pool else { return nil }
            // 同时借出去的不超过 6 块：编码器正常只压着一两帧，超过说明下游卡住了，池不再跟着涨。
            let limit = [kCVPixelBufferPoolAllocationThresholdKey: 6] as CFDictionary
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &buffer)
            return status == kCVReturnSuccess ? buffer : nil
        }
    }
}

/// 带旋转量的画面在送编码器之前转正。输出比来源小的时候**先缩小、再转，并且直接摆进一幅输出尺寸的画面里**
/// （四周补黑）：转的像素少，编码器拿到的已经是它要的尺寸，不用自己再缩一遍。缩小用 VideoToolbox 的像素传输
/// 会话，和编码器内部缩放用的是同一个机制。
///
/// 只先缩小、不摆进输出尺寸的做法量过，是亏的：编码器照样要过一遍自己的缩放，等于多做一遍。
///
/// 给了 `colorMatrix` 时还管颜色：送给编码器的画面一律是「双平面 4:2:0、视频范围、按这个矩阵算」。来源是 BGRA、
/// 是别的矩阵、或者是全范围（ReplayKit 给的就是全范围）时，缩放之后再过一趟像素传输转掉。只换矩阵和数值范围，
/// 不动基色和传递函数（那两样照来源的标记带过去）。为什么不交给编码器：实测它对 BGRA 按 BT.709 转、
/// 对全范围的来源原样编成全范围的码流，而接收端固定按 BT.601、视频范围解。
public final class UprightPreparer: @unchecked Sendable {
    private let outputWidth: Int
    private let outputHeight: Int
    private let scaling: VideoScaling
    private let colorMatrix: VideoColorMatrix?
    private let scaledPool = RotationBufferPool()
    private let convertedPool = RotationBufferPool()
    private let framePool = RotationBufferPool()
    private let rotationPool = RotationBufferPool()
    private var scaler: VTPixelTransferSession?
    private var converter: VTPixelTransferSession?

    /// `colorMatrix` 为 nil 时不管颜色，只转正、缩小。
    public init(
        outputWidth: Int, outputHeight: Int, scaling: VideoScaling, colorMatrix: VideoColorMatrix? = nil
    ) {
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.scaling = scaling
        self.colorMatrix = colorMatrix
    }

    static func matrixName(_ matrix: VideoColorMatrix) -> CFString {
        switch matrix {
        case .bt601: return kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case .bt709: return kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
    }

    /// 这幅画面是不是已经是「双平面 4:2:0、视频范围、标着这个矩阵」。
    public static func conforms(_ buffer: CVPixelBuffer, to matrix: VideoColorMatrix) -> Bool {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            let tag = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil)
        else { return false }
        return CFEqual(tag, matrixName(matrix))
    }

    /// 转正之后、送给编码器的那幅画面里，内容占多大（转正后的宽高）。等比时贴住输出的一条边、另一条边按比例
    /// 取偶数；拉伸时就是输出尺寸。
    public static func contentSize(
        uprightWidth: Int, uprightHeight: Int, outputWidth: Int, outputHeight: Int, scaling: VideoScaling
    ) -> (width: Int, height: Int) {
        guard scaling == .letterbox else { return (outputWidth, outputHeight) }
        func even(_ value: Int) -> Int { max(2, (value + 1) / 2 * 2) }
        if outputWidth * uprightHeight <= outputHeight * uprightWidth {
            return (outputWidth, min(outputHeight, even(outputWidth * uprightHeight / uprightWidth)))
        }
        return (min(outputWidth, even(outputHeight * uprightWidth / uprightHeight)), outputHeight)
    }

    /// 调用方须串行调用（编码器的 `encode` 本来就是）。
    public func upright(_ storage: PixelBufferStorage, clockwise turns: QuarterTurns) throws
        -> PixelBufferStorage
    {
        if let colorMatrix {
            if let prepared = conformed(storage, clockwise: turns, to: colorMatrix) { return prepared }
            // 转不成（建不出会话或缓冲、传输失败）：走下面只转正的老路。颜色可能偏，但画面不断。
        }
        guard turns != .zero else { return storage }
        let source = storage.buffer
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let uprightWidth = turns.swapsDimensions ? height : width
        let uprightHeight = turns.swapsDimensions ? width : height
        let content = Self.contentSize(
            uprightWidth: uprightWidth, uprightHeight: uprightHeight, outputWidth: outputWidth,
            outputHeight: outputHeight, scaling: scaling)
        // 只在确实变小时先缩；要放大的交给编码器，转小图更省。
        guard content.width <= uprightWidth, content.height <= uprightHeight,
            content.width * content.height < uprightWidth * uprightHeight,
            let scaled = scaled(
                source, width: turns.swapsDimensions ? content.height : content.width,
                height: turns.swapsDimensions ? content.width : content.height)
        else {
            return try storage.rotated(clockwise: turns, from: rotationPool)
        }
        guard
            let framed = framePool.buffer(
                width: outputWidth, height: outputHeight, format: CVPixelBufferGetPixelFormatType(scaled))
        else {
            return try PixelBufferStorage(scaled).rotated(clockwise: turns, from: rotationPool)
        }
        // 内容居中；左上角取偶数，色度平面才对得齐。
        let left = (outputWidth - content.width) / 4 * 2
        let top = (outputHeight - content.height) / 4 * 2
        try PixelBufferStorage.rotate(
            scaled, clockwise: turns, into: framed, x: left, y: top, blackenRest: true)
        CVBufferRemoveAllAttachments(framed)
        CVBufferPropagateAttachments(scaled, framed)
        return PixelBufferStorage(framed)
    }

    /// 管颜色的那条路：已经合乎要求的原样返回；否则先缩放到内容尺寸，再换成目标矩阵与视频范围，
    /// 最后转正、摆进输出尺寸的画面里。做不成返回 nil。
    ///
    /// 缩放和换颜色分成两趟，各用各的像素传输会话。实测（macOS 12）来源是全范围的 YCbCr 时，一趟里又缩放
    /// 又换矩阵，矩阵会被换两遍（标 709 的红色本该得到 Y78 Cb92 Cr233，得到的是 Y93 Cb81 Cr233）——
    /// 而 ReplayKit 给的正是全范围。同尺寸只换颜色、或者只缩放不换颜色，各自都是对的。
    private func conformed(
        _ storage: PixelBufferStorage, clockwise turns: QuarterTurns, to matrix: VideoColorMatrix
    ) -> PixelBufferStorage? {
        let source = storage.buffer
        // 不用转、颜色也对：原样交给编码器（尺寸不同的话它自己缩，不会动颜色）。
        if turns == .zero, Self.conforms(source, to: matrix) { return storage }
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let content = Self.contentSize(
            uprightWidth: turns.swapsDimensions ? height : width,
            uprightHeight: turns.swapsDimensions ? width : height, outputWidth: outputWidth,
            outputHeight: outputHeight, scaling: scaling)
        let targetWidth = turns.swapsDimensions ? content.height : content.width
        let targetHeight = turns.swapsDimensions ? content.width : content.height
        var current = source
        if width != targetWidth || height != targetHeight {
            guard let scaled = scaled(source, width: targetWidth, height: targetHeight) else { return nil }
            current = scaled
        }
        if !Self.conforms(current, to: matrix) {
            guard let converted = converted(current) else { return nil }
            current = converted
        }
        if turns == .zero, content.width == outputWidth, content.height == outputHeight {
            return PixelBufferStorage(current)
        }
        guard
            let framed = framePool.buffer(
                width: outputWidth, height: outputHeight, format: CVPixelBufferGetPixelFormatType(current))
        else { return nil }
        let left = (outputWidth - content.width) / 4 * 2
        let top = (outputHeight - content.height) / 4 * 2
        do {
            try PixelBufferStorage.rotate(
                current, clockwise: turns, into: framed, x: left, y: top, blackenRest: true)
        } catch {
            return nil
        }
        CVBufferRemoveAllAttachments(framed)
        CVBufferPropagateAttachments(current, framed)
        return PixelBufferStorage(framed)
    }

    /// 内容在输出画面里的位置（左上角与宽高），和 `upright` 摆的位置一致。测试与排查用。
    public static func contentRect(
        uprightWidth: Int, uprightHeight: Int, outputWidth: Int, outputHeight: Int, scaling: VideoScaling
    ) -> (x: Int, y: Int, width: Int, height: Int) {
        let content = contentSize(
            uprightWidth: uprightWidth, uprightHeight: uprightHeight, outputWidth: outputWidth,
            outputHeight: outputHeight, scaling: scaling)
        return (
            (outputWidth - content.width) / 4 * 2, (outputHeight - content.height) / 4 * 2, content.width,
            content.height
        )
    }

    /// 只缩放：像素格式与颜色标记照来源。缩不成（建不出会话或缓冲、传输失败）返回 nil，调用方退回老路。
    private func scaled(_ source: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        if scaler == nil {
            var created: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &created) == noErr
            else { return nil }
            scaler = created
        }
        guard let scaler,
            let target = scaledPool.buffer(
                width: width, height: height, format: CVPixelBufferGetPixelFormatType(source))
        else { return nil }
        // 池里拿来的缓冲可能还挂着上一帧的颜色标记；留着的话传输会话会按它做颜色转换。
        CVBufferRemoveAllAttachments(target)
        guard VTPixelTransferSessionTransferImage(scaler, from: source, to: target) == noErr else {
            return nil
        }
        // 尺寸是这里按输出算好的；传输会话为了「保持显示比例」可能挂上的像素宽高比、有效区域标记不要，
        // 否则编码器会照着它再缩一次。
        CVBufferRemoveAttachment(target, kCVImageBufferPixelAspectRatioKey)
        CVBufferRemoveAttachment(target, kCVImageBufferCleanApertureKey)
        return target
    }

    /// 只换颜色：同尺寸，转成「双平面 4:2:0、视频范围、`colorMatrix`」。做不成返回 nil。
    private func converted(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        guard let colorMatrix else { return nil }
        if converter == nil {
            var created: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &created) == noErr,
                let created
            else { return nil }
            // 只指定目标矩阵。基色与传递函数不指定：指定了的话，来源标着别的基色（比如 P3）时会话会做
            // 色域换算，标着别的传递函数时会改亮度曲线——那不是这里要做的事。
            let status = VTSessionSetProperty(
                created, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                value: Self.matrixName(colorMatrix))
            guard status == noErr else {
                VTPixelTransferSessionInvalidate(created)
                return nil
            }
            converter = created
        }
        guard let converter,
            let target = convertedPool.buffer(
                width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source),
                format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        else { return nil }
        CVBufferRemoveAllAttachments(target)
        guard VTPixelTransferSessionTransferImage(converter, from: source, to: target) == noErr else {
            return nil
        }
        CVBufferRemoveAttachment(target, kCVImageBufferPixelAspectRatioKey)
        CVBufferRemoveAttachment(target, kCVImageBufferCleanApertureKey)
        return target
    }

    deinit {
        if let scaler { VTPixelTransferSessionInvalidate(scaler) }
        if let converter { VTPixelTransferSessionInvalidate(converter) }
    }
}

/// 视频编码端口的真实适配器：VideoToolbox 的硬件 H.264 编码器。
///
/// 只做 H.264、只接受 `PixelBufferStorage`。画面带旋转量时先在 CPU 上转正再编码。
/// 输出按亿连车机的要求配置：实时、没有 B 帧、每个关键帧都带参数集。
public struct VTVideoEncoderFactory: VideoEncoderFactory {
    public init() {}

    public var supportedCodecs: [VideoCodec] { [.h264] }

    public func makeEncoder(_ configuration: VideoEncoderConfiguration) async throws -> any VideoEncoder {
        try configuration.validate(supportedCodecs: supportedCodecs)
        return try VTVideoEncoder(configuration)
    }
}

public final class VTVideoEncoder: VideoEncoder, @unchecked Sendable {
    public let configuration: VideoEncoderConfiguration
    private let session: VTCompressionSession
    /// 会话是否建在低延迟模式上：是的话 `encode` 返回的就是刚送进去的那一帧。
    public let lowLatency: Bool
    private let lock = NSLock()
    private var finished = false
    private let preparer: UprightPreparer

    init(_ configuration: VideoEncoderConfiguration) throws {
        self.configuration = configuration
        preparer = UprightPreparer(
            outputWidth: configuration.width, outputHeight: configuration.height,
            scaling: configuration.scaling, colorMatrix: configuration.colorMatrix)
        // 先要「低延迟码率控制」模式：实测在它下面每一帧送进去几毫秒就出结果；普通模式下硬件编码器固定滞后一帧。
        // 机器不支持就退回普通模式。
        let lowLatencySpecification =
            [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue] as CFDictionary
        var created: VTCompressionSession?
        var status = noErr
        var lowLatency = false
        for specification in [lowLatencySpecification, nil] as [CFDictionary?] {
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(configuration.width), height: Int32(configuration.height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: specification,
                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                compressionSessionOut: &created)
            if status == noErr, created != nil {
                lowLatency = specification != nil
                break
            }
        }
        guard status == noErr, let created else {
            throw VideoEncoderError.failed("VTCompressionSessionCreate 返回 \(status)")
        }
        self.lowLatency = lowLatency
        session = created
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber)
        // 车机逐帧解码、不重排：不能有 B 帧。
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, Self.profileLevel(configuration.h264Profile))
        set(kVTCompressionPropertyKey_AverageBitRate, configuration.bitrate as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, configuration.fps as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, configuration.maxKeyframeInterval as CFNumber)
        if configuration.scaling == .letterbox {
            let transfer = [kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_Letterbox] as CFDictionary
            set(kVTCompressionPropertyKey_PixelTransferProperties, transfer)
        }
        VTCompressionSessionPrepareToEncodeFrames(created)
    }

    private func set(_ key: CFString, _ value: CFTypeRef) {
        VTSessionSetProperty(session, key: key, value: value)
    }

    /// 编码器已经吐出、还没被 `encode` 取走的帧。输出回调在 VideoToolbox 的线程上写，`encode` 读。
    private final class Outbox: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [VideoFrame] = []
        private var failure: VideoEncoderError?
        private var waiter: CheckedContinuation<Void, Never>?
        private var generation = 0
        /// 已经送进编码器、回调还没来的帧数。
        private var outstanding = 0

        func submitted() { lock.withLock { outstanding += 1 } }

        /// 提交被拒：这一帧不会有回调。
        func withdrawn() { lock.withLock { outstanding = max(0, outstanding - 1) } }

        func deliver(_ result: Result<VideoFrame?, VideoEncoderError>) {
            let pending: CheckedContinuation<Void, Never>? = lock.withLock {
                outstanding = max(0, outstanding - 1)
                switch result {
                case .success(let frame): if let frame { frames.append(frame) }
                case .failure(let error): failure = error
                }
                let current = waiter
                waiter = nil
                return current
            }
            pending?.resume()
        }

        /// 有输出（或出错）就立刻返回；送进去的帧都已经有了交代（包括「丢了」）也立刻返回。否则最多等 `nanos`。
        ///
        /// 后一种情形是实测出来的：低延迟模式在预期帧率高于 30 时丢掉开头的第 1、3、5、7 帧，而「丢了」的回调
        /// 在 `VTCompressionSessionEncodeFrame` 返回之前就来了，那时还没人在等；只看「有没有输出」的话，
        /// 这四帧每帧都要等满时限，开头卡 2 秒。
        func wait(upTo nanos: UInt64) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ticket: Int? = lock.withLock {
                    if !frames.isEmpty || failure != nil || outstanding == 0 { return nil }
                    waiter = continuation
                    generation += 1
                    return generation
                }
                guard let ticket else { return continuation.resume() }
                DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(nanos))) { [self] in
                    // 只叫醒自己那一次等待。不核对的话，早先某次等待留下的定时器会把后面某次等待提前叫醒，
                    // 那一帧的输出随后才到，从此每次返回的都是上一帧（端口契约实跑时抓到的）。
                    let pending: CheckedContinuation<Void, Never>? = lock.withLock {
                        guard generation == ticket else { return nil }
                        let current = waiter
                        waiter = nil
                        return current
                    }
                    pending?.resume()
                }
            }
        }

        func take() throws -> VideoFrame? {
            try lock.withLock {
                if let failure { throw failure }
                return frames.isEmpty ? nil : frames.removeFirst()
            }
        }
    }

    private let outbox = Outbox()

    /// 送进一帧，返回编码器已经吐出的最早一帧。低延迟模式下那就是刚送进去的这一帧。
    ///
    /// 普通模式（机器不支持低延迟模式时的退路）下**不一定是这一帧**，以 `ptsNanos` 为准：实测 Intel 硬件编码器
    /// 在普通模式下第 N 帧的输出要等第 N+1 帧送进去之后约 4 ms 才来，而每帧之后催它（`CompleteFrames`）又会让
    /// 每一帧都变成关键帧。所以不催，等不到就返回 `nil`，那一帧在下一次调用时带出来。调用方须串行调用。
    public func encode(_ frame: RawVideoFrame, forceKeyframe: Bool) async throws -> VideoFrame? {
        guard !lock.withLock({ finished }) else { throw VideoEncoderError.finished }
        guard let storage = frame.pixels as? PixelBufferStorage else {
            throw VideoEncoderError.unsupportedPixelStorage
        }
        let upright = try preparer.upright(storage, clockwise: frame.rotation)
        // 交给编码器的这一帧确实是「视频范围、配置的矩阵」时，才替码流写颜色说明；换颜色没做成（退回了老路）
        // 的那一帧不写，免得说假话。
        let colour: H264ColourDescription.Values? =
            UprightPreparer.conforms(upright.buffer, to: configuration.colorMatrix)
            ? Self.colourValues(for: configuration.colorMatrix) : nil
        let pts = CMTime(value: frame.ptsNanos, timescale: 1_000_000_000)
        let properties: CFDictionary? =
            forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let ptsNanos = frame.ptsNanos
        let outbox = self.outbox
        outbox.submitted()
        let submitted = VTCompressionSessionEncodeFrame(
            session, imageBuffer: upright.buffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: properties, infoFlagsOut: nil
        ) { status, flags, sample in
            guard status == noErr else { return outbox.deliver(.failure(.failed("编码失败 \(status)"))) }
            guard !flags.contains(.frameDropped), let sample else { return outbox.deliver(.success(nil)) }
            do {
                // 会话关掉了帧重排（见 init），所以可以替码流作「不重排」的声明。
                outbox.deliver(
                    .success(
                        try Self.annexB(
                            sample, ptsNanos: ptsNanos, declaringNoReordering: true, colour: colour)))
            } catch {
                outbox.deliver(.failure(.failed("\(error)")))
            }
        }
        guard submitted == noErr else {
            outbox.withdrawn()
            throw VideoEncoderError.failed("提交帧失败 \(submitted)")
        }
        // 低延迟模式下这一帧几毫秒就出来，放心等它；普通模式下它要等下一帧才出来，只等半个帧间隔。
        let patience = lowLatency ? 500_000_000 : UInt64(500_000_000 / max(1, configuration.fps))
        await outbox.wait(upTo: patience)
        return try outbox.take()
    }

    public func setBitrate(_ bitsPerSecond: Int) async {
        set(kVTCompressionPropertyKey_AverageBitRate, bitsPerSecond as CFNumber)
    }

    public func finish() async {
        let first = lock.withLock { () -> Bool in
            guard !finished else { return false }
            finished = true
            return true
        }
        guard first else { return }
        // 还压在编码器里的最后一帧在这里被吐出来，但端口的 finish() 没有返回值，它就此丢弃。
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    /// 配置的档次对应的系统取值（级别让系统按尺寸与帧率自己定）。
    static func profileLevel(_ profile: H264Profile) -> CFString {
        switch profile {
        case .baseline: return kVTProfileLevel_H264_Baseline_AutoLevel
        case .main: return kVTProfileLevel_H264_Main_AutoLevel
        case .high: return kVTProfileLevel_H264_High_AutoLevel
        }
    }

    /// 配置的颜色矩阵对应的颜色说明：原色与传递特性都是 BT.709 / sRGB 那一套（手机屏幕的画面），矩阵照配置。
    static func colourValues(for matrix: VideoColorMatrix) -> H264ColourDescription.Values {
        switch matrix {
        case .bt601: return .bt601Matrix
        case .bt709: return .bt709
        }
    }

    /// VideoToolbox 给的是「长度前缀」的 NAL 序列，参数集放在格式描述里；这里拼成带起始码的 Annex-B，
    /// 关键帧前面带上 SPS / PPS。
    ///
    /// `declaringNoReordering`：给 SPS 补上「不重排」的声明（`H264ReorderDeclaration`）。VideoToolbox 即使
    /// 关掉了帧重排也不写这一组，解码端看不到就先攒几帧再出画（实测真接收端上屏延迟约 173 ms，补上后约 72 ms）。
    /// **只有编这条码流的会话确实关掉了帧重排，才能传 true。** 参数集本来就带声明、或者解析不了，都原样不动。
    ///
    /// `colour`：给 SPS 补上颜色说明（`H264ColourDescription`：视频范围 + 这三项颜色）。不写的话解码端只能猜：
    /// 实测 Chrome 对没写的码流一律按 BT.709 解，按 601 编的画面在它那里偏差 39。**只有这一帧确实是视频范围、
    /// 按这套颜色算的，才能给。** 参数集里已经有视频信号说明（编码器自己写的）时原样不动。
    public static func annexB(
        _ sample: CMSampleBuffer, ptsNanos: Int64, declaringNoReordering: Bool,
        colour: H264ColourDescription.Values? = nil
    ) throws -> VideoFrame {
        let startCode: [UInt8] = [0, 0, 0, 1]
        var keyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first
        {
            keyframe = !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        }
        var output = Data()
        var lengthSize: Int32 = 4
        if let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &lengthSize)
            for index in 0..<(keyframe ? count : 0) {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard status == noErr, let pointer else { continue }
                output.append(contentsOf: startCode)
                let parameterSet = Data(bytes: pointer, count: size)
                if size > 0, pointer[0] & 0x1F == 7 {
                    // 哪一句已经有、或者参数集解析不了，那一句就原样放过。
                    output.append(
                        H264StreamDeclarations.declaring(
                            inSPS: parameterSet, noReordering: declaringNoReordering, colour: colour))
                } else {
                    output.append(parameterSet)
                }
            }
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else {
            throw VideoEncoderError.failed("编码结果里没有数据块")
        }
        let total = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: total)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: &bytes) == noErr
        else { throw VideoEncoderError.failed("读不出编码结果") }
        let prefix = Int(lengthSize)
        var offset = 0
        while offset + prefix <= total {
            var length = 0
            for byte in bytes[offset..<(offset + prefix)] { length = length << 8 | Int(byte) }
            offset += prefix
            guard length > 0, offset + length <= total else { break }
            output.append(contentsOf: startCode)
            output.append(contentsOf: bytes[offset..<(offset + length)])
            offset += length
        }
        return VideoFrame(codec: .h264, annexB: output, ptsNanos: ptsNanos, keyframe: keyframe)
    }
}
#endif
