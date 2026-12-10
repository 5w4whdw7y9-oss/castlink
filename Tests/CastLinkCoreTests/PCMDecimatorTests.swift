import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

/// 整数倍降采样（弱网时给画面让码率用）：低通之后再抽取。
final class PCMDecimatorTests: XCTestCase {
    private func chunk(_ samples: [[Int16]], rate: Int, pts: Int64 = 0) -> CapturedAudio {
        // samples[声道][帧]，装成 16 位小端交错。
        let frames = samples[0].count
        var data = Data(capacity: frames * samples.count * 2)
        for frame in 0..<frames {
            for channel in samples {
                let bits = UInt16(bitPattern: channel[frame])
                data.append(UInt8(truncatingIfNeeded: bits))
                data.append(UInt8(truncatingIfNeeded: bits >> 8))
            }
        }
        return CapturedAudio(
            format: .int16(sampleRate: rate, channels: samples.count), ptsNanos: pts, frameCount: frames,
            buffers: [data])
    }

    private func values(_ chunk: PCMChunk?, channel: Int = 0) -> [Int16] {
        guard let chunk else { return [] }
        return stride(from: channel * 2, to: chunk.samples.count, by: 2 * chunk.channels).map {
            Int16(bitPattern: UInt16(chunk.samples[$0]) | UInt16(chunk.samples[$0 + 1]) << 8)
        }
    }

    private func sine(hz: Double, rate: Int, frames: Int, amplitude: Double = 10000) -> [Int16] {
        (0..<frames).map {
            Int16((amplitude * sin(2 * Double.pi * hz * Double($0) / Double(rate))).rounded())
        }
    }

    /// 稳态段（去掉开头滤波器还没填满的那一段和结尾）的峰值。
    private func steadyPeak(_ output: [Int16]) -> Int {
        output.dropFirst(40).dropLast(4).map { abs(Int($0)) }.max() ?? 0
    }

    private func decimate(
        _ input: [Int16], rate: Int, by divisor: Int
    ) throws -> (rate: Int, output: [Int16]) {
        var converter = PCMConverter(output: PCMOutputShape(rateDivisor: divisor))
        let converted = try converter.convert(chunk([input], rate: rate))
        return (converted?.sampleRate ?? 0, values(converted))
    }

    func testTheRateIsDividedAndASteadyLevelIsKept() throws {
        for divisor in [2, 3, 4] {
            let (rate, output) = try decimate([Int16](repeating: 1000, count: 4800), rate: 48000, by: divisor)
            XCTAssertEqual(rate, 48000 / divisor)
            // 向后要多看半个窗（16 × divisor 帧），这半个窗对应的输出要等下一块。
            XCTAssertEqual(output.count, (4800 - 16 * divisor - 1) / divisor + 1, "降到 1/\(divisor)")
            // 开头半个窗是从静音爬上来的；之后必须一直是原来的电平。
            XCTAssertTrue(output.dropFirst(16).allSatisfy { $0 == 1000 }, "降到 1/\(divisor)：直流增益是 1")
            // 第 0 个输出有半个窗落在开头垫的静音里：比一半高（中间那个系数最大），比满电平低。
            XCTAssertEqual(output.first.map { (550...800).contains(Int($0)) }, true, "降到 1/\(divisor)")
        }
    }

    func testSoundBelowTheNewLimitPassesThrough() throws {
        // 48 kHz → 24 kHz：1 kHz 和 9 kHz 都该原样过去。
        for hz in [1000.0, 5000.0, 9000.0] {
            let (_, output) = try decimate(sine(hz: hz, rate: 48000, frames: 9600), rate: 48000, by: 2)
            let peak = steadyPeak(output)
            XCTAssertGreaterThan(peak, 9500, "\(hz) Hz 不该被削弱")
            XCTAssertLessThan(peak, 10100, "\(hz) Hz 不该被放大")
        }
    }

    func testThePassedToneKeepsItsFrequency() throws {
        // 1 kHz 在 24 kHz 下每周期 24 个样本：数过零点。
        let (_, output) = try decimate(sine(hz: 1000, rate: 48000, frames: 48000), rate: 48000, by: 2)
        let steady = Array(output.dropFirst(100).prefix(12000))
        var crossings = 0
        for index in 1..<steady.count where steady[index - 1] < 0 && steady[index] >= 0 { crossings += 1 }
        XCTAssertEqual(crossings, 500, "半秒里 500 个周期")
    }

    func testSoundAboveTheNewLimitIsRemovedInsteadOfFoldingBack() throws {
        // 不滤就抽的话，18 kHz 会折成 6 kHz 的假声音，幅度不变。
        for (divisor, hz) in [(2, 18000.0), (2, 14000.0), (3, 12000.0), (4, 9000.0), (4, 20000.0)] {
            let (_, output) = try decimate(sine(hz: hz, rate: 48000, frames: 9600), rate: 48000, by: divisor)
            XCTAssertLessThan(steadyPeak(output), 100, "降到 1/\(divisor) 时 \(hz) Hz 应压到 1% 以下")
        }
    }

    func testEachChannelIsFilteredOnItsOwn() throws {
        var converter = PCMConverter(output: PCMOutputShape(rateDivisor: 2))
        let left = [Int16](repeating: 1000, count: 2000)
        let right = [Int16](repeating: -2000, count: 2000)
        let converted = try converter.convert(chunk([left, right], rate: 44100))
        XCTAssertEqual(converted?.sampleRate, 22050)
        XCTAssertEqual(converted?.channels, 2)
        XCTAssertTrue(values(converted, channel: 0).dropFirst(16).allSatisfy { $0 == 1000 })
        XCTAssertTrue(values(converted, channel: 1).dropFirst(16).allSatisfy { $0 == -2000 })
    }

