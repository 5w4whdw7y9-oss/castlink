import Foundation

/// 首帧 H.264 SPS 尺寸校验：按接收端预期的宏块对齐规则从首帧参数集算出宽高。
///
/// 手机以 iOS 传输类型接入时，我们见过的一版车机在把**第一帧**送进解码器之前，会从首帧 SPS 计算
/// 「宏块数 × 16」的宽高，与手机在 0x11 里应答的宽高比较：
/// - 相等 → 放行，此后不再校验；
/// - 不等 → 丢弃该帧且不清除首帧校验状态，导致后续每一帧都被丢弃、画面一直黑屏。
///
/// 这里按该接收端实际接受的首帧尺寸规则解析（不要改成带裁剪的标准 SPS 解析器）：
/// - 首帧须以 `00 00 00 01` + 1 字节 NAL 头开头，从第 5 字节起解析 SPS 载荷；
/// - 仅按宏块数 × 16 计算编码宽高，不应用 `frame_cropping` 裁剪，因此结果为 16 的倍数；
/// - 按原始载荷直接读宏块宽高（不做防竞争字节反转义；越过末尾后比特按 0 计）。
public enum EasyConnFirstFrameCheck {
    /// 从首帧 SPS 算出的宏块对齐宽高（宏块数 × 16）。首帧短到没有 SPS 载荷时返回 nil。
    public static func codedSize(firstFrame: Data) -> (width: Int, height: Int)? {
        parse(firstFrame)?.size
    }

    /// 同 `codedSize`，但只在宽高两项确实从首个 NAL 单元自己的字节内读出时才返回；
    /// 若尚未读到宽高就已到达第一个 NAL 末尾，则返回 nil。
    ///
    /// 用于本端核对「这一帧的编码尺寸与应答尺寸是否一致」：完整编码器输出的参数集可读出有效尺寸，
    /// 残缺或占位参数集不拿越界补零算出的数下结论。
    public static func codedSizeReadFromStream(firstFrame: Data) -> (width: Int, height: Int)? {
        guard let parsed = parse(firstFrame), !parsed.ranPastParameterSet else { return nil }
        return parsed.size
    }

    private static func parse(
        _ firstFrame: Data
    ) -> (size: (width: Int, height: Int), ranPastParameterSet: Bool)? {
        guard firstFrame.count > 5 else { return nil }
        let payload = firstFrame.dropFirst(5)
        var reader = CarBitReader(payload, firstUnitCount: lengthOfFirstUnit(payload))

        let profile = reader.byte()
        for _ in 0..<6 { _ = reader.bit() }
        _ = reader.bits(2)
        _ = reader.byte()  // level_idc
        _ = reader.ue()  // seq_parameter_set_id
        // High 档（100/110/122/144）在 SPS 中多带 chroma_format_idc、位深与缩放表字段。
        if profile == 100 || profile == 110 || profile == 122 || profile == 144 {
            if reader.ue() == 3 { _ = reader.bit() }
            _ = reader.ue()
            _ = reader.ue()
            _ = reader.bit()
            if reader.bit() == 1 {
                for index in 0..<8 where reader.bit() == 1 {
                    reader.skipScalingList(size: index < 6 ? 16 : 64)
                }
            }
        }
        _ = reader.ue()  // log2_max_frame_num_minus4
        let pictureOrderCountType = reader.ue()
        if pictureOrderCountType == 0 {
            _ = reader.ue()
        } else if pictureOrderCountType == 1 {
            _ = reader.bit()
            _ = reader.se()
            _ = reader.se()
            let cycle = reader.ue()
            for _ in 0..<min(cycle, 256) { _ = reader.se() }
        }
        _ = reader.ue()  // max_num_ref_frames
        _ = reader.bit()  // gaps_in_frame_num_value_allowed_flag
        let widthInMacroblocks = reader.ue()
        let heightInMapUnits = reader.ue()
        return (((widthInMacroblocks + 1) * 16, (heightInMapUnits + 1) * 16), reader.ranPastFirstUnit)
    }

    /// 第一个 NAL 的载荷有多少字节：到下一个起始码（`00 00 01`，前面多的那个 0 也算起始码的）为止；
    /// 后面没有别的 NAL 就是全部。
    private static func lengthOfFirstUnit(_ payload: Data) -> Int {
        let bytes = Array(payload)
        guard bytes.count >= 3 else { return bytes.count }
        for index in 0...(bytes.count - 3)
        where bytes[index] == 0 && bytes[index + 1] == 0 && bytes[index + 2] == 1 {
            return index > 0 && bytes[index - 1] == 0 ? index - 1 : index
        }
        return bytes.count
    }

    /// 车机是否放行这一帧作为首帧。
    public static func accepts(firstFrame: Data, repliedWidth: Int, repliedHeight: Int) -> Bool {
        guard let size = codedSize(firstFrame: firstFrame) else { return false }
        return size.width == repliedWidth && size.height == repliedHeight
    }
}

/// 高位在前的顺序比特读取器，读过末尾后比特按 0 返回。
private struct CarBitReader {
    private let bytes: [UInt8]
    private let firstUnitCount: Int
    private var index = 0
    private var remaining = 8
    /// 是否已读过第一个 NAL 单元的最后一个字节。
    private(set) var ranPastFirstUnit = false

    /// 载荷后面补 4 个零字节，`atEnd` 按补完后的长度判定，使 `ue()` 在残缺载荷末尾继续按 0 读完尾部比特。
    ///
    /// - Parameter firstUnitCount: 开头那个 NAL 占 `data` 的前多少字节。
    init(_ data: Data, firstUnitCount: Int) {
        bytes = Array(data) + [0, 0, 0, 0]
        self.firstUnitCount = firstUnitCount
    }

    private var atEnd: Bool { index >= bytes.count }

    mutating func bit() -> Int {
        remaining -= 1
        if index >= firstUnitCount { ranPastFirstUnit = true }
        let value = atEnd ? 0 : Int(bytes[index] >> UInt8(remaining)) & 1
        if remaining == 0 {
            index += 1
            remaining = 8
        }
        return value
    }

    mutating func bits(_ count: Int) -> Int {
        var value = 0
        for _ in 0..<count { value = (value << 1) | bit() }
        return value
    }

    mutating func byte() -> Int { bits(8) }

    /// Exp-Golomb 无符号：前导零个数封顶 32，防止异常码流拖成长循环。
    mutating func ue() -> Int {
        var zeros = 0
        while bit() == 0, zeros < 32, !atEnd { zeros += 1 }
        return (1 << zeros) - 1 + bits(zeros)
    }

    mutating func se() -> Int {
        let code = ue()
        return code & 1 == 1 ? (code + 1) / 2 : -(code / 2)
    }

    mutating func skipScalingList(size: Int) {
        var last = 8
        var next = 8
        for _ in 0..<size {
            if next != 0 { next = (se() + last + 256) % 256 }
            if next != 0 { last = next }
        }
    }
}
