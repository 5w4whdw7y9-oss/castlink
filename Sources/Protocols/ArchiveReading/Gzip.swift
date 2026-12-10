/// gzip（RFC 1952）：这里只当 tar 外面那一层。
enum Gzip {
    static func looksLikeGzip(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B
    }

    /// 把整个文件解开接在 `output` 后面，`output` 总长不许超过 `limit`（超了是 `tooLarge`，当场停）。
    ///
    /// 一个 gzip 文件照规矩可以是好几段接起来的，每段各有头尾：一段一段解。段和段之间、最后一段后面
    /// 垫着的 0 字节放过去（有的工具会垫）；别的多余字节不认。
    static func unpack(
        _ bytes: [UInt8], into output: inout [UInt8], limit: Int
    ) throws(ArchiveReader.Failure) {
        var offset = 0
        repeat {
            offset = try member(bytes, at: offset, into: &output, limit: limit)
            while offset < bytes.count, bytes[offset] == 0 { offset += 1 }
        } while offset < bytes.count
    }

    /// 解从 `offset` 开始的一段，返回这一段结束的位置。
    static func member(
        _ bytes: [UInt8], at offset: Int, into output: inout [UInt8], limit: Int
    ) throws(ArchiveReader.Failure) -> Int {
        // 头：两个字节的标记、压缩办法（只有 8 一种）、标志、时刻、两个不用的字节。
        guard offset >= 0, offset <= bytes.count - 10, bytes[offset] == 0x1F, bytes[offset + 1] == 0x8B,
            bytes[offset + 2] == 8
        else { throw .damaged }
        let flags = bytes[offset + 3]
        // 高三位是留着没用的，规定必须是 0。
        guard flags & 0xE0 == 0 else { throw .damaged }
        var at = offset + 10
        if flags & 0x04 != 0 {  // 附加字段：两个字节的长度，然后是内容
            at += 2 + (try bytes.u16(at))
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {  // 原文件名、注释：各以 0 字节收尾
            guard at <= bytes.count, let end = bytes[at...].firstIndex(of: 0) else { throw .damaged }
            at = end + 1
        }
        if flags & 0x02 != 0 {  // 头的校验：前面这些字节的 CRC-32 的低 16 位
            guard at <= bytes.count, try bytes.u16(at) == Int(CRC32.checksum(bytes[offset..<at]) & 0xFFFF)
            else { throw .damaged }
            at += 2
        }
        guard at <= bytes.count else { throw .damaged }

        let start = output.count
        let end: Int
        do throws(Inflate.Failure) {
            end = try Inflate.inflate(bytes, from: at, to: bytes.count, into: &output, limit: limit)
        } catch {
            throw error == .overLimit ? .tooLarge : .damaged
        }
        // 尾：解出来的内容的 CRC-32，和长度（只记低 32 位）。
        let length = output.count - start
        guard try bytes.u32(end) == Int(CRC32.checksum(output[start...])),
            try bytes.u32(end + 4) == length & 0xFFFF_FFFF
        else { throw .damaged }
        return end + 8
    }
}

/// CRC-32（zip、gzip 用的那一种）。
enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        var value: UInt32 = 0xFFFF_FFFF
        for byte in bytes { value = table[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8) }
        return value ^ 0xFFFF_FFFF
    }
}
