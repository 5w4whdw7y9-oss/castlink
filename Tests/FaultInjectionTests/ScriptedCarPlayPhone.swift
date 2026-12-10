import BinaryPlist
import CarPlayCrypto
import CarPlayPairing
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import TLV8
import VideoFraming
import XCTest

@testable import Simulation

/// 回环接收端与手机两头的配对身份。
struct CarPlayIdentities: Sendable {
    let accessoryID = Data("castlink".utf8)
    let accessoryLTSK: Data
    let accessoryLTPK: Data
    let controllerID = Data("iphone".utf8)
    let controllerLTSK: Data
    let controllerLTPK: Data

    init() {
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        accessoryLTSK = accessory.privateKey
        accessoryLTPK = accessory.publicKey
        controllerLTSK = controller.privateKey
        controllerLTPK = controller.publicKey
    }
}

/// 脚本化的 iPhone（CarPlay 投屏端）。和 `VirtualCarPlayPhone` 走同样的线上步骤，但把「一次通话」做成
/// 可以随时挂断、再打一次的东西：故障场景要在握手的每一步断它、推流中让它消失再回来。
///
/// 每一步等应答都有时限：对面不答就抛错，不会陪着挂住（真手机也会超时）。
final class ScriptedCarPlayPhone: @unchecked Sendable {
    struct NoReply: Error, CustomStringConvertible {
        let description: String
    }

    /// 这部手机的码流和脾气里，和真手机更像、但会改变帧的样子或数目的那几样。默认都关着：
    /// 多数场景只关心连接的来去，用自带参数集的关键帧、手机不自作主张发帧，帧数好数。
    struct Manners: Sendable {
        /// 关键帧不自带参数集（头一个关键帧不带参数集是真机记录里读到的；后来的关键帧按个数推也不带，不是直接读到的。
        /// 中途重发单独的参数集另由下面 `resendsParameterSetsAroundKeyframes` 管）。
        var bareKeyframes = false
        /// 接收端要关键帧时马上出一个（照参考实现读到的做法；记录里从要到关键帧到，53 次里最短 60 毫秒、中位 85 毫秒、
        /// 最长 899 毫秒；也没见过手机自己发关键帧，一部手机、32 遍投屏共 10.1 小时）。
        var sendsAKeyframeWhenAsked = false
        /// 个数是记录里读到的（74 条流里 72 条不带画面的单元数为 `2 × 关键帧数 − 1`：开流一份，之后每多一个关键帧多两份）；
        /// 先后怎么排没有记录能证；这里脚本手机按「参数集 → 两帧增量帧 → 参数集 → 关键帧」排是我们自己定的一种排法，
        /// 用来测这种排法下不出错。开流之后的头一个关键帧不走这一套（开流时已经发过参数集）。
        var resendsParameterSetsAroundKeyframes = false
        /// 连上控制口先发一个可选的 `OPTIONS`（我们的真机记录里未出现过 `OPTIONS`，接收端兼容处理）。
        var opensWithOptions = false
        /// 配对之前先做配件认证：把这段字节用 `POST /auth-setup` 发过去（真手机在这里发的是认证握手，
        /// 这里只是一段可辨认的字节——接收端这一层不看内容）。nil 是不做这一步。
        var authSetup: Data?
        /// 手机自己对表用的口，在第一段 SETUP 里报给接收端（真手机报的是它的 UDP 口）。
        var timingPort = 0
        /// 头一次来的手机：先配对（`pair-setup`，用这个 PIN），从应答里认下接收端的长期公钥，再验证。
        /// 配上一次之后，这部手机后面的通话只做验证（配对信息它存着）。nil 是早就配过对的手机——
        /// 两头的公钥在用例搭台时就互相给了。
        var pairsWithPIN: String?
        /// 验证被拒（接收端不认得这部手机了，比如它重装过）时，就在这条连接上重新配对、再验证一次。
        /// 要和 `pairsWithPIN` 一起给。不给就是原来的样子：验证被拒，这一通打不通。
        var pairsAgainWhenVerificationIsRefused = false
        /// 不守规矩的手机：画面那条连接上，参数集记录之前先发来一个关键帧（不带参数集的）。
        var sendsAPictureBeforeTheParameterSets = false
        /// 验证之后各步的先后（`VirtualCarPlayPhone.Order`）。默认是真手机的先后：配件认证在验证之后（加密
        /// 通道里）、第一段 SETUP 带着手机自己那十几项、连上事件口之后才问 `/info`、RECORD 和三条命令在流的
        /// SETUP 之前。早先的先后（配件认证在配对之前、两段 SETUP 之后才 RECORD）留着，钉住接收端两种都认。
        var order: VirtualCarPlayPhone.Order = .observed
        /// 每一通都从头配对，哪怕这部手机早就配过（要和 `pairsWithPIN` 一起给）。真手机的日志里，同一部手机
        /// 22 秒之后第二次来，又从头配了一遍——「配过对下次直接验证」不能当前提。
        var pairsEveryTime = false
        /// 握手里每发一步之前先叫它一声（给的是这一步的名字，和「等不到应答」报的名字相同），等它返回再发。
        /// 用例拿它把手机停在某一步上，好在那一下做手脚。
        var beforeStep: (@Sendable (_ step: String) async -> Void)?

        /// 尽量像真手机。
        static let faithful = Manners(bareKeyframes: true, sendsAKeyframeWhenAsked: true)
    }

    private let fabric: any TransportFabric
    private let identities: CarPlayIdentities
    private let host: String
    /// 接收端请它来连的控制口（真手机是从请它来连的那条报文里知道的）。
    private let controlPort: Int
    private let stepNanos: UInt64
    private let manners: Manners
    private let lock = NSLock()
    private var placed = 0
    private var live: [Call] = []
    private var pairedTimes = 0
    private var learnedAccessoryKey: Data?

    /// - Parameter stepNanos: 握手的每一步等应答等多久（真实时间）。默认给得宽：机器很忙时一步也可能要一两秒，
    ///   这里要量的不是快慢。要看「等不到应答」的用例在打那一次电话时另外给短的。
    init(
        fabric: any TransportFabric, identities: CarPlayIdentities, host: String = "carplay-receiver",
        controlPort: Int = 7000, stepNanos: UInt64 = 5_000_000_000, manners: Manners = Manners()
    ) {
        self.fabric = fabric
        self.identities = identities
        self.host = host
        self.controlPort = controlPort
        self.stepNanos = stepNanos
        self.manners = manners
    }

    /// 打过几次（含没打通的）。
    var callCount: Int { lock.withLock { placed } }

    /// 配过几次对（走完 `pair-setup` 六步才算）。
    var pairings: Int { lock.withLock { pairedTimes } }

    /// 手机把这台接收端忘了（用户在手机上「忘记此车」）：下次来重新配对。
    func forgetPairing() {
        lock.withLock { learnedAccessoryKey = nil }
    }

    /// 打过的每一通，按先后（含没打通的：打不通时 `call(…)` 抛错，那一通只能从这里看）。
    var calls: [Call] { lock.withLock { live } }

