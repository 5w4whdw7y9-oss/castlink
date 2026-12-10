import CastLinkCore
import Foundation
import XCTest

/// 采样率减半（先低通、再两个取一个）：该留的留着、该压的压掉、一包一包喂和一次喂完一样。
final class HalfRateDecimatorTests: XCTestCase {
    private static let inputRate = 48_000.0

    private static func pcm(_ samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let bits = UInt16(bitPattern: sample)
            data.append(UInt8(truncatingIfNeeded: bits))
            data.append(UInt8(truncatingIfNeeded: bits >> 8))
        }
        return data
    }

    private static func samples(_ data: Data) -> [Int16] {
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count - 1, by: 2).map {
            Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)
        }
    }

    private static func tone(_ hertz: Double, amplitude: Double = 10_000, count: Int = 9_600) -> [Int16] {
        (0..<count).map { Int16((amplitude * sin(2 * Double.pi * hertz * Double($0) / inputRate)).rounded()) }
    }

    /// 稳下来之后（丢掉开头滤波还没填满的那一段）的均方根。
    private static func level(_ samples: [Int16]) -> Double {
        let settled = samples.dropFirst(64)
        let squares = settled.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (squares / Double(settled.count)).squareRoot()
    }

    private func halved(_ input: [Int16]) -> [Int16] {
        var decimator = HalfRateDecimator()
        return Self.samples(decimator.process(Self.pcm(input)))
    }

    func testAConstantLevelComesOutUnchangedAtHalfTheCount() {
        let output = halved([Int16](repeating: 1_000, count: 2_000))
        XCTAssertEqual(output.count, 1_000, "两个取一个")
        for value in output.dropFirst(32) {
            XCTAssertEqual(Int(value), 1_000, accuracy: 1, "恒定的输入出来还是那个值")
        }
    }

    /// 语音用得到的频段（到 8 kHz）基本不动。
    func testSpeechFrequenciesPassThrough() {
        for hertz in [300.0, 1_000, 3_400, 6_000, 8_000] {
            let input = Self.tone(hertz)
            let ratio = Self.level(halved(input)) / Self.level(input)
            XCTAssertEqual(ratio, 1, accuracy: 0.03, "\(Int(hertz)) Hz 应当原样通过，实际是原来的 \(ratio) 倍")
        }
    }

    /// 输出采样率的一半（12 kHz）以上的声音不能直接抽：会折回下面的频段。先压掉——13 kHz 往上压到千分之一以下
    /// （60 分贝）。不先低通的话这些频率一分不少地折回来（18 kHz 变成 6 kHz）。
    func testWhatWouldFoldBackIsRemovedFirst() {
        for hertz in [13_500.0, 15_000, 18_000, 21_000, 23_500] {
            let input = Self.tone(hertz)
            let ratio = Self.level(halved(input)) / Self.level(input)
            XCTAssertLessThan(ratio, 0.001, "\(Int(hertz)) Hz 应当压掉，实际还剩 \(ratio) 倍")
        }
    }

    /// 一包一包喂（长短不齐，还有奇数个字节的）和一次喂完，出来的字节一模一样。
    func testFeedingInPiecesGivesTheSameBytesAsFeedingAtOnce() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        let input = (0..<4_801).map { _ -> Int16 in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int16(truncatingIfNeeded: state >> 40)
        }
        let whole = Self.pcm(input)
        var once = HalfRateDecimator()
        let expected = once.process(whole)
        XCTAssertEqual(expected.count, 2 * 2_401, "4801 个采样取第 0、2、4…个：2401 个")

        for sizes in [[1], [2], [3], [5, 960, 1, 2_880, 7], [1_919, 1_921], [2_880]] {
            var pieces = HalfRateDecimator()
            var output = Data()
            var offset = 0
            var turn = 0
            while offset < whole.count {
                let size = min(sizes[turn % sizes.count], whole.count - offset)
                output.append(pieces.process(whole.subdata(in: offset..<(offset + size))))
                offset += size
                turn += 1
            }
            XCTAssertEqual(output, expected, "每包 \(sizes) 个字节")
        }
    }

    /// 车机 48 kHz 时一包 2880 字节（30 毫秒）：每包出来 1440 字节（24 kHz 的 30 毫秒）。
    func testACarPacketComesOutAsTheSameDurationAtHalfTheRate() {
        var decimator = HalfRateDecimator()
        for _ in 0..<5 {
            XCTAssertEqual(decimator.process(Data(count: 2_880)).count, 1_440)
        }
        XCTAssertEqual(decimator.process(Data()).count, 0)
    }

    /// 很响的输入不绕回去变成反相的爆音：封在 16 位的范围里。从最高跳到最低的那一下，滤波在跳变两侧各冲过头
    /// 一点（超出 16 位的范围）——封住的话出来的只变一次号；绕回去的话冲过头的那几个采样会变成反相的。
    func testLoudInputIsClippedNotWrapped() {
        let output = halved([Int16](repeating: 32_767, count: 400) + [Int16](repeating: -32_768, count: 400))
        XCTAssertEqual(output.dropFirst(32).prefix(150).min(), 32_767)
        XCTAssertEqual(output.suffix(150).max(), -32_768)
        let settled = Array(output.dropFirst(32))
        let signChanges = zip(settled, settled.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        XCTAssertEqual(signChanges, 1, "只在跳变那里变一次号")
    }
}
