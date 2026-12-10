import Foundation

/// 用例里现造的假配件身份。**没有一个字节来自真证书**：公钥、私钥是照一个数算出来的填充，证书只有结构
/// （签名是几个摆样子的字节）。认文件、找叶证书、拼记录这几步只看结构和字节，用它就够；要系统真肯用的
/// 钥匙和验得过的签名，在苹果平台的用例里另造。
enum FakeDER {
    static func element(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        let count = content.count
        let length: [UInt8]
        switch count {
        case ..<0x80: length = [UInt8(count)]
        case ..<0x100: length = [0x81, UInt8(count)]
        default: length = [0x82, UInt8(count >> 8), UInt8(count & 0xff)]
        }
        return [tag] + length + content
    }

    static func sequence(_ parts: [UInt8]...) -> [UInt8] { element(0x30, parts.flatMap { $0 }) }
    static func set(_ parts: [UInt8]...) -> [UInt8] { element(0x31, parts.flatMap { $0 }) }
    static func integer(_ bytes: [UInt8]) -> [UInt8] { element(0x02, bytes) }
    static func oid(_ bytes: [UInt8]) -> [UInt8] { element(0x06, bytes) }
    static func bitString(_ bytes: [UInt8]) -> [UInt8] { element(0x03, [0] + bytes) }
    static func utcTime(_ text: String) -> [UInt8] { element(0x17, Array(text.utf8)) }
    static func generalizedTime(_ text: String) -> [UInt8] { element(0x18, Array(text.utf8)) }
    static func tagged(_ number: UInt8, _ parts: [UInt8]...) -> [UInt8] {
        element(0xa0 | number, parts.flatMap { $0 })
    }

    static let signedData: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, 0x02]
    static let plainData: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, 0x01]
    static let ecdsaWithSHA256: [UInt8] = [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]
    static let ecPublicKey: [UInt8] = [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]
    static let prime256v1: [UInt8] = [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]
    static let commonName: [UInt8] = [0x55, 0x04, 0x03]

    static func name(_ text: String) -> [UInt8] {
        sequence(set(sequence(oid(commonName), element(0x0c, Array(text.utf8)))))
    }
}

struct FakeIdentity {
    /// 97 字节：`04`、64 字节「公钥」、32 字节「私钥」。
    let privateKey: Data
    let publicKey: [UInt8]

    init(seed: UInt8) {
        let filler = (0..<96).map { UInt8(truncatingIfNeeded: Int(seed) * 31 + $0 * 7 + 1) }
        privateKey = Data([0x04] + filler)
        publicKey = [0x04] + Array(filler.prefix(64))
    }

    func certificate(
        serial: UInt8 = 1,
        notBefore: [UInt8] = FakeDER.utcTime("260101000000Z"),
        notAfter: [UInt8] = FakeDER.utcTime("360101000000Z"),
        withVersion: Bool = true
    ) -> Data {
        Data(
            Self.certificate(
                publicKey: publicKey, serial: serial, notBefore: notBefore, notAfter: notAfter,
                withVersion: withVersion))
    }

    static func certificate(
        publicKey: [UInt8], serial: UInt8 = 1,
        notBefore: [UInt8] = FakeDER.utcTime("260101000000Z"),
        notAfter: [UInt8] = FakeDER.utcTime("360101000000Z"),
        withVersion: Bool = true
    ) -> [UInt8] {
        var fields: [[UInt8]] = withVersion ? [FakeDER.tagged(0, FakeDER.integer([2]))] : []
        fields += [
            // 序列号是正数：最高位是 1 的前面垫一个 0。
            FakeDER.integer(serial >= 0x80 ? [0, serial] : [serial]),
            FakeDER.sequence(FakeDER.oid(FakeDER.ecdsaWithSHA256)),
            FakeDER.name("Fake Issuer"),
            FakeDER.sequence(notBefore, notAfter),
            FakeDER.name("Fake Accessory"),
            FakeDER.sequence(
                FakeDER.sequence(FakeDER.oid(FakeDER.ecPublicKey), FakeDER.oid(FakeDER.prime256v1)),
                FakeDER.bitString(publicKey)),
        ]
        return FakeDER.sequence(
            FakeDER.element(0x30, fields.flatMap { $0 }),
            FakeDER.sequence(FakeDER.oid(FakeDER.ecdsaWithSHA256)),
            FakeDER.bitString([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]))
    }

    /// 一张别人的证书（中间证书那一种）：公钥和这把私钥对不上。
    static func unrelatedCertificate(seed: UInt8 = 200) -> Data {
        Data(certificate(publicKey: FakeIdentity(seed: seed).publicKey, serial: seed))
    }

