import BigInteger
import Crypto
import Foundation

/// SRP-6a 客户端（CarPlay/AirPlay pair-setup，HAP 变体：3072-bit 群、g=5、SHA-512）。
/// 公式有两组向量验着（CarPlayCryptoTests）：srptools 生成的一组，和照参考实现的写法独立算的一组（含公钥以零字节
/// 开头的情形）。用户名固定 "Pair-Setup"，口令为 PIN。
public struct SRP6aClient {
    /// RFC 5054 / RFC 3526 的 3072-bit 安全素数（HAP 用）。
    public static let primeHex =
        "ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74"
        + "020bbea63b139b22514a08798e3404ddef9519b3cd3a431b302b0a6df25f1437"
        + "4fe1356d6d51c245e485b576625e7ec6f44c42e9a637ed6b0bff5cb6f406b7ed"
        + "ee386bfb5a899fa5ae9f24117c4b1fe649286651ece45b3dc2007cb8a163bf05"
        + "98da48361c55d39a69163fa8fd24cf5f83655d23dca3ad961c62f356208552bb"
        + "9ed529077096966d670c354e4abc9804f1746c08ca18217c32905e462e36ce3b"
        + "e39e772c180e86039b2783a2ec07a28fb5c55df06f4c52c9de2bcbf695581718"
        + "3995497cea956ae515d2261898fa051015728e5a8aaac42dad33170d04507a33"
        + "a85521abdf1cba64ecfb850458dbef0a8aea71575d060c7db3970f85a6e1e4c7"
        + "abf5ae8cdb0933d71e8c94e04a25619dcee3d2261ad2ee6bf12ffa06d98a0864"
        + "d87602733ec86a64521f2b18177b200cbbe117577a615d6c770988c0bad946e2"
        + "08e24fa074e5ab3143db5bfce0fd108e4b82d120a93ad2caffffffffffffffff"

    let modulus: BigUInt  // N
    let generator: BigUInt  // g
    let multiplier: BigUInt  // k = H(N | PAD(g))
    let padLength: Int

    public init() {
        modulus = BigUInt(hex: Self.primeHex)!
        generator = BigUInt(5)
        padLength = modulus.bytes().count  // 384
        var input = modulus.bytes()
        input += generator.bytes(minCount: modulus.bytes().count)
        multiplier = BigUInt(bigEndian: Self.sha512(input))
    }

    public struct Result: Equatable, Sendable {
        public let clientPublic: Data  // A（定长大端）
        public let clientProof: Data  // M1
        public let sessionKey: Data  // K
    }

    /// 给定口令 PIN、服务端盐与公钥 B、客户端私钥 a，算出 A、M1、K。
    /// （a 由调用方提供随机值；盐/B 来自服务端 M2。）
    public func compute(
        pin: String, salt: Data, serverPublic: BigUInt, clientPrivate: BigUInt
    ) -> Result {
        let user = "Pair-Setup"
        // x = H(s | H(I | ":" | P))
        let inner = Self.sha512(Data((user + ":" + pin).utf8))
        let passwordHash = BigUInt(bigEndian: Self.sha512(salt + inner))
        // A = g^a mod N
        let clientPub = generator.modPow(clientPrivate, modulus)
        // v = g^x mod N
        let verifier = generator.modPow(passwordHash, modulus)
        // u = H(PAD(A) | PAD(B))
        let commonSecret = BigUInt(
            bigEndian: Self.sha512(
                clientPub.bytes(minCount: padLength) + serverPublic.bytes(minCount: padLength)))
        // S = (B - k*v)^(a + u*x) mod N，减法按模处理负值。
        let kTimesV = (multiplier * verifier) % modulus
        let base = (serverPublic + modulus - kTimesV) % modulus
        let exponent = clientPrivate + (commonSecret * passwordHash)
        let premaster = base.modPow(exponent, modulus)
        let sessionKey = Self.sha512(premaster.bytes())
        let proof = Self.clientProof(
            modulus: modulus, generator: generator, salt: salt,
            clientPublic: clientPub.bytes(minCount: padLength),
            serverPublic: serverPublic.bytes(minCount: padLength), sessionKey: sessionKey)

        return Result(
            clientPublic: clientPub.bytes(minCount: padLength), clientProof: proof,
            sessionKey: sessionKey)
    }

    // MARK: - 私有