    /// 打一次：配对验证 → 照 `manners.order` 的先后走完两段 SETUP 和 RECORD → 连媒体口、发参数集记录。
    /// 中途任何一步不通都抛错，并把这次已经建起来的连接全部关掉。
    ///
    /// - Parameter stepNanos: 这一次每一步等应答等多久；不给就用手机的默认值。
    func call(width: Int, height: Int, stepNanos: UInt64? = nil) async throws -> Call {
        try await dial(size: (width, height), stepNanos: stepNanos)
    }

    /// 打一次，画面尺寸不由用例给：像真手机那样问接收端（`GET /info`），它报多大就按多大出图。
    /// 接收端没报尺寸时抛错。
    func callAtTheAnnouncedSize(stepNanos: UInt64? = nil) async throws -> Call {
        try await dial(size: nil, stepNanos: stepNanos)
    }

    private func dial(size: (width: Int, height: Int)?, stepNanos: UInt64?) async throws -> Call {
        let number = lock.withLock { () -> Int in
            placed += 1
            return placed
        }
        let call = Call(number: number, width: size?.width ?? 0, height: size?.height ?? 0, manners: manners)
        lock.withLock { live.append(call) }
        do {
            try await place(call, asksSize: size == nil, limit: stepNanos ?? self.stepNanos)
            return call
        } catch {
            await call.hangUp()
            throw error
        }
    }

    /// 手机彻底走了：所有通话都挂断。
    func shutdown() async {
        for call in lock.withLock({ live }) { await call.hangUp() }
    }

