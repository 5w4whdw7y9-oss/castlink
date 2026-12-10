import ArchiveReading
import Foundation

/// 验过「是一套」的配件身份：证书链、链里的叶证书、私钥。
///
/// 这里的「是一套」只是字节上的：私钥的前 65 个字节（公钥）和链里某一张证书的公钥一模一样。
/// 那 97 个字节是不是一把系统肯用的钥匙、签出来的东西拿证书验不验得过，要到苹果平台那一层建签名器时才知道。
public struct AccessoryIdentity: Sendable {
    /// 握手时原样出示给手机的那一份（PEM 写法的已经解开）。
    public let certificateChain: Data
    /// 链里公钥和私钥对得上的那一张。
    public let leaf: AccessoryCertificate
    public let privateKey: SecretBytes
}

/// 压缩包解不开时，解包的那一头用这几个词说为什么。只有类别，不带条目的名字。
public enum AccessoryIdentityArchiveFailure: Error, Equatable, Sendable {
    /// 这根本不是压缩包。认不出的文件都要交给解包的那一头问一句，所以这一种很平常：照「无关的文件」算。
    case notAnArchive
    /// 超了上限（整包、条目数、单个条目、解出来的总量），或者解着解着超了。
    case tooLarge
    case unreadable
    /// 带口令的。
    case encrypted
    /// 不认的压缩法、ZIP64、分卷。
    case unsupported
}

/// 用户一个个选、或者一次选一个压缩包时，暂存已经认出来的那几样，凑齐了再交出一套。
///
/// 什么都不落盘、不进钥匙串：凑齐、验过、存好之前只在这里；离开设置页、取消、App 退到后台、导入完成，
/// 都要调 `wipe()`。交出去的 `AccessoryIdentity` 和这里握的是**同一份**私钥，所以要先存好再 `wipe()`。
public struct AccessoryIdentityDraft: Sendable {
    /// 要凑齐的两样。叶证书不用另给：它在证书链里，照公钥找得出来。
    public enum Part: String, CaseIterable, Sendable {
        case certificateChain = "certificate_chain"
        case privateKey = "private_key"
    }

    /// 哪里不对。只有类别；写进诊断的就是 `rawValue`，界面照它挑一句话。
    public enum Problem: String, Error, CaseIterable, Sendable {
        /// 这一次选的文件里一个认得出的都没有。
        case nothingRecognized = "nothing_recognized"
        /// 私钥是别种写法（PEM、PKCS#8、`.p12`）。
        case unsupportedPrivateKey = "private_key_unsupported"
        case certificateUnreadable = "certificate_unreadable"
        /// 一次直接选进来的几个文件里有两把不一样的私钥，或者两份不一样的证书链。不替用户挑，请他重新选。
        case multipleIdentities = "multiple_identities"
        /// 同一个压缩包里就有两套。话不一样：这一种要用户去改包。
        case multipleIdentitiesInArchive = "multiple_identities_in_archive"
        case archiveTooLarge = "archive_too_large"
        case archiveUnreadable = "archive_unreadable"
        case archiveEncrypted = "archive_encrypted"
        case archiveUnsupported = "archive_unsupported"
        /// 证书链里没有哪一张的公钥和私钥对得上。
        case certificateKeyMismatch = "certificate_key_mismatch"
        /// 另给的叶证书和私钥对得上，证书链里却没有它。
        case leafNotInChain = "leaf_not_in_chain"
        /// 还没凑齐。
        case incomplete
    }

    /// 选进来一次的结果。
    public struct Added: Equatable, Sendable {
        /// 这一次收下的。同一样先前选过的，被这一次的顶掉。
        public var taken: [Part]
        /// 认不出的文件数（压缩包里的条目也算）。界面上「已忽略 N 个无关文件。」
        public var ignored: Int
        /// 有的话：这一次整个不要（压缩包的毛病、不止一套），或者收下了一部分但有一样要告诉用户
        ///（还缺私钥、而选进来的私钥是别种写法；还缺证书链、而选进来的读不出）。
        public var problem: Problem?
    }

    /// 把一个压缩包解成一个个条目的内容。只在内存里；不许往磁盘上写。出错抛 `AccessoryIdentityArchiveFailure`
    /// （不是压缩包也是一种「错」：`.notAnArchive`）。
    public typealias Expander = (_ archive: Data) throws -> [Data]

