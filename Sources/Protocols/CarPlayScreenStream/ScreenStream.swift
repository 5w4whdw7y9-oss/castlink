// 本文件的一部分代码改写自开源项目 CarWithin（https://github.com/xmz28/CarWithin，对照的提交 cffbf58）的
// `Sources/TDSCarKitCore/ScreenStream.swift`。那个文件的文件头原文（许可标识、出处说明照抄）：
//
//     // SPDX-License-Identifier: GPL-3.0-or-later
//     // AirPlay screen framing adapted from PlayPort ScreenStream.kt.
//
// 改写自上游的文件一览见仓库根目录的 `THIRD_PARTY_NOTICES.md`。

import CarPlayCrypto
import CastLinkCore
import Foundation
import VideoFraming

/// CarPlay/AirPlay 投屏数据流（镜像视频通道）解帧 + 解密纯内核。
///
/// 线上格式（参考 CarWithin/PlayPort 对真机流量的实现）：记录 = 128 字节头 + 载荷；
/// 头部 `[0..4)` 小端载荷长度，`[4]` 记录类型：
/// - 0：加密的视频访问单元。ChaCha20-Poly1305，nonce = 4 个零字节 + 8 字节小端计数器
///   （每条递增），AAD = 整个 128 字节头；明文为 AVCC（4 字节大端 NAL 长度前缀）或已是
///   Annex-B，统一转成 Annex-B 输出。
/// - 1：编解码配置记录（avcC / hvcC，可能包在 MP4 盒子里，也可能是裸记录；
///   iOS 偶发发空配置记录——保持现状继续）。转成 Annex-B 参数集输出并更新 `codec`。
/// - 其它：时间戳/扩展记录，无画面数据，跳过。
///
/// 解密密钥：HKDF-SHA512(配对共享密钥, salt="DataStream-Salt{connectionID}",
/// info="DataStream-Output-Encryption-Key", 32 字节)。
public final class ScreenStream {
    public static let headerSize = 128
    static let maxUnit = 8 * 1024 * 1024

    private let key: Data
    private var buffer = Data()
    private var counter: UInt64 = 0
    private var failed = false

    /// 最近一次配置记录宣布的编解码器；未收到前按 H.264。
    public private(set) var codec: VideoCodec = .h264

