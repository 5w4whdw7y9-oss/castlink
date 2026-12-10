import Foundation

/// tar：512 字节一块，每个条目一块头、后面跟着内容（垫到整块）。认 v7、ustar、pax 的扩展头和 GNU 的长名字。
enum Tar {
    private static let block = 512

    /// 头一块是不是一条校验和对得上的条目头。tar 开头没有固定的标记，就靠这个认。
    static func looksLikeTar(_ bytes: [UInt8]) -> Bool {
        bytes.count >= block && checksumHolds(bytes, at: 0)
    }

    static func read(
        _ bytes: [UInt8], limits: ArchiveReader.Limits, into files: inout [Data]
    ) throws(ArchiveReader.Failure) {
        var entries = 0
        var total = 0
        var offset = 0
        // 扩展头（pax 的、GNU 的）替紧跟着的那一个条目说的名字和大小。
        var nameFromExtension: [UInt8]?
        var sizeFromExtension: Int?

        while bytes.count - offset >= block {
            let header = offset
            // 全 0 的一块是结束标记（照规矩是连着两块，只有一块也认）；它后面的不看。
            if !bytes[header..<(header + block)].contains(where: { $0 != 0 }) { return }
            guard checksumHolds(bytes, at: header), let sizeInHeader = size(bytes, at: header) else {
                throw .damaged
            }
            let type = bytes[header + 156]
            let kind = Kind(type)
            let length: Int
            switch kind {
            case .extensionForNext, .skippedExtension: length = sizeInHeader
            case .file, .other: length = sizeFromExtension ?? sizeInHeader
            // 链接、目录、设备这些后面不跟内容，不管头里的大小写的是什么。
            case .noContent: length = 0
            }
            let start = header + block
            guard length <= bytes.count - start else { throw .damaged }
            let content = start..<(start + length)
            // 内容垫到整块。最后一个条目后面没垫满的也放过去。
            offset = start + (length + block - 1) / block * block

            switch kind {
            case .skippedExtension:
                continue
            case .extensionForNext:
                if type == UInt8(ascii: "L") {
                    nameFromExtension = Array(bytes[content].prefix(while: { $0 != 0 }))
                } else {
                    try paxRecords(bytes, content, name: &nameFromExtension, size: &sizeFromExtension)
                }
                continue
            case .file, .other, .noContent:
                break
            }

            entries += 1
            guard entries <= limits.entries else { throw .tooManyEntries }
            let name = nameFromExtension ?? nameInHeader(bytes, at: header)
            nameFromExtension = nil
            sizeFromExtension = nil
            guard kind == .file, !EntryName.isDirectory(name[...]), !EntryName.isClutter(name[...]),
                length <= limits.entryBytes
            else { continue }
            guard length <= limits.totalBytes - total else { throw .tooLarge }
            total += length
            files.append(Data(bytes[content]))
        }
        // 走到这里是没遇到结束标记就到头了：正好停在整块上的认，剩下不满一块的零头不认。
        guard offset >= bytes.count else { throw .damaged }
    }

    /// 条目头里「类型」那一个字节说的是哪一类。
    private enum Kind: Equatable {
        /// 普通文件。
        case file
        /// 替下一个条目说话的扩展头：pax 的 `x`、GNU 长名字的 `L`。
        case extensionForNext
        /// 用不着的扩展头：pax 全局的 `g`、GNU 长链接名的 `K`。
        case skippedExtension
        /// 硬链接、符号链接、设备、目录、管道：后面不跟内容。
        case noContent
        /// 别的不认得的类型：照规矩后面跟着内容，跳过去。
        case other

        init(_ type: UInt8) {
            switch type {
            case 0, UInt8(ascii: "0"), UInt8(ascii: "7"): self = .file
            case UInt8(ascii: "x"), UInt8(ascii: "L"): self = .extensionForNext
            case UInt8(ascii: "g"), UInt8(ascii: "K"): self = .skippedExtension
            case UInt8(ascii: "1")...UInt8(ascii: "6"): self = .noContent
            default: self = .other
            }
        }
    }

    // MARK: - 条目头里的字段