    /// 真的解包：`ArchiveReading`（zip、tar、tar.gz；上限由其统一约束）。
    /// 它的八个词在这里换成我们的五个。
    public static func readArchive(_ archive: Data) throws -> [Data] {
        do throws(ArchiveReader.Failure) {
            return try ArchiveReader.files(in: archive)
        } catch {
            switch error {
            case .notAnArchive: throw AccessoryIdentityArchiveFailure.notAnArchive
            case .tooLarge, .tooManyEntries: throw AccessoryIdentityArchiveFailure.tooLarge
            case .encrypted: throw AccessoryIdentityArchiveFailure.encrypted
            case .zip64, .multiDisk, .unsupportedCompression:
                throw AccessoryIdentityArchiveFailure.unsupported
            case .damaged: throw AccessoryIdentityArchiveFailure.unreadable
            }
        }
    }

    /// 多给的单张证书最多留这么多张（别人的目录里常并排放着中间证书）。
    static let maximumLooseCertificates = 16

    private var chain: (bytes: Data, certificates: [AccessoryCertificate])?
    private var privateKey: SecretBytes?
    private var looseCertificates: [AccessoryCertificate] = []

    public init() {}

    public var chosen: [Part] {
        Part.allCases.filter { part in
            switch part {
            case .certificateChain: return chain != nil
            case .privateKey: return privateKey != nil
            }
        }
    }

    public var lacking: [Part] { Part.allCases.filter { !chosen.contains($0) } }

    /// 收进用户这一次选的文件（一个或几个；压缩包交给 `expander` 解开，压缩包里套着的压缩包不往里解）。
    ///
    /// 是不是压缩包由解包的那一头说：认不出是私钥、证书、证书链的，都交给它问一句（开头几个字节看着不像的
    /// 也问——没有记号的老式 tar、目录放在末尾的 zip，光看开头认不出），它说不是，才算无关的文件。
    ///
    /// **传进来的每一份内容都会被就地清零**——里面可能有私钥。调用的人不能另留拷贝。
    public mutating func add(
        _ files: inout [Data], expandingWith expander: Expander? = AccessoryIdentityDraft.readArchive
    ) -> Added {
        defer {
            for index in files.indices { SecretBytes.wipe(&files[index]) }
            files.removeAll()
        }
        var seen = Seen()
        for file in files {
            // 开头几个字节像不像压缩包：只拿来定「解不开时怎么说」，是不是由解包的那一头说了算。
            let looksLikeArchive: Bool
            switch AccessoryIdentityFile.recognize(file) {
            case .archive: looksLikeArchive = true
            case .unknown: looksLikeArchive = false
            default:
                seen.take(file)
                continue
            }
            guard file.count <= AccessoryIdentityFile.maximumArchiveBytes, let expander else {
                // 太大的、没接解包那一头的：看着像压缩包的明说，不像的照无关的文件算。
                guard looksLikeArchive else {
                    seen.ignored += 1
                    continue
                }
                return seen.refused(
                    file.count > AccessoryIdentityFile.maximumArchiveBytes
                        ? .archiveTooLarge : .archiveUnsupported)
            }
            var entries: [Data]
            do {
                entries = try expander(file)
            } catch AccessoryIdentityArchiveFailure.notAnArchive {
                guard looksLikeArchive else {
                    seen.ignored += 1
                    continue
                }
                return seen.refused(.archiveUnreadable)
            } catch let failure as AccessoryIdentityArchiveFailure {
                return seen.refused(Self.problem(for: failure))
            } catch {
                return seen.refused(.archiveUnreadable)
            }
            // 先单看这一个包：它自己里面就有两套的，是包的毛病；和包外面的对不上的，是选的毛病。
            var inside = Seen()
            for entry in entries {
                if case .archive = AccessoryIdentityFile.recognize(entry) {
                    inside.ignored += 1
                } else {
                    inside.take(entry)
                }
            }
            for index in entries.indices { SecretBytes.wipe(&entries[index]) }
            seen.merge(inside)
            guard inside.keys.count <= 1, inside.chains.count <= 1 else {
                return seen.refused(.multipleIdentitiesInArchive)
            }
        }

        guard seen.keys.count <= 1, seen.chains.count <= 1 else { return seen.refused(.multipleIdentities) }
        var added = Added(taken: [], ignored: seen.ignored, problem: nil)
        if let found = seen.chains.first {
            chain = found
            // 换了证书链：先前另给的单张证书是对着旧的那一份给的，不留。不然选错过一张（比如续期之前的旧叶证书），
            // 之后怎么换证书链都还是「对不上」，离开这一页之前没法恢复。
            looseCertificates = []
            added.taken.append(.certificateChain)
        }
        if let key = seen.keys.first {
            privateKey?.wipe()
            privateKey = key
            added.taken.append(.privateKey)
        }
        for certificate in seen.certificates
        where !looseCertificates.contains(certificate)
            && looseCertificates.count < Self.maximumLooseCertificates
        {
            looseCertificates.append(certificate)
        }

        // 收下了一部分也可能有话要说：还缺的那一样，这一次给的是不认的写法；或者这一次什么都没收下。
        let nothingTaken = added.taken.isEmpty && seen.certificates.isEmpty
        if seen.unsupportedKeys > 0, privateKey == nil || nothingTaken {
            added.problem = .unsupportedPrivateKey
        } else if seen.unreadableCertificates > 0, chain == nil || nothingTaken {
            added.problem = .certificateUnreadable
        } else if nothingTaken {
            added.problem = .nothingRecognized
        }
        return added
    }

