import BinaryPlist
import CarPlayCrypto
import CastLinkPorts
import Foundation

/// 配件这一侧的配对身份：手机靠它认出「还是上次那台配件」。和 MFi 证书身份是两回事。
///
/// 四样东西第一次用到时一起生成、一起存下来，之后不变：
/// 设备地址、配对标识、配件的长期密钥、认得的手机。只换其中一样，手机拿着旧记录来验证就过不了。
///
/// 里面有私钥。这个类型不往外印它：`description` 和镜像里只有「认得几部手机」。
public struct CarPlayPairingIdentity: Sendable, Equatable {
    /// 认得的一部手机：它在配对里报的标识，和它的长期公钥。
    public struct Controller: Sendable, Equatable {
        public let id: Data
        public let publicKey: Data

        public init(id: Data, publicKey: Data) {
            self.id = id
            self.publicKey = publicKey
        }
    }

    /// 存下来的记录为什么用不了。写进诊断的就是 `rawValue`，不带记录里的任何内容。
    public enum Problem: String, Error, Sendable, Equatable, CaseIterable {
        /// 不是一份能读的记录。
        case unreadable
        case unsupportedVersion = "unsupported_version"
        case invalidDeviceID = "invalid_device_id"
        case invalidPairingID = "invalid_pairing_id"
        case invalidKey = "invalid_key"
        case invalidController = "invalid_controller"
    }

    public static let formatVersion: Int64 = 1
    /// 最多记这么多部手机；再多就忘掉最早记下的。同机这条路上来配对的只有这一部手机，
    /// 多出来的是它换过身份之后留下的旧记录。
    public static let controllerLimit = 16
    static let controllerIDLimit = 128
    static let keyLength = 32

    /// 本地管理的单播 MAC，`XX:XX:XX:XX:XX:XX`。
    public let deviceID: String
    /// UUID 文本，只有可打印字符。
    public let pairingID: String
    /// 配件的长期私钥（Ed25519，32 字节）。
    public let signingKey: Data
    /// 和 `signingKey` 成对的公钥。不存，读回来时由私钥算出。
    public let publicKey: Data
    /// 按记下的先后排。
    public private(set) var controllers: [Controller]

    /// 生成一份全新的身份：随机的设备地址和配对标识，新的一对密钥，不认得任何手机。
    public static func generate() -> CarPlayPairingIdentity {
        var random = SystemRandomNumberGenerator()
        return generate(using: &random, key: CarPlayCrypto.generateEd25519())
    }

    /// 测试用：设备地址和配对标识取自给定的随机源，密钥用给定的这一对。
    static func generate<G: RandomNumberGenerator>(
        using random: inout G, key: (privateKey: Data, publicKey: Data)
    ) -> CarPlayPairingIdentity {
        CarPlayPairingIdentity(
            deviceID: CarPlaySameDeviceConfig.generateUnicastMAC(using: &random),
            pairingID: makeUUID(using: &random), signingKey: key.privateKey, publicKey: key.publicKey,
            controllers: [])
    }

    private init(
        deviceID: String, pairingID: String, signingKey: Data, publicKey: Data,
        controllers: [Controller]
    ) {
        self.deviceID = deviceID
        self.pairingID = pairingID
        self.signingKey = signingKey
        self.publicKey = publicKey
        self.controllers = controllers
    }

    /// 认得的手机，`CarPlaySameDeviceConfig.knownControllers` 要的形状。
    public var knownControllers: [Data: Data] {
        var known: [Data: Data] = [:]
        for controller in controllers { known[controller.id] = controller.publicKey }
        return known
    }

    /// 把这份身份填进一份配置：设备地址、配对标识、密钥、认得的手机。别的项不动。
    public func applied(to base: CarPlaySameDeviceConfig) -> CarPlaySameDeviceConfig {
        var config = base
        config.deviceID = deviceID
        config.pairingID = pairingID
        config.accessoryLTSK = signingKey
        config.accessoryLTPK = publicKey
        config.knownControllers = knownControllers
        return config
    }