    func testOutputLinesUpWithTheInput() throws {
        // 第 480 帧上一个脉冲：降一半之后峰值落在第 240 个输出上。
        var input = [Int16](repeating: 0, count: 2000)
        input[480] = 20000
        let (_, output) = try decimate(input, rate: 48000, by: 2)
        let peak = output.indices.max { abs(Int(output[$0])) < abs(Int(output[$1])) }
        XCTAssertEqual(peak, 240)
    }

    func testAnySplitOfTheInputGivesTheSameOutput() throws {
        let input = sine(hz: 700, rate: 48000, frames: 6000, amplitude: 12000)
        let (_, whole) = try decimate(input, rate: 48000, by: 2)

        var generator = SeededGenerator()
        for _ in 0..<20 {
            var converter = PCMConverter(output: PCMOutputShape(rateDivisor: 2))
            var pieces: [Int16] = []
            var position = 0
            while position < input.count {
                let size = min(input.count - position, Int.random(in: 1...300, using: &generator))
                let piece = Array(input[position..<(position + size)])
                // 这一块第一帧的时间戳照 48 kHz 推算。
                let pts = Int64(position) * 1_000_000_000 / 48000
                if let converted = try converter.convert(chunk([piece], rate: 48000, pts: pts)) {
                    // 这一段输出的第一帧是第几个输出，时间戳就该是它对准的那个输入帧的。
                    let alignedInput = pieces.count * 2
                    XCTAssertEqual(
                        converted.ptsNanos, Int64(alignedInput) * 1_000_000_000 / 48000, accuracy: 1)
                    pieces.append(contentsOf: values(converted))
                }
                position += size
            }
            XCTAssertEqual(pieces, whole)
        }
    }

    func testAChunkTooSmallToProduceAnythingIsNotAnError() throws {
        var converter = PCMConverter(output: PCMOutputShape(rateDivisor: 2))
        // 降一半时要攒够 33 帧才出得来第一个输出。
        XCTAssertNil(try converter.convert(chunk([[Int16](repeating: 500, count: 32)], rate: 48000)))
        let next = try converter.convert(
            chunk([[Int16](repeating: 500, count: 1)], rate: 48000, pts: 666_666))
        XCTAssertEqual(next?.frameCount, 1)
        XCTAssertEqual(next?.ptsNanos, 0, "这个输出对准的是第 0 个输入帧，在上一块里：按这一块的时间戳往回推 32 帧")
    }

    func testARateThatDoesNotDivideIsLeftAlone() throws {
        let input = sine(hz: 440, rate: 32000, frames: 640)
        let (rate, output) = try decimate(input, rate: 32000, by: 3)
        XCTAssertEqual(rate, 32000)
        XCTAssertEqual(output, input, "32000 除不尽 3：原样出，不降")
    }

    func testAFormatChangeStartsOver() throws {
        var converter = PCMConverter(output: PCMOutputShape(rateDivisor: 2))
        _ = try converter.convert(chunk([[Int16](repeating: 9000, count: 1000)], rate: 48000))
        // 换了采样率：上一路攒着的半个窗作废，新的一路从静音爬上来，时间戳从这一块算起。
        let fresh = try converter.convert(
            chunk([[Int16](repeating: 1000, count: 1000)], rate: 44100, pts: 5_000_000))
        XCTAssertEqual(fresh?.sampleRate, 22050)
        XCTAssertEqual(fresh?.ptsNanos, 5_000_000)
        let output = values(fresh)
        XCTAssertEqual(output.first.map { (650...800).contains(Int($0)) }, true, "没有带着上一路 9000 的余音")
        XCTAssertTrue(output.dropFirst(16).allSatisfy { $0 == 1000 })
    }

    func testResetStartsOver() throws {
        var converter = PCMConverter(output: PCMOutputShape(rateDivisor: 2))
        _ = try converter.convert(chunk([[Int16](repeating: 9000, count: 1000)], rate: 48000))
        converter.reset()
        let fresh = try converter.convert(
            chunk([[Int16](repeating: 1000, count: 1000)], rate: 48000, pts: 42))
        XCTAssertEqual(fresh?.ptsNanos, 42)
        XCTAssertEqual(values(fresh).first.map { (650...800).contains(Int($0)) }, true, "从静音爬上来")
    }

    func testLoudInputIsClampedInsteadOfWrappingAround() throws {
        // 满幅的方波（每 40 帧翻一次）过低通会有过冲：过冲要夹在满幅上，不能绕到另一头去。
        let square = (0..<4000).map { ($0 / 40) % 2 == 0 ? Int16.max : Int16.min }
        let (_, output) = try decimate(square, rate: 48000, by: 2)
        for (index, value) in output.enumerated().dropFirst(40) {
            // 翻转之后头几帧是过冲和回摆（幅度一成上下），之后贴着满幅。
            let phase = (index * 2) % 80
            if (8...36).contains(phase) { XCTAssertGreaterThan(value, 30000, "第 \(index) 个输出在高的那半周里") }
            if (48...76).contains(phase) { XCTAssertLessThan(value, -30000, "第 \(index) 个输出在低的那半周里") }
        }
        XCTAssertEqual(output.max(), Int16.max, "过冲被夹在满幅上")
        XCTAssertEqual(output.min(), Int16.min)
    }
}
