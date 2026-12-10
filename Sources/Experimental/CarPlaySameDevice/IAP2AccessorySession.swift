import CastLinkCore
import Foundation

/// 纯同步、无 I/O 的同机 iAP2 配件状态机。
///
/// 完整覆盖建链（Presence / SYN / ACK）→ 配件认证（`0xAA00–0xAA05`）→ 配件识别（`0x1D00–0x1D03`）
/// → 等待 CarPlay 可用通知（`0x4300`）→ 下发无线会话启动（`0x4301`）的全部协议时序与边界校验。
/// 不持锁、不起任务、不碰私有框架与证书内容，便于确定性单测与故障注入。
public struct IAP2AccessorySession: Sendable {
    /// 会话推进阶段。
    public enum Phase: Sendable, Equatable {
        case idle
        case probing
        case linked(session: UInt8)
        case authenticated
        case identified
        case sessionRequested
        case controlConnected
        case failed(FailureReason)
    }

    /// 签名器调用阶段（用于强类型失败归因，绝不携带自由文本）。
    public enum SignerStep: String, Sendable, Equatable {
        case certificateChain = "certificate_chain"
        case sign
    }

    /// 帧解析/结构异常类别（用于强类型失败归因，绝不携带自由文本或对端原文）。
    public enum MalformedKind: String, Sendable, Equatable {
        case linkDecode = "link_decode"
        case synTooShort = "syn_too_short"
        case reassemblyOverflow = "reassembly_overflow"
        case controlLength = "control_length"
        case missingChallenge = "missing_challenge"
        case messageEncode = "message_encode"
    }

    /// 强类型协议失败原因（全部枚举化，绝不含自由文本）。
    public enum FailureReason: Sendable, Equatable {
        case linkReset
        case malformedFrame(MalformedKind)
        case authenticationRejected
        case identificationRejected([UInt16])
        case carPlayBeforeReady
        case signerFailed(SignerStep)

        /// 供结构化诊断写入的稳定短代号（零敏感字节、零自由文本）。
        public var reasonCode: String {
            switch self {
            case .linkReset: return "link_reset"
            case .malformedFrame(let kind): return "malformed.\(kind.rawValue)"
            case .authenticationRejected: return "auth_rejected"
            case .identificationRejected: return "id_rejected"
            case .carPlayBeforeReady: return "carplay_before_ready"
            case .signerFailed(let step): return "signer.\(step.rawValue)"
            }
        }
    }

    /// `0x4300`（CarPlay 可用通知）里单项传输可用状态（仅协议组号、状态码与子参数编号/长度，零自由文本）。
    public struct CarPlayTransportStatus: Sendable, Equatable {
        public let groupID: UInt16
        public let state: UInt8?
        /// 嵌套子参数的 `编号:字节长` 摘要（如 `0:1,1:4`），不含任何内容字节。
        public let paramShapes: String

        public init(groupID: UInt16, state: UInt8?, paramShapes: String = "") {
            self.groupID = groupID
            self.state = state
            self.paramShapes = paramShapes
        }
    }

    /// 状态机向上层汇报的离散事件（供结构化诊断与生命周期联动）。
    public enum Event: Sendable, Equatable {
        case presenceReceived
        case linkEstablished(session: UInt8)
        /// 收到对端控制会话消息（只含消息号与字节长度，绝不含消息体字节）。
        case messageReceived(id: UInt16, bytes: Int)
        /// 发出控制会话消息（只含消息号与字节长度，绝不含证书/签名/密码字节）。
        case messageSent(id: UInt16, bytes: Int)
        case authenticated
        case identified
        case carPlayAvailable(transports: [CarPlayTransportStatus])
        case sessionRequested
        case failed(FailureReason)
    }

    /// 一次输入驱动的纯输出：待发出的 iAP2 帧字节 + 状态事件。
    public struct StepOutput: Sendable, Equatable {
        public var outboundFrames: [Data]
        public var events: [Event]

