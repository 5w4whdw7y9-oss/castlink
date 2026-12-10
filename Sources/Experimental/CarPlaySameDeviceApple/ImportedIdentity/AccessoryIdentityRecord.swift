import Foundation

/// 导入的配件身份在钥匙串里存成**一项**时，那一项内容的拼法。
///
/// 紧凑的二进制，不用 JSON、不用 plist：那两种会把私钥转成 Base64 或者系统托管的字符串，在内存里留下
/// 清不掉的副本。拼出来的这一整份里有明文私钥，所以拼在 `SecretBytes` 里，写完、读完都清零。
///
/// ```
/// "CLAI"（4 字节） 版本（1 字节，现在是 1） 导入时刻（8 字节，大端，1970 年起的秒数）
/// 证书链长度（4 字节，大端） 证书链   私钥长度（4 字节，大端，必是 97） 私钥
/// ```
///
/// 叶证书和有效期不存：读出来时照公钥从证书链里再找一遍，顺带把这一项重新验一遍。
public enum AccessoryIdentityRecord {
    static let magic = Array("CLAI".utf8)
    static let version: UInt8 = 1
    private static let headerBytes = 4 + 1 + 8

    public static func encode(_ identity: AccessoryIdentity, importedAt: Int64) -> SecretBytes {
        let chain = identity.certificateChain
        let total = headerBytes + 4 + chain.count + 4 + identity.privateKey.count
        return SecretBytes(count: total) { buffer in
            var cursor = 0
            func put(_ bytes: some Sequence<UInt8>) {
                for byte in bytes {
                    buffer[cursor] = byte
                    cursor += 1
                }
            }
            func putLength(_ length: Int) {
                put((0..<4).reversed().map { UInt8(truncatingIfNeeded: length >> ($0 * 8)) })
            }
            put(magic)
            put([version])
            put((0..<8).reversed().map { UInt8(truncatingIfNeeded: importedAt >> ($0 * 8)) })
            putLength(chain.count)
            put(chain)
            putLength(identity.privateKey.count)
            identity.privateKey.withBytes { key in
                UnsafeMutableRawBufferPointer(rebasing: buffer[cursor...]).copyMemory(from: key)
            }
        }
    }

    /// 读回来。记号、版本、长度有一样不对，证书链读不出，或者链里没有和私钥对得上的证书，都是 nil——
    /// 存进去之前验过，读出来不对只能是这一项坏了或者不是我们写的。
    public static func decode(_ record: UnsafeRawBufferPointer) -> (
        identity: AccessoryIdentity, importedAt: Int64
    )? {
        guard record.count >= headerBytes + 8, record.prefix(4).elementsEqual(magic), record[4] == version
        else {
            return nil
        }
        var importedAt: Int64 = 0
        for index in 5..<13 { importedAt = importedAt << 8 | Int64(record[index]) }

        var cursor = headerBytes
        func length() -> Int? {
            guard record.count - cursor >= 4 else { return nil }
            var value = 0
            for index in cursor..<(cursor + 4) { value = value << 8 | Int(record[index]) }
            cursor += 4
            return value <= record.count - cursor ? value : nil
        }
        guard let chainLength = length(), chainLength > 0,
            chainLength <= AccessoryIdentityFile.maximumFileBytes
        else { return nil }
        let chain = Data(record[cursor..<(cursor + chainLength)])
        cursor += chainLength
        guard let keyLength = length(), keyLength == AccessoryIdentityFile.privateKeyByteCount,
            cursor + keyLength == record.count, record[cursor] == 0x04
        else { return nil }
        let keyBytes = UnsafeRawBufferPointer(rebasing: record[cursor...])
        let publicKey = keyBytes.prefix(AccessoryIdentityFile.publicKeyByteCount)

        guard let certificates = AccessoryCertificateChain.certificates(in: chain),
            let leaf = certificates.first(where: { $0.publicKey.elementsEqual(publicKey) })
        else { return nil }
        let identity = AccessoryIdentity(
            certificateChain: chain, leaf: leaf, privateKey: SecretBytes(copying: keyBytes))
        return (identity, importedAt)
    }
}

extension AccessoryIdentityRecord {
    /// 和那一项内容一起存的、**不保密**的一小段：什么时候导入的、证书的起止时刻。
    ///
    /// 界面问「现在有没有证书、到什么时候」时只读这一段（钥匙串那一项的属性），不取内容——私钥不用为了
    /// 显示一个日期进一趟内存。和内容在同一次写入里一起换，不会一个新一个旧。
    ///
    /// ```
    /// "CLAS"（4 字节） 版本（1 字节，现在是 1） 有哪几个日期（1 字节：1 = 有起，2 = 有止）
    /// 导入时刻、起、止（各 8 字节，大端，1970 年起的秒数；没有的那一个写 0）
    /// ```
    public struct Summary: Equatable, Sendable {
        public var importedAt: Int64
        public var validity: AccessoryIdentityValidity

        static let magic = Array("CLAS".utf8)
        static let encodedBytes = 4 + 1 + 1 + 3 * 8

        public init(importedAt: Int64, validity: AccessoryIdentityValidity) {
            self.importedAt = importedAt
            self.validity = validity
        }

        public func encoded() -> Data {
            var bytes = Self.magic + [AccessoryIdentityRecord.version]
            bytes.append((validity.notBefore == nil ? 0 : 1) | (validity.notAfter == nil ? 0 : 2))
            for value in [importedAt, validity.notBefore ?? 0, validity.notAfter ?? 0] {
                bytes += (0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
            }
            return Data(bytes)
        }

        /// 长度、记号、版本有一样不对就是 nil（那一项的内容照样可以用，只是显示不出日期）。
        public init?(encoded: Data) {
            let bytes = [UInt8](encoded)
            guard bytes.count == Self.encodedBytes, Array(bytes.prefix(4)) == Self.magic,
                bytes[4] == AccessoryIdentityRecord.version, bytes[5] <= 3
            else { return nil }
            func value(at offset: Int) -> Int64 {
                bytes[offset..<(offset + 8)].reduce(Int64(0)) { $0 << 8 | Int64($1) }
            }
            importedAt = value(at: 6)
            validity = AccessoryIdentityValidity(
                notBefore: bytes[5] & 1 == 0 ? nil : value(at: 14),
                notAfter: bytes[5] & 2 == 0 ? nil : value(at: 22))
        }
    }
}
