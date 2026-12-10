import Foundation

/// 用户选进来的一个文件，按内容认出来是哪一种。
///
/// **只看内容，不看名字**：别人手里的文件未必叫 `certificate.p7b`、`private.x963`，压缩包里放在第几层、
/// 带不带说明文件也都不要紧。名字从头到尾不进这里，也就进不了记录。
public enum AccessoryIdentityFileKind: Equatable, Sendable {
    public enum Archive: Equatable, Sendable {
        case zip
        case tar
        case gzip
    }

    /// 配件私钥：正好 97 字节、`04` 开头（P-256 的 X9.63 写法）。是不是一把能用的钥匙要交给系统建了才知道。
    case privateKey
    /// 证书链（PKCS#7「签名数据」），握手时原样出示给手机的那一份。
    case certificateChain
    /// 单独的一张证书。只要证书链和私钥就够；多给的这一张只核对在不在链里。
    case certificate
    case archive(Archive)
    /// 别种写法的私钥（PEM、PKCS#8、SEC1、`.p12`）。这一版不认，明说，不猜。
    case unsupportedPrivateKey
    /// 自称是证书或证书链，但读不出来。
    case unreadableCertificate
    case unknown
}

public enum AccessoryIdentityFile {
    public static let privateKeyByteCount = 97
    /// 97 字节私钥的前 65 个字节是公钥（`04` 加两个坐标），后 32 个是私钥本身。
    public static let publicKeyByteCount = 65
    /// 单个文件（或压缩包里解出来的一个条目）的上限，和打包脚本一致。
    public static let maximumFileBytes = 65_536
    /// 选进来的一个压缩包的上限。读文件的那一头最多读这么多再加 1 个字节，多出那 1 个就是「过大」。
    public static let maximumArchiveBytes = 262_144

    public static func kind(of file: Data) -> AccessoryIdentityFileKind {
        switch recognize(file) {
        case .privateKey: return .privateKey
        case .chain: return .certificateChain
        case .certificate: return .certificate
        case .archive(let archive): return .archive(archive)
        case .unsupportedPrivateKey: return .unsupportedPrivateKey
        case .unreadableCertificate: return .unreadableCertificate
        case .unknown: return .unknown
        }
    }

    enum Recognized {
        case privateKey
        /// 证书链的字节（PEM 写法的已经解开）和里面的各张证书。
        case chain(Data, [AccessoryCertificate])
        case certificate(AccessoryCertificate)
        case archive(AccessoryIdentityFileKind.Archive)
        case unsupportedPrivateKey
        case unreadableCertificate
        case unknown
    }

    static func recognize(_ file: Data) -> Recognized {
        guard let first = file.first else { return .unknown }
        if file.count == privateKeyByteCount, first == 0x04 { return .privateKey }
        if let archive = archive(file) { return .archive(archive) }
        guard file.count <= maximumFileBytes else { return .unknown }
        if let block = PEMBlock(file) {
            // 哪一段的标签上写着私钥，连解都不解：这一版不认，也就不在内存里多留一份。不止看头一段——
            // 有的工具写出来的私钥文件，头一段是曲线参数，第二段才是私钥。
            if PEMBlock.hasPrivateKeyBlock(file) { return .unsupportedPrivateKey }
            // 自称是证书 / 证书链的，解不开、读不出都说「读不出」，不当成不认识的文件悄悄忽略。
            let claimsCertificate = ["CERTIFICATE", "PKCS7", "CMS"].contains { block.label.contains($0) }
            guard let body = block.decoded() else {
                return claimsCertificate ? .unreadableCertificate : .unknown
            }
            switch recognize(binary: body) {
            case .unknown: return claimsCertificate ? .unreadableCertificate : .unknown
            case let other: return other
            }
        }
        return recognize(binary: file)
    }