        public init(outboundFrames: [Data] = [], events: [Event] = []) {
            self.outboundFrames = outboundFrames
            self.events = events
        }
    }

    /// 构造会话所需的不变启动参数。
    public struct Parameters: Sendable, Equatable {
        public let accessoryName: String
        public let deviceID: String
        public let localAddress: String
        public let controlPort: UInt16
        public let wifi: IAP2WiFiParameters?

        public init(
            accessoryName: String,
            deviceID: String,
            localAddress: String,
            controlPort: UInt16,
            wifi: IAP2WiFiParameters?
        ) {
            self.accessoryName = accessoryName
            self.deviceID = deviceID
            self.localAddress = localAddress
            self.controlPort = controlPort
            self.wifi = wifi
        }
    }

    public static let maxControlReassemblyBytes = 65535

    public private(set) var phase: Phase = .idle
    public private(set) var isLinked = false
    public private(set) var isAuthenticated = false
    public private(set) var isIdentified = false
    public private(set) var hasRequestedSession = false
    /// 手机报过「车载界面可用」（`0x4300`）没有：报过才发得了 `0x4301`。
    ///
    /// 和 `hasRequestedSession` 不是一回事。手机没等我们请就自己连进来的那种（上一次投屏请过它、它还在连，
    /// App 重开后自动开投就是这样），`0x4300` 到的时候控制口已经接入，我们没请，`hasRequestedSession` 一直
    /// 是假的。之后它断了要再请它，凭的是这一个——原来凭 `hasRequestedSession`，这种投屏断了以后一条
    /// `0x4301` 都发不出去，连着的那个状态也不复位，等它回来的时限当场就散了：画面停在最后一幅上没有人管
    ///（否则断线后画面会一直停在最后一帧，直到接收端退出才结束）。
    public private(set) var hasHeardCarPlayAvailable = false
    public private(set) var isControlAccepted = false
    public private(set) var isControlConnected = false

    private let parameters: Parameters
    private var decoder = IAP2LinkDecoder()
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var controlSessionID: UInt8 = 1
    private var reassembly = Data()

    public init(parameters: Parameters) {
        self.parameters = parameters
    }

    /// 启动探测：发出 iAP2 Presence 魔数。
    public mutating func begin() -> StepOutput {
        phase = .probing
        return StepOutput(outboundFrames: [IAP2LinkPacket.presence])
    }

