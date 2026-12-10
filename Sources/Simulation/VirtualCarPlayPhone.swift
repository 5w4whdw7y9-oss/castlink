import BinaryPlist
import CarPlayCrypto
import CarPlayPairing
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import TLV8

/// 忠实于控制面时序的虚拟 iPhone（CarPlay 投屏端）：
/// RTSP pair-verify → 切加密控制通道 → 照 `Order` 的先后走完 SETUP / RECORD → 连媒体端点 →
/// 发 1 条 avcC 配置记录 + N 条加密视频记录（与真机线上格式一致）。
public final class VirtualCarPlayPhone: @unchecked Sendable {
    /// 握手里验证之后各步的先后。
    public enum Order: Sendable, CaseIterable {
        /// 真手机的先后（参考项目公开问题里 5 份真手机的日志，逐份相同）：
        /// 第一段 SETUP（带手机自己那十几项）→ 连事件口 → `GET /info` → RECORD → 三条 `POST /command`
        /// （`modesChanged`、`disableBluetooth`、`modesChanged`）→ 流的 SETUP（只要画面）→ 连画面口；出了画面
        /// 之后发空正文的 `POST /feedback`。要声音的话另发一段 SETUP（那 5 份日志都关着声音，真手机什么时候
        /// 要声音没有依据；接收端捆在一段里来、单独一段来都收）。
        ///
        /// 有依据的是先后、每一步是什么请求、第一段 SETUP 有哪些键；各键的值、三条命令的参数是照着填的。
        case observed
        /// 早先假手机的先后：第一段 SETUP → 连事件口 → 流的 SETUP（画面和声音一段里要）→ RECORD；不问 `/info`、
        /// 不发命令、不发 `/feedback`。留着是为了钉住接收端两种先后都认。
        case streamsBeforeRecord
    }

    private let controlEndpoint: TransportEndpoint
    private let controllerID: Data
    private let controllerLTSK: Data
    private let accessoryLTPK: Data
    private let streamConnectionID: UInt64
    private let order: Order

    /// 事件通道上收到的接收端命令（/command plist），供测试断言。
    public let commands = CommandRecorder()
    private var eventTask: Task<Void, Never>?
    /// `call(env:host:)` 留着的控制连接和事件连接（`hangUp()` 时关）。
    private var held: [any Transport] = []
    /// `call(env:host:)` 打通的那一通（`say(_:)` 在它的控制连接上接着说话）。
    private var line: Opened?

    public init(
        controlEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7000"),
        controllerID: Data, controllerLTSK: Data, accessoryLTPK: Data,
        streamConnectionID: UInt64 = 1, order: Order = .observed
    ) {
        self.controlEndpoint = controlEndpoint
        self.controllerID = controllerID
        self.controllerLTSK = controllerLTSK
        self.accessoryLTPK = accessoryLTPK
        self.streamConnectionID = streamConnectionID
        self.order = order
    }

    /// 握手走完之后手上有的东西：验证过的控制连接、这一通的共享密钥、接收端给的口、挂好的事件通道。
    struct Opened {
        let control: any Transport
        var reader: ResponseReader
        let cipher: HAPSecureSession
        let secret: Data
        var dataPort: Int64
        var audioPort: Int64?
        let event: (any Transport)?
        let eventTask: Task<Void, Never>?
        var cseq: Int
        /// 接收端对 `GET /info` 的应答（只有真手机的先后才问）。
        var info: BinaryPlist.Value?

        /// 在控制连接上发一条请求（加密），等到应答；没答 200 抛错。
        mutating func ask(
            _ method: String, _ uri: String, body: BinaryPlist.Value? = nil, what: String
        ) async throws -> RTSPMessage.Response {
            cseq += 1
            let payload = try body.map { try BinaryPlist.serialize($0) } ?? Data()
            try await control.send(
                try cipher.encrypt(
                    VirtualCarPlayPhone.request(
                        method, uri, cseq: cseq, body: payload,
                        type: body == nil ? nil : CarPlayReceiverControl.plistType)))
            let answer = try await reader.next("答「\(what)」")
            guard answer.statusCode == 200 else {
                throw ProtocolError.malformed("\(what)：接收端答的是 \(answer.statusCode)")
            }
            return answer
        }

