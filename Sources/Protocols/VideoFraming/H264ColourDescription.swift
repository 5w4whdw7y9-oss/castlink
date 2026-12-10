import CastLinkCore
import Foundation

/// H.264 序列参数集（SPS）里的颜色说明：VUI 的 `video_signal_type` 一段，写着这条码流的数值范围，
/// 以及亮度 / 色度是按哪套原色、传递特性、矩阵系数算的。
///
/// 为什么要它：码流里不写的话，解码端只能猜。实测（真 Chrome 154，WebCodecs 与 MSE 两条路，三种尺寸）：
/// 没写说明的码流一律按 BT.709 解。而亿连的接收端固定按 BT.601 解、不看说明（测试台实测），所以我们
/// 按 601 编；这样的码流到了浏览器里，纯绿 `[0,255,0]` 显示成 `[0,216,2]`，偏差 39。写上
/// 「原色 1、传递特性 1、矩阵 6」之后偏差是 2。亿连的接收端不认这一段，写了对它没有影响。
///
/// 做的事：
/// - 参数集里完全没有 `video_signal_type`：补上一段，写「视频范围」加三项颜色。
/// - 已经有这一段、只是没写三项颜色：只把三项颜色补进去，**数值范围照它原来写的，不动**——编码器自己写的范围
///   是它看到的输入的实情（实测硬件编码器拿到全范围的画面会写「全范围」），替它改写就成了假话。
/// - 三项颜色已经写着：原样不动。
/// 别的字段一位都不动。给的三项颜色必须是这条码流的实情，由调用方负责。
public enum H264ColourDescription {
    /// 三项颜色的编号（ITU-T H.264 附录 E 的表 E-3、E-4、E-5，与 H.273 相同）。
    public struct Values: Equatable, Sendable {
        public var primaries: UInt8
        public var transfer: UInt8
        public var matrix: UInt8

        public init(primaries: UInt8, transfer: UInt8, matrix: UInt8) {
            self.primaries = primaries
            self.transfer = transfer
            self.matrix = matrix
        }

        /// 手机屏幕的画面按 BT.601 的系数转成 YCbCr：原色和传递特性仍是 BT.709 / sRGB 那一套（都是 1），
        /// 只有矩阵是 601（6，即 SMPTE 170M）。不是三项都写 601。
        public static let bt601Matrix = Values(primaries: 1, transfer: 1, matrix: 6)
        /// 按 BT.709 的系数转的：三项都是 1。
        public static let bt709 = Values(primaries: 1, transfer: 1, matrix: 1)
    }

    /// 参数集里写着的。
    public struct Declared: Equatable, Sendable {
        /// 数值范围：true = 全范围（亮度 0–255），false = 视频范围（16–235）。
        public var fullRange: Bool
        /// 三项颜色；只写了范围、没写颜色时为 nil。
        public var values: Values?
    }

    public enum Outcome: Equatable, Sendable {
        /// 补上了；带着改写后的 SPS（含 NAL 头，不含起始码）。
        case added(Data)
        /// 参数集里本来就写着三项颜色：原样不动。
        case alreadyPresent
    }

    /// 参数集里写着的颜色说明；没有 `video_signal_type` 时返回 nil。解析不了的参数集抛错。
    public static func declared(inSPS nal: Data) throws -> Declared? {
        guard let signal = try layout(of: nal).layout.videoSignal else { return nil }
        return Declared(
            fullRange: signal.fullRange,
            values: signal.colour.map {
                Values(primaries: $0.primaries, transfer: $0.transfer, matrix: $0.matrix)
            })
    }

