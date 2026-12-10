import CastLinkCore
import Foundation

/// 亿连「路口放大图 / 车道引导图」（手机→车，导航 HUD 的图形放大）：
/// 路口放大图 `0x203E0`、车道引导图 `0x20440`，二者采用相同的分片载荷结构（图像格式、状态标志与图像字节）。
/// 当前仅暴露发送接口并由仿真/测试覆盖，App 运行时尚未调用、分片标志位尚未在实车上完整验证。
///
/// 线格式：每包 body = `[头字节][图像分片]`，头字节按位拆：
/// - **bit7 = 续帧标志**：`1` 还有后续分片、`0` 末片（末片触发回调交付整图）。
/// - **低 5 位 = 分片序号**（0 起，故一图最多 32 片）。
/// - **bit6 / bit5 = 标志位**，按假设分别对应 `status` 与 `format`（没有在实际报文里验过）。
/// 多包按序重组进缓冲，末片拼出整图。
///
/// `bit6/bit5` 按单比特标志（假设 `bit6→status`、`bit5→format`，真车带更多取值时需按实测调整）编码；
/// 常见情形是整图一包（bit7=0、seq=0），多包重组按同一头字节规则拼接。
///
/// 注：我们见过的一版车机不支持车道引导图（`0x20440`），收到后仅回 `0x20441` 而不展示；路口放大图不受影响。
public enum EasyConnHudPicture {
    public static let junctionCommand = EasyConnCommand.P2C.appHudRoadJunctionPicture  // 0x203E0
    public static let laneCommand = EasyConnCommand.P2C.appHudLaneGuidancePicture  // 0x20440

    /// 图种：路口放大图 / 车道引导图（同结构、不同命令号）。
    public enum Kind: Sendable {
        case junction, lane
        public var command: UInt32 { self == .junction ? junctionCommand : laneCommand }
    }

    /// 放大图信息。
    public struct PictureInfo: Equatable, Sendable {
        /// 图像格式标志（车端单比特，0/1；真车更宽值待核）。
        public var format: Int
        /// 状态标志（车端单比特，0/1）。
        public var status: Int
        /// 图像原始字节（JPEG/PNG）。
        public var data: Data
        public init(format: Int = 0, status: Int = 0, data: Data = Data()) {
            self.format = format
            self.status = status
            self.data = data
        }
    }

    /// 最大分片数（头字节低 5 位 = 序号 0..31）。
    public static let maxFragments = 32

    /// 把一张图分帧成多个包 body（每包 `[头字节][分片]`）。`maxFragmentBytes` 为每片图像字节下限：
    /// 序号仅 5 位（最多 32 片），故对大图**按需放大每片**以容纳整图，绝不截断丢数据。
    public static func fragment(_ info: PictureInfo, maxFragmentBytes: Int = 4096) -> [Data] {
        precondition(maxFragmentBytes > 0, "分片大小须为正")
        // 保证分片数 ≤ maxFragments：每片至少 ceil(总长 / 32)，否则会超出 5 位序号而丢尾部。
        let needed: Int
        if info.data.isEmpty {
            needed = maxFragmentBytes
        } else {
            needed = (info.data.count + maxFragments - 1) / maxFragments
        }
        let size = max(maxFragmentBytes, needed)
        let chunks = Self.split(info.data, size: size)
        // 空图也发一个末片（整图一包、零长）。
        let pieces = chunks.isEmpty ? [Data()] : chunks
        var packets: [Data] = []
        for (index, chunk) in pieces.enumerated() {
            let isLast = index == pieces.count - 1
            let header = Self.header(
                moreFragments: !isLast, status: info.status, format: info.format, seq: index)
            var body = Data([header])
            body.append(chunk)
            packets.append(body)
        }
        return packets
    }

    /// 单包整图的便捷编码（最常见：图不大、一包装下）。
    public static func encodeSingle(_ info: PictureInfo) -> Data {
        var body = Data([Self.header(moreFragments: false, status: info.status, format: info.format, seq: 0)])
        body.append(info.data)
        return body
    }

    private static func header(moreFragments: Bool, status: Int, format: Int, seq: Int) -> UInt8 {
        var h: UInt8 = UInt8(seq & 0x1F)
        if moreFragments { h |= 0x80 }
        if status & 1 == 1 { h |= 0x40 }  // bit6
        if format & 1 == 1 { h |= 0x20 }  // bit5
        return h
    }

    private static func split(_ data: Data, size: Int) -> [Data] {
        guard !data.isEmpty else { return [] }
        var out: [Data] = []
        var i = data.startIndex
        while i < data.endIndex {
            let j = data.index(i, offsetBy: size, limitedBy: data.endIndex) ?? data.endIndex
            out.append(Data(data[i..<j]))
            i = j
        }
        return out
    }

    /// 有状态重组器：逐包喂入，按序拼接并在收到末片后交付整图 `PictureInfo`，否则返回 `nil`。
    public struct Reassembler {
        private var buffer = Data()
        private var expectedSeq = 0
        private var format = 0
        private var status = 0
        private var active = false
        public init() {}

        /// 喂入一个包 body；返回非 nil 表示一整图已重组完成。
        public mutating func feed(_ body: Data) -> PictureInfo? {
            guard let header = body.first else { return nil }
            let seq = Int(header & 0x1F)
            let moreFragments = header & 0x80 != 0
            let statusBit = Int((header & 0x40) >> 6)
            let formatBit = Int((header & 0x20) >> 5)
            let fragment = body.dropFirst()

            if seq == 0 {
                // 新图起始：重置重组态。
                buffer = Data()
                expectedSeq = 0
                active = true
            } else if !active || seq != expectedSeq {
                // 乱序/未起始：丢弃，避免拼出错图（仅按顺序接收连续分片）。
                return nil
            }
            buffer.append(fragment)
            status = statusBit
            format = formatBit
            expectedSeq = seq + 1

            guard !moreFragments else { return nil }  // 还有后续分片，继续等
            active = false
            return PictureInfo(format: format, status: status, data: buffer)
        }
    }
}
