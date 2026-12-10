import Foundation

/// 用例里现造的「文件内容」：照固定的式子算出来的假字节，样子像（证书链以 DER 序列开头、私钥 97 字节 `04` 开头），
/// 但不是任何真证书、真钥匙。`Tools/reference-vectors/archive_fixtures.py` 里是同样的式子。
enum Fake: String, CaseIterable {
    case chain, cert, key, note, clutter

    var bytes: [UInt8] {
        switch self {
        case .chain:
            let head: [UInt8] = [
                0x30, 0x82, 0x02, 0x54, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02,
            ]
            let phrase = [UInt8]("CastLink test fixture, not a certificate. ".utf8)
            // 下面三样都写成一步一步的循环、每一步标明类型：写成一个长式子的话，Mac 上的编译器可能
            // 报类型推断超时。
            var bytes = head
            for index in 0..<(600 - head.count) {
                let letter: UInt8 = phrase[index % phrase.count]
                let twist = UInt8((index / 97) & 3)
                bytes.append(letter ^ twist)
            }
            return bytes
        case .cert:
            var bytes: [UInt8] = [0x30, 0x82, 0x01, 0x28, 0x30, 0x81]
            for index in 0..<294 {
                let value: Int = index * index + 5 * index + 1
                bytes.append(UInt8(value & 0xFF))
            }
            return bytes
        case .key:
            var bytes: [UInt8] = [0x04]
            for index in 0..<96 {
                let value: Int = index * 37 + 11
                bytes.append(UInt8(value & 0xFF))
            }
            return bytes
        case .note:
            return [UInt8](String(repeating: "this is not a certificate\n", count: 8).utf8)
        case .clutter:
            return [0x00, 0x05, 0x16, 0x07] + [UInt8](repeating: 0, count: 60)
        }
    }

    var data: Data { Data(bytes) }
}

/// 一位一位往外写（deflate 的次序：先写的在字节的低位）。用来手工拼码流。
struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private var filled = 0

    /// 写一个数的低 `count` 位，低位先写。
    mutating func bits(_ value: Int, _ count: Int) {
        for index in 0..<count {
            if filled == 0 { bytes.append(0) }
            if value >> index & 1 == 1 { bytes[bytes.count - 1] |= 1 << UInt8(filled) }
            filled = (filled + 1) % 8
        }
    }

    /// 写一个前缀码：码的高位先写。
    mutating func code(_ value: Int, _ length: Int) {
        for index in stride(from: length - 1, through: 0, by: -1) { bits(value >> index & 1, 1) }
    }

    /// 补 0 到整字节。
    mutating func alignToByte() { filled = 0 }

    mutating func raw(_ more: [UInt8]) {
        alignToByte()
        bytes += more
    }
}

/// 用例这一头的 deflate 写法：只会最简单的两种（不压缩的块、定长码表的块），够拼出各种形状的码流。
enum TestDeflate {
    /// 一串不压缩的块。
    static func stored(_ content: [UInt8], blockSize: Int = 0xFFFF) -> [UInt8] {
        var writer = BitWriter()
        var offset = 0
        repeat {
            let length = min(blockSize, content.count - offset)
            let isLast = offset + length == content.count
            writer.bits(isLast ? 1 : 0, 1)
            writer.bits(0, 2)
            writer.raw([
                UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8(~length >> 8 & 0xFF),
            ])
            writer.raw(Array(content[offset..<(offset + length)]))
            offset += length
        } while offset < content.count
        return writer.bytes
    }

    /// 一个定长码表的块，全用字面（不往回抄）。
    static func fixedLiterals(_ content: [UInt8]) -> [UInt8] {
        var writer = BitWriter()
        writer.bits(1, 1)
        writer.bits(1, 2)
        for byte in content { literal(Int(byte), into: &writer) }
        endOfBlock(into: &writer)
        return writer.bytes
    }

    /// 定长码表里一个字面或长度符号（0…287）的码。
    static func literal(_ symbol: Int, into writer: inout BitWriter) {
        switch symbol {
        case 0...143: writer.code(0x30 + symbol, 8)
        case 144...255: writer.code(0x190 + symbol - 144, 9)
        case 256...279: writer.code(symbol - 256, 7)
        default: writer.code(0xC0 + symbol - 280, 8)
        }
    }

    static func endOfBlock(into writer: inout BitWriter) { literal(256, into: &writer) }

    /// 定长码表里的「往回 `distance` 个字节抄 `length` 个」。
    static func match(length: Int, distance: Int, into writer: inout BitWriter) {
        let lengthIndex = length == 258 ? 28 : lengthBase.lastIndex(where: { $0 <= length }) ?? 0
        literal(257 + lengthIndex, into: &writer)
        writer.bits(length - lengthBase[lengthIndex], lengthExtra[lengthIndex])
        let distanceIndex = distanceBase.lastIndex(where: { $0 <= distance }) ?? 0
        writer.code(distanceIndex, 5)
        writer.bits(distance - distanceBase[distanceIndex], distanceExtra[distanceIndex])
    }