    /// 证书链文件：PKCS#7「签名数据」，里面带着给的几张证书。
    static func chain(_ certificates: [Data]) -> Data {
        let inner = FakeDER.sequence(
            FakeDER.integer([1]),
            FakeDER.set(),
            FakeDER.sequence(FakeDER.oid(FakeDER.plainData)),
            FakeDER.element(0xa0, certificates.flatMap { [UInt8]($0) }),
            FakeDER.set())
        return Data(FakeDER.sequence(FakeDER.oid(FakeDER.signedData), FakeDER.tagged(0, inner)))
    }

    /// 同一份证书链，外面几层用不定长的写法（有的工具这样写）。
    static func indefiniteChain(_ certificates: [Data]) -> Data {
        let end: [UInt8] = [0x00, 0x00]
        var bytes: [UInt8] = [0x30, 0x80]
        bytes += FakeDER.oid(FakeDER.signedData)
        bytes += [0xa0, 0x80, 0x30, 0x80]
        bytes += FakeDER.integer([1])
        bytes += FakeDER.set()
        bytes += [0x30, 0x80] + FakeDER.oid(FakeDER.plainData) + end
        bytes += [0xa0, 0x80] + certificates.flatMap { [UInt8]($0) } + end
        bytes += FakeDER.set()
        bytes += end + end + end
        return Data(bytes)
    }

    static func pem(_ label: String, _ body: Data) -> Data {
        let lines = stride(from: 0, to: body.count, by: 48).map { offset in
            body.subdata(in: offset..<min(offset + 48, body.count)).base64EncodedString()
        }
        return Data(
            ("-----BEGIN \(label)-----\n" + lines.joined(separator: "\n") + "\n-----END \(label)-----\n").utf8
        )
    }
}

/// 用例里现造的小压缩包（给「接上真的解包」那几条用）。只造最简单的两种：tar，和不压缩的 zip。
enum FakeArchive {
    /// - ustar: 头里写不写「ustar」那个记号。不写的是老式的（v7）：光看开头几个字节认不出它是压缩包。
    static func tar(_ entries: [(String, Data)], ustar: Bool = true) -> Data {
        var bytes: [UInt8] = []
        for (name, content) in entries {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at offset: Int) {
                for (index, byte) in text.utf8.enumerated() { header[offset + index] = byte }
            }
            put(name, at: 0)
            put("0000644", at: 100)
            put("0000000", at: 108)
            put("0000000", at: 116)
            put(String(content.count, radix: 8).leftPadded(to: 11), at: 124)
            put("00000000000", at: 136)
            header[156] = UInt8(ascii: "0")
            if ustar {
                put("ustar", at: 257)
                put("00", at: 263)
            }
            // 校验和：把它自己那 8 个字节当成空格，全头逐字节加起来；写成 6 位八进制、一个 0、一个空格。
            for index in 148..<156 { header[index] = 0x20 }
            let sum = header.reduce(0) { $0 + Int($1) }
            put(String(sum, radix: 8).leftPadded(to: 6), at: 148)
            header[154] = 0
            header[155] = 0x20
            bytes += header
            bytes += [UInt8](content)
            bytes += [UInt8](repeating: 0, count: (512 - content.count % 512) % 512)
        }
        bytes += [UInt8](repeating: 0, count: 1024)
        return Data(bytes)
    }

    /// 不压缩（「存储」）的 zip：每个条目一个本地头，后面是目录和收尾那一段。
    static func storedZip(_ entries: [(String, Data)]) -> Data {
        func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xff), UInt8(value >> 8 & 0xff)] }
        func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * $0) & 0xff) } }
        var body: [UInt8] = []
        var directory: [UInt8] = []
        for (name, content) in entries {
            let nameBytes = [UInt8](name.utf8)
            let checksum = crc32([UInt8](content))
            let size = le32(UInt32(content.count))
            let offset = UInt32(body.count)
            // 版本 20、标志位里第 11 位（名字是 UTF-8）、压缩办法 0、时间日期、校验、两个大小、名字长度、附加长度 0。
            let shared =
                le16(20) + le16(0x0800) + le16(0) + le16(0) + le16(0x21) + le32(checksum) + size + size
            body += [0x50, 0x4b, 0x03, 0x04] + shared + le16(nameBytes.count) + le16(0) + nameBytes
            body += [UInt8](content)
            directory +=
                [0x50, 0x4b, 0x01, 0x02] + le16(20) + shared + le16(nameBytes.count) + le16(0) + le16(0)
            directory += le16(0) + le16(0) + le32(0) + le32(offset) + nameBytes
        }
        let end: [UInt8] =
            [0x50, 0x4b, 0x05, 0x06] + le16(0) + le16(0) + le16(entries.count) + le16(entries.count)
            + le32(UInt32(directory.count)) + le32(UInt32(body.count)) + le16(0)
        return Data(body + directory + end)
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var value: UInt32 = 0xffff_ffff
        for byte in bytes {
            value ^= UInt32(byte)
            for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ 0xedb8_8320 : value >> 1 }
        }
        return ~value
    }
}

extension String {
    fileprivate func leftPadded(to width: Int) -> String {
        String(repeating: "0", count: max(0, width - count)) + self
    }
}
