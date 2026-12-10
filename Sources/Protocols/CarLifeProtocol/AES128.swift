import CastLinkCore
import Foundation

/// 纯 Swift AES-128 分组密码（FIPS-197，查表实现）。
/// 只为 CarLife 内容加密（AES-128-ECB + PKCS#7）服务；对 FIPS 向量验证。
/// 注意：查表实现非恒时，但这里加密的是投屏载荷（非长期秘密），风险可接受。
enum AES128 {
    /// FIPS-197 标准 S 盒（字面常量，避免生成逻辑出错）。
    private static let sbox: [UInt8] = [
        0x63, 0x7C, 0x77, 0x7B, 0xF2, 0x6B, 0x6F, 0xC5, 0x30, 0x01, 0x67, 0x2B, 0xFE, 0xD7,
        0xAB, 0x76,
        0xCA, 0x82, 0xC9, 0x7D, 0xFA, 0x59, 0x47, 0xF0, 0xAD, 0xD4, 0xA2, 0xAF, 0x9C, 0xA4,
        0x72, 0xC0,
        0xB7, 0xFD, 0x93, 0x26, 0x36, 0x3F, 0xF7, 0xCC, 0x34, 0xA5, 0xE5, 0xF1, 0x71, 0xD8,
        0x31, 0x15,
        0x04, 0xC7, 0x23, 0xC3, 0x18, 0x96, 0x05, 0x9A, 0x07, 0x12, 0x80, 0xE2, 0xEB, 0x27,
        0xB2, 0x75,
        0x09, 0x83, 0x2C, 0x1A, 0x1B, 0x6E, 0x5A, 0xA0, 0x52, 0x3B, 0xD6, 0xB3, 0x29, 0xE3,
        0x2F, 0x84,
        0x53, 0xD1, 0x00, 0xED, 0x20, 0xFC, 0xB1, 0x5B, 0x6A, 0xCB, 0xBE, 0x39, 0x4A, 0x4C,
        0x58, 0xCF,
        0xD0, 0xEF, 0xAA, 0xFB, 0x43, 0x4D, 0x33, 0x85, 0x45, 0xF9, 0x02, 0x7F, 0x50, 0x3C,
        0x9F, 0xA8,
        0x51, 0xA3, 0x40, 0x8F, 0x92, 0x9D, 0x38, 0xF5, 0xBC, 0xB6, 0xDA, 0x21, 0x10, 0xFF,
        0xF3, 0xD2,
        0xCD, 0x0C, 0x13, 0xEC, 0x5F, 0x97, 0x44, 0x17, 0xC4, 0xA7, 0x7E, 0x3D, 0x64, 0x5D,
        0x19, 0x73,
        0x60, 0x81, 0x4F, 0xDC, 0x22, 0x2A, 0x90, 0x88, 0x46, 0xEE, 0xB8, 0x14, 0xDE, 0x5E,
        0x0B, 0xDB,
        0xE0, 0x32, 0x3A, 0x0A, 0x49, 0x06, 0x24, 0x5C, 0xC2, 0xD3, 0xAC, 0x62, 0x91, 0x95,
        0xE4, 0x79,
        0xE7, 0xC8, 0x37, 0x6D, 0x8D, 0xD5, 0x4E, 0xA9, 0x6C, 0x56, 0xF4, 0xEA, 0x65, 0x7A,
        0xAE, 0x08,
        0xBA, 0x78, 0x25, 0x2E, 0x1C, 0xA6, 0xB4, 0xC6, 0xE8, 0xDD, 0x74, 0x1F, 0x4B, 0xBD,
        0x8B, 0x8A,
        0x70, 0x3E, 0xB5, 0x66, 0x48, 0x03, 0xF6, 0x0E, 0x61, 0x35, 0x57, 0xB9, 0x86, 0xC1,
        0x1D, 0x9E,
        0xE1, 0xF8, 0x98, 0x11, 0x69, 0xD9, 0x8E, 0x94, 0x9B, 0x1E, 0x87, 0xE9, 0xCE, 0x55,
        0x28, 0xDF,
        0x8C, 0xA1, 0x89, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54,
        0xBB, 0x16,
    ]

    private static let inverseSbox: [UInt8] = {
        var inverse = [UInt8](repeating: 0, count: 256)
        for (index, value) in sbox.enumerated() { inverse[Int(value)] = UInt8(index) }
        return inverse
    }()

    private static func xtime(_ value: UInt8) -> UInt8 {
        (value << 1) ^ ((value & 0x80) != 0 ? 0x1B : 0)
    }