    private static func recognize(binary file: Data) -> Recognized {
        enum Shape {
            case chain
            case certificate
            case keyContainer
            case other
        }
        let shape: Shape = file.withUnsafeBytes { bytes in
            let reader = BERReader(bytes: bytes)
            if AccessoryCertificateChain.looksLikeChain(reader) { return .chain }
            guard let top = try? reader.element(at: 0, upTo: bytes.count), top.tag == 0x30,
                top.whole.count == bytes.count,
                let head = try? reader.element(at: top.content.lowerBound, upTo: top.content.upperBound)
            else { return .other }
            switch head.tag {
            case 0x30: return .certificate
            // 序列里头一项是整数（版本号）：PKCS#8、SEC1、`.p12` 这几种装私钥的写法都是这个开头。
            case 0x02: return .keyContainer
            default: return .other
            }
        }
        switch shape {
        case .chain:
            guard let certificates = AccessoryCertificateChain.certificates(in: file) else {
                return .unreadableCertificate
            }
            // 存的是自己的一份、下标从 0 起：传进来的可能是从别的 `Data` 里切出来的，而且稍后会被就地清零。
            return .chain(Data([UInt8](file)), certificates)
        case .certificate:
            // 「序列套序列」开头的东西很多，读得出公钥的才算证书，读不出的当不认识。
            return AccessoryCertificate(der: file).map(Recognized.certificate) ?? .unknown
        case .keyContainer:
            return .unsupportedPrivateKey
        case .other:
            return .unknown
        }
    }

    private static func archive(_ file: Data) -> AccessoryIdentityFileKind.Archive? {
        let head = [UInt8](file.prefix(4))
        if head.count == 4, head[0] == 0x50, head[1] == 0x4b,
            [[0x03, 0x04], [0x05, 0x06], [0x07, 0x08]].contains(Array(head[2...]))
        {
            return .zip
        }
        if head.count >= 2, head[0] == 0x1f, head[1] == 0x8b { return .gzip }
        // tar 没有开头的记号，认的是第一块里偏移 257 处的「ustar」。
        if file.count >= 512, file.dropFirst(257).prefix(5).elementsEqual("ustar".utf8) { return .tar }
        return nil
    }
}

/// `-----BEGIN XXX-----` 包着的一段 Base64。只取头一段；没有收尾那一行的（截断了）正文算空的。
///
/// 一直在字节上找，不先把整个文件转成字符串：文件可能是别种写法的私钥，转成字符串就多出一份清不掉的拷贝。
/// 标签上写着私钥的，正文连取都不取。
struct PEMBlock {
    let label: String
    private let body: Data

    private static let whitespace: Set<UInt8> = [0x20, 0x09, 0x0d, 0x0a]
    private static let maximumLabelBytes = 64

    init?(_ file: Data) {
        var cursor = file.startIndex
        if file.starts(with: [0xef, 0xbb, 0xbf]) { cursor += 3 }
        while cursor < file.endIndex, Self.whitespace.contains(file[cursor]) { cursor += 1 }
        let opening = Array("-----BEGIN ".utf8)
        let dashes = Array("-----".utf8)
        guard file[cursor...].starts(with: opening) else { return nil }
        cursor += opening.count
        let labelLimit = min(file.endIndex, cursor + Self.maximumLabelBytes + dashes.count)
        guard let labelEnd = Self.find(dashes, in: file, from: cursor, upTo: labelLimit) else { return nil }
        let labelBytes = file[cursor..<labelEnd]
        guard !labelBytes.isEmpty, labelBytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else { return nil }
        label = String(decoding: labelBytes, as: UTF8.self)
        if label.hasSuffix("PRIVATE KEY") {
            body = Data()
            return
        }
        let bodyStart = labelEnd + dashes.count
        let closing = Array("-----END \(label)-----".utf8)
        guard let bodyEnd = Self.find(closing, in: file, from: bodyStart, upTo: file.endIndex) else {
            body = Data()
            return
        }
        body = Data(file[bodyStart..<bodyEnd])
    }

    /// 文件里有没有哪一段的标签以「PRIVATE KEY」结尾（`EC PRIVATE KEY`、`ENCRYPTED PRIVATE KEY`……）。
    static func hasPrivateKeyBlock(_ file: Data) -> Bool {
        find(Array("PRIVATE KEY-----".utf8), in: file, from: file.startIndex, upTo: file.endIndex) != nil
    }

    func decoded() -> Data? {
        // 带「Proc-Type:」「DEK-Info:」这种头的是加了口令的老写法，不认。
        guard !body.isEmpty, !body.contains(UInt8(ascii: ":")) else { return nil }
        return Data(base64Encoded: Data(body.filter { !Self.whitespace.contains($0) }))
    }

    private static func find(_ pattern: [UInt8], in file: Data, from start: Data.Index, upTo end: Data.Index)
        -> Data.Index?
    {
        guard !pattern.isEmpty, end - start >= pattern.count else { return nil }
        var cursor = start
        while cursor <= end - pattern.count {
            if file[cursor..<(cursor + pattern.count)].elementsEqual(pattern) { return cursor }
            cursor += 1
        }
        return nil
    }
}
