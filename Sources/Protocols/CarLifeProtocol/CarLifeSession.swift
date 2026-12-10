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

/// CarLife 会话状态机（纯内核，无 I/O）：吃进站消息、吐出站消息与事件。
/// 时序对齐 CarWithin/OpenXPlay 的真机实现。
public final class CarLifeSession {
    public struct TouchPoint: Equatable, Sendable {
        public let id: Int
        /// 归一化 0…1。
        public let x: Double
        public let y: Double
    }

    public enum Event: Equatable, Sendable {
        case established(String)
        case displayNegotiated(width: Int, height: Int, fps: Int, channel: Int)
        case streamingStarted
        case streamingPaused
        case encryptionEnabled
        case touches([TouchPoint])
        case input(InputEvent)
        case keyframeRequested(String)
    }

    public enum Output: Equatable, Sendable {
        case send(CarLifeMessage)
        case event(Event)
    }

    /// 3.x 车机（协议 1）不挑战认证、参数集只收一次；4.x（协议 3/4）每个关键帧带参数集。
    public enum Profile: Equatable, Sendable {
        case legacy
        case current

        init?(major: Int64) {
            switch major {
            case 1: self = .legacy
            case 3, 4: self = .current
            default: return nil
            }
        }
    }

    private let brand: String
    private let model: String
    private let sdk: String
    private let width: Int
    private let height: Int
    private let maxFPS: Int
    private let random: @Sendable (Int) -> Data

    public private(set) var profile: Profile?
    public private(set) var authenticated = false
    public private(set) var streaming = false
    public private(set) var fps: Int
    public private(set) var encoderChannel = 1
    private let cipher = CarLifeContentCipher()
    private var deviceSent = false
    private var authAnswered = false
    private var authAccepted = false
    private var encryptionRequested = false
    private var waitingForKeyframe = true
    private var parameterSetsSent = false
    private var touches: [TouchPoint] = []

    public init(
        brand: String = "CastLink", model: String = "Relay", sdk: String = "1",
        width: Int, height: Int, maxFPS: Int,
        random: @escaping @Sendable (Int) -> Data
    ) {
        self.brand = brand
        self.model = model
        self.sdk = sdk
        // 尺寸与帧率至少是 1：触控坐标要除以宽高，0 会除出无穷大。
        self.width = max(1, width)
        self.height = max(1, height)
        self.maxFPS = max(1, maxFPS)
        self.fps = max(1, maxFPS)
        self.random = random
    }

    // MARK: - 进站