    public init(sharedSecret: Data, connectionID: UInt64) {
        key = CarPlayCrypto.hkdfSHA512(
            ikm: sharedSecret,
            salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8),
            count: 32)
    }

    /// 喂入网络字节，返回解出的 Annex-B 访问单元（含配置记录的参数集）。
    /// 任一记录解密/解析失败即永久失效（密钥流错位后无法恢复）。
    public func append(_ bytes: Data) throws -> [Data] {
        guard !failed else { throw ProtocolError.closed }
        do {
            guard buffer.count + bytes.count <= Self.maxUnit + Self.headerSize + 65536 else {
                throw ProtocolError.limitExceeded("投屏缓冲区")
            }
            buffer.append(bytes)
            var result: [Data] = []
            // 用游标推进逐条解析，整段只在最后压实一次——避免旧写法里每条记录都
            // `buffer = Data(buffer.dropFirst(...))` 重分配整段剩余（流式下是 O(n²)）。
            let start = buffer.startIndex
            var cursor = 0
            while buffer.count - cursor >= Self.headerSize {
                let headerAt = start + cursor
                let length = (0..<4).reduce(0) { $0 | (Int(buffer[headerAt + $1]) << ($1 * 8)) }
                guard length <= Self.maxUnit else { throw ProtocolError.limitExceeded("投屏帧") }
                guard buffer.count - cursor >= Self.headerSize + length else { break }
                let bodyAt = headerAt + Self.headerSize
                cursor += Self.headerSize + length
                switch buffer[headerAt + 4] {
                case 0:
                    result.append(try decryptAccessUnit(headerAt: headerAt, length: length))
                case 1:
                    guard length > 0 else { continue }
                    // body 作为 buffer 的切片即可：只在这一步里同步消费，压实发生在整段循环之后。
                    let (codec, annexB) = try Self.configuration(buffer[bodyAt..<(bodyAt + length)])
                    self.codec = codec
                    result.append(annexB)
                default:
                    break
                }
            }
            if cursor > 0 { buffer.removeSubrange(start..<(start + cursor)) }
            return result
        } catch {
            failed = true
            buffer = Data()
            throw error
        }
    }

    /// 解一条加密的画面记录。记录整条都在 `buffer` 里：`headerAt` 起 128 字节是记录头，后面 `length` 字节是
    /// 「密文 + 16 字节校验」。
    private func decryptAccessUnit(headerAt: Data.Index, length: Int) throws -> Data {
        guard length >= 16, counter < UInt64.max else {
            throw ProtocolError.malformed("加密视频帧过短")
        }
        let bodyAt = headerAt + Self.headerSize
        // 整个记录头是附加认证数据：拷出来（128 字节），因为下面要借记录头的尾巴。
        let header = buffer.subdata(in: headerAt..<bodyAt)
        // 解密库要的输入是连成一块的「随机数 + 密文 + 校验」。密文和校验在缓冲里本来就挨着；随机数（4 个零字节 +
        // 8 字节小端计数器）直接写在密文前面那 12 个字节上——那是记录头的尾巴，记录头已经拷走，这条记录解完整条
        // 都丢（解不开的话整个缓冲作废）。这样不用为了拼这一块把整帧密文再分配、再拷两三遍。
        // 写的时候缓冲上没有别的切片挂着（`header` 是拷出来的），所以是原地写，不会把整个缓冲拷一遍。
        let nonceAt = bodyAt - 12
        var value = counter
        for offset in 0..<12 {
            if offset < 4 {
                buffer[nonceAt + offset] = 0
            } else {
                buffer[nonceAt + offset] = UInt8(truncatingIfNeeded: value)
                value >>= 8
            }
        }
        var plain = try CarPlayCrypto.chachaPolyOpen(
            key: key, combined: buffer[nonceAt..<(bodyAt + length)], aad: header)
        counter += 1
        // 解出来的这一块只有这里拿着：就地把长度前缀换成起始码，不再为换个前缀把整帧拷一遍。
        try Self.makeAnnexB(&plain)
        return plain
    }

    /// 明文访问单元：已是 Annex-B 则原样校验返回，否则按 AVCC 转 Annex-B。
    static func accessUnitToAnnexB(_ data: Data) throws -> Data {
        var unit = data
        try makeAnnexB(&unit)
        return unit
    }

    /// 明文访问单元就地变成 Annex-B：已是 Annex-B 的只校验结构；否则是长度前缀的 NAL，就地换成起始码。
    private static func makeAnnexB(_ data: inout Data) throws {
        if data.starts(with: [0, 0, 0, 1]) {
            // 只校验结构：用零拷贝的 nalRanges（不像 units 那样把每个 NAL 都复制出来再丢）。
            _ = try AnnexB.nalRanges(in: data)
            return
        }
        try AnnexB.convertAvccToAnnexBInPlace(&data)
    }

    /// 配置记录（avcC/hvcC，允许裸记录或带 MP4 盒子标记）→ (编解码器, Annex-B 参数集)。
    static func configuration(_ body: Data) throws -> (VideoCodec, Data) {
        if let marker = body.range(of: Data("hvcC".utf8)) {
            return (.h265, try hevcParameterSets(Data(body[marker.upperBound...])))
        }
        if let marker = body.range(of: Data("avcC".utf8)) {
            return (.h264, try avcParameterSets(Data(body[marker.upperBound...])))
        }
        // 裸 avcC：8 字节头后紧跟 SPS（NAL 类型 7）。
        let base = body.startIndex
        let looksAVC =
            body.count >= 9 && body[base + 5] & 0x1F >= 1 && body[base + 8] & 0x1F == 7
        if looksAVC { return (.h264, try avcParameterSets(body)) }
        return (.h265, try hevcParameterSets(body))
    }

    // 下面两个比通用的转换多查三样，和参考实现查的一样：缺了它们这条流本来就解不了，当场报错（这条流作废、
    // 诊断里看得见），比交出一个空的或者不全的参数集单元、然后一直黑着强。

    /// avcC → Annex-B 参数集。至少要有一个 SPS 和一个 PPS（按记录里写的个数算）。
    private static func avcParameterSets(_ record: Data) throws -> Data {
        let annexB = try AnnexB.avcConfigToAnnexB(record)
        // 转换成功说明结构是完整的：顺着同样的布局数一遍个数。
        let base = record.startIndex
        let spsCount = Int(record[base + 5] & 0x1F)
        var offset = base + 6
        for _ in 0..<spsCount { offset += 2 + ((Int(record[offset]) << 8) | Int(record[offset + 1])) }
        guard spsCount > 0, record[offset] > 0 else {
            throw ProtocolError.malformed("配置记录里缺 H.264 参数集")
        }
        return annexB
    }

    /// hvcC → Annex-B 参数集。NAL 长度得是 4 字节的（后面的画面按 4 字节长度前缀拆）；VPS、SPS、PPS
    /// 三种数组（类型 32、33、34）都得有内容。
    private static func hevcParameterSets(_ record: Data) throws -> Data {
        let base = record.startIndex
        guard record.count >= 23, record[base + 21] & 0x3 == 0x3 else {
            throw ProtocolError.malformed("不支持的 HEVC 配置记录")
        }
        let annexB = try AnnexB.hvcConfigToAnnexB(record)
        var present = Set<UInt8>()
        var offset = base + 23
        for _ in 0..<Int(record[base + 22]) {
            let type = record[offset] & 0x3F
            let count = (Int(record[offset + 1]) << 8) | Int(record[offset + 2])
            offset += 3
            for _ in 0..<count { offset += 2 + ((Int(record[offset]) << 8) | Int(record[offset + 1])) }
            if count > 0 { present.insert(type) }
        }
        guard present.isSuperset(of: [32, 33, 34]) else {
            throw ProtocolError.malformed("配置记录里缺 H.265 参数集")
        }
        return annexB
    }
}