        /// 向车要麦克风的声音（真手机叫 Siri、打电话时会这样）：在控制连接上 SETUP 一路流 100，带上
        /// `audioType`、单声道 PCM 的格式位、`input` 和手机自己收声音的口。返回接收端应答里给这一路的声音口；
        /// 应答里没有这一路（接收端没接）是 nil。
        ///
        /// 有依据的是这几个键的名字和「带了口才算要」（参考实现的认法）；真手机这一路的 SETUP 只见过一次，
        /// 那一次没记下这几项的值。
        mutating func askForMicrophone(
            host: String, audioType: String, sampleRate: Int, connectionID: UInt64, phonePort: Int
        ) async throws -> Int64? {
            guard let bits = VirtualCarPlayPhone.monoPCMFormatBits[sampleRate] else {
                throw ProtocolError.malformed("没有 \(sampleRate) Hz 单声道 PCM 这种格式")
            }
            let stream: BinaryPlist.Value = .dict([
                "type": .integer(100), "audioType": .string(audioType),
                "streamConnectionID": .uint64(connectionID), "audioFormat": .integer(bits),
                "input": .bool(true), "dataPort": .integer(Int64(phonePort)),
            ])
            let reply = try await ask(
                "SETUP", "rtsp://\(host)/1", body: .dict(["streams": .array([stream])]),
                what: "要麦克风的 SETUP")
            guard case .dict(let fields) = try BinaryPlist.parse(reply.body),
                case .array(let streams)? = fields["streams"]
            else { return nil }
            for entry in streams {
                if case .dict(let granted) = entry, granted["type"] == .integer(100),
                    case .integer(let port)? = granted["dataPort"]
                {
                    return port
                }
            }
            return nil
        }

        /// 停掉几路流（TEARDOWN 点名这几个类型）。
        mutating func tearDown(host: String, types: [Int64]) async throws {
            _ = try await ask(
                "TEARDOWN", "rtsp://\(host)/1",
                body: .dict(["streams": .array(types.map { .dict(["type": .integer($0)]) })]),
                what: "TEARDOWN")
        }
    }

    /// 单声道 16 位 PCM 各采样率的格式位（`CarPlayAudioFormat` 那张表里单声道的几项）。
    static let monoPCMFormatBits: [Int: Int64] = [
        8000: 4, 16000: 16, 24000: 64, 32000: 256, 44100: 1024, 48000: 16384,
    ]

