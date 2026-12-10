import BigInteger
import CastLinkCore
import Foundation
import XCTest

@testable import CarLifeProtocol

/// 车机发来的 RSA 公钥是不可信输入：结构上每个元素不许伸出它所在的容器，数值上模数与指数有界。
final class CarLifeKeyExchangeHardeningTests: XCTestCase {
    // MARK: 造 DER

    private func length(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        if count <= 0xFF { return [0x81, UInt8(count)] }
        return [0x82, UInt8(count >> 8), UInt8(count & 0xFF)]
    }

    private func element(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + length(content.count) + content
    }

    /// 正整数的 INTEGER：最高位是 1 时前面补一个 0。
    private func integer(_ magnitude: [UInt8]) -> [UInt8] {
        element(0x02, (magnitude.first ?? 0) & 0x80 != 0 ? [0] + magnitude : magnitude)
    }

    private func pkcs1(modulus: [UInt8], exponent: [UInt8]) -> [UInt8] {
        element(0x30, integer(modulus) + integer(exponent))
    }

    /// rsaEncryption 的算法标识：SEQ { OID 1.2.840.113549.1.1.1, NULL }。
    private let rsaAlgorithm: [UInt8] = [
        0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00,
    ]

    private func spki(modulus: [UInt8], exponent: [UInt8]) -> [UInt8] {
        element(0x30, rsaAlgorithm + element(0x03, [0] + pkcs1(modulus: modulus, exponent: exponent)))
    }

    /// 一个长度为 `count` 字节、最高位为 1、最低位为 1 的「模数」（只用来过结构与界限检查，不是真的两个素数之积）。
    private func modulus(bytes count: Int) -> [UInt8] {
        var value = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
        value[0] |= 0x80
        value[count - 1] |= 1
        return value
    }

    private let e65537: [UInt8] = [0x01, 0x00, 0x01]

    private func parse(_ der: [UInt8]) throws -> CarLifeKeyExchange.RSAPublicKey {
        try CarLifeKeyExchange.parsePublicKey(der: Data(der))
    }