    /// 生成初始 SYN 帧（上层在 Presence 之后等待 `synDelay` 时调用）。
    public func makeInitialSYN() throws -> Data {
        try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.syn,
            sequence: sequence,
            acknowledgement: 0,
            session: 0,
            payload: IAP2AccessoryMessages.initialSYNPayload
        ).encoded()
    }

    /// 上层收到本机 AirPlay 控制 TCP 连接接入（尚未完成配对/验证）后调用，立即阻止后续 `0x4301` 重发。
    public mutating func markControlAccepted() {
        isControlAccepted = true
    }

    /// 接入的控制连接在起流前断开且控制口已无活跃连接时调用：重新放开 `0x4301` 重发（含收到 `0x4300` 时的重发）。
    /// 已经起流（`markControlConnected`）后调用无效。
    public mutating func markControlLost() {
        guard !isControlConnected else { return }
        isControlAccepted = false
    }

    /// 已起流后控制连接全部断开、需要重新请手机回连时调用：
    /// 复位连接态，重新放开 `0x4301` 定时重发与收到 `0x4300` 时的重发。
    ///
    /// 请没请过它都复位：连着的那个状态留着不动的话，上层等它回来的时限、重发、重新关联全都当它还连着，
    /// 一样也不做（见 `hasHeardCarPlayAvailable`）。
    public mutating func markControlDisconnectedForReconnect() {
        guard isControlConnected else { return }
        isControlConnected = false
        isControlAccepted = false
        if case .failed = phase { return }
        phase = phaseWithoutControl
    }

    /// 控制口没连着的时候该在哪一步：照已经走到的那几样往回数。
    private var phaseWithoutControl: Phase {
        if hasRequestedSession { return .sessionRequested }
        if isIdentified { return .identified }
        if isAuthenticated { return .authenticated }
        if isLinked { return .linked(session: controlSessionID) }
        return .probing
    }

    /// 上层收到本机 AirPlay 控制连接完成鉴权/起流后调用，标记已连上，防止重发 `0x4301`。
    public mutating func markControlConnected() {
        isControlAccepted = true
        isControlConnected = true
        if case .failed = phase { return }
        phase = .controlConnected
    }

    /// 喂入一段从本机配件端点收到的原始字节，产出全部待发送帧与状态事件。
    /// - Parameter localAddress: 可选当前本机地址；若收到 `0x4300` 需要发/重发 `0x4301` 且 DHCP 已换 IP，优先使用此地址。
    public mutating func receive(
        _ data: Data, signer: any CarPlayAuthSigner, localAddress: String? = nil
    ) -> StepOutput {
        if case .failed = phase { return StepOutput() }
        var output = StepOutput()
        do {
            for linkEvent in try decoder.append(data) {
                switch linkEvent {
                case .presence:
                    output.events.append(.presenceReceived)
                case .packet(let packet):
                    try handlePacket(
                        packet, signer: signer, localAddress: localAddress, output: &output)
                    if case .failed = phase { return output }
                }
            }
        } catch {
            fail(.malformedFrame(.linkDecode), output: &output)
        }
        return output
    }

    /// 供结构化诊断写入的当前阶段短代号（零自由文本）。
    public var phaseDiagnosticName: String {
        switch phase {
        case .idle: return "idle"
        case .probing: return "probing"
        case .linked: return "linked"
        case .authenticated: return "authenticated"
        case .identified: return "identified"
        case .sessionRequested: return "session_requested"
        case .controlConnected: return "control_connected"
        case .failed: return "failed"
        }
    }

    /// 当 `makeCustomStartSession` 返回空帧时的固定归因短代号。
    public func startSessionSkipReason(allowAfterConnect: Bool = false) -> String {
        if case .failed = phase { return "failed" }
        if !allowAfterConnect && isControlConnected { return "already_connected" }
        return "not_ready"
    }

    /// 在已收到 `0x4300` 但控制口尚未连上时重发 `0x4301`（对齐参考实现 3 / 6 / 9 秒重试）。
    /// 若提供了 `localAddress`（例如自动重关联后 DHCP 换了新 IP），优先使用新地址。
    public mutating func makeResendStartSession(localAddress: String? = nil) -> StepOutput {
        makeCustomStartSession(wifi: parameters.wifi, localAddress: localAddress)
    }

    /// 构造并发送一条指定 Wi‑Fi 参数（及可选新本机地址）的 `0x4301` 帧（用于重发与自动重关联）。
    /// - Parameter allowAfterConnect: 为 `true` 时允许在控制口已接入/已连上后仍发送（仅用于步 A 已发后的步 B 善后清占位网）。
    public mutating func makeCustomStartSession(
        wifi: IAP2WiFiParameters?, localAddress: String? = nil, allowAfterConnect: Bool = false
    ) -> StepOutput {
        guard isAuthenticated, isIdentified, hasHeardCarPlayAvailable,
            allowAfterConnect || !isControlConnected
        else {
            return StepOutput()
        }
        if case .failed = phase { return StepOutput() }
        let address = (localAddress?.isEmpty == false ? localAddress : nil) ?? parameters.localAddress
        var output = StepOutput()
        do {
            let startMessage = try IAP2AccessoryMessages.buildStartSession(
                address: address,
                port: parameters.controlPort,
                deviceID: parameters.deviceID,
                wifi: wifi)
            try appendControlPacket(startMessage, to: &output)
        } catch {
            fail(.malformedFrame(.messageEncode), output: &output)
            return output
        }
        // 手机自己连进来的那种，这是头一回真的请它：从这以后算请过。控制口还连着时发的（步 B 善后）不改阶段。
        if !hasRequestedSession {
            hasRequestedSession = true
            if !isControlConnected { phase = .sessionRequested }
        }
        return output
    }

    private mutating func handlePacket(
        _ packet: IAP2LinkPacket, signer: any CarPlayAuthSigner, localAddress: String?,
        output: inout StepOutput
    ) throws {
        // 链路重置（兼容 RST 0x10 与 CarWithin 判定的 0x20 位）。
        if (packet.control & (IAP2LinkPacket.Control.eak | IAP2LinkPacket.Control.rst)) != 0 {
            acknowledgement = packet.sequence
            fail(.linkReset, output: &output)
            return
        }

        if (packet.control & IAP2LinkPacket.Control.syn) != 0 {
            guard packet.payload.count >= 13 else {
                fail(.malformedFrame(.synTooShort), output: &output)
                return
            }
            if isLinked {
                // 重复 SYN 重传：按当前 ack 重回 ACK，不把已推进的 phase 倒退回 .linked。
                output.outboundFrames.append(try makeACK())
                return
            }
            acknowledgement = packet.sequence
            controlSessionID = packet.payload[packet.payload.startIndex + 10]
            isLinked = true
            phase = .linked(session: controlSessionID)
            output.outboundFrames.append(try makeACK())
            output.events.append(.linkEstablished(session: controlSessionID))
            return
        }

        guard isLinked, packet.session == controlSessionID, !packet.payload.isEmpty else {
            return
        }

        acknowledgement = packet.sequence
        output.outboundFrames.append(try makeACK())

        // 对重传包去重：照常回 ACK，不重复消费控制消息载荷。
        if lastPayloadSequence == packet.sequence { return }
        lastPayloadSequence = packet.sequence

        guard reassembly.count + packet.payload.count <= Self.maxControlReassemblyBytes else {
            fail(.malformedFrame(.reassemblyOverflow), output: &output)
            return
        }
        reassembly.append(packet.payload)

        while reassembly.count >= 6 {
            let base = reassembly.startIndex
            let length = (Int(reassembly[base + 2]) << 8) | Int(reassembly[base + 3])
            guard length >= 6 else {
                fail(.malformedFrame(.controlLength), output: &output)
                return
            }
            guard reassembly.count >= length else { break }
            let slice = Data(reassembly.prefix(length))
            reassembly.removeFirst(length)
            let message = try IAP2ControlMessage.decode(slice)
            output.events.append(.messageReceived(id: message.id, bytes: slice.count))
            try handleControlMessage(
                message, signer: signer, localAddress: localAddress, output: &output)
            if case .failed = phase { return }
        }
    }

    private mutating func handleControlMessage(
        _ message: IAP2ControlMessage, signer: any CarPlayAuthSigner, localAddress: String?,
        output: inout StepOutput
    ) throws {
        switch message.id {
        case IAP2AccessoryMessages.requestCertificate:
            let chain: Data
            do {
                chain = try signer.certificateChain()
            } catch {
                fail(.signerFailed(.certificateChain), output: &output)
                return
            }
            let reply = IAP2ControlMessage(
                id: IAP2AccessoryMessages.certificateResponse,
                parameters: [IAP2ControlParam(id: 0, value: chain)])
            try appendControlPacket(reply, to: &output)

        case IAP2AccessoryMessages.requestChallenge:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else {
                fail(.malformedFrame(.missingChallenge), output: &output)
                return
            }
            let signature: Data
            do {
                signature = try signer.sign(challenge: challenge)
            } catch {
                fail(.signerFailed(.sign), output: &output)
                return
            }
            let reply = IAP2ControlMessage(
                id: IAP2AccessoryMessages.challengeResponse,
                parameters: [IAP2ControlParam(id: 0, value: signature)])
            try appendControlPacket(reply, to: &output)

        case IAP2AccessoryMessages.authenticationFailed:
            fail(.authenticationRejected, output: &output)

        case IAP2AccessoryMessages.authenticationSucceeded:
            isAuthenticated = true
            phase = .authenticated
            output.events.append(.authenticated)

        case IAP2AccessoryMessages.startIdentification:
            let reply = try IAP2AccessoryMessages.buildIdentification(
                name: parameters.accessoryName, deviceID: parameters.deviceID)
            try appendControlPacket(reply, to: &output)

        case IAP2AccessoryMessages.identificationAccepted:
            isIdentified = true
            phase = .identified
            output.events.append(.identified)

        case IAP2AccessoryMessages.identificationRejected:
            let rejectedIDs = message.parameters.map(\.id)
            fail(.identificationRejected(rejectedIDs), output: &output)

        case IAP2AccessoryMessages.carPlayAvailable:
            guard isAuthenticated, isIdentified else {
                fail(.carPlayBeforeReady, output: &output)
                return
            }
            let statuses = message.parameters.map { param in
                Self.transportStatus(groupID: param.id, value: param.value)
            }
            output.events.append(.carPlayAvailable(transports: statuses))
            hasHeardCarPlayAvailable = true
            // 控制口接入前，每次收到 0x4300 均发送/重发 0x4301（对齐参考实现，防 9 秒后再次报可用时漏发）。
            guard !isControlAccepted, !isControlConnected else { return }
            let address = (localAddress?.isEmpty == false ? localAddress : nil) ?? parameters.localAddress
            let startMessage = try IAP2AccessoryMessages.buildStartSession(
                address: address,
                port: parameters.controlPort,
                deviceID: parameters.deviceID,
                wifi: parameters.wifi)
            try appendControlPacket(startMessage, to: &output)
            let isFirstRequest = !hasRequestedSession
            hasRequestedSession = true
            phase = .sessionRequested
            if isFirstRequest {
                output.events.append(.sessionRequested)
            }

        default:
            break
        }
    }

    /// `0x4300` 每一项的值本身是一组嵌套参数，状态在其中 0 号参数的第一个字节；
    /// 只有一个字节的写法也认。
    /// 同时提取各嵌套子参数的 `编号:字节长`（零内容字节）。
    private static func transportStatus(groupID: UInt16, value: Data) -> CarPlayTransportStatus {
        if let nested = try? IAP2ControlParam.decodeAll(value), !nested.isEmpty {
            let state = nested.first(where: { $0.id == 0 })?.value.first
            let shapes = nested.map { "\($0.id):\($0.value.count)" }.joined(separator: ",")
            return CarPlayTransportStatus(groupID: groupID, state: state, paramShapes: shapes)
        }
        let fallbackState = value.count == 1 ? value.first : nil
        return CarPlayTransportStatus(groupID: groupID, state: fallbackState, paramShapes: "")
    }

    private func makeACK() throws -> Data {
        try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack,
            sequence: sequence,
            acknowledgement: acknowledgement,
            session: 0
        ).encoded()
    }

    private mutating func appendControlPacket(
        _ message: IAP2ControlMessage, to output: inout StepOutput
    ) throws {
        let encoded = try message.encoded()
        sequence &+= 1
        let frame = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack,
            sequence: sequence,
            acknowledgement: acknowledgement,
            session: controlSessionID,
            payload: encoded
        ).encoded()
        output.outboundFrames.append(frame)
        output.events.append(.messageSent(id: message.id, bytes: encoded.count))
    }

    private mutating func fail(_ reason: FailureReason, output: inout StepOutput) {
        phase = .failed(reason)
        output.events.append(.failed(reason))
    }
}