    /// 握手：pair-verify → 切加密 → 照 `order` 的先后走完两段 SETUP 和 RECORD（事件通道在第一段 SETUP 之后连上）。
    ///
    /// - Parameters:
    ///   - wantsAudio: 额外要一条声音流（48k / 双声道 PCM），类型号是 `audioStreamType`。真手机的先后里它单独
    ///     一段 SETUP，早先的先后里和画面捆在一段里。
    ///   - answersCommands: 接收端经事件通道发来的命令，每条回一个 200（真手机会回）。
    ///   - onCommand: 接收端发来的每条命令，按到达的先后一条一条给。
    static func open(
        env: RuntimeEnv, controlEndpoint: TransportEndpoint, host: String, controllerID: Data,
        controllerLTSK: Data, accessoryLTPK: Data, streamConnectionID: UInt64, wantsAudio: Bool,
        audioStreamType: Int64 = 100, order: Order = .observed,
        answersCommands: Bool, onCommand: @escaping @Sendable (BinaryPlist.Value) async -> Void
    ) async throws -> Opened {
        let control = try await StallWatch.shared.waiting("假手机在连接收端的控制口（\(controlEndpoint.id)）") {
            try await env.fabric.connect(to: controlEndpoint)
        }
        var reader = ResponseReader(transport: control)
        var cseq = 0

        // pair-verify M1/M3。
        let controller = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controllerLTSK,
            accessoryLTPK: accessoryLTPK)
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: controller.m1PublicKey),
        ])
        cseq += 1
        try await control.send(
            Self.request("POST", "/pair-verify", cseq: cseq, body: m1, type: "application/pairing+tlv8"))
        let m2 = try await reader.next("答 pair-verify 第一步（等 M2）")
        let m2Items = try TLV8.decode(m2.body)
        guard let aPub = TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items),
            let m2Enc = TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items)
        else { throw ProtocolError.malformed("pair-verify M2 缺字段") }
        let m3Enc = try controller.finish(accessoryPublicKey: aPub, encrypted: m2Enc)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
        ])
        cseq += 1
        try await control.send(
            Self.request("POST", "/pair-verify", cseq: cseq, body: m3, type: "application/pairing+tlv8"))
        _ = try await reader.next("答 pair-verify 第二步（等 M4）")

        // M4 之后切加密（控制端视角：写 Control-Write、读 Control-Read）。
        let secret = try controller.sharedSecret(accessoryPublicKey: aPub)
        let cipher = HAPSecureSession(
            sendKey: CarPlayReceiverControl.deriveControlKey(
                secret, info: "Control-Write-Encryption-Key"),
            recvKey: CarPlayReceiverControl.deriveControlKey(
                secret, info: "Control-Read-Encryption-Key"))
        reader.cipher = cipher

        // SETUP 第一阶段（事件/时钟）。真手机在这一段里带着它自己的十几项。
        cseq += 1
        try await control.send(
            try cipher.encrypt(
                Self.request(
                    "SETUP", "rtsp://\(host)/1", cseq: cseq,
                    body: try BinaryPlist.serialize(
                        order == .observed
                            ? Self.firstSetupAsThePhoneSendsIt(timingPort: 0)
                            : .dict(["timingPort": .integer(0)])),
                    type: CarPlayReceiverControl.plistType)))
        let phase1 = try await reader.next("答第一段 SETUP")
        var eventChannel: (any Transport)?
        var eventTask: Task<Void, Never>?
        if case .dict(let phase1Dict) = try BinaryPlist.parse(phase1.body),
            case .integer(let eventPort)? = phase1Dict["eventPort"], eventPort > 0
        {
            // 手机连事件通道；手机侧：收 = Events-Write（接收端写）、发 = Events-Read。
            let event = try await StallWatch.shared.waiting("假手机在连接收端的事件口（\(eventPort)）") {
                try await env.fabric.connect(to: TransportEndpoint("\(host):\(eventPort)"))
            }
            let eventCipher = HAPSecureSession(
                sendKey: CarPlayCrypto.hkdfSHA512(
                    ikm: secret, salt: Data("Events-Salt".utf8),
                    info: Data("Events-Read-Encryption-Key".utf8), count: 32),
                recvKey: CarPlayCrypto.hkdfSHA512(
                    ikm: secret, salt: Data("Events-Salt".utf8),
                    info: Data("Events-Write-Encryption-Key".utf8), count: 32))
            eventChannel = event
            eventTask = Task {
                var buffer = Data()
                for await chunk in event.incoming {
                    guard let plains = try? eventCipher.pushInbound(chunk) else { break }
                    for plain in plains { buffer.append(plain) }
                    while let (request, consumed) = try? RTSPMessage.parseRequest(buffer) {
                        buffer.removeSubrange(
                            buffer.startIndex..<(buffer.startIndex + consumed))
                        if let plist = try? BinaryPlist.parse(request.body) {
                            await onCommand(plist)
                        }
                        guard answersCommands else { continue }
                        var headers = RTSPHeaders()
                        if let cseq = request.headers["CSeq"] { headers.set("CSeq", cseq) }
                        headers.set("Content-Length", "0")
                        let answer = RTSPMessage.encode(
                            RTSPMessage.Response(statusCode: 200, reason: "OK", headers: headers))
                        guard let sealed = try? eventCipher.encrypt(answer),
                            (try? await event.send(sealed)) != nil
                        else { return }
                    }
                }
            }
        }
        var opened = Opened(
            control: control, reader: reader, cipher: cipher, secret: secret, dataPort: 0, audioPort: nil,
            event: eventChannel, eventTask: eventTask, cseq: cseq)
        let video: BinaryPlist.Value = .dict([
            "type": .integer(110), "streamConnectionID": .uint64(streamConnectionID),
        ])
        let audio: BinaryPlist.Value = .dict([
            "type": .integer(audioStreamType),
            "streamConnectionID": .uint64(streamConnectionID &+ 1),
            "audioFormat": .integer(32768),  // 48k/双声道 PCM
        ])
        /// 发一段要流的 SETUP，把应答里各路的口记下来。
        func setUp(_ streams: [BinaryPlist.Value], _ what: String) async throws {
            let reply = try await opened.ask(
                "SETUP", "rtsp://\(host)/1", body: .dict(["streams": .array(streams)]), what: what)
            guard case .dict(let replyDict) = try BinaryPlist.parse(reply.body),
                case .array(let replyStreams)? = replyDict["streams"]
            else { throw ProtocolError.malformed("SETUP 应答缺 streams") }
            for stream in replyStreams {
                guard case .dict(let fields) = stream,
                    case .integer(let type)? = fields["type"],
                    case .integer(let port)? = fields["dataPort"]
                else { continue }
                if type == 110 { opened.dataPort = port } else { opened.audioPort = port }
            }
        }
        switch order {
        case .observed:
            opened.info = try BinaryPlist.parse(try await opened.ask("GET", "/info", what: "GET /info").body)
            _ = try await opened.ask("RECORD", "rtsp://\(host)/1", what: "RECORD")
            for type in ["modesChanged", "disableBluetooth", "modesChanged"] {
                _ = try await opened.ask(
                    "POST", "/command", body: .dict(["type": .string(type), "params": .dict([:])]),
                    what: "POST /command \(type)")
            }
            try await setUp([video], "流的 SETUP")
            if wantsAudio { try await setUp([audio], "声音的 SETUP") }
        case .streamsBeforeRecord:
            try await setUp(wantsAudio ? [video, audio] : [video], "流的 SETUP")
            _ = try await opened.ask("RECORD", "rtsp://\(host)/1", what: "RECORD")
        }
        guard opened.dataPort > 0 else { throw ProtocolError.malformed("SETUP 应答缺 dataPort") }
        return opened
    }

    /// 第一段 SETUP 的正文，照真手机带的那些键（5 份真手机日志里的键名；另一部手机多 `diagnosticsAndUsage`、
    /// `internalBuild` 两项）。各键的值是照着填的——日志里只有键名，`features` 参考实现当文字数组读。
    static func firstSetupAsThePhoneSendsIt(timingPort: Int) -> BinaryPlist.Value {
        let features = [
            "uiContext", "viewAreas", "cornerMasks", "focusTransfer", "h.264Level5.1", "mainBuffered",
            "altScreen", "enhancedSiri", "hevc", "vehicleStateProtocol", "sessionManagement", "videoPlayback",
            "logTransfer", "iAPChannel",
        ]
        return .dict([
            "deviceID": .string("AA:BB:CC:DD:EE:FF"),
            "features": .array(features.map { .string($0) }),
            "keepAliveLowPower": .bool(true),
            "macAddress": .string("AA:BB:CC:DD:EE:FF"),
            "model": .string("iPhone17,2"),
            "name": .string("iPhone"),
            "osBuildVersion": .string("24A100"),
            "osName": .string("iPhone OS"),
            "osVersion": .string("27.2"),
            "sessionCorrelationUUID": .string("11111111-2222-3333-4444-555555555555"),
            "sessionUUID": .string("66666666-7777-8888-9999-AAAAAAAAAAAA"),
            "sourceVersion": .string("855.31.1"),
            "statsCollectionEnabled": .bool(false),
            "timingPort": .integer(Int64(timingPort)),
            "updateSessionRequest": .dict([:]),
        ])
    }

    /// 给一路流派生数据密钥（手机这头是发的那一把）。
    static func streamKey(secret: Data, connectionID: UInt64) -> Data {
        CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8), count: 32)
    }

    /// 跑完整个投屏会话：返回媒体端点上报的 dataPort（来自 SETUP streams 应答）。
    /// `closeMedia: false` 时媒体通道保持打开（模拟持续投屏中，仅停止发新帧）。
    /// `audioPackets` 非空时在 SETUP 里额外请求一条音频流（48k/双声道 PCM；类型号 `audioStreamType`，
    /// 默认 100）并发包。包上的 RTP 时刻从 `audioFirstTimestamp` 起、每包加 480（32 位，加过头就绕回去）。
    @discardableResult
    public func project(
        env: RuntimeEnv, host: String, sps: Data, pps: Data, frames: [Data],
        closeMedia: Bool = true, audioPackets: [Data] = [], audioStreamType: Int64 = 100,
        audioFirstTimestamp: UInt32 = 0
    ) async throws -> Int {
        let recorder = commands
        await recorder.channelOpened()
        var opened = try await Self.open(
            env: env, controlEndpoint: controlEndpoint, host: host, controllerID: controllerID,
            controllerLTSK: controllerLTSK, accessoryLTPK: accessoryLTPK,
            streamConnectionID: streamConnectionID, wantsAudio: !audioPackets.isEmpty,
            audioStreamType: audioStreamType, order: order, answersCommands: false
        ) { await recorder.record($0) }
        eventTask = opened.eventTask
        let (secret, dataPort, audioPort) = (opened.secret, opened.dataPort, opened.audioPort)
        let audioConnectionID = streamConnectionID &+ 1

        // 媒体面：avcC 配置记录 + 加密视频记录。
        let media = try await StallWatch.shared.waiting("假手机在连接收端的画面口（\(dataPort)）") {
            try await env.fabric.connect(to: TransportEndpoint("\(host):\(dataPort)"))
        }
        let mediaKey = Self.streamKey(secret: secret, connectionID: streamConnectionID)
        try await media.send(Self.configRecord(sps: sps, pps: pps))
        for (index, frame) in frames.enumerated() {
            try await media.send(
                try Self.sealedRecord(frame, counter: UInt64(index), key: mediaKey))
        }
        if order == .observed {
            // 出了画面之后真手机每两秒发一条 `POST /feedback`，正文是空的。这里发一条，接收端得回 200。
            _ = try await opened.ask("POST", "/feedback", what: "POST /feedback")
        }

        // 音频面：RTP（尾部 8 字节计数器 nonce），一包一帧。
        if !audioPackets.isEmpty, let audioPort {
            let audio = try await StallWatch.shared.waiting("假手机在连接收端的声音口（\(audioPort)）") {
                try await env.fabric.connect(to: TransportEndpoint("\(host):\(audioPort)"))
            }
            let audioKey = Self.streamKey(secret: secret, connectionID: audioConnectionID)
            for (index, pcm) in audioPackets.enumerated() {
                try await audio.send(
                    try Self.audioRTPPacket(
                        pcm, counter: UInt64(index), timestamp: audioFirstTimestamp &+ UInt32(index) * 480,
                        key: audioKey))
            }
            await audio.close()
        }

        if closeMedia { await media.close() }
        return Int(dataPort)
    }

    /// 握手之后往画面口发东西要用的两样。
    public struct MediaTicket: Sendable {
        /// 画面这一路的密钥：记录照它封（`sealedRecord`）。
        public let key: Data
        /// 画面口。
        public let endpoint: TransportEndpoint
    }

    /// 只握手（验证 → SETUP → RECORD，事件通道也连上），不发画面：画面由调用方自己连 `endpoint`、照 `key`
    /// 封好了发。基准用它把「封」（手机的活）和「拆」（接收端的活）分开量。控制连接留着，到 `hangUp()` 为止。
    public func call(env: RuntimeEnv, host: String) async throws -> MediaTicket {
        let recorder = commands
        await recorder.channelOpened()
        let opened = try await Self.open(
            env: env, controlEndpoint: controlEndpoint, host: host, controllerID: controllerID,
            controllerLTSK: controllerLTSK, accessoryLTPK: accessoryLTPK,
            streamConnectionID: streamConnectionID, wantsAudio: false, order: order, answersCommands: false
        ) { await recorder.record($0) }
        eventTask = opened.eventTask
        held = [opened.control] + (opened.event.map { [$0] } ?? [])
        line = opened
        return MediaTicket(
            key: Self.streamKey(secret: opened.secret, connectionID: streamConnectionID),
            endpoint: TransportEndpoint("\(host):\(opened.dataPort)"))
    }

    /// 在 `call(env:host:)` 打通的那一通的控制连接上发一条命令（`POST /command`），等到接收端应答——真手机的
    /// `modesChanged` 之类就是这样来的。没打通过抛错。一次说一条：上一条的应答回来了再说下一条。
    public func say(_ command: BinaryPlist.Value) async throws {
        guard var speaking = line else { throw ProtocolError.malformed("假手机还没打通电话") }
        _ = try await speaking.ask("POST", "/command", body: command, what: "POST /command")
        line = speaking
    }

    /// 挂断 `call(env:host:)` 留着的那一通。
    public func hangUp() async {
        for transport in held { await transport.close() }
        held = []
        line = nil
        eventTask?.cancel()
    }

    // MARK: - 线上构造

    static func request(
        _ method: String, _ uri: String, cseq: Int, body: Data = Data(), type: String? = nil
    ) -> Data {
        var headers = RTSPHeaders()
        headers.set("CSeq", String(cseq))
        if let type { headers.set("Content-Type", type) }
        return RTSPMessage.encode(
            RTSPMessage.Request(method: method, uri: uri, headers: headers, body: body))
    }

    /// 开流时的参数集记录（avcC）。
    public static func configRecord(sps: Data, pps: Data) -> Data {
        var avcC = Data([
            1, sps[sps.startIndex + 1], sps[sps.startIndex + 2], sps[sps.startIndex + 3], 0xFF, 0xE1,
        ])
        avcC += Data([0, UInt8(sps.count)]) + sps
        avcC += Data([1, 0, UInt8(pps.count)]) + pps
        var header = Data(count: 128)
        header[4] = 1
        header.replaceSubrange(0..<4, with: le32(avcC.count))
        return header + avcC
    }

    /// 一帧画面的加密记录。`annexB` 是这一帧的明文（Annex-B，或者长度前缀的 NAL——接收端两种都收）；
    /// `counter` 是这条连接上的第几条加密记录（从 0 起）。
    public static func sealedRecord(_ annexB: Data, counter: UInt64, key: Data) throws -> Data {
        var header = Data(count: 128)
        header[4] = 0
        header.replaceSubrange(0..<4, with: le32(annexB.count + 16))
        // 记录头其余的位置真手机放的是时间戳之类的东西。接收端不看内容，但整个记录头是附加认证数据，所以这里
        // 填上随记录变的非零字节：全是零的话，接收端拿错了记录头（或者只拿了一部分）去认证也测不出来。
        for index in 8..<128 {
            header[index] = UInt8(
                truncatingIfNeeded: index &* 13 &+ Int(truncatingIfNeeded: counter) &* 7 &+ 5)
        }
        var nonce = Data(count: 4)
        var value = counter
        for _ in 0..<8 {
            nonce.append(UInt8(truncatingIfNeeded: value))
            value >>= 8
        }
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: nonce, aad: header, plaintext: annexB)
        return header + sealed.ciphertext + sealed.tag
    }

    static func audioRTPPacket(_ pcm: Data, counter: UInt64, timestamp: UInt32, key: Data) throws
        -> Data
    {
        var header = Data([0x80, 96, 0, 0])
        for shift in [24, 16, 8, 0] {
            header.append(UInt8(truncatingIfNeeded: timestamp >> shift))
        }
        header += Data([0, 0, 0, 0])  // SSRC
        let shortNonce = Data(
            stride(from: 0, through: 56, by: 8).map { UInt8(truncatingIfNeeded: counter >> $0) })
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: Data(count: 4) + shortNonce,
            aad: header.subdata(in: 4..<12), plaintext: pcm)
        return header + sealed.ciphertext + sealed.tag + shortNonce
    }

    private static func le32(_ value: Int) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}

