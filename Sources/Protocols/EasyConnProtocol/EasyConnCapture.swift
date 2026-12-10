import CastLinkCore
import Foundation

/// 亿连视频能力协商（命令 0x0010，32 字节普通视频配置）。
///
/// 32 字节结构字段偏移（我们测试过的车机传 `quality = 0x400000`（4 Mbps）、`touchMode = 1`）：
///
///     body[0]  width(2)        body[2]  height(2)
///     body[4]  fps(4)          —— 车机恒写 0 = 按需拉帧，不限定帧率
///     body[8]  encoder(4)      —— 2 = H.264
///     body[12] supportCodec(4) —— 车机写与 encoder 相同的值
///     body[20] quality(4)      —— 码率提示（bit/s），**不是帧率**
///     body[24] capScreenMode(1) body[25] touchMode(1) body[26] orientation(1)
///     body[29] supportExtendedProtocol(1)
///
/// 32 字节结构后可能跟一段加密 HUID，故按 ≥32 解析、只取前 32。
///
/// 只有让会话无法成立的值才拒绝（尺寸、编码器）；帧率/码率/采集偏好都是提示，原样记录、
/// 由协商去钳——把提示字段当硬约束校验，等于为一个不认识的可选值放弃整次连接。
public enum EasyConnCapture {
    public static let command: UInt32 = 0x0010

    public struct Config: Equatable, Sendable {
        public let width: Int
        public let height: Int
        /// 车机要求的帧率；0 = 按需拉帧（不限定）。
        public let fps: Int
        public let encoder: Int  // 2 = H.264
        /// 车机给的码率提示（bit/s）。
        public let quality: Int
        public let capScreenMode: Int
        public let touchMode: Int
        public let orientation: Int
        public let supportExtendedProtocol: Int

        public init(
            width: Int, height: Int, fps: Int = 0, encoder: Int = 2, quality: Int = 0x40_0000,
            capScreenMode: Int = 0, touchMode: Int = 1, orientation: Int = 0,
            supportExtendedProtocol: Int = 0
        ) {
            self.width = width
            self.height = height
            self.fps = fps
            self.encoder = encoder
            self.quality = quality
            self.capScreenMode = capScreenMode
            self.touchMode = touchMode
            self.orientation = orientation
            self.supportExtendedProtocol = supportExtendedProtocol
        }
    }

    /// 解析普通视频配置（≥32 字节，多出的是 HUID）。
    public static func parse(_ body: Data) throws -> Config {
        guard body.count >= 32 else {
            throw ProtocolError.malformed("视频配置至少 32 字节，实际 \(body.count)")
        }
        let width = Int(EasyConnFraming.readLE(body, 0, 2))
        let height = Int(EasyConnFraming.readLE(body, 2, 2))
        let encoder = Int(EasyConnFraming.readLE(body, 8))

        // 太小的尺寸出不了画，拒绝。太大的不拒绝：应答时按 `maximumStreamDimension` 等比缩小
        // （见 `streamSize`），由车机放大铺回屏区——比让握手干等到超时强。
        guard width >= 16, height >= 16 else {
            throw ProtocolError.malformed("视频尺寸不支持：\(width)×\(height)")
        }
        guard encoder == 2 else { throw ProtocolError.malformed("仅支持 H.264，encoder=\(encoder)") }

        return Config(
            width: width, height: height,
            fps: Int(EasyConnFraming.readLE(body, 4)),
            encoder: encoder,
            quality: Int(EasyConnFraming.readLE(body, 20)),
            capScreenMode: Int(EasyConnFraming.readLE(body, 24, 1)),
            touchMode: Int(EasyConnFraming.readLE(body, 25, 1)),
            orientation: Int(EasyConnFraming.readLE(body, 26, 1)),
            supportExtendedProtocol: Int(EasyConnFraming.readLE(body, 29, 1)))
    }

    /// 编码 32 字节视频配置（仿真车机与测试共用，布局只此一处）。
    public static func encode(_ config: Config) -> Data {
        var body = Data(count: 32)
        func put(_ value: Int, _ offset: Int, _ count: Int) {
            let bytes = EasyConnFraming.le(UInt32(truncatingIfNeeded: value), count)
            body.replaceSubrange(offset..<(offset + count), with: bytes)
        }
        put(config.width, 0, 2)
        put(config.height, 2, 2)
        put(config.fps, 4, 4)
        put(config.encoder, 8, 4)
        put(config.encoder, 12, 4)
        put(config.quality, 20, 4)
        put(config.capScreenMode, 24, 1)
        put(config.touchMode, 25, 1)
        put(config.orientation, 26, 1)
        put(config.supportExtendedProtocol, 29, 1)
        return body
    }

    /// 协商回复：encoder(4) + width(2) + height(2)，对方有扩展能力则追加一个 0。
    /// 车机将回复的 `body[4..6)` / `[6..8)` 作为手机实际码流尺寸。
    public static func reply(_ config: Config, width: Int, height: Int) -> Data {
        var result =
            EasyConnFraming.le(UInt32(config.encoder)) + EasyConnFraming.le(UInt32(width), 2)
            + EasyConnFraming.le(UInt32(height), 2)
        if config.supportExtendedProtocol != 0 { result.append(0) }
        return result
    }

