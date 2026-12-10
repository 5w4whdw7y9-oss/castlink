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

/// 百度 CarLife 的通道分帧（参考 CarWithin/OpenXPlay 对真机流量的实现）。
///
/// 七条 TCP 通道（1 命令、2 视频、6 触控…），手机监听、车机连入；
/// 通道 1 和 6 用 8 字节头 `[len:2 BE][0:2][id:4 BE]`，其余 12 字节头
/// `[len:4 BE][0:4][id:4 BE]`；payload 按消息 id 的语义解释（多为 proto2 子集）。
public struct CarLifeMessage: Equatable, Sendable {
    public let channel: Int
    public let id: Int
    public var payload: Data

    public init(channel: Int, id: Int, payload: Data = Data()) {
        self.channel = channel
        self.id = id
        self.payload = payload
    }
}

public enum CarLifeFraming {
    public static let maximumMessageBytes = 67_108_864
    /// 入站上限：只有出站视频通道会有大消息。
    public static let maximumInboundBytes = 4 * 1024 * 1024

    /// 通道 1（命令）与 6（触控）用 8 字节头，其余 12 字节。
    public static func headerSize(_ channel: Int) -> Int {
        channel == 1 || channel == 6 ? 8 : 12
    }

    public static func encode(_ message: CarLifeMessage) throws -> Data {
        let header = headerSize(message.channel)
        guard message.payload.count <= maximumMessageBytes - header else {
            throw ProtocolError.limitExceeded("CarLife 消息")
        }
        var data = Data(capacity: header + message.payload.count)
        if header == 8 {
            guard message.payload.count <= 65535 else {
                throw ProtocolError.limitExceeded("CarLife 短头消息")
            }
            appendBE16(&data, UInt16(message.payload.count))
            appendBE16(&data, 0)
        } else {
            appendBE32(&data, UInt32(message.payload.count))
            appendBE32(&data, 0)
        }
        appendBE32(&data, UInt32(truncatingIfNeeded: message.id))
        data.append(message.payload)
        return data
    }

    /// 从缓冲取出一个完整消息；不足返回 nil；长度非法抛错。
    public static func take(from buffer: inout Data, channel: Int) throws -> CarLifeMessage? {
        let size = headerSize(channel)
        guard buffer.count >= size else { return nil }
        let bytes = [UInt8](buffer.prefix(size))
        let length: Int
        let id: Int
        if size == 8 {
            length = Int(bytes[0]) << 8 | Int(bytes[1])
            id = Int(
                UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8
                    | UInt32(bytes[7]))
        } else {
            length = Int(
                UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8
                    | UInt32(bytes[3]))
            id = Int(
                UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8
                    | UInt32(bytes[11]))
        }
        guard (0...(maximumMessageBytes - size)).contains(length) else {
            throw ProtocolError.malformed("CarLife 消息长度非法")
        }
        guard length <= maximumInboundBytes else {
            throw ProtocolError.limitExceeded("CarLife 入站消息")
        }
        guard buffer.count >= size + length else { return nil }
        let start = buffer.startIndex + size
        let payload = Data(buffer[start..<(start + length)])
        buffer.removeSubrange(buffer.startIndex..<(start + length))
        return CarLifeMessage(channel: channel, id: id, payload: payload)
    }

    private static func appendBE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendBE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value >> 24))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