    public func receive(_ wire: CarLifeMessage) throws -> [Output] {
        // CarLife 只有七条通道。别的通道号说明调用方接错了线，回包也无处可发。
        guard (1...7).contains(wire.channel) else { throw ProtocolError.malformed("CarLife 通道号非法") }
        let message = try cipher.open(wire)
        guard profile != nil || message.id == 98305 else { return [] }

        func proto() throws -> CarLifeProto { try CarLifeProto(parsing: message.payload) }

        switch message.id {
        case 98305:
            guard profile == nil else { throw ProtocolError.malformed("重复版本协商") }
            let payload = try proto()
            guard let major = payload.number(1), let selected = Profile(major: major) else {
                throw ProtocolError.negotiationFailed("CarLife 协议版本不支持")
            }
            profile = selected
            return [send(1, 65538, CarLifeProtoWriter().number(1, 1).number(2, major).data)]
        case 98343, 98307:
            return sendDevice()
        case 98376:
            guard deviceSent else { throw ProtocolError.malformed("时序错误：未发设备信息") }
            guard let challenge = try proto().text(1) else {
                throw ProtocolError.malformed("认证挑战缺失")
            }
            let answer = try CarLifeAuth.answer(
                brand: brand, model: model, sdk: sdk, challenge: challenge)
            authAnswered = true
            return [send(1, 65609, CarLifeProtoWriter().text(1, answer).data)]
        case 98378:
            guard authAnswered else { throw ProtocolError.malformed("时序错误：未应答挑战") }
            guard try proto().number(1) == 1 else {
                throw ProtocolError.authenticationFailed("CarLife 认证被拒")
            }
            authAccepted = true
            return [send(1, 65611, CarLifeProtoWriter().number(1, 1).data)]
        case 98380:
            guard authAccepted else { throw ProtocolError.malformed("时序错误：认证未通过") }
            var outputs = established("认证通过")
            let flags: [(String, Int64)] = [
                ("AAC_SUPPORT", 0), ("CONTENT_ENCRYPTION", 0), ("CONNECT_TYPE", 5),
            ]
            var writer = CarLifeProtoWriter().number(1, Int64(flags.count))
            for (key, value) in flags {
                writer = writer.bytes(
                    2, CarLifeProtoWriter().text(1, key).number(2, value).data)
            }
            outputs.append(send(1, 65617, writer.data))
            return outputs
        case 98386:
            let wantsEncryption = try proto().messages(2).contains {
                $0.text(1) == "CONTENT_ENCRYPTION" && $0.number(2) == 1
            }
            if wantsEncryption, !encryptionRequested, !cipher.active {
                encryptionRequested = true
                return [send(1, 65642)]
            }
            return []
        case 98411:
            guard authenticated, !cipher.active else {
                throw ProtocolError.malformed("时序错误：加密协商")
            }
            guard let key = try proto().text(1) else {
                throw ProtocolError.malformed("公钥缺失")
            }
            let negotiated = try CarLifeKeyExchange.negotiate(
                publicKeyBase64: key, random: random)
            try cipher.install(key: negotiated.aesKey)
            return [
                send(1, 65644, CarLifeProtoWriter().text(1, negotiated.encryptedBase64).data)
            ]
        case 98413:
            guard !cipher.active else { throw ProtocolError.malformed("加密已生效") }
            return [send(1, 65646)]
        case 98415:
            try cipher.activate()
            return [.event(.encryptionEnabled)]
        case 98311:
            var outputs: [Output] = []
            if !authenticated, profile == .legacy { outputs += established("车机无需认证") }
            guard authenticated else { throw ProtocolError.malformed("时序错误：视频协商") }
            let payload = try proto()
            guard let rawWidth = payload.number(1), let rawHeight = payload.number(2),
                (16...16384).contains(rawWidth), (16...16384).contains(rawHeight)
            else { throw ProtocolError.malformed("车机屏幕参数非法") }
            let requestedFPS = Int(payload.number(3) ?? 0)
            fps = requestedFPS > 0 ? min(max(requestedFPS, 1), maxFPS) : maxFPS
            encoderChannel = message.channel
            outputs.append(
                .event(
                    .displayNegotiated(
                        width: Int(rawWidth), height: Int(rawHeight), fps: fps,
                        channel: encoderChannel)))
            outputs.append(
                send(
                    encoderChannel, 65544,
                    CarLifeProtoWriter().number(1, Int64(width)).number(2, Int64(height))
                        .number(3, Int64(fps)).data))
            return outputs
        case 98313:
            guard authenticated else { throw ProtocolError.malformed("时序错误：开始投屏") }
            streaming = true
            waitingForKeyframe = true
            return [.event(.streamingStarted), .event(.keyframeRequested("车机请求画面"))]
        case 98314:
            streaming = false
            var outputs: [Output] = [.event(.streamingPaused)]
            if !touches.isEmpty {
                touches.removeAll()
                outputs.append(.event(.touches([])))
            }
            return outputs
        case 425985, 425998:
            guard authenticated else { return [] }
            return (try? touch(message.payload, raw: message.id == 425998)) ?? []
        case 425992:
            guard authenticated, let code = try? proto().number(1),
                let event = Self.input(forAndroidKey: code)
            else { return [] }
            return [.event(.input(event))]
        default:
            return []  // 心跳与未知扩展不回包。
        }
    }

    // MARK: - 出站视频

    /// 投一帧（NAL 单元，不带起始码）。按协议门控：等关键帧、按 profile 决定参数集携带方式；
    /// `pendingBytes` 为视频通道积压（超过 1MiB 则跳到下一关键帧并请求 IDR）。
    public func video(
        picture: [Data], keyframe: Bool, parameterSets: [Data], pendingBytes: Int = 0
    ) -> [Output] {
        guard authenticated, streaming, let profile else { return [] }
        if waitingForKeyframe {
            guard keyframe else { return [] }
            waitingForKeyframe = false
        } else if !keyframe, pendingBytes > 1024 * 1024 {
            waitingForKeyframe = true
            return [.event(.keyframeRequested("网络积压"))]
        }
        var units = picture
        if keyframe {
            switch profile {
            case .current:
                units = parameterSets + picture
            case .legacy:
                let idr = Array(picture.drop { ($0.first ?? 0) & 0x1F != 5 })
                if !idr.isEmpty {
                    units = (parameterSetsSent ? [] : parameterSets) + idr
                    // 真的发出去过才算数：这个关键帧没带参数集的话，下一个带的还要发。
                    if !parameterSets.isEmpty { parameterSetsSent = true }
                }
            }
        }
        var annexB = Data(capacity: units.reduce(0) { $0 + 4 + $1.count })
        for unit in units {
            annexB.append(contentsOf: [0, 0, 0, 1])
            annexB.append(unit)
        }
        return [send(2, 131073, annexB)]
    }

    /// 心跳（上层超过 1 秒无发送时调用）。
    public func heartbeat(hasVideoChannel: Bool) -> [Output] {
        guard profile != nil else { return [] }
        return [send(hasVideoChannel ? 2 : 1, 131074)]
    }

