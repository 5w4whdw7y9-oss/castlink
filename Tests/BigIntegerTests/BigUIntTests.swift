import Foundation
import XCTest

@testable import BigInteger

/// 用 Python 任意精度整数预先生成的 1080 条随机算术向量验证 `BigUInt` 的 `+` / `-` / `*` / `divMod` / `modPow`（`Resources/vectors.txt`）。
///
/// `vectors.txt` 的生成方式：在 Python 3 中随机抽取无符号大整数（全部十六进制小写、无 `0x` 前缀；操作数位宽：
/// `ADD` / `SUB` / `MUL` 为 2–512 位，`DIVMOD` 为 27–599 位，`MODPOW` 为 6–1024 位），用内置 `+`、`-`、`*`、
/// `divmod(a, b)` 与 `pow(a, e, m)` 计算期望值后按行写出；当时使用的一次性生成脚本未入库。
///
/// 每行以空格分隔，共五类（合计 1080 行）：
/// - `ADD a b sum`（150 行）：`a + b == sum`
/// - `SUB a b diff`（150 行，`a >= b`）：`a - b == diff`
/// - `MUL a b prod`（150 行）：`a * b == prod`
/// - `DIVMOD a b q r`（600 行，覆盖 Knuth 除法借位修正路径）：`divmod(a, b) == (q, r)`
/// - `MODPOW a e m res`（30 行）：`pow(a, e, m) == res`
final class BigUIntTests: XCTestCase {

    private func big(_ hex: String) -> BigUInt { BigUInt(hex: hex)! }

    func testBasics() {
        XCTAssertTrue(BigUInt().isZero)
        XCTAssertEqual(BigUInt(0).hexString, "0")
        XCTAssertEqual(BigUInt(255).hexString, "ff")
        XCTAssertEqual(BigUInt(0x1_0000_0001).hexString, "100000001")
        XCTAssertEqual(big("deadbeef"), BigUInt(0xDEAD_BEEF))
        XCTAssertNil(BigUInt(hex: "xyz"))
        XCTAssertTrue(BigUInt(5) < BigUInt(6))
        XCTAssertTrue(BigUInt(0x1_0000_0000) > BigUInt(0xFFFF_FFFF))
    }

    func testByteRoundTrip() {
        let n = big("0102030405060708090a0b")
        XCTAssertEqual(BigUInt(bigEndian: n.bytes()), n)
        // 定长补零。
        XCTAssertEqual(Array(BigUInt(1).bytes(minCount: 4)), [0, 0, 0, 1])
        XCTAssertEqual(BigUInt(bigEndian: Data([0, 0, 5])), BigUInt(5))
    }

    func testAgainstPythonVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "vectors", withExtension: "txt"))
        let text = try String(contentsOf: url, encoding: .utf8)
        var count = 0
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ").map(String.init)
            switch parts[0] {
            case "ADD":
                XCTAssertEqual((big(parts[1]) + big(parts[2])).hexString, parts[3])
            case "SUB":
                XCTAssertEqual((big(parts[1]) - big(parts[2])).hexString, parts[3])
            case "MUL":
                XCTAssertEqual((big(parts[1]) * big(parts[2])).hexString, parts[3])
            case "DIVMOD":
                let (q, r) = big(parts[1]).divMod(big(parts[2]))
                XCTAssertEqual(q.hexString, parts[3], "商 \(line)")
                XCTAssertEqual(r.hexString, parts[4], "余 \(line)")
            case "MODPOW":
                XCTAssertEqual(
                    big(parts[1]).modPow(big(parts[2]), big(parts[3])).hexString, parts[4],
                    "modpow \(parts[0])")
            default:
                XCTFail("未知向量 \(parts[0])")
            }
            count += 1
        }
        XCTAssertGreaterThan(count, 1000, "应跑了足够多的向量")
    }

    func testDivisionEdges() {
        // 单字除数走 divModSingle，用 (q*d+r==n) 自洽校验。
        let n = big("1234567890abcdef1234567890abcdef")
        let (q, r) = n.divMod(BigUInt(7))
        XCTAssertEqual((q * BigUInt(7) + r), n)
        XCTAssertTrue(r < BigUInt(7))
        // 除数大于被除数 → 商 0 余自身。
        let (q2, r2) = BigUInt(5).divMod(BigUInt(9))
        XCTAssertTrue(q2.isZero)
        XCTAssertEqual(r2, BigUInt(5))
    }

    func testZeroAndShiftEdges() {
        XCTAssertTrue((BigUInt() * big("abcdef")).isZero)
        XCTAssertEqual(big("abcd") - big("abcd"), BigUInt())
        XCTAssertTrue(big("ff").shiftedRight(bits: 100).isZero)  // 右移超过位宽
        XCTAssertEqual(big("1").shiftedLeft(bits: 32).hexString, "100000000")
        XCTAssertEqual(big("ff00").shiftedRight(bits: 8).hexString, "ff")
        XCTAssertEqual(BigUInt(0).bytes(minCount: 0).count, 0)
    }

    func testModPowEdgeCases() {
        XCTAssertEqual(BigUInt(2).modPow(BigUInt(10), BigUInt(1000)), BigUInt(24))  // 1024 mod 1000
        XCTAssertEqual(BigUInt(7).modPow(BigUInt(0), BigUInt(13)), BigUInt(1))  // x^0=1
        XCTAssertTrue(BigUInt(5).modPow(BigUInt(3), BigUInt(1)).isZero)  // mod 1 = 0
    }
}