    // RFC 1951 3.2.5 的两张表，用例这一头自己再抄一份（和被测的那一份各写各的）。
    static let lengthBase = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163,
        195, 227, 258,
    ]
    static let lengthExtra = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    static let distanceBase = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049,
        3073, 4097, 6145, 8193, 12289, 16385, 24577,
    ]
    static let distanceExtra = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]
}

/// 用例这一头自己算的 CRC-32（一位一位算，慢，但和被测的查表那一份各写各的）。
func referenceCRC32(_ bytes: [UInt8]) -> UInt32 {
    var value: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
        value ^= UInt32(byte)
        for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ 0xEDB8_8320 : value >> 1 }
    }
    return ~value
}

func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)] }
func le32(_ value: Int) -> [UInt8] { le16(value & 0xFFFF) + le16(value >> 16 & 0xFFFF) }

/// 拼一个 zip。每个条目的每个字段都可以单独写错，用来摆各种坏法。
struct ZipBuilder {
    struct Entry {
        var name: String
        var content: [UInt8]
        /// 0 不压缩，8 deflate。
        var method = 0
        /// 写进包里的那一段（压缩过的）。不给就照 `method` 现做。
        var packed: [UInt8]?
        var flags = 0
        var madeBy = 0x031E  // Unix
        var attributes = 0o100644 << 16
        var checksum: Int?
        var size: Int?
        var packedSize: Int?
        /// 条目自己的头里附加字段的长度（和目录里的那一份各算各的）。
        var localExtra: [UInt8] = []
        var directoryExtra: [UInt8] = []
        var comment: [UInt8] = []
        var startDisk = 0
        /// 条目头里的大小和校验写 0，真的数放在内容后面（流式写出来的包是这样的）。
        var usesDataDescriptor = false
        var headerOffset: Int?

        init(_ name: String, _ content: [UInt8], method: Int = 0) {
            self.name = name
            self.content = content
            self.method = method
        }
    }

    var entries: [Entry] = []
    var comment: [UInt8] = []
    var disk = 0
    var directoryDisk = 0
    var entriesOnThisDisk: Int?
    var totalEntries: Int?
    var directorySize: Int?
    var directoryOffset: Int?
    /// 垫在最前面的字节。
    var prefix: [UInt8] = []
    /// 垫在目录和结束记录之间的字节。
    var beforeEndRecord: [UInt8] = []

    func build() -> Data {
        var out = prefix
        var directory: [UInt8] = []
        for entry in entries {
            let name = [UInt8](entry.name.utf8)
            let packed =
                entry.packed ?? (entry.method == 8 ? TestDeflate.fixedLiterals(entry.content) : entry.content)
            let checksum = entry.checksum ?? Int(referenceCRC32(entry.content))
            let size = entry.size ?? entry.content.count
            let packedSize = entry.packedSize ?? packed.count
            let flags = entry.flags | (entry.usesDataDescriptor ? 0x08 : 0)
            let offset = entry.headerOffset ?? out.count

            out += le32(0x0403_4B50) + le16(20) + le16(flags) + le16(entry.method) + le16(0) + le16(0x21)
            if entry.usesDataDescriptor {
                out += le32(0) + le32(0) + le32(0)
            } else {
                out += le32(checksum) + le32(packedSize) + le32(size)
            }
            out += le16(name.count) + le16(entry.localExtra.count) + name + entry.localExtra + packed
            if entry.usesDataDescriptor {
                out += le32(0x0807_4B50) + le32(checksum) + le32(packedSize) + le32(size)
            }

            directory += le32(0x0201_4B50) + le16(entry.madeBy) + le16(20) + le16(flags) + le16(entry.method)
            directory += le16(0) + le16(0x21) + le32(checksum) + le32(packedSize) + le32(size)
            directory += le16(name.count) + le16(entry.directoryExtra.count) + le16(entry.comment.count)
            directory += le16(entry.startDisk) + le16(0) + le32(entry.attributes) + le32(offset)
            directory += name + entry.directoryExtra + entry.comment
        }
        let directoryStart = out.count
        out += directory + beforeEndRecord
        out += le32(0x0605_4B50) + le16(disk) + le16(directoryDisk)
        out += le16(entriesOnThisDisk ?? entries.count) + le16(totalEntries ?? entries.count)
        out += le32(directorySize ?? directory.count) + le32(directoryOffset ?? directoryStart)
        out += le16(comment.count) + comment
        return Data(out)
    }
}

/// 拼一个 tar。
struct TarBuilder {
    enum Flavour { case v7, ustar, gnu }

    private(set) var bytes: [UInt8] = []

