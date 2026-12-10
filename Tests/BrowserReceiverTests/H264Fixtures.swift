import CastLinkCore
import Foundation

/// 测试用 H.264 素材。SPS/PPS 是 x264 真实产出（`avcC` 期望值取自 ffmpeg 复用同一码流的结果）；
/// 切片只取真实的 NAL 头，负载是占位字节——这些单测只验证打包，不解码。
/// 解码正确性由 `Tools/browser-e2e`（ffprobe + 真浏览器）验证。
enum H264Fixtures {
    static let startCode = Data([0, 0, 0, 1])

    /// 64x48 Constrained Baseline，level 1.0。
    static let sps64x48 = hex("6742c00ad9047b0110000003001000000303c0f1226480")
    static let pps64x48 = hex("68cb83cb20")
    /// ffmpeg 对上面这组参数集写出的 AVCDecoderConfigurationRecord。
    static let avcC64x48 = hex(
        "0142c00affe100176742c00ad9047b0110000003001000000303c0f122648001000568cb83cb20")

    /// 1280x720 High，level 3.1。
    static let sps720pHigh = hex("6764001facb200a00b760220000003002000000781e30649")
    static let pps720pHigh = hex("68ebc3cb22c0")
    /// High 档的配置记录在 PPS 之后多 4 字节：色度格式、亮度/色度位深、SPS 扩展数。
    static let avcC720pHigh = hex(
        "0164001fffe100186764001facb200a00b760220000003002000000781e3064901000668ebc3cb22c0fdf8f800")

    /// 320x240 High 4:2:2。
    static let sps422 = hex("677a000dbcb20283f60220000003002000000781e28549")
    static let avcC422 = hex(
        "017a000dffe10017677a000dbcb20283f60220000003002000000781e2854901000668ebc3cb22c0fef8f800")

    static let sei = Data([0x06, 0x05, 0x01, 0xAA, 0x80])
    static let aud = Data([0x09, 0xF0])
    static let idr = Data([0x65, 0x88, 0x84, 0x21, 0xA0])
    static let delta = Data([0x41, 0x9A, 0x38, 0x11])
    static let delta2 = Data([0x41, 0x9A, 0x42, 0x33, 0x44])

    /// 真手机车载界面码流里的参数集（1920×1080 High 4.2）和三种切片头。切片只留到
    /// 片头里量化参数那一项为止，后面的位清零了，不带画面。量化参数（QP）：关键帧 28（录到的 22 个关键帧都是
    /// 它）；画面静下来、压到最细的 P 片 10；关键帧后面那几帧的 P 片 36。
    static let spsPhone = hex("2764002aac1314501e0089f966e021a0c0da08846580")
    static let ppsPhone = hex("28ee3cb0")
    static let idrPhoneQP28 = hex("25b800400090")
    static let deltaPhoneQP10 = hex("21e13e0ae2529f8210")
    static let deltaPhoneQP36 = hex("21e01e01010a00")
    /// 用的是一份没见过的参数集（号 1）的 P 片：量化参数读不出来。
    static let deltaUnreadable = Data([0x41, 0x99, 0x00, 0x11])

    static func annexB(_ units: [Data]) -> Data {
        units.reduce(Data()) { $0 + startCode + $1 }
    }

    /// 真手机那种关键帧：参数集 + QP 28 的关键片。
    static var keyframePhone: Data { annexB([spsPhone, ppsPhone, idrPhoneQP28]) }

    /// 自带参数集的关键帧（x264 的典型形态）。
    static var keyframe64x48: Data { annexB([sps64x48, pps64x48, idr]) }
    static var keyframe720p: Data { annexB([sps720pHigh, pps720pHigh, idr]) }

    static func video(_ annexB: Data, keyframe: Bool, pts: Int64 = 0, codec: VideoCodec = .h264) -> MediaFrame
    {
        .video(VideoFrame(codec: codec, annexB: annexB, ptsNanos: pts, keyframe: keyframe))
    }

    static func hex(_ text: String) -> Data {
        var out = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            out.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return out
    }
}

/// ISO BMFF 盒遍历（测试用）：只认本复用器会写的容器盒。
struct Mp4Box {
    let type: String
    /// 盒负载（不含 8 字节头）。
    let payload: Data
    /// 盒在所属缓冲区里的起点偏移与总长。
    let offset: Int
    let size: Int

    static let containers: Set<String> = [
        "moov", "trak", "mdia", "minf", "stbl", "mvex", "moof", "traf", "dinf",
    ]

    /// 顺序解出一层盒；任何大小不自洽返回 nil。
    static func parse(_ data: Data) -> [Mp4Box]? {
        var boxes: [Mp4Box] = []
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            guard offset + 8 <= bytes.count else { return nil }
            let size = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            guard size >= 8, offset + size <= bytes.count else { return nil }
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            boxes.append(
                Mp4Box(
                    type: type, payload: Data(bytes[(offset + 8)..<(offset + size)]), offset: offset,
                    size: size))
            offset += size
        }
        return boxes
    }

    var children: [Mp4Box] { Mp4Box.containers.contains(type) ? (Mp4Box.parse(payload) ?? []) : [] }

    /// 按路径找后代盒，如 `["traf", "trun"]`。
    func find(_ path: [String]) -> Mp4Box? {
        guard let first = path.first else { return self }
        guard let child = children.first(where: { $0.type == first }) else { return nil }
        return child.find(Array(path.dropFirst()))
    }

    /// 负载里某偏移处的大端无符号整数。
    func uint(at offset: Int, bytes: Int) -> UInt64 {
        payload.dropFirst(offset).prefix(bytes).reduce(0) { ($0 << 8) | UInt64($1) }
    }
}
