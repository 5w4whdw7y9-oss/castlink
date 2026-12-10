import Foundation

/// 一帧画面的像素。像素本身不过端口：这里只是个不透明句柄，由成对的采集适配器与编码适配器约定具体类型
/// （真机 = 包着 `CVPixelBuffer` 的盒子，零拷贝；仿真 = 帧序号）。
public protocol PixelStorage: Sendable {}

/// 以 90° 为单位的顺时针旋转。
public enum QuarterTurns: Int, Sendable, Equatable, CaseIterable {
    case zero = 0
    case one = 1
    case two = 2
    case three = 3

    /// 转过之后宽高是否互换。
    public var swapsDimensions: Bool { self == .one || self == .three }
}

/// 一帧未编码画面。
public struct RawVideoFrame: Sendable {
    /// 缓冲区的像素宽高（旋转之前）。
    public let width: Int
    public let height: Int
    /// 采集时间戳（纳秒）。只在同一路采集内部可比。
    public let ptsNanos: Int64
    /// 缓冲区里的画面要顺时针转这么多才是正的。
    public let rotation: QuarterTurns
    public let pixels: any PixelStorage

    public init(width: Int, height: Int, ptsNanos: Int64, rotation: QuarterTurns, pixels: any PixelStorage) {
        self.width = width
        self.height = height
        self.ptsNanos = ptsNanos
        self.rotation = rotation
        self.pixels = pixels
    }
}

/// 输入画面与输出尺寸的宽高比不一致时怎么办。
public enum VideoScaling: Sendable, Equatable {
    /// 等比缩放，空出的部分补黑边。
    case letterbox
    /// 拉伸铺满。
    case stretch
}

/// 码流里的亮度 / 色度按哪一套系数从 RGB 算出来。接收端按另一套解，颜色就偏
/// （实测 BT.709 编、BT.601 解：纯红 240 变 217，纯绿里多出 20 的红）。
public enum VideoColorMatrix: Sendable, Equatable {
    /// BT.601。实测亿连接收端的解码器不看码流里的颜色标记，固定按这一套解。
    case bt601
    /// BT.709。
    case bt709
}

/// H.264 的档次。档次越高同样画质用的码率越少，但接收端的解码器得认、得跟得上。
///
/// 基线档没有重排、没有算术编码，是硬件解码器最不容易出问题的一种（参考实现在真车上跑通的就是基线）；
/// 主档与高档压缩更好。车机接收端的参数集解析器这三种都认（`VideoEncoderContract` 的第 14 条）。
public enum H264Profile: Sendable, Equatable, CaseIterable {
    case baseline
    case main
    case high

    /// 写进参数集的 `profile_idc`。
    public var profileIDC: UInt8 {
        switch self {
        case .baseline: return 66
        case .main: return 77
        case .high: return 100
        }
    }
}

public struct VideoEncoderConfiguration: Sendable, Equatable {
    public var codec: VideoCodec
    /// 输出画面的宽高。
    public var width: Int
    public var height: Int
    /// 码控用的期望帧率。
    public var fps: Int
    /// 目标平均码率（bps）。
    public var bitrate: Int
    /// 两个关键帧之间最多隔多少帧。
    public var maxKeyframeInterval: Int
    public var scaling: VideoScaling
    /// 输出码流的颜色矩阵；数值范围一律是视频范围（亮度 16–235）。输入画面是别的矩阵、全范围、或者 RGB 时，
    /// 由编码器转过来。
    public var colorMatrix: VideoColorMatrix
    /// H.264 的档次（编 H.265 时不看这一项）。编码器要么照这个档次出，要么开不起来时抛
    /// `unsupportedConfiguration`，不能悄悄换成别的；基线档必须支持。
    public var h264Profile: H264Profile
    /// 码率封顶：任意一秒里出的数据不超过平均码率的这么多（百分比，150 = 一倍半）；nil 表示不封顶。
    /// 关键帧和画面剧烈变化时编码器会短时超出平均码率，接收端的缓冲有限时用它压住。
    /// `setBitrate` 之后按新的平均码率照同一个比例算。小于 100 的值不接受。
    /// 真编码器的适配器（`VTVideoEncoder`）现在不读这一项：给了也不起作用、不报错。端口契约只验「带着它照常出帧」，
    /// 封没封住不验。
    public var bitrateCeilingPercent: Int?

    public init(
        codec: VideoCodec, width: Int, height: Int, fps: Int, bitrate: Int, maxKeyframeInterval: Int,
        scaling: VideoScaling = .letterbox, colorMatrix: VideoColorMatrix = .bt601,
        h264Profile: H264Profile = .main, bitrateCeilingPercent: Int? = nil
    ) {
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
        self.maxKeyframeInterval = maxKeyframeInterval
        self.scaling = scaling
        self.colorMatrix = colorMatrix
        self.h264Profile = h264Profile
        self.bitrateCeilingPercent = bitrateCeilingPercent
    }

