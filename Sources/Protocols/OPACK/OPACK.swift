// 本文件的编码部分改写自开源项目 pyatv（https://github.com/postlund/pyatv，对照的版本 0.18.0）的
// `pyatv/support/opack.py`。那个文件没有文件头；pyatv 的 `LICENSE.md` 开头原文（照抄）：
//
//     # The MIT License (MIT)
//
//     Copyright (c) 2020 Pierre Ståhl
//
// 许可全文和改写自上游的文件一览见仓库根目录的 `THIRD_PARTY_NOTICES.md`。

import CastLinkCore
import Foundation

/// OPACK 序列化（Apple 二进制序列化，CarPlay/AirPlay 控制消息用）。
/// 字节级与 pyatv 的参考实现对齐（见 OPACKTests 的黄金向量），含对象去重回引（object referencing）。
/// 防御式解析：坏数据抛 `ProtocolError`，不越界/不死循环。
public enum OPACK {

    public struct Entry: Equatable, Sendable {
        public let key: Value
        public let value: Value
        public init(_ key: Value, _ value: Value) {
            self.key = key
            self.value = value
        }
    }

    public indirect enum Value: Equatable, Sendable {
        case null
        case bool(Bool)
        case integer(Int64)
        case double(Double)
        case string(String)
        case data(Data)
        case array([Value])
        case dict([Entry])
    }

    static let maxDepth = 64
    /// 单次解包最多展开的节点数：防无尽数组/字典借单字节回引放大节点数与内存（与 BinaryPlist 同口径）。
    static let maxDecodedNodes = 65_536

    // MARK: - 编码（含去重回引，逐字节对齐 pyatv）

    public static func pack(_ value: Value) -> Data {
        var objectList: [Data] = []
        return pack(value, &objectList, depth: 0)
    }

    /// 回引第 `index` 个对象的写法：前 33 个用 0xA0–0xC0 一个字节；再往后用 0xC1–0xC4，低四位（1–4）就是
    /// 索引占几个字节（pyatv 的格式说明）。pyatv 自己写的一侧在 0xC3 / 0xC4 上用的是 4 / 8 字节，和它读的
    /// 一侧、和格式说明都对不上；这里读写都照格式说明。4 个字节装不下的索引没有写法，返回 nil（不回引，
    /// 整个对象照写）。
    static func backReference(to index: Int) -> Data? {
        if index < 0x21 { return Data([0xA0 + UInt8(index)]) }
        if index <= 0xFF { return Data([0xC1]) + le(UInt64(index), 1) }
        if index <= 0xFFFF { return Data([0xC2]) + le(UInt64(index), 2) }
        if index <= 0xFF_FFFF { return Data([0xC3]) + le(UInt64(index), 3) }
        if index <= 0xFFFF_FFFF { return Data([0xC4]) + le(UInt64(index), 4) }
        return nil
    }

    private static func pack(_ value: Value, _ objectList: inout [Data], depth: Int) -> Data {
        let bytes = encode(value, &objectList, depth: depth)
        if let index = objectList.firstIndex(of: bytes) {
            return backReference(to: index) ?? bytes
        } else if bytes.count > 1 {
            objectList.append(bytes)
        }
        return bytes
    }

    private static func encode(_ value: Value, _ objectList: inout [Data], depth: Int) -> Data {
        switch value {
        case .null: return Data([0x04])
        case .bool(let b): return Data([b ? 0x01 : 0x02])
        case .integer(let i): return encodeInt(i)
        case .double(let d):
            return Data([0x36]) + le(d.bitPattern, 8)
        case .string(let s):
            let utf8 = Data(s.utf8)
            if utf8.count <= 0x20 { return Data([0x40 + UInt8(utf8.count)]) + utf8 }
            if utf8.count <= 0xFF { return Data([0x61]) + le(UInt64(utf8.count), 1) + utf8 }
            if utf8.count <= 0xFFFF { return Data([0x62]) + le(UInt64(utf8.count), 2) + utf8 }
            if utf8.count <= 0xFFFFFF { return Data([0x63]) + le(UInt64(utf8.count), 3) + utf8 }
            return Data([0x64]) + le(UInt64(utf8.count), 4) + utf8
        case .data(let d):
            if d.count <= 0x20 { return Data([0x70 + UInt8(d.count)]) + d }
            if d.count <= 0xFF { return Data([0x91]) + le(UInt64(d.count), 1) + d }
            if d.count <= 0xFFFF { return Data([0x92]) + le(UInt64(d.count), 2) + d }
            if d.count <= 0xFFFF_FFFF { return Data([0x93]) + le(UInt64(d.count), 4) + d }
            return Data([0x94]) + le(UInt64(d.count), 8) + d
        case .array(let items):
            var out = Data([0xD0 + UInt8(min(items.count, 0xF))])
            for item in items { out += pack(item, &objectList, depth: depth + 1) }
            if items.count >= 0xF { out.append(0x03) }
            return out
        case .dict(let entries):
            var out = Data([0xE0 + UInt8(min(entries.count, 0xF))])
            for entry in entries {
                out += pack(entry.key, &objectList, depth: depth + 1)
                out += pack(entry.value, &objectList, depth: depth + 1)
            }
            if entries.count >= 0xF { out.append(0x03) }
            return out
        }
    }