    private func assertRejected(
        _ der: [UInt8], _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try parse(der), what, file: file, line: line) { error in
            XCTAssertTrue(error is ProtocolError, "\(what)：应抛协议错误，实际 \(error)", file: file, line: line)
        }
    }

    // MARK: 合法的两种写法

    func testSPKIAndBarePKCS1GiveTheSameKey() throws {
        let n = modulus(bytes: 128)
        let fromSPKI = try parse(spki(modulus: n, exponent: e65537))
        let fromPKCS1 = try parse(pkcs1(modulus: n, exponent: e65537))
        XCTAssertEqual(fromSPKI, fromPKCS1)
        XCTAssertEqual(fromSPKI.byteCount, 128)
        XCTAssertEqual(fromSPKI.modulus, BigUInt(bigEndian: Data(n)))
        XCTAssertEqual(fromSPKI.exponent, BigUInt(65537))
    }

    func testCommonExponentsAndEncodingsAreAccepted() throws {
        let n = modulus(bytes: 128)
        for exponent in [[UInt8(3)], [17], e65537, [0x00, 0x00, 0x03]] {
            let key = try parse(spki(modulus: n, exponent: exponent))
            XCTAssertEqual(key.exponent, BigUInt(bigEndian: Data(exponent)), "\(exponent)")
        }
        // 模数前面多补了几个 0（不规范，但值是一样的）：按值接受。
        let padded = element(0x30, element(0x02, [0, 0, 0] + n) + integer(e65537))
        XCTAssertEqual(try parse(padded).byteCount, 128)
        // 长度用了不必要的长形式（0x81 0x03）：不影响取值。
        let longForm = element(0x30, integer(n) + [0x02, 0x81, 0x03] + e65537)
        XCTAssertEqual(try parse(longForm).exponent, BigUInt(65537))
    }

    // MARK: 界限

    func testModulusSizeBounds() throws {
        XCTAssertEqual(CarLifeKeyExchange.modulusByteRange, 64...1024)
        XCTAssertEqual(
            try parse(pkcs1(modulus: modulus(bytes: 64), exponent: e65537)).byteCount, 64, "512 位：接受")
        XCTAssertEqual(
            try parse(pkcs1(modulus: modulus(bytes: 1024), exponent: e65537)).byteCount, 1024, "8192 位：接受")
        assertRejected(pkcs1(modulus: modulus(bytes: 63), exponent: e65537), "504 位：太短")
        assertRejected(pkcs1(modulus: modulus(bytes: 1025), exponent: e65537), "8200 位：太长")
        assertRejected(pkcs1(modulus: [0x01], exponent: e65537), "模数是 1")
        assertRejected(element(0x30, element(0x02, []) + integer(e65537)), "模数是空的")
        // 前面的 0 不算长度：63 个有效字节前面补 0 凑到 64，仍然太短。
        assertRejected(element(0x30, element(0x02, [0] + modulus(bytes: 63)) + integer(e65537)), "补 0 凑长度")
    }

    func testEvenModulusIsRejected() {
        var even = modulus(bytes: 128)
        even[127] &= 0xFE
        assertRejected(pkcs1(modulus: even, exponent: e65537), "偶数不是 RSA 模数")
    }

    func testWeakOrOversizedExponentsAreRejected() {
        let n = modulus(bytes: 128)
        assertRejected(element(0x30, integer(n) + element(0x02, [])), "指数是空的")
        assertRejected(pkcs1(modulus: n, exponent: [0]), "指数 0")
        assertRejected(pkcs1(modulus: n, exponent: [1]), "指数 1：等于不加密")
        assertRejected(pkcs1(modulus: n, exponent: [2]), "偶数指数")
        assertRejected(pkcs1(modulus: n, exponent: [0x01, 0x00, 0x00]), "65536：偶数")
        assertRejected(pkcs1(modulus: n, exponent: [1, 0, 0, 0, 0, 0, 0, 0, 1]), "9 个字节：超过 64 位")
        // 低 64 位单看是个合法指数（3），高位还有东西：不能只看低位就放行。
        assertRejected(pkcs1(modulus: n, exponent: [1, 0, 0, 0, 0, 0, 0, 0, 3]), "9 个字节，低 64 位是 3")
        assertRejected(pkcs1(modulus: n, exponent: [UInt8](repeating: 0x7F, count: 128)), "和模数一样长的指数")
        XCTAssertNoThrow(
            try parse(pkcs1(modulus: n, exponent: [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])),
            "8 个字节的奇数：接受")
    }

    func testOversizedDERIsRejectedBeforeParsing() {
        XCTAssertEqual(CarLifeKeyExchange.maximumDERBytes, 4_096)
        XCTAssertThrowsError(try parse([UInt8](repeating: 0x30, count: 4_097))) {
            XCTAssertEqual($0 as? ProtocolError, .limitExceeded("RSA 公钥 DER"))
        }
        // 正好 4096 字节的过得了这一道（随后因为内容不是公钥被拒绝）。
        XCTAssertThrowsError(try parse([UInt8](repeating: 0x30, count: 4_096))) {
            guard case ProtocolError.malformed = $0 else { return XCTFail("应是结构非法：\($0)") }
        }
        // base64 文本在解码之前就按长度拦下：报的是文本超限。
        let limit = (CarLifeKeyExchange.maximumDERBytes + 2) / 3 * 4
        XCTAssertEqual(limit, 5_464)
        XCTAssertThrowsError(
            try CarLifeKeyExchange.negotiate(
                publicKeyBase64: String(repeating: "A", count: limit + 4), random: { Data(count: $0) })
        ) {
            XCTAssertEqual($0 as? ProtocolError, .limitExceeded("RSA 公钥 base64"))
        }
        // 正好到上限的文本过得了这一道，解出来 4098 字节，被下一道（DER 上限）拦下。
        XCTAssertThrowsError(
            try CarLifeKeyExchange.negotiate(
                publicKeyBase64: String(repeating: "A", count: limit), random: { Data(count: $0) })
        ) {
            XCTAssertEqual($0 as? ProtocolError, .limitExceeded("RSA 公钥 DER"))
        }
    }

    /// 公钥的 base64 文本带换行（每 76 个字符一行，行尾 `\n` 或 `\r\n`，末尾再带一个）时照样能用；
    /// 夹着别的字符就拒绝。
    func testBase64TextMayBeWrappedIntoLines() throws {
        let der = Data(spki(modulus: modulus(bytes: 128), exponent: e65537))
        let plain = der.base64EncodedString()
        let random: (Int) -> Data = { Data(repeating: 9, count: $0) }
        let expected = try CarLifeKeyExchange.negotiate(publicKeyBase64: plain, random: random)

        for lineEnding in ["\n", "\r\n"] {
            var wrapped = ""
            var rest = Substring(plain)
            while !rest.isEmpty {
                wrapped += rest.prefix(76) + lineEnding
                rest = rest.dropFirst(76)
            }
            XCTAssertGreaterThan(wrapped.count, plain.count + 2, "确实折了行")
            let negotiated = try CarLifeKeyExchange.negotiate(publicKeyBase64: wrapped, random: random)
            XCTAssertEqual(negotiated.encryptedBase64, expected.encryptedBase64)
            XCTAssertEqual(negotiated.aesKey, expected.aesKey)
        }
        XCTAssertNoThrow(
            try CarLifeKeyExchange.negotiate(publicKeyBase64: " \t" + plain + " ", random: random))

        var dirty = plain
        dirty.insert("*", at: dirty.index(dirty.startIndex, offsetBy: 10))
        XCTAssertThrowsError(
            try CarLifeKeyExchange.negotiate(publicKeyBase64: dirty, random: random), "夹着别的字符")
        XCTAssertThrowsError(try CarLifeKeyExchange.negotiate(publicKeyBase64: "", random: random), "空文本")
        XCTAssertThrowsError(
            try CarLifeKeyExchange.negotiate(publicKeyBase64: "\n\n", random: random), "只有换行")
        // 空白不计入长度上限，但去掉空白之后仍然太长的照样拦下。
        let long = String(repeating: "AAAA\n", count: 2_000)
        XCTAssertThrowsError(try CarLifeKeyExchange.negotiate(publicKeyBase64: long, random: random)) {
            guard case ProtocolError.limitExceeded = $0 else { return XCTFail("应是超限：\($0)") }
        }
    }

    // MARK: 结构：元素不许伸出容器

    func testTrailingBytesAreRejected() {
        let valid = spki(modulus: modulus(bytes: 128), exponent: e65537)
        assertRejected(valid + [0x00], "顶层之后多一个字节")
        assertRejected(valid + valid, "两把公钥连在一起")
        // PKCS#1 序列里多出第三个元素。
        let n = modulus(bytes: 128)
        assertRejected(element(0x30, integer(n) + integer(e65537) + integer([0x05])), "序列里有第三个整数")
        // BIT STRING 里，PKCS#1 序列之后还有东西。
        let inner = pkcs1(modulus: n, exponent: e65537)
        assertRejected(
            element(0x30, rsaAlgorithm + element(0x03, [0] + inner + [0x05, 0x00])), "BIT STRING 里有多余内容")
        // SPKI 的 BIT STRING 之后还有元素。
        assertRejected(
            element(0x30, rsaAlgorithm + element(0x03, [0] + inner) + [0x05, 0x00]), "SPKI 里有第三个元素")
    }

    /// 里层声称的长度比外层给它的地方大：读的时候会伸到外层之后的字节里去。
    func testInnerElementReachingPastItsContainerIsRejected() {
        let n = modulus(bytes: 64)
        // 外层 SEQUENCE 只声明到模数为止，指数的字节放在它后面：解析指数时会越过外层的末尾。
        let modulusOnly = integer(n)
        let truncatedOuter = [0x30] + length(modulusOnly.count) + modulusOnly + integer(e65537)
        assertRejected(truncatedOuter, "指数在外层序列之外")

        // 指数声称 3 个字节，但序列里只剩 1 个字节的地方，后面 2 个字节在序列之外。
        let body = integer(n) + [0x02, 0x03, 0x01]
        assertRejected([0x30] + length(body.count) + body + [0x00, 0x01], "指数的内容伸出序列")

        // SPKI：BIT STRING 里的 PKCS#1 序列声称的长度比 BIT STRING 大。
        var inner = pkcs1(modulus: n, exponent: e65537)
        let bitString = element(0x03, [0] + inner)
        inner[1] = inner[1] &+ 4  // 短形式长度加 4：伸出 BIT STRING
        let lying = [0x03] + length(inner.count + 1) + [0] + inner
        XCTAssertEqual(lying.count, bitString.count)
        assertRejected(element(0x30, rsaAlgorithm + lying) + [1, 2, 3, 4], "里层序列伸出 BIT STRING")
    }

    /// 取元素的那一步本身：标签、长度字段、内容，任何一部分伸出容器的末尾都拒绝——哪怕缓冲后面还有字节可读。
    func testElementMustFitInsideItsContainer() throws {
        // 位置 0 起：INTEGER，长度 3，内容 3 字节；后面还跟着 4 个字节（容器之外）。
        let short: [UInt8] = [0x02, 0x03, 0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33, 0x44]
        let whole = try CarLifeKeyExchange.derElement(short, at: 0, within: 5)
        XCTAssertEqual(whole.tag, 0x02)
        XCTAssertEqual([whole.start, whole.end], [2, 5], "正好装满容器")
        XCTAssertThrowsError(try CarLifeKeyExchange.derElement(short, at: 0, within: 4), "内容比容器多 1 字节")
        XCTAssertThrowsError(try CarLifeKeyExchange.derElement(short, at: 0, within: 2), "容器里只有标签和长度")
        XCTAssertThrowsError(try CarLifeKeyExchange.derElement(short, at: 0, within: 1), "容器里只有标签")
        XCTAssertThrowsError(try CarLifeKeyExchange.derElement(short, at: 4, within: 5), "标签在容器的最后一个字节上")
        XCTAssertThrowsError(try CarLifeKeyExchange.derElement(short, at: 5, within: 5), "起点就在容器末尾")
        XCTAssertThrowsError(try CarLifeKeyExchange.derElement(short, at: -1, within: 5), "起点为负")
        XCTAssertThrowsError(try CarLifeKeyExchange.derElement(short, at: 0, within: 10), "容器比缓冲还长")

        // 长形式：0x82 后面两个字节是长度。长度字段自己也不许伸出容器。
        let long: [UInt8] = [0x02, 0x82, 0x00, 0x01, 0x7F, 0x99, 0x99]
        let fits = try CarLifeKeyExchange.derElement(long, at: 0, within: 5)
        XCTAssertEqual([fits.start, fits.end], [4, 5])
        XCTAssertThrowsError(try CarLifeKeyExchange.derElement(long, at: 0, within: 3), "长度字段的第二个字节在容器之外")
        XCTAssertThrowsError(try CarLifeKeyExchange.derElement(long, at: 0, within: 4), "长度字段读完，内容在容器之外")

        // 空内容的元素放在容器的最后两个字节上：合法。
        let empty = try CarLifeKeyExchange.derElement([0x05, 0x00, 0x05, 0x00], at: 2, within: 4)
        XCTAssertEqual([empty.start, empty.end], [4, 4])
    }

    func testEveryTruncationIsRejected() {
        for valid in [
            spki(modulus: modulus(bytes: 128), exponent: e65537),
            pkcs1(modulus: modulus(bytes: 128), exponent: e65537),
        ] {
            for count in 0..<valid.count {
                assertRejected(Array(valid.prefix(count)), "截到 \(count) 字节")
            }
        }
    }

    func testMalformedLengthsAndTagsAreRejected() {
        let n = modulus(bytes: 64)
        assertRejected([0x30, 0x80] + integer(n) + integer(e65537) + [0, 0], "不定长")
        assertRejected([0x30, 0x85, 0, 0, 0, 0, 0x50] + integer(n) + integer(e65537), "长度占 5 个字节")
        assertRejected([0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF], "长度大得离谱")
        assertRejected([0x31] + Array(pkcs1(modulus: n, exponent: e65537).dropFirst()), "顶层不是 SEQUENCE")
        assertRejected(element(0x30, element(0x04, n) + integer(e65537)), "模数不是 INTEGER")
        assertRejected(element(0x30, integer(n) + element(0x04, e65537)), "指数不是 INTEGER")
        let inner = pkcs1(modulus: n, exponent: e65537)
        assertRejected(element(0x30, rsaAlgorithm + element(0x04, [0] + inner)), "SPKI 里不是 BIT STRING")
        assertRejected(element(0x30, rsaAlgorithm + element(0x03, [3] + inner)), "BIT STRING 有未用位")
        assertRejected(element(0x30, rsaAlgorithm + element(0x03, [0])), "BIT STRING 是空的")
        assertRejected([], "空输入")
        assertRejected([0x30], "只有一个字节")
    }

    // MARK: 模糊

    /// 在合法公钥上随机改字节、删字节、插字节：要么解析成功（那就一定满足界限），要么抛协议错误，绝不崩。
    func testMutatedKeysEitherParseWithinBoundsOrThrow() {
        var generator = SeededGenerator()
        let seeds = [
            spki(modulus: modulus(bytes: 128), exponent: e65537),
            pkcs1(modulus: modulus(bytes: 64), exponent: [3]),
        ]
        var parsed = 0
        for round in 0..<6_000 {
            var bytes = seeds[round % seeds.count]
            for _ in 0..<Int.random(in: 1...4, using: &generator) {
                let position = Int.random(in: 0..<bytes.count, using: &generator)
                switch Int.random(in: 0..<3, using: &generator) {
                case 0: bytes[position] = UInt8.random(in: 0...255, using: &generator)
                case 1: bytes.remove(at: position)
                default: bytes.insert(UInt8.random(in: 0...255, using: &generator), at: position)
                }
                if bytes.isEmpty { break }
            }
            do {
                let key = try parse(bytes)
                parsed += 1
                XCTAssertTrue(CarLifeKeyExchange.modulusByteRange.contains(key.byteCount))
                XCTAssertEqual(key.modulus.bytes(minCount: 1).last.map { $0 & 1 }, 1, "模数是奇数")
                XCTAssertEqual(key.exponent.bytes(minCount: 1).last.map { $0 & 1 }, 1, "指数是奇数")
                XCTAssertGreaterThanOrEqual(key.exponent, BigUInt(3))
            } catch is ProtocolError {
            } catch {
                XCTFail("第 \(round) 轮抛了别的错误：\(error)")
            }
        }
        XCTAssertGreaterThan(parsed, 0, "改动落在模数的中间字节上时仍是合法公钥，应当有解析成功的")
    }

    // MARK: 算得动

    /// 界限之内最大的公钥（8192 位模数、64 位指数）加密一次也很快：畸形公钥拖不垮手机。
    ///
    /// 上限 15 秒：要拦的是「算上几分钟」这个量级。未优化的调试构建在较慢的旧款双核机器上耗时约数秒，
    /// 留 15 秒余量可避免慢机器误报。
    func testLargestAcceptedKeyEncryptsQuickly() throws {
        let key = try parse(
            pkcs1(modulus: modulus(bytes: 1024), exponent: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
        let started = Date()
        let cipher = try CarLifeKeyExchange.encryptPKCS1(
            Data(repeating: 7, count: 16), key: key, random: { Data(repeating: 9, count: $0) })
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(cipher.count, 1024)
        XCTAssertLessThan(elapsed, 15, "8192 位模数、64 位指数：\(elapsed) 秒")
    }
}