    /// 封顶折成「任意一秒最多多少比特」，按给定的平均码率算；不封顶为 nil。
    /// 这是给屏幕镜像那条路用的：源拿它和实际出的数据比。真编码器的适配器不读封顶这一项，也不用这个数。
    /// 那条路已经移除，现在源码里没有调用它的地方，只有用例在用。
    public func bitrateCeiling(atBitrate bitsPerSecond: Int) -> Int? {
        bitrateCeilingPercent.map { bitsPerSecond * $0 / 100 }
    }

    /// 所有编码适配器共用的配置检查：`supportedCodecs` 之外的编码、非正或奇数的宽高、
    /// 非正的帧率 / 码率 / 关键帧间隔、低于平均码率的封顶一律拒绝。
    public func validate(supportedCodecs: [VideoCodec]) throws {
        guard supportedCodecs.contains(codec) else {
            throw VideoEncoderError.unsupportedConfiguration("不支持的编码 \(codec)")
        }
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else {
            throw VideoEncoderError.unsupportedConfiguration("宽高须为正偶数：\(width)×\(height)")
        }
        guard fps > 0, bitrate > 0, maxKeyframeInterval > 0 else {
            throw VideoEncoderError.unsupportedConfiguration("帧率、码率、关键帧间隔须为正")
        }
        if let ceiling = bitrateCeilingPercent, ceiling < 100 {
            throw VideoEncoderError.unsupportedConfiguration("码率封顶不能低于平均码率：\(ceiling)%")
        }
    }
}

public enum VideoEncoderError: Error, Sendable, Equatable {
    /// 编码器不接受这份配置。
    case unsupportedConfiguration(String)
    /// 画面的像素句柄不是本编码器认识的类型：采集适配器与编码适配器不配套。
    case unsupportedPixelStorage
    /// 编码会话被系统收走（如 iOS 上 App 进后台）。这个编码器不能再用，调用方重建一个。
    case sessionInvalidated
    /// 已经 `finish()`。
    case finished
    /// 其余失败；文本只供诊断。
    case failed(String)
}

/// 编码器工厂，放进 `RuntimeEnv`。真实 = VideoToolbox；仿真 = `SyntheticVideoEncoderFactory`。
public protocol VideoEncoderFactory: Sendable {
    /// 能编哪些格式，按偏好排序。
    var supportedCodecs: [VideoCodec] { get }
    /// 按配置开一个编码器。换格式（尺寸、编码、帧率）就另开一个。
    func makeEncoder(_ configuration: VideoEncoderConfiguration) async throws -> any VideoEncoder
}

/// 视频编码端口：未编码画面进，Annex-B 访问单元出。
///
/// 契约（`VideoEncoderContract` 逐条验证）：
/// - 输出是 Annex-B 访问单元，`codec` 等于配置值。
/// - 第一帧输出是关键帧；`forceKeyframe: true` 的那一帧，输出就是关键帧。
/// - 每个关键帧在片之前带齐参数集（H.264：SPS、PPS；H.265：VPS、SPS、PPS）。
/// - 参数集声明的显示宽高等于配置宽高；输入的尺寸或方向与之不同时由编码器缩放、旋转。
/// - 颜色按配置的矩阵、视频范围编（契约验不了画面内容，这一条由各适配器自己的用例验）；
///   H.264 的参数集里要写明（VUI 的颜色说明：视频范围、矩阵与配置一致），否则解码端只能猜。
/// - 不重排：输出的 `ptsNanos` 等于输入的；逐帧串行调用时，输出顺序就是输入顺序。
///   H.264 的参数集里要写明这一点（VUI 的 `max_num_reorder_frames = 0`），否则解码端会先攒几帧再出画。
/// - H.264 的档次等于配置要的档次；关键帧以 SPS 开头，前面不垫别的单元。
/// - 相邻关键帧的间隔不超过 `maxKeyframeInterval`。
/// - 带码率封顶（`bitrateCeilingPercent`）的配置照样开得起来、照常出帧；封没封住契约验不了，
///   由各适配器自己的用例验。
/// - `finish()` 可重复调用；之后 `encode` 抛 `VideoEncoderError.finished`。
/// - 每次 `encode` 都在实时编码的量级内返回，被丢掉的帧也一样。
public protocol VideoEncoder: Sendable {
    var configuration: VideoEncoderConfiguration { get }
    /// 编一帧。返回 `nil` 表示编码器按码控丢掉了这一帧；丢帧时当场返回，不为不会来的输出干等。
    func encode(_ frame: RawVideoFrame, forceKeyframe: Bool) async throws -> VideoFrame?
    /// 调整目标码率，对之后的帧生效。
    func setBitrate(_ bitsPerSecond: Int) async
    func finish() async
}

/// 画面采集端口。真实 = `SampleBufferVideoCapture`（把系统交来的画面缓冲接成这条流）；
/// 仿真 = `SyntheticScreenCapture`（脚本化的合成画面）。这个口子是给屏幕镜像那条路开的，那条路连同它的
/// 广播扩展已经移除；口子和适配器留着。真实的那个适配器现在 App 里没有人用；仿真的那个，演示用的内容源
/// （`DemoContentSource`）拿它出画面。
///
/// 采集由平台驱动，所以这里只有一条被动的流：采集结束时流结束。消费跟不上时只保留最新一帧。
public protocol VideoCapture: Sendable {
    var frames: AsyncStream<RawVideoFrame> { get }
}
