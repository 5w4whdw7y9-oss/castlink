#if canImport(CoreVideo)
import CoreVideo
import Foundation

/// 造测试用的像素缓冲，以及逐像素读回来。
enum PixelBufferFixtures {
    /// 纯色画面。BGRA 四个通道都填 `shade`；双平面 4:2:0 的亮度填 `shade`、色度填中性灰。
    static func solid(width: Int, height: Int, format: OSType, shade: UInt8) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, format, attributes, &created) == kCVReturnSuccess,
            let buffer = created
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if CVPixelBufferIsPlanar(buffer) {
            for (plane, value) in [(0, Int32(shade)), (1, Int32(0x80))] {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
                memset(
                    base, value,
                    CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                        * CVPixelBufferGetHeightOfPlane(buffer, plane))
            }
        } else if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, Int32(shade), CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
        }
        return buffer
    }

    /// 第 `plane` 个平面里，每个像素的第一个字节等于 `value` 的位置（x, y）。非平面格式传 nil。
    static func positions(of value: UInt8, in buffer: CVPixelBuffer, plane: Int?, bytesPerPixel: Int)
        -> [[Int]]
    {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base: UnsafeMutableRawPointer?
        let rowBytes: Int
        let width: Int
        let height: Int
        if let plane {
            base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)
            rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            width = CVPixelBufferGetWidthOfPlane(buffer, plane)
            height = CVPixelBufferGetHeightOfPlane(buffer, plane)
        } else {
            base = CVPixelBufferGetBaseAddress(buffer)
            rowBytes = CVPixelBufferGetBytesPerRow(buffer)
            width = CVPixelBufferGetWidth(buffer)
            height = CVPixelBufferGetHeight(buffer)
        }
        guard let base else { return [] }
        var found: [[Int]] = []
        for y in 0..<height {
            for x in 0..<width
            where base.load(fromByteOffset: y * rowBytes + x * bytesPerPixel, as: UInt8.self) == value {
                found.append([x, y])
            }
        }
        return found
    }

    /// 色度平面逐行的 (Cb, Cr) 对。
    static func chromaRows(_ buffer: CVPixelBuffer) -> [[[UInt8]]] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return [] }
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        return (0..<CVPixelBufferGetHeightOfPlane(buffer, 1)).map { y in
            (0..<CVPixelBufferGetWidthOfPlane(buffer, 1)).map { x in
                [
                    base.load(fromByteOffset: y * rowBytes + x * 2, as: UInt8.self),
                    base.load(fromByteOffset: y * rowBytes + x * 2 + 1, as: UInt8.self),
                ]
            }
        }
    }

    /// 画面里全部有效字节（各平面逐行，不含行尾的填充），用来整幅比较两块缓冲。
    static func contents(_ buffer: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var bytes: [UInt8] = []
        func append(_ base: UnsafeMutableRawPointer?, rowBytes: Int, rowLength: Int, rows: Int) {
            guard let base else { return }
            for y in 0..<rows {
                bytes.append(
                    contentsOf: UnsafeRawBufferPointer(start: base + y * rowBytes, count: rowLength))
            }
        }
        if CVPixelBufferIsPlanar(buffer) {
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                // 双平面 4:2:0 的色度平面每个像素两个字节。
                let bytesPerPixel = plane == 0 ? 1 : 2
                append(
                    CVPixelBufferGetBaseAddressOfPlane(buffer, plane),
                    rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, plane),
                    rowLength: CVPixelBufferGetWidthOfPlane(buffer, plane) * bytesPerPixel,
                    rows: CVPixelBufferGetHeightOfPlane(buffer, plane))
            }
        } else {
            append(
                CVPixelBufferGetBaseAddress(buffer), rowBytes: CVPixelBufferGetBytesPerRow(buffer),
                rowLength: CVPixelBufferGetWidth(buffer) * 4, rows: CVPixelBufferGetHeight(buffer))
        }
        return bytes
    }

    /// 每个有效字节都不一样的画面（按位置与 `seed` 算），转错一个像素都能看出来。
    static func patterned(width: Int, height: Int, format: OSType, seed: Int) -> CVPixelBuffer? {
        guard let buffer = solid(width: width, height: height, format: format, shade: 0) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        func fill(_ base: UnsafeMutableRawPointer?, rowBytes: Int, rowLength: Int, rows: Int, salt: Int) {
            guard let base else { return }
            for y in 0..<rows {
                for x in 0..<rowLength {
                    let value = UInt8(truncatingIfNeeded: (x * 7 + y * 31 + seed * 13 + salt) % 251)
                    base.storeBytes(of: value, toByteOffset: y * rowBytes + x, as: UInt8.self)
                }
            }
        }
        if CVPixelBufferIsPlanar(buffer) {
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                fill(
                    CVPixelBufferGetBaseAddressOfPlane(buffer, plane),
                    rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, plane),
                    rowLength: CVPixelBufferGetWidthOfPlane(buffer, plane) * (plane == 0 ? 1 : 2),
                    rows: CVPixelBufferGetHeightOfPlane(buffer, plane), salt: plane * 97)
            }
        } else {
            fill(
                CVPixelBufferGetBaseAddress(buffer), rowBytes: CVPixelBufferGetBytesPerRow(buffer),
                rowLength: CVPixelBufferGetWidth(buffer) * 4, rows: CVPixelBufferGetHeight(buffer), salt: 0)
        }
        return buffer
    }

    /// 四个象限各一种亮度的画面（左上、右上、左下、右下）。BGRA 的三个颜色通道都填这个值。
    static func quadrants(width: Int, height: Int, format: OSType, shades: [UInt8]) -> CVPixelBuffer? {
        guard let buffer = solid(width: width, height: height, format: format, shade: 0) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let planar = CVPixelBufferIsPlanar(buffer)
        guard
            let base = planar
                ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
        else { return nil }
        let rowBytes =
            planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        let bytesPerPixel = planar ? 1 : 4
        for y in 0..<height {
            let row = base + y * rowBytes
            let left = shades[y < height / 2 ? 0 : 2]
            let right = shades[y < height / 2 ? 1 : 3]
            memset(row, Int32(left), (width / 2) * bytesPerPixel)
            memset(row + (width / 2) * bytesPerPixel, Int32(right), (width - width / 2) * bytesPerPixel)
        }
        return buffer
    }

    /// 画面里一块区域（默认整幅）的四个象限正中各取一个 8×8 小块的平均亮度（左上、右上、左下、右下）。
    /// BGRA 取第一个通道。
    static func quadrantShades(
        _ buffer: CVPixelBuffer, x: Int = 0, y: Int = 0, width: Int? = nil, height: Int? = nil
    ) -> [Int] {
        let width = width ?? CVPixelBufferGetWidth(buffer)
        let height = height ?? CVPixelBufferGetHeight(buffer)
        return [(1, 1), (3, 1), (1, 3), (3, 3)].map { (qx, qy) -> Int in
            var sum = 0
            for dy in 0..<8 {
                for dx in 0..<8 {
                    sum += luma(buffer, x: x + width * qx / 4 - 4 + dx, y: y + height * qy / 4 - 4 + dy)
                }
            }
            return sum / 64
        }
    }

    /// 一个像素的亮度。BGRA 取第一个通道。
    static func luma(_ buffer: CVPixelBuffer, x: Int, y: Int) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let planar = CVPixelBufferIsPlanar(buffer)
        guard
            let base = planar
                ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
        else { return -1 }
        let rowBytes =
            planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        return Int(base.load(fromByteOffset: y * rowBytes + x * (planar ? 1 : 4), as: UInt8.self))
    }

    /// 纯色的 BGRA 画面。
    static func solidBGRA(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) -> CVPixelBuffer? {
        guard let buffer = solid(width: width, height: height, format: kCVPixelFormatType_32BGRA, shade: 0)
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var pixel: [UInt8] = [blue, green, red, 255]
        for y in 0..<height {
            memset_pattern4(base + y * rowBytes, &pixel, width * 4)
        }
        return buffer
    }

    /// 纯色的双平面 4:2:0 画面，直接给亮度与两个色度的数值。
    static func solidYCbCr(width: Int, height: Int, format: OSType, luma: UInt8, cb: UInt8, cr: UInt8)
        -> CVPixelBuffer?
    {
        guard let buffer = solid(width: width, height: height, format: format, shade: luma) else {
            return nil
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        var pair: [UInt8] = [cb, cr, cb, cr]
        for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) {
            memset_pattern4(base + y * rowBytes, &pair, CVPixelBufferGetWidthOfPlane(buffer, 1) * 2)
        }
        return buffer
    }

    /// 双平面 4:2:0 画面里一个点的（亮度，Cb，Cr）。
    static func yCbCr(_ buffer: CVPixelBuffer, x: Int, y: Int) -> [Int] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) == 2,
            let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
            let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)
        else { return [] }
        let offset = (y / 2) * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + (x / 2) * 2
        return [
            Int(
                luma.load(
                    fromByteOffset: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x, as: UInt8.self)),
            Int(chroma.load(fromByteOffset: offset, as: UInt8.self)),
            Int(chroma.load(fromByteOffset: offset + 1, as: UInt8.self)),
        ]
    }

    /// 往第 `plane` 个平面（非平面格式传 nil）的开头写几个字节。
    static func write(_ bytes: [UInt8], to buffer: CVPixelBuffer, plane: Int?) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base =
            plane.map { CVPixelBufferGetBaseAddressOfPlane(buffer, $0) }
            ?? CVPixelBufferGetBaseAddress(buffer)
        guard let base else { return }
        for (offset, byte) in bytes.enumerated() {
            base.storeBytes(of: byte, toByteOffset: offset, as: UInt8.self)
        }
    }
}
#endif