    /// 凑齐了就核对是不是一套，是就交出来。没凑齐是 `.incomplete`。
    public func assembled() -> Result<AccessoryIdentity, Problem> {
        guard let chain, let privateKey else { return .failure(.incomplete) }
        let publicKey = privateKey.withBytes { Data($0.prefix(AccessoryIdentityFile.publicKeyByteCount)) }
        let matching = looseCertificates.filter { $0.publicKey == publicKey }
        guard let leaf = chain.certificates.first(where: { $0.publicKey == publicKey }) else {
            return .failure(matching.isEmpty ? .certificateKeyMismatch : .leafNotInChain)
        }
        guard matching.allSatisfy({ $0.der == leaf.der }) else { return .failure(.leafNotInChain) }
        return .success(AccessoryIdentity(certificateChain: chain.bytes, leaf: leaf, privateKey: privateKey))
    }

    /// 把暂存的都清掉；私钥就地清零。
    public mutating func wipe() {
        privateKey?.wipe()
        privateKey = nil
        chain = nil
        looseCertificates = []
    }

    private static func problem(for failure: AccessoryIdentityArchiveFailure) -> Problem {
        switch failure {
        case .tooLarge: return .archiveTooLarge
        case .unreadable, .notAnArchive: return .archiveUnreadable
        case .encrypted: return .archiveEncrypted
        case .unsupported: return .archiveUnsupported
        }
    }

    /// 一次选进来的东西里见到的。内容一模一样的算一份。
    private struct Seen {
        var keys: [SecretBytes] = []
        var chains: [(bytes: Data, certificates: [AccessoryCertificate])] = []
        var certificates: [AccessoryCertificate] = []
        var ignored = 0
        var unsupportedKeys = 0
        var unreadableCertificates = 0

        mutating func take(_ file: Data) {
            switch AccessoryIdentityFile.recognize(file) {
            case .privateKey:
                let key = file.withUnsafeBytes { SecretBytes(copying: $0) }
                if !keys.contains(where: { $0.hasSameBytes(as: key) }) { keys.append(key) }
            case .chain(let bytes, let found):
                if !chains.contains(where: { $0.bytes == bytes }) { chains.append((bytes, found)) }
            case .certificate(let certificate):
                if !certificates.contains(certificate) { certificates.append(certificate) }
            case .unsupportedPrivateKey:
                unsupportedKeys += 1
            case .unreadableCertificate:
                unreadableCertificates += 1
            case .archive, .unknown:
                ignored += 1
            }
        }

        mutating func merge(_ other: Seen) {
            for key in other.keys where !keys.contains(where: { $0.hasSameBytes(as: key) }) {
                keys.append(key)
            }
            for chain in other.chains where !chains.contains(where: { $0.bytes == chain.bytes }) {
                chains.append(chain)
            }
            for certificate in other.certificates where !certificates.contains(certificate) {
                certificates.append(certificate)
            }
            ignored += other.ignored
            unsupportedKeys += other.unsupportedKeys
            unreadableCertificates += other.unreadableCertificates
        }

        /// 这一次整个不要：见到的私钥随这个值放掉时自己清零，暂存的那一套原样不动。
        func refused(_ problem: Problem) -> Added {
            Added(taken: [], ignored: ignored, problem: problem)
        }
    }
}
