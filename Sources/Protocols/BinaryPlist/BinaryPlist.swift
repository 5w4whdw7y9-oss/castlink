import CastLinkCore
import Foundation

/// 二进制 plist（`bplist00`）解析（纯函数式，无 I/O）。
/// CarPlay/AirPlay 的 RTSP `POST /command` 载荷是 `application/x-apple-binary-plist`。
/// 这是公开稳定格式；防御式解析，坏数据抛错、绝不越界/死循环。
public enum BinaryPlist {

    public indirect enum Value: Equatable, Sendable {
        case null
        case bool(Bool)
        /// 放得进有符号 64 位的整数。
        case integer(Int64)
        /// 放不进有符号 64 位的无符号数（不小于 2^63）。这个格式里 8 字节整数是有符号的，这样的数苹果写成
        /// 16 字节、高 8 字节全 0。`parse` 读到这样的给这一种，`serialize` 照样写成 16 字节——所以读进来的值
        /// 原样写回去，字节和来的时候一样；而同样的 64 位、写成 8 字节负数来的是 `.integer`，写回去还是 8 字节。
        /// 手机发来的随机 64 位编号（SETUP 里的流号）有一半最高位是 1，是哪一种写法由手机定。
        ///
        /// 只放不小于 2^63 的数（`parse` 只在这时给它）。自己装一个无符号数用 `uint64(_:)`，它替你挑是哪一种；
        /// 万一放了小的，写出来和 `.integer` 一样，只是和读回来的 `.integer` 比不相等。
        /// 只要那 64 位、不在意是哪一种的，用 `bits64`。
        case unsigned(UInt64)
        case real(Double)
        case string(String)
        case data(Data)
        case date(Double)  // 自 2001-01-01 的秒数
        case uid(UInt64)
        case array([Value])
        case dict([String: Value])
    }

    static let maxDepth = 64
    /// 单次解析最多展开的节点数：防 DAG 共享引用把几十字节的 plist 指数级展开成数亿节点（OOM / 卡死）。
    static let maxDecodedNodes = 65_536

    // MARK: - 序列化

    /// 把一个 `Value` 编码成 bplist00 字节流（不做对象去重，顶对象索引 0）。
    /// 与 `parse` 构成往返；输出可被 Apple/Python 的 plist 读取。
    public static func serialize(_ value: Value) throws -> Data {
        // 单遍构建：每个节点分配唯一索引并记录其引用的子节点索引（对重复值也正确）。
        var nodes: [EncodeNode] = []
        _ = try buildNode(value, into: &nodes, depth: 0)
        // 编号的宽度按对象个数挑，不按最大的编号挑（差在正好 256 个、65536 个对象时）。苹果自己写的时候按个数挑；
        // 它公开的那份读法开读之前先核「这个宽度放得下的数比对象个数多」，不满足的整份不认——256 个对象、
        // 编号用 1 个字节的，我们自己读得回来，手机不认。
        let refSize = byteWidth(for: UInt64(nodes.count))

        var body = Data("bplist00".utf8)
        var offsets: [Int] = []
        for node in nodes {
            offsets.append(body.count)
            body.append(encodeNode(node, refSize: refSize))
        }
        let offsetTableOffset = body.count
        let offsetSize = byteWidth(for: UInt64(max(offsetTableOffset, 1)))
        for offset in offsets { body.append(bytes(UInt64(offset), width: offsetSize)) }

        var trailer = Data(count: 6)
        trailer.append(UInt8(offsetSize))
        trailer.append(UInt8(refSize))
        trailer.append(bytes(UInt64(nodes.count), width: 8))
        trailer.append(bytes(0, width: 8))  // 顶对象固定为索引 0
        trailer.append(bytes(UInt64(offsetTableOffset), width: 8))
        body.append(trailer)
        return body
    }

    private struct EncodeNode {
        let value: Value
        var arrayRefs: [Int] = []
        var dictKeyRefs: [Int] = []
        var dictValRefs: [Int] = []
    }