/// 记录事件通道上收到的 /command plist。
///
/// **开场单算。** 每条事件通道一连上，接收端先发来一条此刻的昼夜（`setNightMode`）。它收在 `openings` 里，
/// 不算进 `received`、`count()`、`waitForCount`——用例数的、按下标取的，都是开场之后接收端发来的命令。
/// 一条通道上来的第一条命令不是昼夜的话（接收端没发开场），它照常算进 `received`，`openings` 里没有这一条。
public actor CommandRecorder {
    /// 开场之后收到的命令，按到达的先后。
    public private(set) var received: [BinaryPlist.Value] = []
    /// 各条事件通道的开场，按通道连上的先后。
    public private(set) var openings: [BinaryPlist.Value] = []
    private var expectingOpening = false
    private struct Waiter {
        let target: Int
        let forOpenings: Bool
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [Int: Waiter] = [:]
    private var nextWaiterID = 0
    public init() {}

    /// 一条新的事件通道连上了：它上面来的第一条命令如果是昼夜，算这条通道的开场。
    func channelOpened() {
        expectingOpening = true
    }

    func record(_ value: BinaryPlist.Value) {
        let isOpening: Bool
        if expectingOpening, case .dict(let fields) = value, fields["type"] == .string("setNightMode") {
            isOpening = true
        } else {
            isOpening = false
        }
        expectingOpening = false
        if isOpening { openings.append(value) } else { received.append(value) }
        // 先取快照再增删，避免边遍历边改字典。
        let readyIDs = waiters.compactMap { waiter -> Int? in
            let reached = waiter.value.forOpenings ? openings.count : received.count
            return waiter.value.target <= reached ? waiter.key : nil
        }
        for id in readyIDs {
            waiters.removeValue(forKey: id)?.continuation.resume(returning: true)
        }
    }

    /// 开场之后收到了几条。
    public func count() -> Int { received.count }

    /// 等到收齐 `target` 条开场（每条事件通道一条）：到了返回 `true`，超时返回 `false`。
    public func waitForOpenings(_ target: Int = 1, timeoutNanos: UInt64 = 60_000_000_000) async -> Bool {
        await wait(target, forOpenings: true, timeoutNanos: timeoutNanos)
    }

    /// 等到累计记录达到 `target` 条：到了返回 `true`（已达到立即 true），超 `timeoutNanos` 返回 `false`。
    /// 命令一落即由 `record` 恢复——**挂起而非轮询**，把 CPU 让给发送侧任务：旧版「轮询 + 固定迭代
    /// 预算」会忙等占线程、把发送任务饿死而假超时，本实现不占 CPU，发送侧更易被调度。
    /// 60s 超时只作安全网（正常投递 < 1s），给同机并发/CPU 争用（如另一工作区同时跑测试）留足裕量，
    /// 真超时则干净返回 `false` 由调用方 `XCTFail`，绝不挂死。
    public func waitForCount(_ target: Int, timeoutNanos: UInt64 = 60_000_000_000) async -> Bool {
        await wait(target, forOpenings: false, timeoutNanos: timeoutNanos)
    }

    private func wait(_ target: Int, forOpenings: Bool, timeoutNanos: UInt64) async -> Bool {
        if (forOpenings ? openings.count : received.count) >= target { return true }
        let id = nextWaiterID
        nextWaiterID += 1
        let timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanos)
            await self?.expire(id)
        }
        let delivered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            waiters[id] = Waiter(target: target, forOpenings: forOpenings, continuation: continuation)
        }
        timeout.cancel()
        return delivered
    }

    private func expire(_ id: Int) {
        waiters.removeValue(forKey: id)?.continuation.resume(returning: false)
    }
}

/// 控制通道响应读取器：收集 incoming 字节（可选解密），逐条解析 RTSP 响应。
struct ResponseReader {
    private var iterator: AsyncStream<Data>.AsyncIterator
    private var buffer = Data()
    var cipher: HAPSecureSession?

    init(transport: any Transport) {
        iterator = transport.incoming.makeAsyncIterator()
    }

    /// 读下一条应答。`what` 说的是在等接收端答哪一条请求：这一等没有时限，等的时候登记着，用例等不到、或者
    /// 整个卡在这儿时，失败信息和现场里（`StallWatch`）说得出手机在等接收端的什么。
    mutating func next(_ what: @autoclosure () -> String = "答上一条请求") async throws -> RTSPMessage.Response {
        let open = StallWatch.shared.beginWaiting("假手机等接收端" + what())
        defer { StallWatch.shared.endWaiting(open) }
        while true {
            if let (response, consumed) = try RTSPMessage.parseResponse(buffer) {
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed))
                return response
            }
            guard let chunk = await iterator.next() else { throw TransportError.closed }
            if let cipher {
                for plain in try cipher.pushInbound(chunk) { buffer.append(plain) }
            } else {
                buffer.append(chunk)
            }
        }
    }
}
