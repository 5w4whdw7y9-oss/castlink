import CastLinkPorts
import Foundation

/// 用蓝牙向车机问一遍它在建网这件事上怎么答：发什么、每一步之前等多久，回答怎么读成记录里放得下的样子。
///
/// 连蓝牙、写块、收块是平台那一层的事；这里给它要写的字节，和一个把收到的块读成「发现」的读器。
extension EasyConnBluetooth {
    /// 探测里的一步：往车机写一帧。
    public struct ProbeStep: Sendable, Equatable {
        /// 记录里的名字（`0x30` 这样）。
        public var name: String
        public var frame: Frame
        /// 写这一步之前等多久（发现服务并订上通知后先等片刻再发第一条）。
        public var waitBefore: TimeSpan
        /// 写完之后等回答等多久。
        public var replyWithin: TimeSpan

        /// 除了同一个命令号的回答，另外这几个命令号的回答也算答了这一步。
        public var alsoAnsweredBy: [String] = []
        /// 对方答「在办」之后隔多久再问、一共最多问几遍（不给是不隔、不限）。
        public var asksAgainAfter: TimeSpan = .milliseconds(0)
        public var asksAtMost: Int?

        /// 这一步要写的各块（见 `EasyConnBluetooth.chunks`：不管一次能写多少，每块最多 20 字节）。`coding` 照
        /// 连上之后定下的那种摆法给；内容过了变换放不进一帧的，一块都没有。
        public func chunks(maximumChunk: Int, coding: PayloadCoding = .plain) -> [Data] {
            guard let wire = EasyConnBluetooth.encode(frame, coding: coding) else { return [] }
            return EasyConnBluetooth.chunks(of: wire, maximumChunk: maximumChunk)
        }
    }

    /// 订上通知后发第一条前的等待时间。
    public static let settleBeforeFirstStep = TimeSpan.seconds(1)
    /// 问能力（`0x30`）等回答的时限。
    public static let capabilityReplyWithin = TimeSpan.seconds(6)
    /// 蓝牙组网阶段总时限，**从蓝牙连上那一刻算**：找服务、订通知、配对、问能力、请建网、
    /// 车机答「在办」之后的再问，都在这里面；再问不重新算。协议没有蓝牙取消建网报文，
    /// 到点直接停表报超时并断开。
    public static let groupingWithin = TimeSpan.seconds(30)
    /// 车机在蓝牙连上约 1.5 秒后主动推来的一条 13 字节裸文本通知（不成帧，记录里叫 `bind`）。
    /// 需要断开时要等它发完再收尾（见 `BluetoothProbeRun.Limits.holdSeconds`）。
    public static let bindNotice = Data("ftBindSuccess".utf8)
    public static let bindNoticeName = "bind"
    /// 「请建网」（`0x50`）车机答「在办」之后隔 1 秒再问，连头一遍最多问 30 遍（受 `groupingWithin`
    /// 30 秒总时限约束，实际问不满 30 遍）；加 1 秒间隔避免短时高频重复请求触发车机报错（实车上曾见过一次弹窗报错）。
    public static let buildNetAsksAgainAfter = TimeSpan.seconds(1)
    public static let buildNetAsksAtMost = 30

    /// 探测要走的几步。
    ///
    /// - Parameters:
    ///   - phoneType: 见 `clientInfo(phoneType:phoneID:)`。
    ///   - phoneID: 同上。
    ///   - requestsBuildNet: 问完能力之后要不要再发建网请求。**默认不发**：建网请求会触发车机开热点，
    ///     只问能力的那一步是只读的。
    /// - Returns: 身份那一条放不下一帧（`phoneID` 太长）时是空的。
    public static func probe(phoneType: Int, phoneID: String, requestsBuildNet: Bool = false) -> [ProbeStep] {
        guard let hello = clientInfo(phoneType: phoneType, phoneID: phoneID) else { return [] }
        var steps = [
            // 我们见过的一版车机以 `0x59` 应答 `0x30`，同样视为已收到并继续下一步。
            ProbeStep(
                name: "0x30", frame: hello, waitBefore: settleBeforeFirstStep,
                replyWithin: capabilityReplyWithin,
                alsoAnsweredBy: ["0x" + String(Command.helloAcknowledged, radix: 16)])
        ]
        if requestsBuildNet {
            // 「请建网」自己没有单独的时限：车机答「在办」就隔一会儿再问，问满了遍数或者到了组网阶段的总时限为止。
            var buildNet = ProbeStep(
                name: "0x50", frame: requestBuildNet, waitBefore: .milliseconds(0),
                replyWithin: groupingWithin)
            buildNet.asksAgainAfter = buildNetAsksAgainAfter
            buildNet.asksAtMost = buildNetAsksAtMost
            steps.append(buildNet)
        }
        return steps
    }