    private static func encodeInt(_ i: Int64) -> Data {
        // 0x07 是 −1，0x08–0x2F 是 0–39（pyatv 的格式说明）。别的负数没有短写法，走 8 字节补码。
        if i == -1 { return Data([0x07]) }
        if (0..<0x28).contains(i) { return Data([UInt8(i + 8)]) }
        let u = UInt64(bitPattern: i)
        if u <= 0xFF { return Data([0x30]) + le(u, 1) }
        if u <= 0xFFFF { return Data([0x31]) + le(u, 2) }
        if u <= 0xFFFF_FFFF { return Data([0x32]) + le(u, 4) }
        return Data([0x33]) + le(u, 8)
    }

    // MARK: - 解码

    public static func unpack(_ data: Data) throws -> Value {
        var objectList: [Value] = []
        var cursor = data.startIndex
        var decodedNodes = 0
        let value = try unpack(data, &cursor, &objectList, &decodedNodes, depth: 0)
        return value
    }

    private static func unpack(
        _ data: Data, _ cursor: inout Data.Index, _ objectList: inout [Value], _ decodedNodes: inout Int,
        depth: Int
    ) throws -> Value {
        guard depth < maxDepth else { throw ProtocolError.limitExceeded("OPACK 嵌套深度") }
        decodedNodes += 1
        guard decodedNodes <= maxDecodedNodes else { throw ProtocolError.limitExceeded("OPACK 展开节点数") }
        guard cursor < data.endIndex else { throw ProtocolError.malformed("OPACK 截断") }
        let marker = data[cursor]
        cursor += 1
        var addToList = true
        let value: Value

        switch marker {
        case 0x01: value = .bool(true); addToList = false
        case 0x02: value = .bool(false); addToList = false
        case 0x04: value = .null; addToList = false
        case 0x07...0x2F:
            value = .integer(Int64(marker) - 8)
            addToList = false
        case 0x35:
            let bits = try readUInt(data, &cursor, 4)
            value = .double(Double(Float(bitPattern: UInt32(bits))))
        case 0x36:
            value = .double(Double(bitPattern: try readUInt(data, &cursor, 8)))
        case 0x30, 0x31, 0x32, 0x33:
            let n = 1 << Int(marker & 0xF)
            value = .integer(Int64(bitPattern: try readUInt(data, &cursor, n)))
        case 0x40...0x60:
            value = .string(try readString(data, &cursor, Int(marker) - 0x40))
        case 0x61...0x64:
            let n = Int(marker & 0xF)
            let length = try readLength(data, &cursor, n)
            value = .string(try readString(data, &cursor, length))
        case 0x70...0x90:
            value = .data(try readBytes(data, &cursor, Int(marker) - 0x70))
        case 0x91...0x94:
            let n = 1 << (Int(marker & 0xF) - 1)
            let length = try readLength(data, &cursor, n)
            value = .data(try readBytes(data, &cursor, length))
        case 0xD0...0xDF:
            value = .array(
                try unpackArray(
                    data, &cursor, &objectList, &decodedNodes, count: Int(marker & 0xF), depth: depth))
            addToList = false
        case 0xE0...0xEF:
            value = .dict(
                try unpackDict(
                    data, &cursor, &objectList, &decodedNodes, count: Int(marker & 0xF), depth: depth))
            addToList = false
        case 0xA0...0xC0:
            let index = Int(marker) - 0xA0
            guard index < objectList.count else { throw ProtocolError.malformed("OPACK 回引越界") }
            value = objectList[index]
            addToList = false
        case 0xC1...0xC4:
            let n = Int(marker & 0x0F)
            let rawIndex = try readUInt(data, &cursor, n)
            guard rawIndex < UInt64(objectList.count) else { throw ProtocolError.malformed("OPACK 回引越界") }
            value = objectList[Int(rawIndex)]
            addToList = false
        default:
            throw ProtocolError.malformed("OPACK 未知标记 0x\(String(marker, radix: 16))")
        }

        if addToList { objectList.append(value) }
        return value
    }