    private func place(_ call: Call, asksSize: Bool, limit: UInt64) async throws {
        let control = try await fabric.connect(to: TransportEndpoint("\(host):\(controlPort)"))
        call.adopt(control: control)
        var reader = ResponseReader(transport: control)
        var cseq = 0

        // 应答限时读：`ResponseReader` 是值类型且要改自己，所以每次把它交进去、再拿回来。
        func reply(_ what: String) async throws -> RTSPMessage.Response {
            let box = ReaderBox(reader)
            let response = try await Self.within(limit, what) { try await box.next() }
            reader = box.reader
            return response
        }

        // 可选前置步骤：OPTIONS 与（早先先后下的）配对前配件认证。应答是什么都记下来，接着往下走。
        if manners.opensWithOptions {
            cseq += 1
            try await control.send(VirtualCarPlayPhone.request("OPTIONS", "*", cseq: cseq))
            call.noteOptions(status: try await reply("OPTIONS").statusCode)
        }
        if let body = manners.authSetup, manners.order == .streamsBeforeRecord {
            cseq += 1
            try await control.send(
                VirtualCarPlayPhone.request(
                    "POST", "/auth-setup", cseq: cseq, body: body, type: "application/octet-stream"))
            let answer = try await reply("auth-setup")
            call.noteAuthSetup(status: answer.statusCode, body: answer.body)
        }

        // 头一次来先配对（PIN），从最后一步的应答里认下接收端的长期公钥；配过了就直接验证。
        func pairSetup(pin: String) async throws -> Data {
            let pairing = CarPlaySetupController(
                pin: pin, controllerID: identities.controllerID, controllerLTSK: identities.controllerLTSK,
                controllerLTPK: identities.controllerLTPK)
            func exchange(_ items: [TLV8.Item], _ what: String) async throws -> [TLV8.Item] {
                await manners.beforeStep?(what)
                cseq += 1
                try await control.send(
                    VirtualCarPlayPhone.request(
                        "POST", "/pair-setup", cseq: cseq, body: TLV8.encode(items),
                        type: "application/pairing+tlv8"))
                let answer = try TLV8.decode(try await reply(what).body)
                if let code = TLV8.firstValue(PairingTLV.Kind.error, in: answer)?.first {
                    throw ProtocolError.authenticationFailed("\(what) 被拒（错误码 \(code)）")
                }
                return answer
            }
            let m2 = try await exchange(
                [
                    TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
                    TLV8.Item(type: PairingTLV.Kind.method, value: Data([0])),
                ], "pair-setup M2")
            guard let salt = TLV8.firstValue(PairingTLV.Kind.salt, in: m2),
                let serverPublic = TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2)
            else { throw ProtocolError.malformed("pair-setup M2 缺字段") }
            let m3 = pairing.respondM2(salt: salt, serverPublic: serverPublic)
            _ = try await exchange(
                [
                    TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
                    TLV8.Item(type: PairingTLV.Kind.publicKey, value: m3.clientPublic),
                    TLV8.Item(type: PairingTLV.Kind.proof, value: m3.clientProof),
                ], "pair-setup M4")
            let m6 = try await exchange(
                [
                    TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m5])),
                    TLV8.Item(
                        type: PairingTLV.Kind.encryptedData,
                        value: try pairing.makeM5(sessionKey: m3.sessionKey)),
                ], "pair-setup M6")
            guard let sealed = TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m6) else {
                throw ProtocolError.malformed("pair-setup M6 缺字段")
            }
            return try pairing.verifyM6(sessionKey: m3.sessionKey, encrypted: sealed).accessoryLTPK
        }
        var accessoryKey = identities.accessoryLTPK
        if let pin = manners.pairsWithPIN {
            if let known = lock.withLock({ learnedAccessoryKey }), !manners.pairsEveryTime {
                accessoryKey = known
            } else {
                accessoryKey = try await pairSetup(pin: pin)
                lock.withLock {
                    learnedAccessoryKey = accessoryKey
                    pairedTimes += 1
                }
            }
        }

        // pair-verify M1 / M3。验过了给共享密钥；接收端不认这部手机时最后一步的应答里带的是错误码
        // （真手机到这里就知道没验过），给那个错误码。
        func verify(with accessoryKey: Data) async throws -> (secret: Data?, refusal: UInt8?) {
            let controller = CarPlayVerifyController(
                controllerID: identities.controllerID, controllerLTSK: identities.controllerLTSK,
                accessoryLTPK: accessoryKey)
            await manners.beforeStep?("pair-verify M2")
            cseq += 1
            try await control.send(
                VirtualCarPlayPhone.request(
                    "POST", "/pair-verify", cseq: cseq,
                    body: TLV8.encode([
                        TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
                        TLV8.Item(type: PairingTLV.Kind.publicKey, value: controller.m1PublicKey),
                    ]), type: "application/pairing+tlv8"))
            let m2 = try TLV8.decode(try await reply("pair-verify M2").body)
            guard let accessoryPublic = TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2),
                let sealed = TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2)
            else { throw ProtocolError.malformed("pair-verify M2 缺字段") }
            await manners.beforeStep?("pair-verify M4")
            cseq += 1
            try await control.send(
                VirtualCarPlayPhone.request(
                    "POST", "/pair-verify", cseq: cseq,
                    body: TLV8.encode([
                        TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
                        TLV8.Item(
                            type: PairingTLV.Kind.encryptedData,
                            value: try controller.finish(
                                accessoryPublicKey: accessoryPublic, encrypted: sealed)),
                    ]), type: "application/pairing+tlv8"))
            let m4 = try TLV8.decode(try await reply("pair-verify M4").body)
            if let code = TLV8.firstValue(PairingTLV.Kind.error, in: m4)?.first { return (nil, code) }
            return (try controller.sharedSecret(accessoryPublicKey: accessoryPublic), nil)
        }
        var verified = try await verify(with: accessoryKey)
        if verified.secret == nil, manners.pairsAgainWhenVerificationIsRefused, let pin = manners.pairsWithPIN
        {
            // 接收端不认得了：就在这条连接上重新配对，再验证一次。
            accessoryKey = try await pairSetup(pin: pin)
            lock.withLock {
                learnedAccessoryKey = accessoryKey
                pairedTimes += 1
            }
            verified = try await verify(with: accessoryKey)
        }
        guard let secret = verified.secret else {
            throw ProtocolError.authenticationFailed("pair-verify 被拒（错误码 \(verified.refusal ?? 0)）")
        }
        let cipher = HAPSecureSession(
            sendKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Write-Encryption-Key"),
            recvKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Read-Encryption-Key"))
        reader.cipher = cipher
        let observed = manners.order == .observed

        // 真手机：配件认证在验证之后，走的是加密通道。
        if let body = manners.authSetup, observed {
            cseq += 1
            try await control.send(
                try cipher.encrypt(
                    VirtualCarPlayPhone.request(
                        "POST", "/auth-setup", cseq: cseq, body: body, type: "application/octet-stream")))
            let answer = try await reply("auth-setup")
            call.noteAuthSetup(status: answer.statusCode, body: answer.body)
        }

        // 问接收端要多大的画面（真手机拿 `/info` 里报的屏幕尺寸出图）。
        // - Parameter adopts: 这一通按它报的尺寸出图（报的不成样子就抛错）；否则只要它答了 200。
        func askInfo(adopts: Bool) async throws {
            await manners.beforeStep?("info")
            cseq += 1
            try await control.send(
                try cipher.encrypt(VirtualCarPlayPhone.request("GET", "/info", cseq: cseq)))
            let answer = try await reply("info")
            guard answer.statusCode == 200 else {
                throw ProtocolError.malformed("/info 答的是 \(answer.statusCode)")
            }
            // 它报的那块屏记下来（读不出来就算了：按它报的尺寸出图的那种在下面另有要求）。
            if case .dict(let fields)? = try? BinaryPlist.parse(answer.body),
                case .array(let displays)? = fields["displays"], case .dict(let display)? = displays.first
            {
                call.noteDisplay(display)
            }
            guard adopts else { return }
            let info = try BinaryPlist.parse(answer.body)
            guard case .dict(let fields) = info, case .array(let displays)? = fields["displays"],
                case .dict(let display)? = displays.first,
                case .integer(let width)? = display["widthPixels"],
                case .integer(let height)? = display["heightPixels"], width > 0, height > 0
            else { throw ProtocolError.malformed("/info 里没有屏幕尺寸") }
            call.adopt(width: Int(width), height: Int(height))
        }
        func record() async throws {
            await manners.beforeStep?("RECORD")
            cseq += 1
            try await control.send(
                try cipher.encrypt(VirtualCarPlayPhone.request("RECORD", "rtsp://\(host)/1", cseq: cseq)))
            _ = try await reply("RECORD")
        }
        // 早先的先后：要按接收端报的尺寸出图的话，第一段 SETUP 之前就问。
        if asksSize, !observed { try await askInfo(adopts: true) }

        await manners.beforeStep?("SETUP 第一段")
        // SETUP 第一段：事件口。真手机在这一段里带着它自己的十几项。
        var firstBody = BinaryPlist.Value.dict(["timingPort": .integer(Int64(manners.timingPort))])
        if observed {
            firstBody = VirtualCarPlayPhone.firstSetupAsThePhoneSendsIt(timingPort: manners.timingPort)
        }
        cseq += 1
        try await control.send(
            try cipher.encrypt(
                VirtualCarPlayPhone.request(
                    "SETUP", "rtsp://\(host)/1", cseq: cseq,
                    body: try BinaryPlist.serialize(firstBody),
                    type: CarPlayReceiverControl.plistType)))
        let first = try BinaryPlist.parse(try await reply("SETUP 第一段").body)
        guard case .dict(let ports) = first, case .integer(let eventPort)? = ports["eventPort"], eventPort > 0
        else { throw ProtocolError.malformed("SETUP 应答缺 eventPort") }
        if case .integer(let timingPort)? = ports["timingPort"] { call.noteTimingPort(Int(timingPort)) }
        if case .array(let features)? = ports["enabledFeatures"] {
            call.noteFeatures(
                features.compactMap { feature -> String? in
                    guard case .string(let name) = feature else { return nil }
                    return name
                })
        }
        let event = try await fabric.connect(to: TransportEndpoint("\(host):\(eventPort)"))
        call.adopt(
            event: event,
            cipher: HAPSecureSession(
                sendKey: CarPlayCrypto.hkdfSHA512(
                    ikm: secret, salt: Data("Events-Salt".utf8),
                    info: Data("Events-Read-Encryption-Key".utf8), count: 32),
                recvKey: CarPlayCrypto.hkdfSHA512(
                    ikm: secret, salt: Data("Events-Salt".utf8),
                    info: Data("Events-Write-Encryption-Key".utf8), count: 32)))
        // 事件口一连上，接收端先说一遍此刻的昼夜（参考实现每次会话都发，真手机的日志里排在手机问 `/info` 之前）。
        // 这部手机等到它、答了它再往下走：接收端哪天不发了，每个场景都会在这一步停下；往下数「答过几条命令」
        // 的用例也因此数得准（开场这一条总是答过的）。
        let opening = try await Self.within(limit, "事件口的开场（接收端先说一遍昼夜）") { await call.openingHeard() }
        guard opening?["type"] == .string("setNightMode") else {
            throw ProtocolError.malformed("事件口上的第一条命令不是昼夜")
        }

        if observed {
            // 真手机：连上事件口之后才问 `/info`，接着 RECORD，再发三条命令，然后才要流。
            try await askInfo(adopts: asksSize)
            try await record()
            for type in ["modesChanged", "disableBluetooth", "modesChanged"] {
                await manners.beforeStep?("command")
                cseq += 1
                try await control.send(
                    try cipher.encrypt(
                        VirtualCarPlayPhone.request(
                            "POST", "/command", cseq: cseq,
                            body: try BinaryPlist.serialize(
                                .dict(["type": .string(type), "params": .dict([:])])),
                            type: CarPlayReceiverControl.plistType)))
                let answer = try await reply("command \(type)")
                guard answer.statusCode == 200 else {
                    throw ProtocolError.malformed("命令 \(type) 答的是 \(answer.statusCode)")
                }
            }
        }

        await manners.beforeStep?("SETUP 第二段")
        // SETUP 第二段：投屏流。每次通话用不同的流号，密钥也就不同。
        let streamID = Self.videoStreamID(forCall: call.number)
        let written = Self.videoStreamWriting(forCall: call.number).value(streamID)
        cseq += 1
        try await control.send(
            try cipher.encrypt(
                VirtualCarPlayPhone.request(
                    "SETUP", "rtsp://\(host)/1", cseq: cseq,
                    body: try BinaryPlist.serialize(
                        .dict([
                            "streams": .array([
                                .dict([
                                    "type": .integer(110),
                                    "streamConnectionID": written,
                                ])
                            ])
                        ])), type: CarPlayReceiverControl.plistType)))
        let second = try BinaryPlist.parse(try await reply("SETUP 第二段").body)
        guard case .dict(let fields) = second, case .array(let streams)? = fields["streams"],
            case .dict(let stream)? = streams.first, case .integer(let dataPort)? = stream["dataPort"]
        else { throw ProtocolError.malformed("SETUP 应答缺 dataPort") }

        if !observed { try await record() }
        call.adopt(
            controlState: Call.ControlState(
                transport: control, cipher: cipher, reader: ReaderBox(reader), cseq: cseq, secret: secret))

        // 媒体口：先发参数集记录，发完才把这条连接交给发帧的那一头——手机应接收端的要求出关键帧是另一个
        // 任务在做，连接先交出去的话，那个关键帧可能抢在参数集记录前面上线（真手机不会这样）。
        let media = try await fabric.connect(to: TransportEndpoint("\(host):\(dataPort)"))
        let key = Self.mediaKey(secret: secret, streamID: streamID)
        var counter: UInt64 = 0
        do {
            if manners.sendsAPictureBeforeTheParameterSets {
                try await media.send(
                    try VirtualCarPlayPhone.sealedRecord(
                        ScriptedFrames.bareKeyframe(0), counter: counter, key: key))
                counter += 1
            }
            try await media.send(try Self.configRecord(for: call))
        } catch {
            await media.close()
            throw error
        }
        if !call.adopt(media: media, key: key, counter: counter) { await media.close() }
    }

    private static func mediaKey(secret: Data, streamID: UInt64) -> Data {
        CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("DataStream-Salt\(streamID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8), count: 32)
    }

    private static func configRecord(for call: Call) throws -> Data {
        try configRecord(width: call.width, height: call.height)
    }

    /// 画面那条连接上的参数集记录（不加密、不占加密记录的计数）。
    fileprivate static func configRecord(width: Int, height: Int) throws -> Data {
        let units = try AnnexB.units(in: ScriptedFrames.keyframe(0, width: width, height: height))
        guard let sps = units.first(where: { ($0.first ?? 0) & 0x1F == 7 }),
            let pps = units.first(where: { ($0.first ?? 0) & 0x1F == 8 })
        else { throw ProtocolError.malformed("测试帧里没有参数集") }
        return VirtualCarPlayPhone.configRecord(sps: sps, pps: pps)
    }

    /// 在这通电话的控制连接上发一个（加密的）请求，限时等应答。
    private func controlRequest(
        _ call: Call, _ method: String, uri: String? = nil, body: BinaryPlist.Value?, what: String
    ) async throws -> RTSPMessage.Response {
        let (state, cseq) = try call.nextControlRequest()
        let uri = uri ?? "rtsp://\(host)/1"
        let request: Data
        if let body {
            request = VirtualCarPlayPhone.request(
                method, uri, cseq: cseq, body: try BinaryPlist.serialize(body),
                type: CarPlayReceiverControl.plistType)
        } else {
            request = VirtualCarPlayPhone.request(method, uri, cseq: cseq)
        }
        try await state.transport.send(try state.cipher.encrypt(request))
        let reader = state.reader
        return try await Self.within(stepNanos, what) { try await reader.next() }
    }

    /// 在这通电话的控制连接上发一个（加密的）请求并等应答，返回状态码。
    func ask(_ call: Call, _ method: String, uri: String, body: BinaryPlist.Value? = nil) async throws -> Int
    {
        try await controlRequest(call, method, uri: uri, body: body, what: "\(method) \(uri)").statusCode
    }

    /// 在这通电话的控制连接上发一个（加密的）请求，不等应答：给「这条请求会让接收端挂断」的用例用。
    func tell(_ call: Call, _ method: String, uri: String, body: Data = Data()) async throws {
        let (state, cseq) = try call.nextControlRequest()
        try await state.transport.send(
            try state.cipher.encrypt(VirtualCarPlayPhone.request(method, uri, cseq: cseq, body: body)))
    }

    /// 同一通电话里把第一段 SETUP 再发一遍（不带流的那一段：事件口、对表口）。返回接收端这回给的对表口。
    func setUpAgain(_ call: Call) async throws -> Int? {
        let reply = try BinaryPlist.parse(
            try await controlRequest(
                call, "SETUP", body: .dict(["timingPort": .integer(Int64(manners.timingPort))]),
                what: "再发第一段 SETUP"
            ).body)
        guard case .dict(let fields) = reply, case .integer(let port)? = fields["timingPort"] else {
            return nil
        }
        return Int(port)
    }

    /// 同一通电话里起一路声音：在控制连接上 SETUP 这一路。返回接收端应答里给这一路的两个口和回填的流号；
    /// 应答里没有这一路（接收端没接下来）时返回 nil。声音本身这部手机不发——这一层要看的是口和生死。
    ///
    /// `writing`：这部手机把流号写上线的写法（`StreamNumberWriting`）。
    /// `echoedAsSent`：应答里回填的流号是不是照发去的写法写的——解出来是同一种数，字节里也找得到发去的那一串。
    /// 光看那 64 位相等不够：16 字节的正数和 8 字节的负数位型一样，真手机的解析读到的却是两个数。
    /// `extra`：这一路的 SETUP 里另带的键（手机向车要麦克风的声音时带的 `input`、`dataPort`）。
    func startAudio(
        _ call: Call, type: Int, audioType: String, streamID: UInt64, formatBits: UInt64,
        writing: StreamNumberWriting = .unsigned, extra: [String: BinaryPlist.Value] = [:]
    ) async throws -> (dataPort: Int, controlPort: Int, streamConnectionID: UInt64?, echoedAsSent: Bool)? {
        let sent = writing.value(streamID)
        var stream: [String: BinaryPlist.Value] = [
            "type": .integer(Int64(type)),
            "audioType": .string(audioType),
            "streamConnectionID": sent,
            "audioFormat": .integer(Int64(bitPattern: formatBits)),
        ]
        stream.merge(extra) { _, added in added }
        let body =
            try await controlRequest(
                call, "SETUP", body: .dict(["streams": .array([.dict(stream)])]), what: "声音 SETUP"
            ).body
        let reply = try BinaryPlist.parse(body)
        guard case .dict(let fields) = reply, case .array(let streams)? = fields["streams"] else {
            return nil
        }
        let sameBytes = body.range(of: try Self.integerBytes(of: sent)) != nil
        for stream in streams {
            guard case .dict(let entry) = stream, entry["type"] == .integer(Int64(type)),
                case .integer(let dataPort)? = entry["dataPort"],
                case .integer(let controlPort)? = entry["controlPort"]
            else { continue }
            let echoed = entry["streamConnectionID"]
            return (Int(dataPort), Int(controlPort), echoed?.bits64, echoed == sent && sameBytes)
        }
        return nil
    }

    /// 手机这头的一条声音连接：连到接收端在声音那一路的应答里给的口上（接收端自己收声音的那条内置的路）。
    /// 往上发的是加密的声音包；接收端经它送回来的（麦克风的声音）都留着，用例自己拆。
    final class AudioLine: @unchecked Sendable {
        private let transport: any Transport
        private let key: Data
        private let lock = NSLock()
        private var received: [Data] = []
        private var sent: UInt64 = 0
        private var ended = false
        private var reader: Task<Void, Never>?

        fileprivate init(transport: any Transport, key: Data) {
            self.transport = transport
            self.key = key
            let reader = Task { [weak self] in
                for await packet in transport.incoming { self?.note(packet) }
                self?.note(nil)
            }
            lock.withLock { self.reader = reader }
        }

        /// 来了一包；nil 是对面关了。
        private func note(_ packet: Data?) {
            lock.withLock {
                if let packet { received.append(packet) } else { ended = true }
            }
        }

        /// 接收端送回来的包，按先后。
        var packets: [Data] { lock.withLock { received } }
        /// 这条连接被对面关掉了。
        var isClosedByPeer: Bool { lock.withLock { ended } }

        /// 发一包声音（内容随便，接收端不解码）。时刻每包加 480。
        func send(_ payload: Data) async throws {
            let counter = lock.withLock { () -> UInt64 in
                defer { sent += 1 }
                return sent
            }
            let timestamp = UInt32(truncatingIfNeeded: counter) &* 480
            try await transport.send(
                try VirtualCarPlayPhone.audioRTPPacket(
                    payload, counter: counter, timestamp: timestamp, key: key))
        }

        func close() async {
            await transport.close()
            lock.withLock { reader }?.cancel()
        }
    }

    /// 连上接收端的声音口，这条连接上的声音照 `streamID` 那一路的密钥封。这一通挂断时跟着关。
    func openAudioLine(_ call: Call, port: Int, streamID: UInt64) async throws -> AudioLine {
        let (state, _) = try call.nextControlRequest()
        let transport = try await fabric.connect(to: TransportEndpoint("\(host):\(port)"))
        let key = VirtualCarPlayPhone.streamKey(secret: state.secret, connectionID: streamID)
        let line = AudioLine(transport: transport, key: key)
        if !call.adopt(audio: transport) { await transport.close() }
        return line
    }

    /// 手机把一个流号写上线的写法。流号是随机的 64 位数，只有最高位是 1 的那一半分得出两种写法；
    /// 真手机用哪一种没有实测过，所以两种都得走得通、回填都得原样。
    enum StreamNumberWriting: Sendable {
        /// 当无符号数写：不小于 2^63 的是 16 字节整数（`0x14`，高 8 字节全 0）。
        case unsigned
        /// 当有符号数写：不小于 2^63 的是 8 字节的负数（`0x13`）。
        case signed

        func value(_ id: UInt64) -> BinaryPlist.Value {
            switch self {
            case .unsigned: return .uint64(id)
            case .signed: return .integer(Int64(bitPattern: id))
            }
        }
    }

    /// 每一通的画面流号：单数的那几通（第 1、3、5…通）最高位是 1，双数的不是。
    static func videoStreamID(forCall number: Int) -> UInt64 {
        number % 2 == 1 ? 0xC0DE_0000_0000_0000 &+ UInt64(100 + number) : UInt64(100 + number)
    }

    /// 每一通的画面流号怎么写上线：第 1、5、9…通是 16 字节的正数，第 3、7…通是 8 字节的负数
    /// （双数的那几通流号小，两种写法写出来一样）。所有场景三种样子都走得到。
    static func videoStreamWriting(forCall number: Int) -> StreamNumberWriting {
        number % 4 == 3 ? .signed : .unsigned
    }

    /// 这个值在二进制 plist 里写出来的那几个字节（16 字节的正数是 `0x14` 加 16 个字节，8 字节的负数是 `0x13` 加 8 个）。
    static func integerBytes(of value: BinaryPlist.Value) throws -> Data {
        // 只有一个整数的 plist：8 字节的头之后就是这个对象，后面跟 1 字节的偏移表和 32 字节的尾部。
        let alone = try BinaryPlist.serialize(value)
        return Data(alone.dropFirst(8).dropLast(33))
    }

    /// 同一通电话里停掉几路流（TEARDOWN 点名这几个类型）；`types` 为 nil 是不点名——全部的流都停。
    /// 控制连接、事件连接留着；手机自己的媒体连接这里不关。
    func stopStreams(_ call: Call, types: [Int]?) async throws {
        let body: BinaryPlist.Value? = types.map { types in
            .dict(["streams": .array(types.map { .dict(["type": .integer(Int64($0))]) })])
        }
        _ = try await controlRequest(call, "TEARDOWN", body: body, what: "TEARDOWN")
    }

    /// 问一次 `/feedback`，返回接收端答的内容（答空体时为 nil）。
    func feedback(_ call: Call) async throws -> BinaryPlist.Value? {
        let reply = try await controlRequest(call, "POST", uri: "/feedback", body: nil, what: "feedback")
        return reply.body.isEmpty ? nil : try BinaryPlist.parse(reply.body)
    }

    /// 只把事件连接关掉：控制连接和媒体连接都留着。
    func closeEventChannel(_ call: Call) async {
        await call.detachEvent()?.close()
    }

    /// 同一通电话里把事件口重新连上：密钥照旧从这一通的配对密钥派生，计数从头来。
    func reopenEventChannel(_ call: Call) async throws {
        let (state, _) = try call.nextControlRequest()
        let event = try await fabric.connect(to: TransportEndpoint("\(host):7200"))
        call.adopt(event: event, cipher: Self.eventCipher(secret: state.secret))
    }

    private static func eventCipher(secret: Data) -> HAPSecureSession {
        HAPSecureSession(
            sendKey: CarPlayCrypto.hkdfSHA512(
                ikm: secret, salt: Data("Events-Salt".utf8),
                info: Data("Events-Read-Encryption-Key".utf8), count: 32),
            recvKey: CarPlayCrypto.hkdfSHA512(
                ikm: secret, salt: Data("Events-Salt".utf8),
                info: Data("Events-Write-Encryption-Key".utf8), count: 32))
    }

    /// 同一通电话里把画面停掉（手机锁屏时就是这样）：TEARDOWN 画面那一路、关掉媒体连接；控制连接和事件连接留着。
    func stopVideo(_ call: Call) async throws {
        call.stopStreaming()
        _ = try await controlRequest(
            call, "TEARDOWN", body: .dict(["streams": .array([.dict(["type": .integer(110)])])]),
            what: "TEARDOWN")
        await call.detachMedia()?.close()
    }

    /// 同一通电话里重新起画面（解锁）：在原来的控制连接上再 SETUP 一次（换一个流号）、RECORD，
    /// 连媒体口、发参数集记录。之前没停过的话，旧的媒体连接由这里关掉。
    func startVideoAgain(_ call: Call, streamID: UInt64, writing: StreamNumberWriting = .unsigned)
        async throws
    {
        let second = try BinaryPlist.parse(
            try await controlRequest(
                call, "SETUP",
                body: .dict([
                    "streams": .array([
                        .dict([
                            "type": .integer(110),
                            "streamConnectionID": writing.value(streamID),
                        ])
                    ])
                ]), what: "再次 SETUP"
            ).body)
        guard case .dict(let fields) = second, case .array(let streams)? = fields["streams"],
            case .dict(let stream)? = streams.first, case .integer(let dataPort)? = stream["dataPort"]
        else { throw ProtocolError.malformed("SETUP 应答缺 dataPort") }
        _ = try await controlRequest(call, "RECORD", body: nil, what: "再次 RECORD")
        let (state, _) = try call.nextControlRequest()
        // 同上：参数集记录先上线，再把这条连接交给发帧的那一头。
        let media = try await fabric.connect(to: TransportEndpoint("\(host):\(dataPort)"))
        do {
            try await media.send(try Self.configRecord(for: call))
        } catch {
            await media.close()
            throw error
        }
        await call.replaceMedia(media, key: Self.mediaKey(secret: state.secret, streamID: streamID))?.close()
    }

    /// 限时执行；到时抛 `NoReply`，不等被限时的操作结束。
    private static func within<T: Sendable>(
        _ nanos: UInt64, _ what: String, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let race = Race<T>()
        let worker = Task {
            do {
                race.settle(.success(try await work()))
            } catch {
                race.settle(.failure(error))
            }
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: nanos)
            if !Task.isCancelled { race.settle(.failure(NoReply(description: "手机等不到应答：\(what)"))) }
        }
        let outcome = await race.wait()
        timer.cancel()
        worker.cancel()
        return try outcome.get()
    }

    fileprivate final class ReaderBox: @unchecked Sendable {
        var reader: ResponseReader
        init(_ reader: ResponseReader) { self.reader = reader }
        func next() async throws -> RTSPMessage.Response { try await reader.next() }
    }

    private final class Race<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Result<T, any Error>?
        private var waiter: CheckedContinuation<Result<T, any Error>, Never>?

        func settle(_ result: Result<T, any Error>) {
            let waiting = lock.withLock { () -> CheckedContinuation<Result<T, any Error>, Never>? in
                guard outcome == nil else { return nil }
                outcome = result
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume(returning: result)
        }

        func wait() async -> Result<T, any Error> {
            await withCheckedContinuation { continuation in
                let ready = lock.withLock { () -> Result<T, any Error>? in
                    if let outcome { return outcome }
                    waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }
    }

    /// 一次通话：三条连接（控制、事件、媒体），外加从事件口收到的命令。
    final class Call: @unchecked Sendable {
        let number: Int
        private var size: (width: Int, height: Int)
        private let manners: Manners
        private let lock = NSLock()
        /// 发帧排成一队：帧号、加密计数的先后就是上线的先后（定时发帧和「应要求出关键帧」可能同时来）。
        private var sendTail: OneShotSignal?
        private var control: (any Transport)?
        private var event: (any Transport)?
        private var media: (any Transport)?
        private var audio: [any Transport] = []
        private var mediaKey = Data()
        private var counter: UInt64 = 0
        private var sequence = 0
        private var owesKeyframe = true
        /// 按「参数集 → 两帧增量帧 → 参数集 → 关键帧」那种排法（我们自己定的，先后怎么排记录里读不到）出关键帧时，
        /// 欠着的那个关键帧之前已经出了几帧增量帧（nil：不在这一套里）。
        private var deltasBeforeOwedKeyframe: Int?
        private var commands: [[String: BinaryPlist.Value]] = []
        /// 应接收端的要求去发的关键帧里，还没发完的有几个（见 `isAnsweringAnAsk`）。
        private var asksBeingAnswered = 0
        /// 事件口上记下了、还没答完的命令有几条（见 `isAnsweringACommand`）。
        private var commandsBeingAnswered = 0
        /// 事件口上来的第一条命令处理完了（记下、该答的答了）。
        private let firstCommandHandled = OneShotSignal()
        private var eventReplies: [RTSPMessage.Response] = []
        private var eventWriter: EventWriter?
        private var answers = true
        private var controlState: ControlState?
        private var eventReader: Task<Void, Never>?
        private var ticker: Task<Void, Never>?
        private var hungUp = false

        fileprivate init(number: Int, width: Int, height: Int, manners: Manners) {
            self.number = number
            size = (width, height)
            self.manners = manners
        }

        /// 这一通出图的尺寸（按接收端报的尺寸打的那种，握手问到之前是 0）。
        var width: Int { lock.withLock { size.width } }
        var height: Int { lock.withLock { size.height } }

        fileprivate func adopt(width: Int, height: Int) { lock.withLock { size = (width, height) } }

        fileprivate func adopt(control: any Transport) { lock.withLock { self.control = control } }

        private var optionsAnswer: Int?
        private var authSetupAnswer: (status: Int, body: Data)?
        private var timingPortAnswer: Int?

        fileprivate func noteTimingPort(_ port: Int) { lock.withLock { timingPortAnswer = port } }

        private var featuresAnswer: [String]?
        private var displayAnswer: [String: BinaryPlist.Value]?

        fileprivate func noteFeatures(_ features: [String]) { lock.withLock { featuresAnswer = features } }

        fileprivate func noteDisplay(_ display: [String: BinaryPlist.Value]) {
            lock.withLock { displayAnswer = display }
        }

        /// 接收端在 `/info` 里报的那块屏（`displays` 的头一项；没问过、读不出来是 nil）。
        var announcedDisplay: [String: BinaryPlist.Value]? { lock.withLock { displayAnswer } }

        /// 接收端在第一段 SETUP 的应答里说这一通用上的功能（应答里没有这一项是 nil）。
        var enabledFeatures: [String]? { lock.withLock { featuresAnswer } }

        /// 接收端在第一段 SETUP 的应答里给的对表口（0 是它没有）。
        var receiverTimingPort: Int? { lock.withLock { timingPortAnswer } }

        /// 这一通配对验证得出的共享密钥（握手没走完时为 nil）。
        var sharedSecret: Data? { lock.withLock { controlState?.secret } }

        fileprivate func noteOptions(status: Int) { lock.withLock { optionsAnswer = status } }

        fileprivate func noteAuthSetup(status: Int, body: Data) {
            lock.withLock { authSetupAnswer = (status, body) }
        }

        /// 接收端对 `OPTIONS` 回的状态码（没发过为 nil）。
        var optionsStatus: Int? { lock.withLock { optionsAnswer } }

        /// 接收端对 `POST /auth-setup` 回的状态码和应答体（没发过为 nil）。
        var authSetupReply: (status: Int, body: Data)? { lock.withLock { authSetupAnswer } }

        /// 握手走完之后控制连接上接着发请求要用的东西。
        fileprivate struct ControlState {
            let transport: any Transport
            let cipher: HAPSecureSession
            let reader: ReaderBox
            var cseq: Int
            let secret: Data
        }

        fileprivate func adopt(controlState: ControlState) {
            lock.withLock { self.controlState = controlState }
        }

        /// 取下一个 CSeq 和发请求用的东西；握手没走完时抛错。
        fileprivate func nextControlRequest() throws -> (state: ControlState, cseq: Int) {
            try lock.withLock {
                guard var state = controlState else { throw TransportError.closed }
                state.cseq += 1
                controlState = state
                return (state, state.cseq)
            }
        }

        /// 媒体连接换成新的（同一通电话里重新起画面）：帧号接着走，下一帧是关键帧。返回旧的那条。
        fileprivate func replaceMedia(_ media: any Transport, key: Data) -> (any Transport)? {
            lock.withLock {
                defer {
                    self.media = media
                    mediaKey = key
                    counter = 0
                    owesKeyframe = true
                    deltasBeforeOwedKeyframe = nil
                }
                return self.media
            }
        }

        /// 把事件连接摘下来（要关掉它）。
        fileprivate func detachEvent() -> (any Transport)? {
            lock.withLock {
                defer {
                    event = nil
                    eventWriter = nil
                }
                return event
            }
        }

        /// 把媒体连接摘下来（要关掉它）：之后 `sendFrame()` 抛错，直到换上新的。
        fileprivate func detachMedia() -> (any Transport)? {
            lock.withLock {
                defer { media = nil }
                return media
            }
        }

        /// 事件口上往外发的东西（对接收端命令的应答、手机自己的请求）都经它：加密次序就是上线次序。
        ///
        /// 「加密、发出去」得是不可分的一步，一条发完才轮到下一条：只把加密放进 actor 不够——发的那一下要等，
        /// 等的时候 actor 就放下一条进来加密了，两条随后谁先上线看调度；后加密的先到，接收端按序解不开，
        /// 事件通道就废了（撞到过：96 次里 2 次）。所以每一条都排在上一条后面。
        private actor EventWriter {
            private let transport: any Transport
            private let cipher: HAPSecureSession
            private var tail: Task<Void, Never>?

            init(transport: any Transport, cipher: HAPSecureSession) {
                self.transport = transport
                self.cipher = cipher
            }

            func send(_ message: Data) async {
                let previous = tail
                let turn = Task { [transport, cipher] in
                    await previous?.value
                    guard let frame = try? cipher.encrypt(message) else { return }
                    try? await transport.send(frame)
                }
                tail = turn
                await turn.value
            }
        }

        /// 事件口：接收端发来的命令记下来，并像真手机那样每条回一个 200；接收端对手机自己那些请求的应答也记下来。
        fileprivate func adopt(event: any Transport, cipher: HAPSecureSession) {
            let writer = EventWriter(transport: event, cipher: cipher)
            let reader = Task { [weak self] in
                var buffer = Data()
                reading: for await chunk in event.incoming {
                    guard let plains = try? cipher.pushInbound(chunk) else { break }
                    for plain in plains { buffer.append(plain) }
                    while !buffer.isEmpty {
                        if buffer.starts(with: Data("RTSP/".utf8)) || buffer.starts(with: Data("HTTP/".utf8))
                        {
                            guard let parsed = try? RTSPMessage.parseResponse(buffer) else { break }
                            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + parsed.1))
                            self?.receivedReply(parsed.0)
                        } else {
                            guard let (request, consumed) = try? RTSPMessage.parseRequest(buffer) else {
                                break
                            }
                            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed))
                            // 命令是先记下、后回 200 的：记下到答完之间，这条连接上有一个应答在路上
                            // （`isAnsweringACommand`）。
                            self?.answeringCommand(1)
                            if case .dict(let command)? = try? BinaryPlist.parse(request.body) {
                                self?.received(command)
                                if command["type"] == .string("forceKeyFrame"),
                                    self?.manners.sendsAKeyframeWhenAsked == true
                                {
                                    // 另起一个任务去发：画面那一路堵着的时候，事件口照样要能读、能答。
                                    // 发完之前记着「有一帧在路上」：这一帧是先数进 `framesSent`、后到接收端的，
                                    // 用例要拿帧数当记号的话得先等它落地（`isAnsweringAnAsk`）。
                                    self?.answering(1)
                                    Task { [weak self] in
                                        try? await self?.sendFrame()
                                        self?.answering(-1)
                                    }
                                }
                            }
                            if self?.answersCommands ?? false {
                                var headers = RTSPHeaders()
                                if let cseq = request.headers["CSeq"] { headers.set("CSeq", cseq) }
                                await writer.send(
                                    RTSPMessage.encode(
                                        RTSPMessage.Response(statusCode: 200, reason: "OK", headers: headers))
                                )
                            }
                            self?.answeringCommand(-1)
                            self?.firstCommandHandled.fire()
                        }
                    }
                }
            }
            lock.withLock {
                self.event = event
                eventWriter = writer
                eventReader = reader
            }
        }

        /// 手机自己在事件口上发一个请求（真手机会发通知之类的东西，接收端得回 200）。
        /// - Parameter version: 起始行里的协议名（`RTSP/1.0` 或 `HTTP/1.1`）。
        func sendEventRequest(
            _ method: String, _ uri: String, cseq: Int, body: Data = Data(),
            version: String = RTSPMessage.defaultVersion
        ) async {
            let writer = lock.withLock { eventWriter }
            var headers = RTSPHeaders()
            headers.set("CSeq", String(cseq))
            await writer?.send(
                RTSPMessage.encode(
                    RTSPMessage.Request(
                        method: method, uri: uri, headers: headers, body: body, version: version)))
        }

        /// 在事件口上发一段原样的字节（加密之后）：用来发不合规矩的东西。
        func sendEventBytes(_ bytes: Data) async {
            let writer = lock.withLock { eventWriter }
            await writer?.send(bytes)
        }

        /// 等事件口上来的第一条命令处理完，返回它（等的时候任务被取消返回 nil）。
        fileprivate func openingHeard() async -> [String: BinaryPlist.Value]? {
            guard await firstCommandHandled.wait() else { return nil }
            return lock.withLock { commands.first }
        }

        /// 事件口的开场：接收端一连上先说的那一条昼夜（`true` 是夜里）。
        var openingNightMode: Bool? {
            lock.withLock {
                guard let first = commands.first, first["type"] == .string("setNightMode"),
                    case .dict(let params)? = first["params"], case .bool(let night)? = params["nightMode"]
                else { return nil }
                return night
            }
        }

        /// 接收端经事件口说过的昼夜，按先后（`true` 是夜里）。头一条是开场；事件口重连过的话，每条连接各有一条开场。
        var nightModes: [Bool] {
            lock.withLock {
                commands.compactMap { command -> Bool? in
                    guard command["type"] == .string("setNightMode"),
                        case .dict(let params)? = command["params"],
                        case .bool(let night)? = params["nightMode"]
                    else { return nil }
                    return night
                }
            }
        }

        private func receivedReply(_ reply: RTSPMessage.Response) {
            lock.withLock { eventReplies.append(reply) }
        }

        /// 接收端在事件口上回给手机的应答（对手机自己发的请求），按先后。
        var repliesToEventRequests: [RTSPMessage.Response] { lock.withLock { eventReplies } }

        /// 不再应答接收端的命令（最不配合的手机：只收不回）。
        func stopAnsweringCommands() { lock.withLock { answers = false } }

        private var answersCommands: Bool { lock.withLock { answers } }

        /// - Parameter counter: 这条连接上已经发过几条加密记录（下一条的计数从它起）。
        /// - Returns: 收下了没有。这一通已经挂断的话不收，调用方自己把连接关掉。
        fileprivate func adopt(media: any Transport, key: Data, counter: UInt64 = 0) -> Bool {
            lock.withLock {
                guard !hungUp else { return false }
                self.media = media
                mediaKey = key
                self.counter = counter
                return true
            }
        }

        /// 这一通名下多一条声音连接。返回收下了没有（已经挂断的话不收）。
        fileprivate func adopt(audio transport: any Transport) -> Bool {
            lock.withLock {
                guard !hungUp else { return false }
                audio.append(transport)
                return true
            }
        }

        private func received(_ command: [String: BinaryPlist.Value]) {
            lock.withLock {
                commands.append(command)
                if command["type"] == .string("forceKeyFrame") {
                    if manners.resendsParameterSetsAroundKeyframes, !owesKeyframe, sequence > 0 {
                        deltasBeforeOwedKeyframe = 0
                    }
                    owesKeyframe = true
                }
            }
        }

        /// 接收端经事件口发来的触控 HID 报告，按先后。
        var touchReports: [Data] {
            lock.withLock {
                commands.compactMap { command -> Data? in
                    guard command["type"] == .string("hidSendReport"),
                        case .data(let report)? = command["hidReport"]
                    else { return nil }
                    return report
                }
            }
        }

        /// 接收端经事件口发来的「改模式」命令（`changeModes`），按先后，原样。
        var modeChanges: [BinaryPlist.Value] {
            lock.withLock { commands.filter { $0["type"] == .string("changeModes") }.map { .dict($0) } }
        }

        /// 接收端要过几次关键帧。
        var keyframeRequests: Int {
            lock.withLock { commands.filter { $0["type"] == .string("forceKeyFrame") }.count }
        }

        /// 手机正在应接收端的要求发关键帧，还没发完（`sendsAKeyframeWhenAsked` 的手机才会有）。这一帧是另起的
        /// 任务去发的，`framesSent` 先加上、帧后到：这时候拿 `framesSent` 当「之前发了几帧」会把在路上的这一帧
        /// 也数进去。
        var isAnsweringAnAsk: Bool { lock.withLock { asksBeingAnswered > 0 } }

        private func answering(_ change: Int) { lock.withLock { asksBeingAnswered += change } }

        /// 事件口上收到的命令里，还有记下了、那个 200 还没发出去的。
        ///
        /// 应答和用例自己往事件口上发的东西（`sendEventBytes`）走同一条连接、按先后排着发。拿「命令到了」
        /// （`touchReports`、`nightModes`）当记号、接着把一条报文分几段发的用例，得先等这个变回 false：不然那个
        /// 200 会插在两段中间，接收端读到的就不是用例想摆的那串字节了。不应答的手机（`stopAnsweringCommands`）
        /// 记下就算完。
        var isAnsweringACommand: Bool { lock.withLock { commandsBeingAnswered > 0 } }

        private func answeringCommand(_ change: Int) { lock.withLock { commandsBeingAnswered += change } }

        /// 在画面那条连接上发一段原样的字节（不加密、不成记录）：用来发接收端解不开的东西。
        func sendMediaBytes(_ bytes: Data) async throws {
            guard let media = lock.withLock({ media }) else { throw TransportError.closed }
            try await media.send(bytes)
        }

        /// 在控制连接上发一段原样的字节（不加密）：验证之后发它，接收端解密不了。
        func sendControlBytes(_ bytes: Data) async throws {
            guard let control = lock.withLock({ control }) else { throw TransportError.closed }
            try await control.send(bytes)
        }

        /// 已经发出的帧数。
        var framesSent: Int { lock.withLock { sequence } }

        /// 接收端要过关键帧，手机却不当回事：下一帧照旧是增量帧。
        func forgetKeyframeRequest() {
            lock.withLock {
                owesKeyframe = false
                deltasBeforeOwedKeyframe = nil
            }
        }

        /// 发下一帧：第一帧、以及接收端要过关键帧之后的那一帧是关键帧，其余是增量帧。帧号全程递增。
        /// 同时来的几次按先后排队，一帧发完才轮到下一帧。
        func sendFrame() async throws {
            // 每一次领一个「我发完了」的信号挂在队尾，先等前一位的信号。
            let (previous, done) = lock.withLock { () -> (OneShotSignal?, OneShotSignal) in
                let mine = OneShotSignal()
                defer { sendTail = mine }
                return (sendTail, mine)
            }
            defer { done.fire() }
            if let previous, !(await previous.wait()) { throw CancellationError() }
            try await sendNextFrame()
        }

        private func sendNextFrame() async throws {
            let (transport, records) = try lock.withLock { () -> ((any Transport)?, [Data]) in
                guard media != nil else { return (nil, []) }
                var records: [Data] = []
                let annexB: Data
                if owesKeyframe, let before = deltasBeforeOwedKeyframe, before < 2 {
                    // 我们自己定的一种排法（参数集 → 两帧增量帧 → 参数集 → 关键帧），用来测这种排法下不出错（先后怎么排没有记录能证）。
                    if before == 0 {
                        records.append(
                            try ScriptedCarPlayPhone.configRecord(width: size.width, height: size.height))
                    }
                    deltasBeforeOwedKeyframe = before + 1
                    annexB = ScriptedFrames.delta(sequence)
                } else if !owesKeyframe {
                    annexB = ScriptedFrames.delta(sequence)
                } else {
                    if deltasBeforeOwedKeyframe != nil {
                        // ……再重发一遍参数集记录，然后才是那个关键帧。
                        records.append(
                            try ScriptedCarPlayPhone.configRecord(width: size.width, height: size.height))
                        deltasBeforeOwedKeyframe = nil
                    }
                    annexB =
                        manners.bareKeyframes
                        ? ScriptedFrames.bareKeyframe(sequence)
                        : ScriptedFrames.keyframe(sequence, width: size.width, height: size.height)
                    owesKeyframe = false
                }
                sequence += 1
                defer { counter += 1 }
                records.append(try VirtualCarPlayPhone.sealedRecord(annexB, counter: counter, key: mediaKey))
                return (media, records)
            }
            guard let transport else { throw TransportError.closed }
            for record in records { try await transport.send(record) }
        }

        /// 每隔一小段时间发一帧，直到 `stopStreaming()` 或挂断。
        func startStreaming(everyNanos interval: UInt64 = 2_000_000) {
            let task = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, (try? await self.sendFrame()) != nil else { return }
                    try? await Task.sleep(nanoseconds: interval)
                }
            }
            lock.withLock {
                ticker?.cancel()
                ticker = task
            }
        }

        func stopStreaming() {
            lock.withLock {
                ticker?.cancel()
                ticker = nil
            }
        }

        /// 挂断：三条连接全部关掉。
        func hangUp() async {
            let (connections, tasks) = lock.withLock { () -> ([any Transport], [Task<Void, Never>]) in
                guard !hungUp else { return ([], []) }
                hungUp = true
                defer {
                    ticker = nil
                    eventReader = nil
                }
                let connections = audio + [media, event, control].compactMap { $0 }
                return (connections, [ticker, eventReader].compactMap { $0 })
            }
            tasks.forEach { $0.cancel() }
            for connection in connections { await connection.close() }
        }
    }
}
