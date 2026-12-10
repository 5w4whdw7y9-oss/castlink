import Foundation

/// zip：目录在文件末尾。从末尾找到目录，照目录里写的偏移和大小去读每个条目——
/// 每个条目前面还各有一份自报的大小，那一份不信。
enum Zip {
    private static let localHeader = 0x0403_4B50
    private static let directoryEntry = 0x0201_4B50
    private static let endRecord = 0x0605_4B50
    private static let zip64Locator = 0x0706_4B50
    private static let spanningMarker = 0x0807_4B50
    /// 32 位、16 位的字段写满了，是「真正的数在 ZIP64 的扩展里」的意思。
    private static let escaped32 = 0xFFFF_FFFF
    private static let escaped16 = 0xFFFF

    /// 开头是 zip 的标记，或者末尾有一条对得上的目录结束记录（前面垫了别的东西的、分卷的最后一卷）。
    static func looksLikeZip(_ bytes: [UInt8]) -> Bool {
        if let head = bytes.le32(at: 0), [localHeader, endRecord, spanningMarker].contains(head) {
            return true
        }
        return endRecordOffset(bytes) != nil
    }

    /// 目录结束记录在哪：22 个字节加一段注释。从后往前找，要求它的注释正好到文件末尾。
    private static func endRecordOffset(_ bytes: [UInt8]) -> Int? {
        var offset = bytes.count - 22
        let lowest = max(0, offset - escaped16)
        while offset >= lowest {
            if bytes.le32(at: offset) == endRecord, let comment = bytes.le16(at: offset + 20),
                offset + 22 + comment == bytes.count
            {
                return offset
            }
            offset -= 1
        }
        return nil
    }

    static func read(
        _ bytes: [UInt8], limits: ArchiveReader.Limits, into files: inout [Data]
    ) throws(ArchiveReader.Failure) {
        if bytes.le32(at: 0) == spanningMarker { throw .multiDisk }
        guard let end = endRecordOffset(bytes) else { throw .damaged }
        let disk = try bytes.u16(end + 4)
        let directoryDisk = try bytes.u16(end + 6)
        let entriesOnThisDisk = try bytes.u16(end + 8)
        let entries = try bytes.u16(end + 10)
        let directorySize = try bytes.u32(end + 12)
        let directoryOffset = try bytes.u32(end + 16)
        if [disk, directoryDisk, entriesOnThisDisk, entries].contains(escaped16)
            || directorySize == escaped32 || directoryOffset == escaped32
            || bytes.le32(at: end - 20) == zip64Locator
        {
            throw .zip64
        }
        guard disk == 0, directoryDisk == 0, entriesOnThisDisk == entries else { throw .multiDisk }
        guard entries <= limits.entries else { throw .tooManyEntries }
        guard directoryOffset <= end, directorySize <= end - directoryOffset else { throw .damaged }
        let directoryEnd = directoryOffset + directorySize

        var total = 0
        var at = directoryOffset
        for _ in 0..<entries {
            // 目录里的一条：46 个字节的定长部分，后面是名字、附加字段、注释。
            guard at <= directoryEnd - 46, try bytes.u32(at) == directoryEntry else { throw .damaged }
            let hostSystem = try bytes.u16(at + 4) >> 8
            let flags = try bytes.u16(at + 8)
            let method = try bytes.u16(at + 10)
            let checksum = try bytes.u32(at + 16)
            let packedSize = try bytes.u32(at + 20)
            let size = try bytes.u32(at + 24)
            let nameLength = try bytes.u16(at + 28)
            let extraLength = try bytes.u16(at + 30)
            let commentLength = try bytes.u16(at + 32)
            let startDisk = try bytes.u16(at + 34)
            let attributes = try bytes.u32(at + 38)
            let headerOffset = try bytes.u32(at + 42)
            let nameStart = at + 46
            at = nameStart + nameLength + extraLength + commentLength
            guard at <= directoryEnd else { throw .damaged }
            let name = bytes[nameStart..<(nameStart + nameLength)]

            if packedSize == escaped32 || size == escaped32 || headerOffset == escaped32
                || startDisk == escaped16
            {
                throw .zip64
            }
            guard startDisk == 0 else { throw .multiDisk }
            // 不读的：不是普通文件的、明显无关的、自报太大的。它们用的什么压缩办法、带不带口令都不看。
            guard isOrdinaryFile(name: name, hostSystem: hostSystem, attributes: attributes),
                !EntryName.isClutter(name), size <= limits.entryBytes
            else { continue }
            // 标志的第 0 位：带口令；第 6 位：另一种加密。
            guard flags & 0x41 == 0 else { throw .encrypted }
            guard method == 0 || method == 8 else { throw .unsupportedCompression }

            // 条目自己的头：30 个字节的定长部分，后面是名字和附加字段（长度和目录里的那一份可以不一样），
            // 再后面才是内容。内容得整个落在目录前面（头在内容前面，也就跟着在目录前面了）。
            guard try bytes.u32(headerOffset) == localHeader else { throw .damaged }
            let start =
                headerOffset + 30 + (try bytes.u16(headerOffset + 26))
                + (try bytes.u16(headerOffset + 28))
            guard start <= directoryOffset, packedSize <= directoryOffset - start else { throw .damaged }
            guard size <= limits.totalBytes - total else { throw .tooLarge }

            var content: [UInt8] = []
            defer { wipe(&content) }
            if method == 0 {
                guard packedSize == size else { throw .damaged }
                content = Array(bytes[start..<(start + size)])
            } else {
                // 最多解到自报的大小：解出来的比自报的多，是包在说谎。
                content.reserveCapacity(size)
                do throws(Inflate.Failure) {
                    try Inflate.inflate(
                        bytes, from: start, to: start + packedSize, into: &content, limit: size)
                } catch {
                    throw .damaged
                }
                guard content.count == size else { throw .damaged }
            }
            guard Int(CRC32.checksum(content[...])) == checksum else { throw .damaged }
            total += size
            files.append(Data(content))
        }
    }

    /// 是不是普通文件。目录：名字以 `/` 结尾，或者属性里标着目录。Unix 上打的包在属性的高 16 位里带着
    /// 文件类型：符号链接、设备、管道这些都不是普通文件。
    private static func isOrdinaryFile(name: ArraySlice<UInt8>, hostSystem: Int, attributes: Int) -> Bool {
        if EntryName.isDirectory(name) || attributes & 0x10 != 0 { return false }
        guard hostSystem == 3 || hostSystem == 19 else { return true }
        let type = (attributes >> 16) & 0o170000
        return type == 0o100000 || type == 0
    }
}