    /// 车机的一条回答，或者一段读不成帧的字节，在记录里的样子。**不带任何值**——只有热点的名称例外
    /// （密码只有长度，在 `fields` 里）。
    public struct ProbeFinding: Sendable, Equatable {
        /// 命令号（`0x30` 这样）；读不成帧的那种是 `-`。
        public var command: String
        /// `0x30` 的回答：`supportFunction=3` 这样（没有这一项是 nil）。`0x50` 的回答：认得的状态的名字
        /// （`succeeded` / `needsPhoneToJoin` / `usesPhoneAccessPoint` / `authPending` / `authFailed`），
        /// 没见过的数原样写。
        public var status: String?
        public var fields: [FieldSize]
        /// 车机热点的名称（回答里带了才有）。
        public var networkName: String?
        /// 读不懂：不成帧（校验、帧尾、长度不对），或者成帧但内容不是 JSON 对象。
        public var malformed: Bool
        /// 到这里为止，后面的步骤不要发了：车机没说它支持建网、回答读不懂，或者建网请求已经有了结果。
        public var stops: Bool
        /// 车机说「在办」（「请建网」答 `status=-1`）：不是最终结果，按间隔再问同一句，
        /// 直到返回热点凭据或达到总时限（实车是否会走这条分支尚未实测验证）。
        public var asksAgain = false
    }

    /// 把车机推来的块读成发现。每次探测新造一个。
    public struct ProbeReader: Sendable {
        private var reassembler = Reassembler()
        private let coding: PayloadCoding

        /// - coding: 连上之后定下的那种摆法下，帧的内容怎么上线。
        public init(coding: PayloadCoding = .plain) {
            self.coding = coding
        }

        public mutating func receive(_ chunk: Data) -> [ProbeFinding] {
            read(chunk).map(\.finding)
        }

        /// 同 `receive`，另外带上「请建网」的结果（`BuildNet`，里面有车机热点的名称和**密码**）。真要去连车机
        /// 热点的那一方用这一个；只为了记录的用 `receive`。交出去的密码只许留在内存里，不许进记录。
        public mutating func read(_ chunk: Data) -> [ProbeReading] {
            // 车机连上一会儿之后自己推来的那一条裸文本通知（不是帧）：认出来只记一笔，不当成读不懂的、也不喂给
            // 重组（它会把正在凑的那一帧搅乱）。
            if chunk == EasyConnBluetooth.bindNotice {
                return [
                    ProbeReading(
                        finding: ProbeFinding(
                            command: EasyConnBluetooth.bindNoticeName, status: nil, fields: [],
                            networkName: nil, malformed: false, stops: false))
                ]
            }
            return reassembler.receive(chunk).map { event in
                switch event {
                case .frame(let wire) where wire.command == Command.helloAcknowledged:
                    // 车机已确认收到身份帧（以 `0x59` 应答 `0x30`）。**内容不解、不记**：只记命令号和载荷字节数。
                    return ProbeReading(
                        finding: ProbeFinding(
                            command: "0x" + String(wire.command, radix: 16), status: nil,
                            fields: [FieldSize(name: "payload", bytes: wire.payload.count)],
                            networkName: nil, malformed: false, stops: false))
                case .frame(let wire):
                    // 帧是齐的、校验也对，可内容变不回来：照「成帧但读不懂」记，带着命令号。
                    guard let frame = EasyConnBluetooth.decoded(wire, coding: coding) else {
                        return ProbeReading(
                            finding: ProbeFinding(
                                command: "0x" + String(wire.command, radix: 16), status: nil, fields: [],
                                networkName: nil, malformed: true, stops: true))
                    }
                    let message = EasyConnBluetooth.read(frame)
                    var reading = ProbeReading(finding: EasyConnBluetooth.finding(message))
                    if case .buildNet(let reply) = message.content { reading.buildNet = reply }
                    return reading
                case .rejected:
                    return ProbeReading(
                        finding: ProbeFinding(
                            command: "-", status: nil, fields: [], networkName: nil, malformed: true,
                            stops: true))
                }
            }
        }
    }

    /// 读出来的一条：记录里的样子（`finding`，不带值），和——它是「请建网」的结果时——那份结果本身。
    public struct ProbeReading: Sendable, Equatable {
        public var finding: ProbeFinding
        /// 「请建网」的回答（`0x50`）；别的命令是 nil。里面有密码：见 `ProbeReader.read`。
        public var buildNet: BuildNet?

        public init(finding: ProbeFinding, buildNet: BuildNet? = nil) {
            self.finding = finding
            self.buildNet = buildNet
        }
    }

    static func finding(_ message: Message) -> ProbeFinding {
        var finding = ProbeFinding(
            command: "0x" + String(message.command, radix: 16), status: nil, fields: message.fields,
            networkName: nil, malformed: message.unreadable, stops: message.unreadable)
        switch message.content {
        case .carInfo(let info):
            finding.status = info.supportFunction.map { "supportFunction=\($0)" }
            finding.stops = !info.supportsBuildNet
        case .buildNet(let reply):
            finding.status = reply.status.map { "\($0)" } ?? reply.rawStatus.map(String.init)
            finding.networkName = reply.network?.ssid
            finding.asksAgain = reply.status == .authPending
            finding.stops = !finding.asksAgain
        case .carAddresses, .other:
            break
        }
        return finding
    }
}
