#if canImport(CoreVideo)
import CastLinkPorts
import CoreVideo
import Foundation

/// 调试用的测试画面，画在像素缓冲里（BGRA）：上面四分之三是八条彩条，下面四分之一是十六级灰阶，
/// 一根白色竖条（黑边）每帧向右走一点，四个角各有一个颜色不同的小方块。
///
/// 看它能看出：有没有画面、在不在动（竖条走不走、卡不卡）、颜色对不对（彩条的先后是白、黄、青、绿、品红、
/// 红、蓝、黑）、有没有被裁掉或者左右上下颠倒（四个角：左上红、右上绿、左下蓝、右下黄）。
/// 给 `TestPictureSource` 当画画的人用。
public enum TestPicture {
    /// 画第 `index` 帧，`width × height` 像素。建不出像素缓冲返回 nil。
    public static func frame(width: Int, height: Int, index: Int, ptsNanos: Int64) -> RawVideoFrame? {
        guard width >= 16, height >= 16 else { return nil }
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &created)
                == kCVReturnSuccess, let buffer = created
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)

        // 两种行各画一遍（彩条的、灰阶的），走动的竖条直接画在行里，然后整行整行地铺。
        var bars = [UInt32](repeating: 0, count: width)
        var ramp = [UInt32](repeating: 0, count: width)
        for x in 0..<width {
            bars[x] = barColours[min(barColours.count - 1, x * barColours.count / width)]
            let level = UInt32(min(15, x * 16 / width) * 17)
            ramp[x] = pixel(red: level, green: level, blue: level)
        }
        let stripe = movingStripe(width: width, index: index)
        for x in stripe {
            let edge = x == stripe.lowerBound || x == stripe.upperBound - 1
            let colour = edge ? pixel(red: 0, green: 0, blue: 0) : pixel(red: 255, green: 255, blue: 255)
            bars[x] = colour
            ramp[x] = colour
        }
        let split = height * 3 / 4
        bars.withUnsafeBytes { row in
            for y in 0..<split { memcpy(base + y * rowBytes, row.baseAddress, width * 4) }
        }
        ramp.withUnsafeBytes { row in
            for y in split..<height { memcpy(base + y * rowBytes, row.baseAddress, width * 4) }
        }

        let corner = cornerSize(width: width, height: height)
        let corners: [(x: Int, y: Int, colour: UInt32)] = [
            (0, 0, pixel(red: 255, green: 0, blue: 0)),
            (width - corner, 0, pixel(red: 0, green: 255, blue: 0)),
            (0, height - corner, pixel(red: 0, green: 0, blue: 255)),
            (width - corner, height - corner, pixel(red: 255, green: 255, blue: 0)),
        ]
        for square in corners {
            for y in square.y..<(square.y + corner) {
                for x in square.x..<(square.x + corner) {
                    base.storeBytes(of: square.colour, toByteOffset: y * rowBytes + x * 4, as: UInt32.self)
                }
            }
        }
        return RawVideoFrame(
            width: width, height: height, ptsNanos: ptsNanos, rotation: .zero,
            pixels: PixelBufferStorage(buffer))
    }

    /// 第 `index` 帧里那根竖条占的列。每帧走 `width / 120`（至少 2 像素），走到头从左边再来。
    public static func movingStripe(width: Int, index: Int) -> Range<Int> {
        let step = max(2, width / 120)
        let start = (max(0, index) * step) % width
        return start..<min(width, start + max(4, width / 64))
    }

    /// 四个角上小方块的边长。
    public static func cornerSize(width: Int, height: Int) -> Int { max(8, min(width, height) / 12) }

    /// 彩条从左到右：白、黄、青、绿、品红、红、蓝、黑（75% 的那一套太暗，这里用满的）。
    private static let barColours: [UInt32] = [
        pixel(red: 255, green: 255, blue: 255), pixel(red: 255, green: 255, blue: 0),
        pixel(red: 0, green: 255, blue: 255), pixel(red: 0, green: 255, blue: 0),
        pixel(red: 255, green: 0, blue: 255), pixel(red: 255, green: 0, blue: 0),
        pixel(red: 0, green: 0, blue: 255), pixel(red: 0, green: 0, blue: 0),
    ]

    /// BGRA 在内存里的先后是蓝、绿、红、透明度；小端上按 32 位整数写就是下面这样。
    private static func pixel(red: UInt32, green: UInt32, blue: UInt32) -> UInt32 {
        blue | green << 8 | red << 16 | 0xFF << 24
    }
}
#endif