    private static func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var result: UInt8 = 0
        var x = a
        var y = b
        for _ in 0..<8 {
            if y & 1 != 0 { result ^= x }
            x = xtime(x)
            y >>= 1
        }
        return result
    }

    /// 11 轮轮密钥（176 字节）。
    static func expandKey(_ key: [UInt8]) -> [UInt8] {
        var schedule = key
        var rcon: UInt8 = 1
        while schedule.count < 176 {
            var word = Array(schedule.suffix(4))
            if schedule.count % 16 == 0 {
                word = [word[1], word[2], word[3], word[0]].map { sbox[Int($0)] }
                word[0] ^= rcon
                rcon = xtime(rcon)
            }
            for i in 0..<4 { word[i] ^= schedule[schedule.count - 16 + i] }
            schedule.append(contentsOf: word)
        }
        return schedule
    }

    static func encryptBlock(_ input: [UInt8], schedule: [UInt8]) -> [UInt8] {
        var state = input
        for i in 0..<16 { state[i] ^= schedule[i] }
        for round in 1...10 {
            for i in 0..<16 { state[i] = sbox[Int(state[i])] }
            state = shiftRows(state)
            if round != 10 { state = mixColumns(state) }
            for i in 0..<16 { state[i] ^= schedule[round * 16 + i] }
        }
        return state
    }

    static func decryptBlock(_ input: [UInt8], schedule: [UInt8]) -> [UInt8] {
        var state = input
        for i in 0..<16 { state[i] ^= schedule[160 + i] }
        for round in stride(from: 9, through: 0, by: -1) {
            state = inverseShiftRows(state)
            for i in 0..<16 { state[i] = inverseSbox[Int(state[i])] }
            for i in 0..<16 { state[i] ^= schedule[round * 16 + i] }
            if round != 0 { state = inverseMixColumns(state) }
        }
        return state
    }

    private static func shiftRows(_ s: [UInt8]) -> [UInt8] {
        [
            s[0], s[5], s[10], s[15],
            s[4], s[9], s[14], s[3],
            s[8], s[13], s[2], s[7],
            s[12], s[1], s[6], s[11],
        ]
    }

    private static func inverseShiftRows(_ s: [UInt8]) -> [UInt8] {
        [
            s[0], s[13], s[10], s[7],
            s[4], s[1], s[14], s[11],
            s[8], s[5], s[2], s[15],
            s[12], s[9], s[6], s[3],
        ]
    }

    private static func mixColumns(_ s: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for c in 0..<4 {
            let a0 = s[c * 4]
            let a1 = s[c * 4 + 1]
            let a2 = s[c * 4 + 2]
            let a3 = s[c * 4 + 3]
            out[c * 4] = xtime(a0) ^ (xtime(a1) ^ a1) ^ a2 ^ a3
            out[c * 4 + 1] = a0 ^ xtime(a1) ^ (xtime(a2) ^ a2) ^ a3
            out[c * 4 + 2] = a0 ^ a1 ^ xtime(a2) ^ (xtime(a3) ^ a3)
            out[c * 4 + 3] = (xtime(a0) ^ a0) ^ a1 ^ a2 ^ xtime(a3)
        }
        return out
    }

    private static func inverseMixColumns(_ s: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for c in 0..<4 {
            let a0 = s[c * 4]
            let a1 = s[c * 4 + 1]
            let a2 = s[c * 4 + 2]
            let a3 = s[c * 4 + 3]
            out[c * 4] =
                multiply(a0, 14) ^ multiply(a1, 11) ^ multiply(a2, 13) ^ multiply(a3, 9)
            out[c * 4 + 1] =
                multiply(a0, 9) ^ multiply(a1, 14) ^ multiply(a2, 11) ^ multiply(a3, 13)
            out[c * 4 + 2] =
                multiply(a0, 13) ^ multiply(a1, 9) ^ multiply(a2, 14) ^ multiply(a3, 11)
            out[c * 4 + 3] =
                multiply(a0, 11) ^ multiply(a1, 13) ^ multiply(a2, 9) ^ multiply(a3, 14)
        }
        return out
    }
}

/// AES-128-ECB + PKCS#7（CarLife 内容加密用的组合）。
public enum AES128ECB {
    public static func encrypt(_ plaintext: Data, key: Data) throws -> Data {
        guard key.count == 16 else { throw ProtocolError.malformed("AES 密钥须 16 字节") }
        return encrypt(plaintext, schedule: AES128.expandKey([UInt8](key)))
    }

    public static func decrypt(_ ciphertext: Data, key: Data) throws -> Data {
        guard key.count == 16 else { throw ProtocolError.malformed("AES 密钥须 16 字节") }
        return try decrypt(ciphertext, schedule: AES128.expandKey([UInt8](key)))
    }

    /// 用已经展开好的轮密钥加密。轮密钥来自 `AES128.expandKey`，长度有保证，所以不会失败。
    static func encrypt(_ plaintext: Data, schedule: [UInt8]) -> Data {
        let padding = 16 - plaintext.count % 16
        var padded = [UInt8](plaintext)
        padded.append(contentsOf: [UInt8](repeating: UInt8(padding), count: padding))
        var output = [UInt8]()
        output.reserveCapacity(padded.count)
        for offset in stride(from: 0, to: padded.count, by: 16) {
            output.append(
                contentsOf: AES128.encryptBlock(Array(padded[offset..<offset + 16]), schedule: schedule))
        }
        return Data(output)
    }

    static func decrypt(_ ciphertext: Data, schedule: [UInt8]) throws -> Data {
        guard !ciphertext.isEmpty, ciphertext.count % 16 == 0 else {
            throw ProtocolError.malformed("AES-ECB 密文长度非法")
        }
        var output = [UInt8]()
        output.reserveCapacity(ciphertext.count)
        let bytes = [UInt8](ciphertext)
        for offset in stride(from: 0, to: bytes.count, by: 16) {
            output.append(
                contentsOf: AES128.decryptBlock(Array(bytes[offset..<offset + 16]), schedule: schedule))
        }
        guard let padding = output.last, (1...16).contains(padding),
            output.suffix(Int(padding)).allSatisfy({ $0 == padding })
        else {
            throw ProtocolError.malformed("PKCS#7 填充非法")
        }
        output.removeLast(Int(padding))
        return Data(output)
    }
}