    // MARK: - 私有

    private func established(_ reason: String) -> [Output] {
        authenticated = true
        return [.event(.established(reason))]
    }

    private func sendDevice() -> [Output] {
        guard !deviceSent else { return [] }
        deviceSent = true
        return [
            send(
                1, 65540,
                CarLifeProtoWriter().text(1, "Android").text(4, brand).text(14, model)
                    .text(20, sdk).text(24, "4.0.0").data)
        ]
    }

    private func send(_ channel: Int, _ id: Int, _ payload: Data = Data()) -> Output {
        // 加密生效之后这里一定加密：`seal` 不会失败，不存在「加密不成就发明文」这条路。
        .send(cipher.seal(CarLifeMessage(channel: channel, id: id, payload: payload)))
    }

    /// 触控：action 低字节 0 down/1 up/2 move/3 cancel/5 pointer-down/6 pointer-up(高8位=索引)。
    private func touch(_ payload: Data, raw: Bool) throws -> [Output] {
        var contacts: [(id: Int, x: Int, y: Int)] = []
        let action: Int
        if raw {
            let bytes = [UInt8](payload)
            guard bytes.count >= 4, (bytes.count - 4) % 5 == 0, (bytes.count - 4) / 5 <= 10
            else { throw ProtocolError.malformed("触控数据非法") }
            action = Int(
                Int32(
                    bitPattern: UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16
                        | UInt32(bytes[2]) << 8 | UInt32(bytes[3])))
            var offset = 4
            while offset < bytes.count {
                contacts.append(
                    (
                        Int(bytes[offset]),
                        Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]),
                        Int(bytes[offset + 3]) << 8 | Int(bytes[offset + 4])
                    ))
                offset += 5
            }
        } else {
            let proto = try CarLifeProto(parsing: payload)
            guard let value = proto.number(1) else { throw ProtocolError.malformed("触控缺 action") }
            action = Int(truncatingIfNeeded: value)
            if let x = proto.number(2), let y = proto.number(3) {
                contacts.append((0, Int(x), Int(y)))
            } else {
                guard [1, 3, 6].contains(action & 255) else {
                    throw ProtocolError.malformed("触控缺坐标")
                }
            }
            let px = Int(proto.number(4) ?? 0)
            let py = Int(proto.number(5) ?? 0)
            if px != 0 || py != 0 { contacts.append((1, px, py)) }
        }
        let masked = action & 255
        guard [0, 1, 2, 3, 5, 6].contains(masked) else {
            throw ProtocolError.malformed("触控 action 非法")
        }

        func point(_ c: (id: Int, x: Int, y: Int)) -> TouchPoint {
            TouchPoint(
                id: c.id, x: min(max(Double(c.x) / Double(width), 0), 1),
                y: min(max(Double(c.y) / Double(height), 0), 1))
        }
        let valid = contacts.filter { (0...9).contains($0.id) }

        func merge(_ update: [(id: Int, x: Int, y: Int)]) {
            for contact in update {
                if let index = touches.firstIndex(where: { $0.id == contact.id }) {
                    touches[index] = point(contact)
                } else {
                    touches.append(point(contact))
                }
            }
        }

        var outputs: [Output] = []
        switch masked {
        case 1, 3:
            // 先把手指移到抬起位置，再整体释放。
            let moved = valid.filter { contact in touches.contains { $0.id == contact.id } }
            if !moved.isEmpty {
                merge(moved)
                outputs.append(.event(.touches(touches)))
            }
            touches.removeAll()
        case 6:
            let releasedIndex = (action >> 8) & 255
            let releasedID =
                contacts.indices.contains(releasedIndex)
                ? contacts[releasedIndex].id
                : touches.indices.contains(releasedIndex) ? touches[releasedIndex].id : nil
            merge(valid)
            if let releasedID {
                outputs.append(.event(.touches(touches)))
                touches.removeAll { $0.id == releasedID }
            }
        default:
            var seen = Set<Int>()
            touches = valid.filter { seen.insert($0.id).inserted }.map(point)
        }
        outputs.append(.event(.touches(touches)))
        return outputs
    }

    /// Android keycode → 统一输入事件。
    static func input(forAndroidKey code: Int64) -> InputEvent? {
        switch code {
        case 3: return .key(KeyEvent(.home))
        case 4: return .key(KeyEvent(.back))
        case 19, 21: return .rotary(RotaryEvent(.stepCCW))
        case 20, 22: return .rotary(RotaryEvent(.stepCW))
        case 23, 66: return .rotary(RotaryEvent(.press))
        case 79, 85: return .key(KeyEvent(.playPause))
        case 87: return .key(KeyEvent(.next))
        case 88: return .key(KeyEvent(.previous))
        case 219, 231: return .siri(SiriEvent(.invoke))
        default: return nil
        }
    }
}