    private static func unpackArray(
        _ data: Data, _ cursor: inout Data.Index, _ objectList: inout [Value], _ decodedNodes: inout Int,
        count: Int, depth: Int
    ) throws -> [Value] {
        var items: [Value] = []
        if count == 0xF {
            while true {
                guard cursor < data.endIndex else { throw ProtocolError.malformed("OPACK 无尽数组未终止") }
                if data[cursor] == 0x03 {
                    cursor += 1
                    break
                }
                items.append(try unpack(data, &cursor, &objectList, &decodedNodes, depth: depth + 1))
            }
        } else {
            for _ in 0..<count {
                items.append(try unpack(data, &cursor, &objectList, &decodedNodes, depth: depth + 1))
            }
        }
        return items
    }

    private static func unpackDict(
        _ data: Data, _ cursor: inout Data.Index, _ objectList: inout [Value], _ decodedNodes: inout Int,
        count: Int, depth: Int
    ) throws -> [Entry] {
        var entries: [Entry] = []
        if count == 0xF {
            while true {
                guard cursor < data.endIndex else { throw ProtocolError.malformed("OPACK 无尽字典未终止") }
                if data[cursor] == 0x03 {
                    cursor += 1
                    break
                }
                let key = try unpack(data, &cursor, &objectList, &decodedNodes, depth: depth + 1)
                let value = try unpack(data, &cursor, &objectList, &decodedNodes, depth: depth + 1)
                entries.append(Entry(key, value))
            }
        } else {
            for _ in 0..<count {
                let key = try unpack(data, &cursor, &objectList, &decodedNodes, depth: depth + 1)
                let value = try unpack(data, &cursor, &objectList, &decodedNodes, depth: depth + 1)
                entries.append(Entry(key, value))
            }
        }
        return entries
    }

    // MARK: - 私有

    private static func le(_ value: UInt64, _ width: Int) -> Data {
        var out = Data(count: width)
        for i in 0..<width { out[i] = UInt8((value >> (8 * i)) & 0xFF) }
        return out
    }

    private static func readUInt(_ data: Data, _ cursor: inout Data.Index, _ width: Int) throws
        -> UInt64
    {
        guard width <= 8, cursor + width <= data.endIndex else {
            throw ProtocolError.malformed("OPACK 整型越界")
        }
        var value: UInt64 = 0
        for i in 0..<width { value |= UInt64(data[cursor + i]) << (8 * i) }
        cursor += width
        return value
    }

    /// 读取一个长度字段并在转 Int 前用剩余字节数把关，避免巨值溢出。
    private static func readLength(_ data: Data, _ cursor: inout Data.Index, _ width: Int) throws
        -> Int
    {
        let value = try readUInt(data, &cursor, width)
        guard value <= UInt64(data.count) else { throw ProtocolError.malformed("OPACK 长度越界") }
        return Int(value)
    }

    private static func readBytes(_ data: Data, _ cursor: inout Data.Index, _ length: Int) throws
        -> Data
    {
        guard length >= 0, cursor + length <= data.endIndex else {
            throw ProtocolError.malformed("OPACK 数据越界")
        }
        let out = Data(data[cursor..<cursor + length])
        cursor += length
        return out
    }

    private static func readString(_ data: Data, _ cursor: inout Data.Index, _ length: Int) throws
        -> String
    {
        let bytes = try readBytes(data, &cursor, length)
        guard let s = String(data: bytes, encoding: .utf8) else {
            throw ProtocolError.malformed("OPACK 字符串非 UTF-8")
        }
        return s
    }
}