    /// 递归分配索引：先给自己占位，再构建子节点（其索引随之确定），回填引用。
    private static func buildNode(_ value: Value, into nodes: inout [EncodeNode], depth: Int) throws
        -> Int
    {
        guard depth < maxDepth else { throw ProtocolError.limitExceeded("bplist 序列化深度") }
        let index = nodes.count
        nodes.append(EncodeNode(value: value))
        switch value {
        case .array(let items):
            var refs: [Int] = []
            for item in items { refs.append(try buildNode(item, into: &nodes, depth: depth + 1)) }
            nodes[index].arrayRefs = refs
        case .dict(let map):
            let keys = map.keys.sorted()
            var keyRefs: [Int] = []
            for key in keys {
                keyRefs.append(try buildNode(.string(key), into: &nodes, depth: depth + 1))
            }
            var valRefs: [Int] = []
            for key in keys {
                valRefs.append(try buildNode(map[key]!, into: &nodes, depth: depth + 1))
            }
            nodes[index].dictKeyRefs = keyRefs
            nodes[index].dictValRefs = valRefs
        default:
            break
        }
        return index
    }

    private static func encodeNode(_ node: EncodeNode, refSize: Int) -> Data {
        switch node.value {
        case .null: return Data([0x00])
        case .bool(let b): return Data([b ? 0x09 : 0x08])
        case .integer(let i):
            let u = UInt64(bitPattern: i)
            let width = i < 0 ? 8 : byteWidth(for: u)
            let marker: UInt8 = width == 1 ? 0x10 : width == 2 ? 0x11 : width == 4 ? 0x12 : 0x13
            return Data([marker]) + bytes(u, width: width)
        case .unsigned(let u):
            // 8 字节整数是有符号的：最高位是 1 的无符号数放不进去，写成 16 字节、高 8 字节全 0。
            guard u > UInt64(Int64.max) else {
                let width = byteWidth(for: u)
                let marker: UInt8 = width == 1 ? 0x10 : width == 2 ? 0x11 : width == 4 ? 0x12 : 0x13
                return Data([marker]) + bytes(u, width: width)
            }
            return Data([0x14]) + bytes(0, width: 8) + bytes(u, width: 8)
        case .real(let d):
            return Data([0x23]) + bytes(d.bitPattern, width: 8)
        case .date(let d):
            return Data([0x33]) + bytes(d.bitPattern, width: 8)
        case .uid(let u):
            let width = byteWidth(for: u)
            return Data([0x80 | UInt8(width - 1)]) + bytes(u, width: width)
        case .string(let s):
            if s.canBeConverted(to: .ascii), let ascii = s.data(using: .ascii) {
                return marker(0x50, count: ascii.count) + ascii
            }
            let utf16 = Array(s.utf16)
            var out = marker(0x60, count: utf16.count)
            for unit in utf16 { out.append(bytes(UInt64(unit), width: 2)) }
            return out
        case .data(let d):
            return marker(0x40, count: d.count) + d
        case .array(let items):
            var out = marker(0xA0, count: items.count)
            for ref in node.arrayRefs { out.append(bytes(UInt64(ref), width: refSize)) }
            return out
        case .dict:
            var out = marker(0xD0, count: node.dictKeyRefs.count)
            for ref in node.dictKeyRefs { out.append(bytes(UInt64(ref), width: refSize)) }
            for ref in node.dictValRefs { out.append(bytes(UInt64(ref), width: refSize)) }
            return out
        }
    }

    private static func marker(_ base: UInt8, count: Int) -> Data {
        if count < 0x0F { return Data([base | UInt8(count)]) }
        let width = byteWidth(for: UInt64(count))
        let intMarker: UInt8 = width == 1 ? 0x10 : width == 2 ? 0x11 : width == 4 ? 0x12 : 0x13
        return Data([base | 0x0F, intMarker]) + bytes(UInt64(count), width: width)
    }

