import BigInteger
import CastLinkCore
import Foundation

/// CarLife 密钥交换：车机发 RSA 公钥（SubjectPublicKeyInfo，base64，消息 98411），
/// 手机生成 AES-128 密钥，用 **RSA-PKCS#1 v1.5** 加密后 base64 回去（消息 65644）。
/// RSA 用自家 `BigUInt.modPow`，DER 解析只接受 RSAPublicKey 所需的最小结构。
///
/// 公钥来自对端，按不可信输入处理：结构上每个元素都必须落在它所在的容器之内、末尾不许有多余字节；
/// 数值上限定模数与指数的大小，免得一把畸形的「公钥」让模幂算上很久。
public enum CarLifeKeyExchange {
    /// 接受的模数长度（字节）：512 位到 8192 位。
    public static let modulusByteRange = 64...1024
    /// 公钥指数最多这么多字节（64 位）。常见的是 3、17、65537。
    public static let maximumExponentBytes = 8
    /// 公钥的 DER 最多这么多字节（8192 位的 SPKI 约 1100 字节）。
    public static let maximumDERBytes = 4096
    /// base64 文本里允许夹带的空白：空格、制表、回车、换行。
    private static let base64Whitespace: Set<UInt8> = [0x20, 0x09, 0x0D, 0x0A]

    public struct RSAPublicKey: Equatable, Sendable {
        public let modulus: BigUInt
        public let exponent: BigUInt
        /// 模长（字节），即密文长度。
        public let byteCount: Int
    }

    /// 解析 SPKI 或裸 PKCS#1 RSAPublicKey 的 DER。
    public static func parsePublicKey(der: Data) throws -> RSAPublicKey {
        guard der.count <= maximumDERBytes else { throw ProtocolError.limitExceeded("RSA 公钥 DER") }
        let bytes = [UInt8](der)

        func element(_ at: Int, within limit: Int) throws -> (tag: UInt8, start: Int, end: Int) {
            try derElement(bytes, at: at, within: limit)
        }

        // SPKI：SEQ { SEQ(algorithm), BIT STRING { PKCS#1 SEQ } }；裸 PKCS#1：SEQ { INT, INT }。
        let outer = try element(0, within: bytes.count)
        guard outer.tag == 0x30 else { throw ProtocolError.malformed("DER 顶层非 SEQUENCE") }
        guard outer.end == bytes.count else { throw ProtocolError.malformed("DER 末尾有多余字节") }
        var sequence = (start: outer.start, end: outer.end)
        let first = try element(outer.start, within: outer.end)
        if first.tag == 0x30 {
            let bits = try element(first.end, within: outer.end)
            guard bits.tag == 0x03, bits.end == outer.end, bits.end > bits.start + 1, bytes[bits.start] == 0
            else { throw ProtocolError.malformed("SPKI BIT STRING 非法") }
            let inner = try element(bits.start + 1, within: bits.end)
            guard inner.tag == 0x30, inner.end == bits.end else {
                throw ProtocolError.malformed("PKCS#1 非 SEQUENCE")
            }
            sequence = (inner.start, inner.end)
        }
        let modulus = try element(sequence.start, within: sequence.end)
        let exponent = try element(modulus.end, within: sequence.end)
        guard modulus.tag == 0x02, exponent.tag == 0x02 else {
            throw ProtocolError.malformed("PKCS#1 缺 INTEGER")
        }
        guard exponent.end == sequence.end else { throw ProtocolError.malformed("PKCS#1 里有多余的元素") }
        return try make(
            modulus: bytes[modulus.start..<modulus.end], exponent: bytes[exponent.start..<exponent.end])
    }

