import Foundation

/// 画面尺寸的换算。
public enum VideoGeometry {
    /// 把 `width × height` 等比缩进 `maxWidth × maxHeight` 的框里；已经在框内就原样返回。
    /// 结果取偶数——编码器要求宽高为偶数。
    public static func fit(width: Int, height: Int, maxWidth: Int, maxHeight: Int) -> (
        width: Int, height: Int
    ) {
        guard width > 0, height > 0, maxWidth > 0, maxHeight > 0, width > maxWidth || height > maxHeight
        else {
            return (width, height)
        }
        // 用整数交叉相乘比较两个缩放比，避免浮点舍入把结果顶出框外。
        let limitedByWidth = maxWidth * height <= maxHeight * width
        let scaled =
            limitedByWidth
            ? (maxWidth, height * maxWidth / width)
            : (width * maxHeight / height, maxHeight)
        return (max(2, scaled.0 / 2 * 2), max(2, scaled.1 / 2 * 2))
    }
}

/// 画面尺寸由自己决定的接收端：可以按上限把画面缩小。
///
/// CarLife（手机告诉车机自己出多大的画面）与浏览器接收页（网页收什么尺寸都能播）属于这一类。
/// 亿连不是：尺寸由车机在协商时指定，码流尺寸必须与之相等，否则首帧校验就拒收，所以它不实现这个协议。
public protocol ResolutionLimitable: ProjectionSink {
    /// 一个画面不超过 `maxWidth × maxHeight` 的同类接收端：等比缩小、宽高取偶数，本来就不超过时尺寸不变。
    /// 除了尺寸，其余（发现、端口、内部共享的状态）都与原来的是同一份。
    func limitingResolution(maxWidth: Int, maxHeight: Int) -> any ProjectionSink
}

/// 画面尺寸可由上层指定的接收端（车机浏览器跟屏出流时，按该听的那位观众窗口屏幕像素经规整后出流）。
///
/// 上层在知道该是多大之后（观众报了自己的屏幕、上层按内容源画得了的像素规整过）拿它造一份「从这个像素起步」
/// 的接收端，下一条会话直接按它谈——不然每条新会话都从配置的默认尺寸起步，观众连上来又要换一次。
public protocol PictureSizeAdoptable: ProjectionSink {
    /// 一个从 `width × height` 起步的同类接收端：下一条会话谈成的画面就是这个像素。和 `limitingResolution`
    /// 不同：那个是等比缩进框里，这个不改比例、给多少是多少。除了尺寸，其余（发现、端口、内部共享的状态）
    /// 都与原来的是同一份。
    ///
    /// 用不上的时候返回自己，等于没指定：宽或高不是正的偶数、超过它自己的上限（先按「分辨率上限」收紧、
    /// 再调这个）、它现在不是跟着观众定尺寸的（尺寸固定的配置——那时没有人会来纠正一个过时的像素）。
    func adoptingPictureSize(width: Int, height: Int) -> any ProjectionSink
}

extension SinkCapabilities {
    /// 最大宽高等比缩进框里之后的能力，其余不变。
    public func limitingResolution(maxWidth: Int, maxHeight: Int) -> SinkCapabilities {
        let size = VideoGeometry.fit(
            width: self.maxWidth, height: self.maxHeight, maxWidth: maxWidth, maxHeight: maxHeight)
        return SinkCapabilities(
            codecs: codecs, maxWidth: size.width, maxHeight: size.height, maxFPS: maxFPS,
            wantsAudio: wantsAudio,
            sendsInput: sendsInput)
    }
}

extension NegotiatedFormat {
    /// 宽高等比缩进框里之后的格式，其余不变。
    public func limitingResolution(maxWidth: Int, maxHeight: Int) -> NegotiatedFormat {
        let size = VideoGeometry.fit(width: width, height: height, maxWidth: maxWidth, maxHeight: maxHeight)
        return NegotiatedFormat(
            width: size.width, height: size.height, fps: fps, videoCodec: videoCodec, hasAudio: hasAudio)
    }
}