    private static func byteWidth(for value: UInt64) -> Int {
        if value <= 0xFF { return 1 }
        if value <= 0xFFFF { return 2 }
        if value <= 0xFFFF_FFFF { return 4 }
        return 8
    }

    private static func bytes(_ value: UInt64, width: Int) -> Data {
        var out = Data(count: width)
        for i in 0..<width { out[width - 1 - i] = UInt8((value >> (8 * i)) & 0xFF) }
        return out
    }

    /// 解析一个 bplist00 顶层对象。
    public static func parse(_ data: Data) throws -> Value {
        guard data.count >= 8 + 32 else { throw ProtocolError.malformed("bplist 过短") }
        guard data.prefix(8) == Data("bplist00".utf8) else {
            throw ProtocolError.malformed("bplist 魔数错误")
        }
        let trailer = data.suffix(32)
        let t = trailer.startIndex
        let offsetSize = Int(trailer[t + 6])
        let refSize = Int(trailer[t + 7])
        guard (1...8).contains(offsetSize), (1...8).contains(refSize) else {
            throw ProtocolError.malformed("bplist 整型宽度非法")
        }
        // 用 UInt64 先做边界判断，避免转 Int 溢出陷阱。
        let count64 = UInt64(data.count)
        let numObjects64 = readUInt(trailer, t + 8, 8)
        let topObject64 = readUInt(trailer, t + 16, 8)
        let offsetTableOffset64 = readUInt(trailer, t + 24, 8)
        guard numObjects64 > 0, numObjects64 <= count64 else {
            throw ProtocolError.malformed("bplist 对象数非法")
        }
        guard topObject64 < numObjects64 else { throw ProtocolError.malformed("bplist 顶对象越界") }
        let (tableBytes, mulOverflow) = numObjects64.multipliedReportingOverflow(by: UInt64(offsetSize))
        let (tableEnd, addOverflow) = offsetTableOffset64.addingReportingOverflow(tableBytes)
        guard !mulOverflow, !addOverflow, offsetTableOffset64 >= 8, tableEnd <= count64 - 32 else {
            throw ProtocolError.malformed("bplist 偏移表越界")
        }
        let numObjects = Int(numObjects64)
        let topObject = Int(topObject64)
        let offsetTableOffset = Int(offsetTableOffset64)

        var ctx = Context(
            data: data, offsetTableOffset: offsetTableOffset, offsetSize: offsetSize,
            refSize: refSize, numObjects: numObjects)
        return try ctx.object(at: topObject, depth: 0)
    }

    // MARK: - 私有

    private struct Context {
        let data: Data
        let offsetTableOffset: Int
        let offsetSize: Int
        let refSize: Int
        let numObjects: Int
        var visitedNodes = 0

        func objectOffset(_ index: Int) throws -> Int {
            guard index < numObjects else { throw ProtocolError.malformed("bplist 对象引用越界") }
            let pos = offsetTableOffset + index * offsetSize
            let offset64 = readUInt(data, data.startIndex + pos, offsetSize)
            guard offset64 >= 8, offset64 < UInt64(data.count - 32) else {
                throw ProtocolError.malformed("bplist 对象偏移越界")
            }
            return Int(offset64)
        }