    /// 补上这三项颜色（参数集里没有视频信号说明时，连同「视频范围」一起写）。
    /// 解析不了的参数集抛错——调用方应当原样放过。
    public static func adding(_ values: Values, toSPS nal: Data) throws -> Outcome {
        guard nal.count >= 4, nal[nal.startIndex] & 0x1F == 7 else {
            throw ProtocolError.malformed("不是 H.264 SPS")
        }
        var reader = RBSPBitReader(nalPayload: nal.dropFirst())
        let layout = try H264ReorderDeclaration.locate(&reader)
        guard layout.videoSignal?.colour == nil else { return .alreadyPresent }
        // 只改结尾合规的参数集（结束位就在语法结束的地方，之后只有 0）：下面要照抄「直到结束位之前」的内容。
        let stopAt = try H264ReorderDeclaration.syntaxEnd(
            &reader, restrictionPresent: layout.restrictionPresent)
        let rbsp = reader.rbsp

        var writer = H264ReorderDeclaration.BitWriter()
        func writeSignal(into writer: inout H264ReorderDeclaration.BitWriter) {
            writer.write(1, bits: 1)  // video_signal_type_present_flag
            writer.write(5, bits: 3)  // video_format：5 = 未指明
            writer.write(0, bits: 1)  // video_full_range_flag：视频范围
            writer.write(1, bits: 1)  // colour_description_present_flag
            writer.write(Int(values.primaries), bits: 8)
            writer.write(Int(values.transfer), bits: 8)
            writer.write(Int(values.matrix), bits: 8)
        }
        if let flagAt = layout.videoSignalFlagAt {
            if layout.videoSignal != nil {
                // 已有视频信号说明、没写三项颜色：格式与范围（标志位后面的 4 位）照抄，
                // 把「有没有三项颜色」那一位置 1，插入三项，其余照抄。
                let colourFlagAt = flagAt + 5
                writer.copy(bits: colourFlagAt, from: rbsp)
                writer.write(1, bits: 1)  // colour_description_present_flag
                writer.write(Int(values.primaries), bits: 8)
                writer.write(Int(values.transfer), bits: 8)
                writer.write(Int(values.matrix), bits: 8)
                writer.copy(bits: (colourFlagAt + 1)..<stopAt, from: rbsp)
            } else {
                // 已有 VUI、没有视频信号说明：标志位之前照抄，写上这一段，标志位之后直到结束位之前照抄。
                writer.copy(bits: flagAt, from: rbsp)
                writeSignal(into: &writer)
                writer.copy(bits: (flagAt + 1)..<stopAt, from: rbsp)
            }
        } else {
            // 没有 VUI：加一个，里面只有这一段。
            writer.copy(bits: layout.insertAt, from: rbsp)
            writer.write(1, bits: 1)  // vui_parameters_present_flag
            writer.write(0, bits: 2)  // aspect_ratio_info_present_flag、overscan_info_present_flag
            writeSignal(into: &writer)
            // chroma_loc、timing、nal_hrd、vcl_hrd、pic_struct、bitstream_restriction：都没有。
            writer.write(0, bits: 6)
        }
        writer.writeTrailingBits()

        var output = Data([nal[nal.startIndex]])
        output.append(contentsOf: H264ReorderDeclaration.escaped(writer.bytes))
        return .added(output)
    }

    private static func layout(of nal: Data) throws -> (
        layout: H264ReorderDeclaration.Layout, rbsp: [UInt8]
    ) {
        guard nal.count >= 4, nal[nal.startIndex] & 0x1F == 7 else {
            throw ProtocolError.malformed("不是 H.264 SPS")
        }
        var reader = RBSPBitReader(nalPayload: nal.dropFirst())
        return (try H264ReorderDeclaration.locate(&reader), reader.rbsp)
    }

}

/// 编码适配器在输出参数集时替码流作的两句声明，合在一处用：「不重排」（`H264ReorderDeclaration`）
/// 与颜色说明（`H264ColourDescription`）。
public enum H264StreamDeclarations {
    /// 给一个 SPS 补上要补的声明。哪一句已经有、或者参数集解析不了，那一句就原样放过；永不抛错，
    /// 不会因为改写不了而不出画。
    ///
    /// - Parameters:
    ///   - noReordering: 编这条码流的编码器确实关掉了帧重排时才能传 true。
    ///   - colour: 码流实际按哪套颜色编的；不知道就传 nil。参数集里没有视频信号说明时，数值范围会写成视频范围，
    ///     所以只有画面确实是视频范围时才能给（编码器自己写了范围的，范围照它的）。
    public static func declaring(
        inSPS nal: Data, noReordering: Bool, colour: H264ColourDescription.Values?
    ) -> Data {
        var sps = nal
        if noReordering,
            case .added(let rewritten)? = try? H264ReorderDeclaration.addingNoReordering(toSPS: sps)
        {
            sps = rewritten
        }
        if let colour, case .added(let rewritten)? = try? H264ColourDescription.adding(colour, toSPS: sps) {
            sps = rewritten
        }
        return sps
    }
}
