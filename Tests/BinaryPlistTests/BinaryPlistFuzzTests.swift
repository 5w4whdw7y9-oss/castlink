import BinaryPlist
import CastLinkCore
import Foundation
import XCTest

/// 二进制 plist（`BinaryPlist.parse`）的乱字节、变异与恶意构造模糊测试。
/// 含两处实测抓出的真崩溃 / OOM 专项回归（`UInt64.max` 偏移表溢出与 DAG 指数展开炸弹）。
final class BinaryPlistFuzzTests: XCTestCase {
    private static func iterations(defaultCount: Int) -> Int {
        guard let raw = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_ITERS"],
            let n = Int(raw), n > 0
        else { return defaultCount }
        return n
    }

    private func nonZeroSlice(_ data: Data, prefixLen: Int = 11) -> Data {
        var padded = Data(repeating: 0xBE, count: prefixLen)
        padded.append(data)
        padded.append(Data(repeating: 0xEF, count: 5))
        return padded[prefixLen..<(prefixLen + data.count)]
    }

    private func be64(_ value: UInt64) -> [UInt8] {
        stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: value >> $0) }
    }

    // MARK: - 专项回归：实测抓出的崩溃与 OOM

    func testOffsetTableOffsetOverflowDoesNotTrap() {
        // 构造 offsetTableOffset64 = UInt64.max、numObjects64 = 1、offsetSize = 1：
        // 修复前 `offsetTableOffset64 + numObjects64 &* UInt64(offsetSize)` 会直接 UInt64 溢出 SIGILL。
        var bytes = [UInt8]("bplist00".utf8)
        bytes.append(0x08)  // bool false
        bytes.append(0x08)  // 1 字节偏移表项
        // 32 字节尾：6 保留 + offsetSize(1) + refSize(1) + numObjects(8) + topObject(8) + offsetTableOffset(8)
        bytes.append(contentsOf: [0, 0, 0, 0, 0, 0, 1, 1])
        bytes.append(contentsOf: be64(1))
        bytes.append(contentsOf: be64(0))
        bytes.append(contentsOf: be64(UInt64.max))

        let data = Data(bytes)
        XCTAssertThrowsError(try BinaryPlist.parse(data)) { error in
            guard case ProtocolError.malformed = error else {
                XCTFail("期望 malformed，实际：\(error)")
                return
            }
        }
        XCTAssertThrowsError(try BinaryPlist.parse(nonZeroSlice(data)))
    }

    func testDAGExpansionBombHitsNodeLimitInsteadOfOOM() {
        // 构造 29 层二元 DAG：obj[i] = [obj[i+1], obj[i+1]]（0 <= i < 28），obj[28] = false。
        // 仅 ~150 字节但完整展开有 2^29 - 1 ≈ 5.3 亿节点，且深度 29 < maxDepth(64)；
        // 必须被展开节点上限拦截并秒级抛 limitExceeded。
        let levels = 28
        let numObjects = levels + 1
        var bytes = [UInt8]("bplist00".utf8)
        var offsets: [UInt8] = []
        for i in 0..<levels {
            offsets.append(UInt8(bytes.count))
            bytes.append(0xA2)  // 2 元素数组
            bytes.append(UInt8(i + 1))
            bytes.append(UInt8(i + 1))
        }
        offsets.append(UInt8(bytes.count))
        bytes.append(0x08)  // 叶节点 false
        let tableOffset = UInt64(bytes.count)
        bytes.append(contentsOf: offsets)
        bytes.append(contentsOf: [0, 0, 0, 0, 0, 0, 1, 1])
        bytes.append(contentsOf: be64(UInt64(numObjects)))
        bytes.append(contentsOf: be64(0))
        bytes.append(contentsOf: be64(tableOffset))

        let bomb = Data(bytes)
        XCTAssertLessThan(bomb.count, 200)
        XCTAssertThrowsError(try BinaryPlist.parse(bomb)) { error in
            guard case ProtocolError.limitExceeded = error else {
                XCTFail("期望 limitExceeded，实际：\(error)")
                return
            }
        }
    }

    func testEmptyTruncatedAndNonZeroSliceEdgeCases() throws {
        XCTAssertThrowsError(try BinaryPlist.parse(Data()))
        XCTAssertThrowsError(try BinaryPlist.parse(Data("bplist00".utf8)))
        XCTAssertThrowsError(try BinaryPlist.parse(nonZeroSlice(Data())))

        let sample: BinaryPlist.Value = .dict([
            "streams": .array([
                .dict([
                    "type": .integer(100),
                    "streamConnectionID": .uint64(UInt64.max),
                    "audioType": .string("media"),
                    "ok": .bool(true),
                    "raw": .data(Data([0, 1, 2, 3])),
                    "rate": .real(48000.0),
                ])
            ])
        ])
        let wire = try BinaryPlist.serialize(sample)
        XCTAssertEqual(try BinaryPlist.parse(nonZeroSlice(wire, prefixLen: 17)), sample)
        // 截断每个字节位置都应 cleanly 抛错不崩。
        for cut in 0..<wire.count {
            XCTAssertThrowsError(try BinaryPlist.parse(Data(wire.prefix(cut))))
        }
    }

    // MARK: - 乱字节与合法 bplist 变异 Fuzz

    func testFuzzRandomAndMutatedBinaryPlistsNeverCrash() throws {
        var rng = SeededGenerator()
        let iters = Self.iterations(defaultCount: 1000)

        let seeds: [Data] = try [
            BinaryPlist.serialize(
                .dict([
                    "timingPort": .integer(7010),
                    "deviceID": .string("AA:BB:CC:DD:EE:FF"),
                    "streams": .array([
                        .dict([
                            "type": .integer(100),
                            "audioFormat": .integer(32768),
                            "streamConnectionID": .unsigned(0xFFFF_FFFF_FFFF_FF01),
                            "audioType": .string("media"),
                        ]),
                        .dict([
                            "type": .integer(110),
                            "streamConnectionID": .integer(-42),
                        ]),
                    ]),
                ])),
            BinaryPlist.serialize(
                .array([
                    .null, .bool(false), .bool(true), .integer(Int64.min), .integer(Int64.max),
                    .unsigned(UInt64.max), .real(.pi), .date(1_700_000_000),
                    .data(Data(repeating: 0x7A, count: 24)), .string("中文UTF16测试"), .uid(42),
                ])),
        ]

        for i in 0..<iters {
            let candidate: Data
            switch i % 4 {
            case 0:  // 完全随机字节
                let len = Int.random(in: 0...256, using: &rng)
                var d = Data(count: len)
                for j in 0..<len { d[j] = UInt8.random(in: 0...255, using: &rng) }
                candidate = d
            case 1:  // 带 bplist00 魔数的随机载荷 + 合法大小尾
                let bodyLen = Int.random(in: 0...96, using: &rng)
                var d = Data("bplist00".utf8)
                for _ in 0..<(bodyLen + 32) { d.append(UInt8.random(in: 0...255, using: &rng)) }
                candidate = d
            case 2:  // 合法 bplist 变异（翻位 / 改尾字段 / 截断 / 拼接）
                var bytes = [UInt8](seeds[i % seeds.count])
                let op = Int.random(in: 0..<5, using: &rng)
                switch op {
                case 0:  // 翻 1~3 位
                    for _ in 0..<Int.random(in: 1...3, using: &rng) {
                        let idx = Int.random(in: 0..<bytes.count, using: &rng)
                        bytes[idx] ^= UInt8(1 << Int.random(in: 0..<8, using: &rng))
                    }
                case 1:  // 专门篡改 32 字节尾里的宽度/计数/偏移
                    let tailStart = max(0, bytes.count - 32)
                    let idx = Int.random(in: tailStart..<bytes.count, using: &rng)
                    bytes[idx] = UInt8.random(in: 0...255, using: &rng)
                case 2:  // 截断
                    bytes = Array(bytes.prefix(Int.random(in: 0..<bytes.count, using: &rng)))
                case 3:  // 拼接两份
                    bytes.append(contentsOf: bytes)
                default:  // 改对象区 marker / 长度字段
                    if bytes.count > 40 {
                        let idx = Int.random(in: 8..<(bytes.count - 32), using: &rng)
                        bytes[idx] = UInt8.random(in: 0...255, using: &rng)
                    }
                }
                candidate = Data(bytes)
            default:  // 改坏某个对象成 0x0F 变长头 + 随机计数
                var bytes = [UInt8](seeds[i % seeds.count])
                if bytes.count > 44 {
                    let idx = Int.random(in: 8..<(bytes.count - 36), using: &rng)
                    bytes[idx] = [0x4F, 0x5F, 0x6F, 0xAF, 0xCF, 0xDF].randomElement(using: &rng)!
                    bytes[idx + 1] = UInt8(0x10 | Int.random(in: 0...4, using: &rng))
                    bytes[idx + 2] = UInt8.random(in: 0...255, using: &rng)
                }
                candidate = Data(bytes)
            }

            let input = (i % 2 == 0) ? candidate : nonZeroSlice(candidate, prefixLen: (i % 19) + 1)
            _ = try? BinaryPlist.parse(input)
        }
    }
}