    // MARK: - 码流尺寸与车机视图

    /// 手机应答（并据此出图）的码流尺寸：车机请求尺寸**向下取到 16 的倍数**。
    ///
    /// 车机对 iPhone 的首帧做一道硬校验（见 `EasyConnFirstFrameCheck`）：SPS 的宏块数×16
    /// 必须等于应答的宽高，否则丢弃全部帧。H.264 的编码尺寸必然是 16 的倍数，所以只有应答
    /// 宏块对齐的尺寸、并让源按同样尺寸出图，校验才可能通过。
    /// 向下取整还保住清晰度：车机把视图等比放进屏区（见 `viewSize`），屏区只要有一边本就是
    /// 16 的倍数，缩放比恰为 1——画面逐像素上屏，另一边留不足 16 像素的黑边；向上取整则
    /// 必然被缩小重采样，文字发虚。
    ///
    /// 请求的宽或高超过 `maximumDimension` 时不按原样应答：先等比缩小到长边不超过它，再向下取整。
    /// 车机会把应答的画面等比放大铺回屏区（见 `viewSize`），触控仍按那个视图换算。
    public static func streamSize(
        requestedWidth: Int, requestedHeight: Int, maximumDimension: Int = maximumStreamDimension
    ) -> (width: Int, height: Int) {
        var (width, height) = (requestedWidth, requestedHeight)
        let longest = max(width, height)
        if longest > maximumDimension, maximumDimension > 0 {
            // 用整数算：长边正好落在上限上。用小数乘回去的话，长边会差一点点、被向下对齐多削掉 16 个像素
            // （4032 按 3840 的上限缩，会成 3824）。
            width = width * maximumDimension / longest
            height = height * maximumDimension / longest
        }
        return (max(16, width & ~15), max(16, height & ~15))
    }

    /// 应答尺寸的上限：车机要的宽或高超过它，就不照单全收。
    ///
    /// 3840，和车载界面那一头报给手机的屏幕尺寸上限是同一个数（`CarPlayReceiverInfo.maxDisplaySide`）。内容源
    /// 现在只有它：这里答应车机的尺寸它出不出得来，要看它的上限。原来这里是 4096，两处不一样——遇到比
    /// 3840 宽的屏区（已知的整屏是 4032×756），这里答应 4032、内容源只出得了 3840，车机拿答应的尺寸核首帧，
    /// 对不上就一直黑着。统一之后那种屏区按 3840×720 出、车机等比放大 5% 铺回去（会发虚，但有画面）。
    /// 不超上限的宽屏（如 1904×672）不受影响。
    ///
    /// 那一头另有两条这里没管的：面积不超过 3840×2160、每边不小于 320。没见过会碰到它们的车机屏区。
    public static let maximumStreamDimension = 3840

    /// 车机镜像视图的像素尺寸——**车机回传的触控坐标就落在这个空间里**。
    ///
    /// 视图布局规则：把应答的码流尺寸等比放进屏区（= 请求尺寸），
    /// 居中，触控坐标是减去留边偏移后的视图像素。屏区宽高比与码流不同时，视图尺寸既不等于
    /// 请求值也不等于应答值，必须按同一算法算出来才能把触点映射准。
    /// 运算用单精度并截断取整，与实测真车机算出的视图尺寸一致。
    public static func viewSize(
        requestedWidth: Int, requestedHeight: Int, streamWidth: Int, streamHeight: Int
    ) -> (width: Int, height: Int) {
        guard streamWidth > 0, streamHeight > 0 else { return (requestedWidth, requestedHeight) }
        let ratioWidth = Float(requestedWidth) / Float(streamWidth)
        let ratioHeight = Float(requestedHeight) / Float(streamHeight)
        if ratioWidth >= ratioHeight {
            return (Int(ratioHeight * Float(streamWidth)), requestedHeight)
        }
        return (requestedWidth, Int(ratioWidth * Float(streamHeight)))
    }

    /// 镜像视图在屏区里的留边偏移（`offsetX` / `offsetY`），与 `viewSize` 同源：
    /// 视图居中，留边的那个方向是「（屏区 − 视图）整除 2」，另一个方向是 0，都不小于 0。
    ///
    /// 用处：实测车机回传触控时，线上坐标在视图内坐标的基础上少了一个留边偏移，
    /// 最左（上）几列可能为负，接收方要把它加回来，见 `EasyConnTouch.inputEvent`。
    ///
    /// 依据：两个方向都在真接收端上实测过。横向：请求 1908、应答 1904 时偏移 2，线上 x = 视图内 x − 2；
    /// 请求 2348、应答 2336 时偏移 6。纵向：竖屏请求 720×1284、应答 720×1280 时偏移 2，
    /// 线上 y = 视图内 y − 2。加回去之后发送端报的位置与手指所在的行列逐一对上。
    public static func viewOffset(
        requestedWidth: Int, requestedHeight: Int, streamWidth: Int, streamHeight: Int
    ) -> (x: Int, y: Int) {
        let view = viewSize(
            requestedWidth: requestedWidth, requestedHeight: requestedHeight,
            streamWidth: streamWidth, streamHeight: streamHeight)
        return (max(0, (requestedWidth - view.width) / 2), max(0, (requestedHeight - view.height) / 2))
    }
}
