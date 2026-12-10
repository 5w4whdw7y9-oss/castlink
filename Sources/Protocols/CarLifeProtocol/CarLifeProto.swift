// 本文件的一部分代码改写自开源项目 CarWithin（https://github.com/xmz28/CarWithin，对照的提交 cffbf58）的
// `App/CarLifeOutput.swift`。那个文件的文件头原文（版权行、许可标识、出处说明照抄）：
//
//     // SPDX-FileCopyrightText: 2026 OpenXPlay.org
//     // SPDX-License-Identifier: AGPL-3.0-only
//     // Swift port of OpenXPlay-Stream kotlin/carlife (CarlifeFraming, Proto, CarlifeCrypto, CarlifeInput,
//     // CarlifeSession, CarlifeOutput, ReceiverProfile). Experimental; see THIRD_PARTY_NOTICES.txt.
//
// 改写自上游的文件一览见仓库根目录的 `THIRD_PARTY_NOTICES.md`。

import CastLinkCore
import Foundation

/// proto2 的带存在性子集（CarLife 消息载荷用）：
/// varint 字段收进 `integers`、长度前缀字段收进 `strings`（保留重复），
/// fixed32/64 与组（group）跳过、未知字段不解释；深度与边界全部防御。
public struct CarLifeProto: Sendable {
    public private(set) var integers: [Int: Int64] = [:]
    public private(set) var strings: [Int: [Data]] = [:]

    public func number(_ field: Int) -> Int64? { integers[field] }
    public func text(_ field: Int) -> String? {
        strings[field]?.last.map { String(decoding: $0, as: UTF8.self) }
    }
    public func bytes(_ field: Int) -> Data? { strings[field]?.last }
    public func messages(_ field: Int) -> [CarLifeProto] {
        (strings[field] ?? []).compactMap { try? CarLifeProto(parsing: $0) }
    }

    public init(parsing data: Data) throws {
        let bytes = [UInt8](data)
        var offset = 0

        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<10 {
                guard offset < bytes.count else { throw ProtocolError.malformed("protobuf 截断") }
                let next = bytes[offset]
                offset += 1
                if index == 9, next > 1 { throw ProtocolError.malformed("varint 溢出") }
                value |= UInt64(next & 127) << UInt64(index * 7)
                if next < 128 { return value }
            }
            throw ProtocolError.malformed("varint 非法")
        }

        func skip(_ count: Int) throws {
            guard count >= 0, count <= bytes.count - offset else {
                throw ProtocolError.malformed("protobuf 越界")
            }
            offset += count
        }

        func field(_ tag: UInt64, depth: Int, collect: Bool) throws {
            guard depth < 32, (1...536_870_911).contains(tag >> 3) else {
                throw ProtocolError.malformed("protobuf 字段号非法")
            }
            let number = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                let value = try varint()
                if collect { integers[number] = Int64(bitPattern: value) }
            case 1:
                try skip(8)
            case 2:
                let length = try varint()
                guard length <= UInt64(bytes.count - offset) else {
                    throw ProtocolError.malformed("protobuf 长度越界")
                }
                let end = offset + Int(length)
                if collect { strings[number, default: []].append(Data(bytes[offset..<end])) }
                offset = end
            case 3:
                while true {
                    let nested = try varint()
                    if nested & 7 == 4 {
                        guard nested >> 3 == UInt64(number) else {
                            throw ProtocolError.malformed("group 不匹配")
                        }
                        break
                    }
                    try field(nested, depth: depth + 1, collect: false)
                }
            case 5:
                try skip(4)
            default:
                throw ProtocolError.malformed("protobuf 线类型非法")
            }
        }

        while offset < bytes.count {
            try field(try varint(), depth: 0, collect: true)
        }
    }
}

/// proto2 子集写入器（值语义链式 API）。
///
/// 字段号必须在 1…536870911 之间（protobuf 的规定）；不在范围里的写入被忽略，不会崩。
public struct CarLifeProtoWriter: Sendable {
    public private(set) var data = Data()

    public init() {}

    private static func isValid(_ field: Int) -> Bool { (1...536_870_911).contains(field) }

    private mutating func varint(_ number: UInt64) {
        var value = number
        while value & ~UInt64(127) != 0 {
            data.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        data.append(UInt8(value))
    }

    public func number(_ field: Int, _ value: Int64) -> Self {
        guard Self.isValid(field) else { return self }
        var copy = self
        copy.varint(UInt64(field) << 3)
        copy.varint(UInt64(bitPattern: value))
        return copy
    }

    public func text(_ field: Int, _ value: String) -> Self {
        bytes(field, Data(value.utf8))
    }

    public func bytes(_ field: Int, _ value: Data) -> Self {
        guard Self.isValid(field) else { return self }
        var copy = self
        copy.varint(UInt64(field) << 3 | 2)
        copy.varint(UInt64(value.count))
        copy.data.append(value)
        return copy
    }
}
