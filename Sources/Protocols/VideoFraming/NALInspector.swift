import CastLinkCore
import Foundation

/// 一个访问单元里 NAL 的归类结果（H.264 / HEVC 通用）。
public struct AccessUnitSummary: Equatable, Sendable {
    /// 参数集 NAL（H.264：SPS/PPS；HEVC：VPS/SPS/PPS），按出现顺序，不含起始码。
    public var parameterSets: [Data] = []
    /// 其余 NAL（切片、SEI、AUD…），按出现顺序，不含起始码。
    public var others: [Data] = []
    /// 含编码切片（VCL）。只有参数集的「帧」为 false。
    public var hasVCL = false
    /// 含随机接入点切片：H.264 IDR(5)；HEVC IRAP(16...21)。全新解码器只能从这里起解。
    public var isRandomAccess = false

    public init() {}
}

/// 按编码标准给 NAL 归类（纯函数）。
/// - H.264（§7.4.1 表 7-1）：1–5 为 VCL，5 = IDR，7 = SPS，8 = PPS。
/// - HEVC（§7.4.2 表 7-1）：类型 = `(首字节 >> 1) & 0x3F`；0–31 为 VCL，16–21 = IRAP，
///   32/33/34 = VPS/SPS/PPS。
public enum NALInspector {
    /// 参数集在规范顺序里的名次（越小越靠前）；不是参数集返回 nil。
    public static func parameterSetRank(_ nal: Data, codec: VideoCodec) -> Int? {
        guard let first = nal.first else { return nil }
        switch codec {
        case .h264:
            switch first & 0x1F {
            case 7: return 0
            case 8: return 1
            default: return nil
            }
        case .h265:
            switch (first >> 1) & 0x3F {
            case 32: return 0
            case 33: return 1
            case 34: return 2
            default: return nil
            }
        }
    }

    /// 一组参数集「够不够起解」所需的名次集合。
    public static func requiredRanks(codec: VideoCodec) -> Set<Int> {
        codec == .h264 ? [0, 1] : [0, 1, 2]
    }

    public static func isVCL(_ nal: Data, codec: VideoCodec) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264: return (1...5).contains(first & 0x1F)
        case .h265: return (first >> 1) & 0x3F <= 31
        }
    }

    public static func isRandomAccess(_ nal: Data, codec: VideoCodec) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264: return first & 0x1F == 5
        case .h265: return (16...21).contains((first >> 1) & 0x3F)
        }
    }

    /// 归类一个 Annex-B 访问单元。非法 Annex-B 抛错。
    public static func summarize(_ annexB: Data, codec: VideoCodec) throws -> AccessUnitSummary {
        var summary = AccessUnitSummary()
        for unit in try AnnexB.units(in: annexB) {
            if parameterSetRank(unit, codec: codec) != nil {
                summary.parameterSets.append(unit)
                continue
            }
            summary.others.append(unit)
            if isVCL(unit, codec: codec) {
                summary.hasVCL = true
                if isRandomAccess(unit, codec: codec) { summary.isRandomAccess = true }
            }
        }
        return summary
    }

    /// 把一组 NAL 重新拼成 Annex-B（统一 4 字节起始码）。
    public static func annexB(_ units: [Data]) -> Data {
        var out = Data()
        for unit in units {
            out.append(contentsOf: AnnexB.startCode)
            out.append(unit)
        }
        return out
    }
}

/// 参数集缓存：记住码流里最近出现的 VPS/SPS/PPS。
///
/// 为什么需要：有的源（如 CarPlay）开流时把配置记录**单独成帧**下发，头一个关键帧不自带参数集是真机记录里
/// 读到的（89/89），按个数推：后来的关键帧自己也不带（不是直接读到的）；
/// 晚加入的解码端（浏览器观众、重连后的车机）若拿到不带参数集的 IDR 起不了解码，得由发送侧把缓存补进去。
///
/// 策略：某一名次（SPS/PPS/…）在一帧里出现，就**整组替换**该名次的缓存——编码器总是成组发全。
public struct ParameterSetCache: Equatable, Sendable {
    public private(set) var codec: VideoCodec?
    private var byRank: [Int: [Data]] = [:]

    public init() {}

    /// 记下一帧里出现的参数集；换了编码标准则清空重来。
    public mutating func observe(_ sets: [Data], codec: VideoCodec) {
        if self.codec != codec {
            self.codec = codec
            byRank = [:]
        }
        var grouped: [Int: [Data]] = [:]
        for unit in sets {
            guard let rank = NALInspector.parameterSetRank(unit, codec: codec) else { continue }
            grouped[rank, default: []].append(unit)
        }
        for (rank, units) in grouped { byRank[rank] = units }
    }

    /// 是否已齐（够一个全新解码器起解）。
    public var isComplete: Bool {
        guard let codec else { return false }
        return NALInspector.requiredRanks(codec: codec).allSatisfy { !(byRank[$0] ?? []).isEmpty }
    }

    /// 规范顺序（VPS → SPS → PPS）的全部缓存参数集。
    public var units: [Data] {
        byRank.keys.sorted().flatMap { byRank[$0] ?? [] }
    }

    /// 给定的一组参数集自身是否已齐。
    public static func isComplete(_ sets: [Data], codec: VideoCodec) -> Bool {
        let present = Set(sets.compactMap { NALInspector.parameterSetRank($0, codec: codec) })
        return NALInspector.requiredRanks(codec: codec).isSubset(of: present)
    }
}