    /// 取 `at` 处的一个 DER 元素：返回标签、内容的起点与终点。
    ///
    /// 整个元素（标签、长度、内容）必须落在 `limit` 之前——`limit` 是它所在容器的末尾。只拿整段缓冲的长度来查
    /// 是不够的：里层元素会读到容器之后的字节里去。
    static func derElement(
        _ bytes: [UInt8], at: Int, within limit: Int
    ) throws -> (tag: UInt8, start: Int, end: Int) {
        guard at >= 0, limit <= bytes.count, at + 2 <= limit else { throw ProtocolError.malformed("DER 截断") }
        var length = Int(bytes[at + 1])
        var start = at + 2
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, start + count <= limit else {
                throw ProtocolError.malformed("DER 长度非法")
            }
            length = bytes[start..<(start + count)].reduce(0) { $0 << 8 | Int($1) }
            start += count
        }
        guard length <= limit - start else { throw ProtocolError.malformed("DER 越界") }
        return (bytes[at], start, start + length)
    }

    private static func make(modulus: ArraySlice<UInt8>, exponent: ArraySlice<UInt8>) throws -> RSAPublicKey {
        let modulusBytes = modulus.drop { $0 == 0 }
        guard modulusByteRange.contains(modulusBytes.count) else {
            throw ProtocolError.malformed("RSA 模数须在 512 到 8192 位之间")
        }
        // 两个奇素数的乘积必是奇数；偶数「模数」不是 RSA 公钥。
        guard let lowest = modulusBytes.last, lowest & 1 == 1 else {
            throw ProtocolError.malformed("RSA 模数是偶数")
        }

        let exponentBytes = exponent.drop { $0 == 0 }
        guard !exponentBytes.isEmpty, exponentBytes.count <= maximumExponentBytes else {
            throw ProtocolError.malformed("RSA 指数非法")
        }
        let value = exponentBytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        // 指数是 1 等于不加密；偶数指数与 φ(n) 不互素，解不回来。
        guard value >= 3, value & 1 == 1 else { throw ProtocolError.malformed("RSA 指数非法") }

        return RSAPublicKey(
            modulus: BigUInt(bigEndian: Data(modulusBytes)),
            exponent: BigUInt(bigEndian: Data(exponentBytes)),
            byteCount: modulusBytes.count)
    }

    /// RSA-PKCS#1 v1.5 加密：`EM = 00 02 PS(非零随机≥8) 00 M`，`c = EM^e mod n`。
    /// `random` 注入以便确定性测试；产出的随机字节中的 0 会被替换成 1。
    public static func encryptPKCS1(
        _ message: Data, key: RSAPublicKey, random: (Int) -> Data
    ) throws -> Data {
        let paddingCount = key.byteCount - 3 - message.count
        guard paddingCount >= 8 else { throw ProtocolError.limitExceeded("RSA 明文") }
        var padding = random(paddingCount)
        guard padding.count == paddingCount else { throw ProtocolError.malformed("随机源长度不符") }
        for index in padding.indices where padding[index] == 0 { padding[index] = 1 }
        var em = Data([0x00, 0x02])
        em += padding
        em.append(0x00)
        em += message
        let c = BigUInt(bigEndian: em).modPow(key.exponent, key.modulus)
        return c.bytes(minCount: key.byteCount)
    }

    /// 完整协商：解析车机公钥（base64 SPKI）→ 生成 AES-128 密钥 → PKCS#1 加密 → base64。
    public static func negotiate(
        publicKeyBase64: String, random: (Int) -> Data
    ) throws -> (aesKey: Data, encryptedBase64: String) {
        // 文本里的空白先去掉：按每 76 个字符换行的写法（Android 的默认编码方式）会夹着换行。
        // 真车机发的是哪一种没有实测，两种都接受。
        let text = publicKeyBase64.utf8.filter { !base64Whitespace.contains($0) }
        // 再按上限拦一道：解码之前就不该让它把内存吃掉。
        guard text.count <= (maximumDERBytes + 2) / 3 * 4 else {
            throw ProtocolError.limitExceeded("RSA 公钥 base64")
        }
        guard let der = Data(base64Encoded: Data(text)) else {
            throw ProtocolError.malformed("公钥非 base64")
        }
        let key = try parsePublicKey(der: der)
        let aesKey = random(16)
        guard aesKey.count == 16 else { throw ProtocolError.malformed("随机源长度不符") }
        let encrypted = try encryptPKCS1(aesKey, key: key, random: random)
        return (aesKey, encrypted.base64EncodedString())
    }
}