    /// M1 = H(H(N) XOR H(g) | H(用户名) | 盐 | A | B | K)。
    ///
    /// A、B 用线上的那 384 个字节（定长，前面的零留着），和参考实现一样。
    /// 去掉前导零的写法只在 A 或 B 恰好以零字节开头时
    /// 算得不一样，大约每 128 次配对一次，所以平时看不出来。
    static func clientProof(
        modulus: BigUInt, generator: BigUInt, salt: Data, clientPublic: Data, serverPublic: Data,
        sessionKey: Data
    ) -> Data {
        var input = xor(sha512(modulus.bytes()), sha512(generator.bytes()))
        input += sha512(Data("Pair-Setup".utf8))
        input += salt
        input += clientPublic
        input += serverPublic
        input += sessionKey
        return sha512(input)
    }

    static func sha512(_ data: Data) -> Data { Data(SHA512.hash(data: data)) }

    static func xor(_ a: Data, _ b: Data) -> Data {
        Data(zip(a, b).map { $0 ^ $1 })
    }
}

/// SRP-6a 服务端（配件侧 = CastLink 在 CarPlay 环回里的角色）。
public struct SRP6aServer {
    let modulus: BigUInt
    let generator: BigUInt
    let multiplier: BigUInt
    let padLength: Int

    public init() {
        modulus = BigUInt(hex: SRP6aClient.primeHex)!
        generator = BigUInt(5)
        padLength = modulus.bytes().count
        var input = modulus.bytes()
        input += generator.bytes(minCount: padLength)
        multiplier = BigUInt(bigEndian: SRP6aClient.sha512(input))
    }

    /// 口令验证器 v = g^x mod N。
    public func verifier(pin: String, salt: Data) -> BigUInt {
        let inner = SRP6aClient.sha512(Data(("Pair-Setup:" + pin).utf8))
        let passwordHash = BigUInt(bigEndian: SRP6aClient.sha512(salt + inner))
        return generator.modPow(passwordHash, modulus)
    }

    /// 服务端公钥 B = (k*v + g^b) mod N。
    public func serverPublic(verifier v: BigUInt, serverPrivate b: BigUInt) -> BigUInt {
        ((multiplier * v) % modulus + generator.modPow(b, modulus)) % modulus
    }

    /// 客户端公钥能不能用：要在 1 … N−1 之间，并且和 B 一起算出的 u 不为 0（参考实现两条都查）。
    ///
    /// A 是 0 或 N 的倍数时共享值恒为 0，不知道口令的人也算得出证明；所以这一条要在算会话之前查。
    public func accepts(clientPublic: BigUInt, serverPublic: BigUInt) -> Bool {
        guard !clientPublic.isZero, clientPublic < modulus else { return false }
        let u = BigUInt(
            bigEndian: SRP6aClient.sha512(
                clientPublic.bytes(minCount: padLength) + serverPublic.bytes(minCount: padLength)))
        return !u.isZero
    }

    public struct Session: Equatable, Sendable {
        public let sessionKey: Data  // K
        public let expectedClientProof: Data  // M1
        public let serverProof: Data  // M2 = H(A | M1 | K)
    }

    /// 给定客户端公钥 A、服务端私钥 b、验证器 v、盐、B，算出会话密钥与双方证明。
    public func session(
        clientPublic: BigUInt, serverPrivate: BigUInt, verifier v: BigUInt, salt: Data,
        serverPublic: BigUInt
    ) -> Session {
        // u = H(PAD(A) | PAD(B))
        let u = BigUInt(
            bigEndian: SRP6aClient.sha512(
                clientPublic.bytes(minCount: padLength) + serverPublic.bytes(minCount: padLength)))
        // S = (A * v^u)^b mod N
        let base = (clientPublic * v.modPow(u, modulus)) % modulus
        let premaster = base.modPow(serverPrivate, modulus)
        let sessionKey = SRP6aClient.sha512(premaster.bytes())
        let paddedA = clientPublic.bytes(minCount: padLength)
        let m1 = SRP6aClient.clientProof(
            modulus: modulus, generator: generator, salt: salt, clientPublic: paddedA,
            serverPublic: serverPublic.bytes(minCount: padLength), sessionKey: sessionKey)
        // M2 = H(A | M1 | K)，A 同样是定长的。
        let m2 = SRP6aClient.sha512(paddedA + m1 + sessionKey)
        return Session(sessionKey: sessionKey, expectedClientProof: m1, serverProof: m2)
    }
}