    /// 记下一部配上对的手机。返回记录有没有变（同一部手机、同一把公钥再来一次不算变）。
    ///
    /// 同一个标识换了公钥时以新的为准：能走完配对的一方已经证明它知道配对口令，和第一次配对是同等的凭据；
    /// 拒掉它只会让手机重置之后再也配不上，而想冒充的人换一个标识照样配得进来，拒掉挡不住什么。
    public mutating func remember(controllerID: Data, publicKey: Data) -> Bool {
        guard Self.isValidController(id: controllerID, publicKey: publicKey) else { return false }
        if let index = controllers.firstIndex(where: { $0.id == controllerID }) {
            guard controllers[index].publicKey != publicKey else { return false }
            controllers.remove(at: index)
        }
        controllers.append(Controller(id: controllerID, publicKey: publicKey))
        if controllers.count > Self.controllerLimit {
            controllers.removeFirst(controllers.count - Self.controllerLimit)
        }
        return true
    }

    // MARK: 存和读

    /// 存下来的那份记录。**里面有私钥**：只交给 `CarPlayPairingIdentityStorage`，不写日志、不进诊断。
    public func encoded() throws -> Data {
        try BinaryPlist.serialize(
            .dict([
                "version": .integer(Self.formatVersion),
                "deviceID": .string(deviceID),
                "pairingID": .string(pairingID),
                "signingKey": .data(signingKey),
                "controllers": .array(
                    controllers.map { .dict(["id": .data($0.id), "key": .data($0.publicKey)]) }),
            ]))
    }

    /// 读回一份存下来的记录。每一项都验过才用；有一项不对就整份不要，抛出是哪一类不对。
    public init(decoding record: Data) throws {
        guard case .dict(let fields)? = try? BinaryPlist.parse(record) else { throw Problem.unreadable }
        guard case .integer(let version)? = fields["version"] else { throw Problem.unreadable }
        guard version == Self.formatVersion else { throw Problem.unsupportedVersion }

        guard case .string(let deviceID)? = fields["deviceID"], Self.isUnicastLocalMAC(deviceID) else {
            throw Problem.invalidDeviceID
        }
        guard case .string(let pairingID)? = fields["pairingID"], Self.isUUIDText(pairingID) else {
            throw Problem.invalidPairingID
        }
        guard case .data(let signingKey)? = fields["signingKey"], signingKey.count == Self.keyLength,
            let publicKey = try? CarPlayCrypto.ed25519PublicKey(privateKey: signingKey)
        else { throw Problem.invalidKey }

        guard case .array(let entries)? = fields["controllers"], entries.count <= Self.controllerLimit
        else { throw Problem.invalidController }
        var controllers: [Controller] = []
        for entry in entries {
            guard case .dict(let item) = entry, case .data(let id)? = item["id"],
                case .data(let key)? = item["key"], Self.isValidController(id: id, publicKey: key),
                !controllers.contains(where: { $0.id == id })
            else { throw Problem.invalidController }
            controllers.append(Controller(id: id, publicKey: key))
        }
        self.init(
            deviceID: deviceID, pairingID: pairingID, signingKey: signingKey, publicKey: publicKey,
            controllers: controllers)
    }

    // MARK: 各项的形状

    static func isValidController(id: Data, publicKey: Data) -> Bool {
        !id.isEmpty && id.count <= controllerIDLimit && publicKey.count == keyLength
    }

    /// 六段两位十六进制、冒号隔开，首字节是「本地管理、单播」（低两位是 `10`）。
    static func isUnicastLocalMAC(_ text: String) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(isHexDigit) }),
            let first = UInt8(parts[0], radix: 16)
        else { return false }
        return first & 0x03 == 0x02
    }

    /// `8-4-4-4-12` 的十六进制 UUID 文本。
    static func isUUIDText(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [8, 4, 4, 4, 12]
            && parts.allSatisfy { $0.allSatisfy(isHexDigit) }
    }

    private static func isHexDigit(_ character: Character) -> Bool {
        character.isASCII && character.isHexDigit
    }

    /// 随机的 UUID 文本（RFC 4122 第 4 版），大写。
    static func makeUUID<G: RandomNumberGenerator>(using random: inout G) -> String {
        var bytes = (0..<16).map { _ in UInt8.random(in: 0...255, using: &random) }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { byte -> String in
            let text = String(byte, radix: 16, uppercase: true)
            return byte < 0x10 ? "0" + text : text
        }
        return [hex[0..<4], hex[4..<6], hex[6..<8], hex[8..<10], hex[10..<16]]
            .map { $0.joined() }.joined(separator: "-")
    }
}