        mutating func object(at index: Int, depth: Int) throws -> Value {
            guard depth < maxDepth else { throw ProtocolError.limitExceeded("bplist 嵌套深度") }
            visitedNodes += 1
            guard visitedNodes <= BinaryPlist.maxDecodedNodes else {
                throw ProtocolError.limitExceeded("bplist 展开节点数")
            }
            let start = data.startIndex + (try objectOffset(index))
            let marker = data[start]
            let type = marker & 0xF0
            let info = Int(marker & 0x0F)

            switch type {
            case 0x00:
                switch info {
                case 0x00: return .null
                case 0x08: return .bool(false)
                case 0x09: return .bool(true)
                default: throw ProtocolError.malformed("bplist 未知简单值 \(info)")
                }
            case 0x10:  // int：2^info 字节
                let count = 1 << info
                if count == 16 {
                    // 苹果的写法：放不进有符号 64 位的无符号数写成 16 字节，高 8 字节全 0（`.unsigned`）。手机发来的
                    // 随机 64 位流号可能就是这个样子；整条 SETUP 不该因为它解析失败。别的数写成 16 字节的少见
                    // （高 8 字节全 0 的小数、高 8 字节全 1 的负数），都放得进有符号 64 位，照 `.integer` 给。
                    try require(start + 17 <= data.endIndex, "int 越界")
                    let high = readUInt(data, start + 1, 8)
                    let low = readUInt(data, start + 9, 8)
                    guard high == 0 || (high == UInt64.max && low >> 63 == 1) else {
                        throw ProtocolError.malformed("bplist 整型超出 64 位")
                    }
                    if high == 0, low > UInt64(Int64.max) { return .unsigned(low) }
                    return .integer(Int64(bitPattern: low))
                }
                guard count <= 8 else { throw ProtocolError.malformed("bplist 不支持 >64 位整型") }
                try require(start + 1 + count <= data.endIndex, "int 越界")
                return .integer(readInt(data, start + 1, count))
            case 0x20:  // real
                let count = 1 << info
                guard count == 4 || count == 8 else { throw ProtocolError.malformed("bplist real 宽度非法") }
                try require(start + 1 + count <= data.endIndex, "real 越界")
                if count == 4 {
                    return .real(Double(Float(bitPattern: UInt32(readUInt(data, start + 1, 4)))))
                }
                return .real(Double(bitPattern: readUInt(data, start + 1, 8)))
            case 0x30:  // date：8 字节 double
                try require(start + 9 <= data.endIndex, "date 越界")
                return .date(Double(bitPattern: readUInt(data, start + 1, 8)))
            case 0x40:  // data
                let (count, valueStart) = try sizedCount(start: start, info: info)
                try require(valueStart + count <= data.endIndex, "data 越界")
                return .data(Data(data[valueStart..<valueStart + count]))
            case 0x50:  // ASCII 字符串
                let (count, valueStart) = try sizedCount(start: start, info: info)
                try require(valueStart + count <= data.endIndex, "ascii 越界")
                guard let s = String(data: data[valueStart..<valueStart + count], encoding: .ascii)
                else { throw ProtocolError.malformed("bplist ascii 非法") }
                return .string(s)
            case 0x60:  // UTF-16BE 字符串
                let (count, valueStart) = try sizedCount(start: start, info: info)
                let byteCount = count * 2
                try require(valueStart + byteCount <= data.endIndex, "utf16 越界")
                guard
                    let s = String(
                        data: data[valueStart..<valueStart + byteCount], encoding: .utf16BigEndian)
                else { throw ProtocolError.malformed("bplist utf16 非法") }
                return .string(s)
            case 0x80:  // uid
                let count = info + 1
                guard count <= 8 else { throw ProtocolError.malformed("bplist uid 过宽") }
                try require(start + 1 + count <= data.endIndex, "uid 越界")
                return .uid(readUInt(data, start + 1, count))
            case 0xA0, 0xC0:  // array / set
                let (count, refStart) = try sizedCount(start: start, info: info)
                try require(refStart + count * refSize <= data.endIndex, "array refs 越界")
                var items: [Value] = []
                items.reserveCapacity(min(count, BinaryPlist.maxDecodedNodes))
                for i in 0..<count {
                    let ref = try readRef(refStart + i * refSize)
                    items.append(try object(at: ref, depth: depth + 1))
                }
                return .array(items)
            case 0xD0:  // dict
                let (count, refStart) = try sizedCount(start: start, info: info)
                try require(refStart + 2 * count * refSize <= data.endIndex, "dict refs 越界")
                var result: [String: Value] = [:]
                for i in 0..<count {
                    let keyRef = try readRef(refStart + i * refSize)
                    let valRef = try readRef(refStart + (count + i) * refSize)
                    let key = try object(at: keyRef, depth: depth + 1)
                    guard case .string(let keyString) = key else {
                        throw ProtocolError.malformed("bplist 字典键非字符串")
                    }
                    result[keyString] = try object(at: valRef, depth: depth + 1)
                }
                return .dict(result)
            default:
                throw ProtocolError.malformed("bplist 未知对象类型 0x\(String(type, radix: 16))")
            }
        }