    /// 一个条目：头，加上垫到整块的内容。`sizeField` 不给就照内容的长度写。
    mutating func entry(
        _ name: String, _ content: [UInt8] = [], type: Character = "0", flavour: Flavour = .ustar,
        prefix: String = "", sizeField: [UInt8]? = nil, checksum: Checksum = .unsigned, padded: Bool = true
    ) {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: [UInt8], at offset: Int) {
            for (index, byte) in text.enumerated() { header[offset + index] = byte }
        }
        put(Array(name.utf8.prefix(100)), at: 0)
        put([UInt8]("0000644\0".utf8), at: 100)
        put([UInt8]("0000000\0".utf8), at: 108)
        put([UInt8]("0000000\0".utf8), at: 116)
        put(sizeField ?? TarBuilder.octal(content.count, width: 12), at: 124)
        put([UInt8]("00000000000\0".utf8), at: 136)
        header[156] = type == "\0" ? 0 : type.asciiValue ?? 0
        switch flavour {
        case .v7: break
        case .ustar:
            put([UInt8]("ustar\0".utf8) + [UInt8]("00".utf8), at: 257)
            put(Array(prefix.utf8.prefix(155)), at: 345)
        case .gnu:
            // GNU 的写法：标记不一样，「前缀」那一段它另有用处（放时刻之类），不是名字的一部分。
            put([UInt8]("ustar  \0".utf8), at: 257)
            put(Array(prefix.utf8.prefix(155)), at: 345)
        }
        put([UInt8](repeating: 0x20, count: 8), at: 148)
        switch checksum {
        case .unsigned:
            put(TarBuilder.octal(header.reduce(0) { $0 + Int($1) }, width: 7) + [0x20], at: 148)
        case .signed:
            put(
                TarBuilder.octal(header.reduce(0) { $0 + Int(Int8(bitPattern: $1)) }, width: 7) + [0x20],
                at: 148)
        case .wrong:
            put(TarBuilder.octal(header.reduce(0) { $0 + Int($1) } + 1, width: 7) + [0x20], at: 148)
        case .text(let text):
            put(Array(text.utf8.prefix(8)), at: 148)
        }
        bytes += header + content
        if padded { bytes += [UInt8](repeating: 0, count: (512 - content.count % 512) % 512) }
    }

    enum Checksum {
        case unsigned, signed, wrong
        case text(String)
    }

    /// pax 的扩展头：一条条「长度 键=值\n」。
    mutating func pax(_ records: [(String, String)], type: Character = "x") {
        entry("PaxHeaders/next", TarBuilder.paxRecords(records), type: type)
    }

    static func paxRecords(_ records: [(String, String)]) -> [UInt8] {
        var out: [UInt8] = []
        for (key, value) in records {
            let body = " \(key)=\(value)\n"
            var length = body.utf8.count + 1
            while "\(length)".utf8.count + body.utf8.count != length { length += 1 }
            out += [UInt8]("\(length)\(body)".utf8)
        }
        return out
    }

    /// GNU 的长名字：一个类型是 `L` 的条目，内容是名字。
    mutating func gnuLongName(_ name: String) {
        entry("././@LongLink", [UInt8](name.utf8) + [0], type: "L", flavour: .gnu)
    }

    /// 结束标记：全 0 的块。
    mutating func end(blocks: Int = 2) { bytes += [UInt8](repeating: 0, count: 512 * blocks) }

    mutating func raw(_ more: [UInt8]) { bytes += more }

    var data: Data { Data(bytes) }

    static func octal(_ value: Int, width: Int) -> [UInt8] {
        let digits = String(value, radix: 8)
        return [UInt8]((String(repeating: "0", count: max(0, width - 1 - digits.count)) + digits + "\0").utf8)
    }
}

/// 拼一段 gzip。
enum GzipBuilder {
    static func member(
        _ content: [UInt8], packed: [UInt8]? = nil, method: UInt8 = 8, flags: UInt8 = 0,
        extra: [UInt8]? = nil,
        name: String? = nil, comment: String? = nil, headerChecksum: Int? = nil, checksum: Int? = nil,
        size: Int? = nil
    ) -> [UInt8] {
        var all = flags
        if extra != nil { all |= 0x04 }
        if name != nil { all |= 0x08 }
        if comment != nil { all |= 0x10 }
        var out: [UInt8] = [0x1F, 0x8B, method, all, 0, 0, 0, 0, 0, 3]
        if let extra { out += le16(extra.count) + extra }
        if let name { out += [UInt8](name.utf8) + [0] }
        if let comment { out += [UInt8](comment.utf8) + [0] }
        if all & 0x02 != 0 { out += le16(headerChecksum ?? Int(referenceCRC32(out) & 0xFFFF)) }
        out += packed ?? TestDeflate.fixedLiterals(content)
        out += le32(checksum ?? Int(referenceCRC32(content))) + le32(size ?? content.count)
        return out
    }
}