extension CarPlayPairingIdentity: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var description: String { "CarPlayPairingIdentity(controllers: \(controllers.count))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["controllers": controllers.count], displayStyle: .struct)
    }
}

extension CarPlayPairingIdentity.Controller: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var description: String { "Controller" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// 存配对身份那份记录的地方。真机 = 钥匙串；测试 = 内存。
///
/// 记录里有配件的长期私钥，实现的一方要守的规矩：
/// - 只留在这台设备上：不随账号同步到别的设备，也不会随备份恢复到别的手机上。
/// - 记录的内容不写日志、不进诊断、不拼进错误里。抛出的错误只带类别或系统给的代码。
/// - 两个方法都是同步的，很快返回；会被并发调用，自己保证先后。
public protocol CarPlayPairingIdentityStorage: Sendable {
    /// 读出存着的记录。从来没存过返回 `nil`；存着但这会儿读不到（设备还没解锁、没有权限）要抛错，
    /// 不能返回 `nil`——那会让上层以为没存过、生成一份新的把原来的盖掉。
    func read() throws -> Data?
    /// 整份换成这一份。
    func write(_ record: Data) throws
}

/// 配对身份的保管：App 一次运行里建一个，所有投屏共用。
///
/// 建的时候读一次：读得出来就用存着的；从来没存过就生成一份存下来；存着的那份坏了就换一份新的。
/// 存的地方这会儿用不了（读或写抛了错）时，这一次运行先用一份只在内存里的身份，不去碰存着的那份。
/// 定下来之后，这一次运行里设备地址、配对标识、密钥都不再变；手机每配上一次对，认得的手机多记一部并存下来。
public final class CarPlayPairingIdentityStore: @unchecked Sendable {
    /// 这一次运行用的身份是怎么来的。写进诊断的就是 `rawValue`。
    public enum Origin: String, Sendable, Equatable {
        /// 读出了存着的那份。
        case loaded
        /// 从来没存过，新生成并存下了。
        case created
        /// 存着的那份用不了，换成了新生成的。
        case replaced
        /// 存的地方用不了，这一份只在内存里，App 关掉就没了。
        case temporary
    }

    public enum StorageOperation: String, Sendable, Equatable {
        case read
        case write
    }

    public let origin: Origin
    /// 存着的那份用不了时：它是哪一类不对。
    public let problem: CarPlayPairingIdentity.Problem?
    /// `temporary` 时：是读不出来还是存不进去。
    public let failedOperation: StorageOperation?

    private let storage: any CarPlayPairingIdentityStorage
    private let notes: (any DiagnosticNotes)?
    private let lock = NSLock()
    private var current: CarPlayPairingIdentity

    /// - Parameters:
    /// - storage: 记录存在哪。
    /// - notes: 现场诊断。只记来历、认得几部手机、存没存成，不记身份里的任何一项。
    public convenience init(storage: any CarPlayPairingIdentityStorage, notes: (any DiagnosticNotes)? = nil) {
        self.init(storage: storage, notes: notes, generate: CarPlayPairingIdentity.generate)
    }