    /// 校验和：整块 512 个字节加起来，校验和自己那 8 个字节当空格算。老工具有按有符号字节加的，两种都认。
    private static func checksumHolds(_ bytes: [UInt8], at offset: Int) -> Bool {
        guard let recorded = octal(bytes, at: offset + 148, length: 8) else { return false }
        var unsigned = 0
        var signed = 0
        for index in 0..<block {
            let byte = (148..<156).contains(index) ? UInt8(ascii: " ") : bytes[offset + index]
            unsigned += Int(byte)
            signed += Int(Int8(bitPattern: byte))
        }
        return recorded == unsigned || recorded == signed
    }

    /// 头里的数：八进制数字，前面可以有空格，后面用空格或 0 字节收尾。里面夹着别的字节的不认。
    private static func octal(_ bytes: [UInt8], at offset: Int, length: Int) -> Int? {
        var index = offset
        let end = offset + length
        while index < end, bytes[index] == UInt8(ascii: " ") { index += 1 }
        var value = 0
        while index < end, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "7") {
            value = value * 8 + Int(bytes[index] - UInt8(ascii: "0"))
            index += 1
        }
        while index < end {
            guard bytes[index] == UInt8(ascii: " ") || bytes[index] == 0 else { return nil }
            index += 1
        }
        return value
    }

    /// 内容的大小。GNU 给放不下的大数另有一种写法：头一个字节最高位是 1，后面按大端二进制数。
    private static func size(_ bytes: [UInt8], at offset: Int) -> Int? {
        let field = offset + 124
        guard bytes[field] & 0x80 != 0 else { return octal(bytes, at: field, length: 12) }
        guard bytes[field] == 0x80 else { return nil }
        var value = 0
        for index in 1..<12 {
            // 这里的包最多几百 KB：数大到这个份上，后面一定装不下，不用再算。
            guard value < 1 << 32 else { return nil }
            value = value * 256 + Int(bytes[field + index])
        }
        return value
    }

    /// 头里写的名字。ustar 写法把长路径拆成「前缀」和「名字」两段。
    private static func nameInHeader(_ bytes: [UInt8], at offset: Int) -> [UInt8] {
        let name = bytes[offset..<(offset + 100)].prefix(while: { $0 != 0 })
        guard bytes[(offset + 257)..<(offset + 263)].elementsEqual("ustar\0".utf8) else { return Array(name) }
        let prefix = bytes[(offset + 345)..<(offset + 500)].prefix(while: { $0 != 0 })
        return prefix.isEmpty ? Array(name) : Array(prefix) + [UInt8(ascii: "/")] + Array(name)
    }

    // MARK: - pax 的扩展头

    /// 一条条「<长度> <键>=<值>\n」，长度是十进制的、整条记录（连它自己和末尾的换行）的字节数。
    /// 只取两样：`path`（名字）和 `size`（内容的大小）。
    private static func paxRecords(
        _ bytes: [UInt8], _ range: Range<Int>, name: inout [UInt8]?, size: inout Int?
    ) throws(ArchiveReader.Failure) {
        var at = range.lowerBound
        while at < range.upperBound {
            var length = 0
            var cursor = at
            while cursor < range.upperBound, let digit = decimalDigit(bytes[cursor]) {
                length = length * 10 + digit
                guard length <= range.upperBound - at else { throw .damaged }
                cursor += 1
            }
            // 至少是：长度的数字、一个空格、一个等号、一个换行。
            guard cursor > at, cursor < range.upperBound, bytes[cursor] == UInt8(ascii: " "),
                length >= cursor - at + 3, bytes[at + length - 1] == UInt8(ascii: "\n")
            else { throw .damaged }
            let record = bytes[(cursor + 1)..<(at + length - 1)]
            guard let equals = record.firstIndex(of: UInt8(ascii: "=")) else { throw .damaged }
            let key = record[..<equals]
            let value = record[(equals + 1)...]
            if key.elementsEqual("path".utf8) {
                name = Array(value)
            } else if key.elementsEqual("size".utf8) {
                var number = 0
                guard !value.isEmpty else { throw .damaged }
                for byte in value {
                    guard let digit = decimalDigit(byte), number < 1 << 32 else { throw .damaged }
                    number = number * 10 + digit
                }
                size = number
            }
            at += length
        }
    }

    private static func decimalDigit(_ byte: UInt8) -> Int? {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") ? Int(byte - UInt8(ascii: "0")) : nil
    }
}