        /// info==0xF 时元素数由后随的 int 对象给出；否则 info 即数量。返回（数量, 值起点绝对索引）。
        private func sizedCount(start: Data.Index, info: Int) throws -> (Int, Data.Index) {
            if info != 0x0F { return (info, start + 1) }
            try require(start + 1 < data.endIndex, "size 标记越界")
            let sizeMarker = data[start + 1]
            guard sizeMarker & 0xF0 == 0x10 else { throw ProtocolError.malformed("bplist size 非 int") }
            let sizeBytes = 1 << Int(sizeMarker & 0x0F)
            guard sizeBytes <= 8 else { throw ProtocolError.malformed("bplist size 过宽") }
            try require(start + 2 + sizeBytes <= data.endIndex, "size 越界")
            let count64 = readUInt(data, start + 2, sizeBytes)
            // 上界用总字节数：字符串/数据的 count 是字节/字符数（可超对象数），
            // 数组/字典的引用再由各自的边界检查把关。
            guard count64 <= UInt64(data.count) else {
                throw ProtocolError.malformed("bplist 元素数非法")
            }
            return (Int(count64), start + 2 + sizeBytes)
        }

        private func readRef(_ pos: Data.Index) throws -> Int {
            try require(pos + refSize <= data.endIndex, "ref 越界")
            let ref = readUInt(data, pos, refSize)
            guard ref < UInt64(numObjects) else { throw ProtocolError.malformed("bplist ref 越界") }
            return Int(ref)
        }

        private func require(_ condition: Bool, _ message: String) throws {
            guard condition else { throw ProtocolError.malformed("bplist \(message)") }
        }
    }

    static func readUInt(_ data: Data, _ offset: Data.Index, _ count: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<count { value = (value << 8) | UInt64(data[offset + i]) }
        return value
    }

    static func readInt(_ data: Data, _ offset: Data.Index, _ count: Int) -> Int64 {
        let raw = readUInt(data, offset, count)
        // bplist：1/2/4 字节为无符号，8 字节按有符号（二补）解释。
        if count >= 8 { return Int64(bitPattern: raw) }
        return Int64(raw)
    }
}

extension BinaryPlist.Value {
    /// 照苹果的写法装一个无符号 64 位数：放得进有符号 64 位的是 `.integer`，放不进的是 `.unsigned`
    /// （写出来是 16 字节）。时间戳、随机编号这类会用到最高位的数，自己往外写的时候用它——
    /// 写成 `.integer(Int64(bitPattern:))` 的话，最高位是 1 的写出来是 8 字节的负数。
    public static func uint64(_ value: UInt64) -> BinaryPlist.Value {
        value > UInt64(Int64.max) ? .unsigned(value) : .integer(Int64(value))
    }

    /// 整数的那 64 位：`.integer` 给位型，`.unsigned` 给原值；不是整数是 nil。
    ///
    /// 读随机的 64 位编号用它：同一个编号，对面可能写成 8 字节的负数，也可能写成 16 字节的正数，
    /// 拿来派生密钥、对号的是这 64 位。
    public var bits64: UInt64? {
        switch self {
        case .integer(let signed): return UInt64(bitPattern: signed)
        case .unsigned(let value): return value
        default: return nil
        }
    }
}