    init(
        storage: any CarPlayPairingIdentityStorage, notes: (any DiagnosticNotes)?,
        generate: () -> CarPlayPairingIdentity
    ) {
        self.storage = storage
        self.notes = notes

        let stored: Data?
        do {
            stored = try storage.read()
        } catch {
            // 读不到不等于没有：不生成新的去盖它，这一次运行先用内存里的一份。
            let fresh = generate()
            current = fresh
            origin = .temporary
            problem = nil
            failedOperation = .read
            Self.noteOrigin(of: fresh, .temporary, nil, .read, error, to: notes)
            return
        }

        var decodeProblem: CarPlayPairingIdentity.Problem?
        if let stored {
            do {
                let found = try CarPlayPairingIdentity(decoding: stored)
                current = found
                origin = .loaded
                problem = nil
                failedOperation = nil
                Self.noteOrigin(of: found, .loaded, nil, nil, nil, to: notes)
                return
            } catch {
                decodeProblem = (error as? CarPlayPairingIdentity.Problem) ?? .unreadable
            }
        }

        let fresh = generate()
        current = fresh
        problem = decodeProblem
        do {
            try storage.write(try fresh.encoded())
            origin = stored == nil ? .created : .replaced
            failedOperation = nil
            Self.noteOrigin(of: fresh, origin, decodeProblem, nil, nil, to: notes)
        } catch {
            origin = .temporary
            failedOperation = .write
            Self.noteOrigin(of: fresh, .temporary, decodeProblem, .write, error, to: notes)
        }
    }

    /// 这一次运行用的身份（含到现在为止认得的手机）。
    public var identity: CarPlayPairingIdentity { lock.withLock { current } }

    /// 把身份填进一份配置。每次投屏造内容源之前调，拿到的是到那一刻为止认得的手机。
    public func configuration(from base: CarPlaySameDeviceConfig = CarPlaySameDeviceConfig())
        -> CarPlaySameDeviceConfig
    {
        identity.applied(to: base)
    }

    /// 交给内容源的 `onPairing`：手机配上对时记下它并存起来。
    public var onPairing: @Sendable (_ controllerID: Data, _ publicKey: Data) -> Void {
        { [weak self] controllerID, publicKey in
            self?.remember(controllerID: controllerID, publicKey: publicKey)
        }
    }

    /// 记下一部配上对的手机并存起来。存不进去时内存里照样记着，这一次运行里仍然认得它。
    public func remember(controllerID: Data, publicKey: Data) {
        // 读不出来的那种「只在内存里」不往存的地方写：那里可能有一份这会儿读不到的好记录。
        let mayWrite = failedOperation != .read
        var failure: (any Error)?
        let count = lock.withLock { () -> Int? in
            guard current.remember(controllerID: controllerID, publicKey: publicKey) else { return nil }
            if mayWrite {
                do { try storage.write(try current.encoded()) } catch { failure = error }
            }
            return current.controllers.count
        }
        guard let count else { return }
        var fields = [DiagnosticNote.Field("controllers", "\(count)")]
        if !mayWrite {
            fields.append(DiagnosticNote.Field("saved", "skipped"))
        } else if let failure {
            fields.append(DiagnosticNote.Field("saved", "0"))
            fields.append(DiagnosticNote.Field("detail", ErrorDigest.of(failure)))
        } else {
            fields.append(DiagnosticNote.Field("saved", "1"))
        }
        notes?.record(DiagnosticNote(topic: "carplay.pairing_identity.remembered", fields: fields))
    }

    private static func noteOrigin(
        of identity: CarPlayPairingIdentity, _ origin: Origin, _ problem: CarPlayPairingIdentity.Problem?,
        _ failedOperation: StorageOperation?, _ failure: (any Error)?, to notes: (any DiagnosticNotes)?
    ) {
        guard let notes else { return }
        var fields = [
            DiagnosticNote.Field("status", origin.rawValue),
            DiagnosticNote.Field("controllers", "\(identity.controllers.count)"),
        ]
        if let problem { fields.append(DiagnosticNote.Field("problem", problem.rawValue)) }
        if let failedOperation {
            fields.append(DiagnosticNote.Field("failed", failedOperation.rawValue))
        }
        if let failure { fields.append(DiagnosticNote.Field("detail", ErrorDigest.of(failure))) }
        notes.record(DiagnosticNote(topic: "carplay.pairing_identity", fields: fields))
    }
}
