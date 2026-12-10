import CastLinkCore
import Foundation
import XCTest

/// 采样率翻倍（补一个、再低通）：原来的声音一样响，多出来的那一份倒影压掉，一包一包喂和一次喂完一样。
final class DoubleRateInterpolatorTests: XCTestCase {
    private static let inputRate = 16_000.0
    private static let outputRate = 32_000.0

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

    private static func tone(_ hertz: Double, amplitude: Double = 10_000, count: Int = 3_200) -> [Int16] {
        (0..<count).map { Int16((amplitude * sin(2 * Double.pi * hertz * Double($0) / inputRate)).rounded()) }
    }

    /// 稳下来之后（丢掉开头滤波还没填满的那一段）这个频率上有多响（幅度）：和这个频率的正弦、余弦各对一遍。
    private static func amplitude(of hertz: Double, in samples: [Int16]) -> Double {
        let settled = Array(samples.dropFirst(64))
        var (inPhase, quadrature) = (0.0, 0.0)
        for (index, value) in settled.enumerated() {
            let angle = 2 * Double.pi * hertz * Double(index) / outputRate
            inPhase += Double(value) * sin(angle)
            quadrature += Double(value) * cos(angle)
        }
        return 2 * (inPhase * inPhase + quadrature * quadrature).squareRoot() / Double(settled.count)
    }

    private func doubled(_ input: [Int16]) -> [Int16] {
        var interpolator = DoubleRateInterpolator()
        return Self.samples(interpolator.process(Self.pcm(input)))
    }

    func testAConstantLevelComesOutUnchangedAtTwiceTheCount() {
        let output = doubled([Int16](repeating: 1_000, count: 1_000))
        XCTAssertEqual(output.count, 2_000, "每个采样出两个")
        for value in output.dropFirst(64) {
            XCTAssertEqual(Int(value), 1_000, accuracy: 1, "恒定的输入出来还是那个值")
        }
    }

    /// 语音的主要频段原样通过：一样的频率、一样响。
    func testSpeechFrequenciesComeOutAsLoud() {
        for hertz in [300.0, 1_000, 3_400, 5_000] {
            let heard = Self.amplitude(of: hertz, in: doubled(Self.tone(hertz)))
            XCTAssertEqual(heard, 10_000, accuracy: 300, "\(Int(hertz)) Hz 应当一样响，实际幅度 \(heard)")
        }
    }

    /// 补出来的采样不能凭空多出声音：16 kHz 录的 f，光补零的话会在 16 kHz − f 上又响一次。压到千分之一以下。
    func testTheMirrorImageAboveTheInputBandIsRemoved() {
        for hertz in [300.0, 1_000, 3_400, 5_000, 7_000] {
            let image = Self.amplitude(of: Self.inputRate - hertz, in: doubled(Self.tone(hertz)))
            XCTAssertLessThan(
                image, 10, "\(Int(hertz)) Hz 的倒影（\(Int(Self.inputRate - hertz)) Hz）应当压掉，实际幅度 \(image)")
        }
    }

    /// 输出比输入晚 31 个输出采样，别的不变：一个慢慢变的波形，出来的每个采样都落在原来的曲线上。
    func testTheOutputFollowsTheInputCurveThirtyOneSamplesLate() {
        let output = doubled(Self.tone(500))
        for (index, value) in output.enumerated().dropFirst(64) {
            let expected = 10_000 * sin(2 * Double.pi * 500 * (Double(index) - 31) / Self.outputRate)
            XCTAssertEqual(Double(value), expected, accuracy: 60, "第 \(index) 个采样")
        }
    }

    /// 一包一包喂（长短不齐，还有奇数个字节的）和一次喂完，出来的字节一模一样。
    func testFeedingInPiecesGivesTheSameBytesAsFeedingAtOnce() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        let input = (0..<2_401).map { _ -> Int16 in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int16(truncatingIfNeeded: state >> 40)
        }
        let whole = Self.pcm(input)
        var once = DoubleRateInterpolator()
        let expected = once.process(whole)
        XCTAssertEqual(expected.count, 4 * 2_401)

        for sizes in [[1], [2], [3], [5, 960, 1, 2_880, 7], [959, 961], [960]] {
            var pieces = DoubleRateInterpolator()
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

    /// 车机 16 kHz 时一包 960 字节（30 毫秒）：每包出来 1920 字节（32 kHz 的 30 毫秒）。
    func testACarPacketComesOutAsTheSameDurationAtTwiceTheRate() {
        var interpolator = DoubleRateInterpolator()
        for _ in 0..<5 {
            XCTAssertEqual(interpolator.process(Data(count: 960)).count, 1_920)
        }
        XCTAssertEqual(interpolator.process(Data()).count, 0)
    }

    /// 很响的输入不绕回去变成反相的爆音：从最高跳到最低，出来的只变一次号。
    func testLoudInputIsClippedNotWrapped() {
        let output = doubled([Int16](repeating: 32_767, count: 200) + [Int16](repeating: -32_768, count: 200))
        let settled = Array(output.dropFirst(64))
        let signChanges = zip(settled, settled.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        XCTAssertEqual(signChanges, 1, "只在跳变那里变一次号")
        XCTAssertEqual(settled.max(), 32_767)
        XCTAssertEqual(settled.min(), -32_768)
    }
}
