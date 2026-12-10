import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 声音的排法转换：系统给什么排法，出来都是 16 位小端交错。
final class PCMConverterTests: XCTestCase {
    /// 一个单声道样本的字节 → 转出来的 16 位值。
    private func convertOne(_ bytes: [UInt8], _ format: PCMFormat) throws -> Int16 {
        var converter = PCMConverter()
        let chunk = CapturedAudio(format: format, ptsNanos: 0, frameCount: 1, buffers: [Data(bytes)])
        let converted = try XCTUnwrap(try converter.convert(chunk))
        XCTAssertEqual(converted.samples.count, 2)
        return Int16(bitPattern: UInt16(converted.samples[0]) | UInt16(converted.samples[1]) << 8)
    }

    private func integer(
        bits: Int, bytes: Int, _ order: PCMFormat.ByteOrder, alignedHigh: Bool = true
    ) -> PCMFormat {
        PCMFormat(
            sampleRate: 48000, channels: 1, kind: .signedInteger, validBits: bits, bytesPerSample: bytes,
            alignedHigh: alignedHigh, byteOrder: order, layout: .interleaved)
    }

    private func float(bits: Int, _ order: PCMFormat.ByteOrder) -> PCMFormat {
        PCMFormat(
            sampleRate: 48000, channels: 1, kind: .float, validBits: bits, bytesPerSample: bits / 8,
            byteOrder: order, layout: .interleaved)
    }

    // MARK: 逐字节的例子（手写的字节，不经合成器）

    func testSixteenBitIntegersInBothByteOrders() throws {
        XCTAssertEqual(try convertOne([0x34, 0x12], integer(bits: 16, bytes: 2, .little)), 0x1234)
        XCTAssertEqual(try convertOne([0x12, 0x34], integer(bits: 16, bytes: 2, .big)), 0x1234)
        XCTAssertEqual(try convertOne([0xFF, 0xFE], integer(bits: 16, bytes: 2, .big)), -2)
        XCTAssertEqual(try convertOne([0x00, 0x80], integer(bits: 16, bytes: 2, .little)), -32768)
        XCTAssertEqual(try convertOne([0x7F, 0xFF], integer(bits: 16, bytes: 2, .big)), 32767)
    }

    func testTwentyFourBitIntegersKeepTheTopSixteenBits() throws {
        // 0x123456：装 3 字节。
        XCTAssertEqual(try convertOne([0x56, 0x34, 0x12], integer(bits: 24, bytes: 3, .little)), 0x1234)
        XCTAssertEqual(try convertOne([0x12, 0x34, 0x56], integer(bits: 24, bytes: 3, .big)), 0x1234)
        XCTAssertEqual(try convertOne([0x00, 0x00, 0x80], integer(bits: 24, bytes: 3, .little)), -32768)
        XCTAssertEqual(try convertOne([0xFF, 0xFF, 0xFF], integer(bits: 24, bytes: 3, .little)), -1)
    }

    func testTwentyFourBitsInFourBytesHonoursTheAlignment() throws {
        // 靠高位：0x12345600。
        XCTAssertEqual(
            try convertOne(
                [0x00, 0x56, 0x34, 0x12], integer(bits: 24, bytes: 4, .little, alignedHigh: true)),
            0x1234)
        // 靠低位：0x00123456。
        XCTAssertEqual(
            try convertOne(
                [0x56, 0x34, 0x12, 0x00], integer(bits: 24, bytes: 4, .little, alignedHigh: false)),
            0x1234)
        XCTAssertEqual(
            try convertOne([0x00, 0x12, 0x34, 0x56], integer(bits: 24, bytes: 4, .big, alignedHigh: false)),
            0x1234)
        // 靠低位的负数：0xFF800000 = −8388608，是 24 位能表示的最小值。
        XCTAssertEqual(
            try convertOne(
                [0x00, 0x00, 0x80, 0xFF], integer(bits: 24, bytes: 4, .little, alignedHigh: false)),
            -32768)
        // 靠低位时高位上的内容不可信：同样的 24 位，高字节是乱的，结果不变。
        XCTAssertEqual(
            try convertOne(
                [0x56, 0x34, 0x12, 0xAB], integer(bits: 24, bytes: 4, .little, alignedHigh: false)),
            0x1234)
        // 同一组字节按「靠高位」去读，是另一个数：对齐方式确实起作用。
        XCTAssertEqual(
            try convertOne(
                [0x56, 0x34, 0x12, 0x00], integer(bits: 24, bytes: 4, .little, alignedHigh: true)),
            0x0012)
    }

    func testThirtyTwoBitIntegers() throws {
        XCTAssertEqual(
            try convertOne([0x78, 0x56, 0x34, 0x12], integer(bits: 32, bytes: 4, .little)), 0x1234)
        XCTAssertEqual(try convertOne([0x12, 0x34, 0x56, 0x78], integer(bits: 32, bytes: 4, .big)), 0x1234)
        XCTAssertEqual(
            try convertOne([0x00, 0x00, 0x00, 0x80], integer(bits: 32, bytes: 4, .little)), -32768)
    }

    func testFloatsAreClampedAndRounded() throws {
        func value(_ float: Float, _ order: PCMFormat.ByteOrder = .little) throws -> Int16 {
            let bits = float.bitPattern
            let little = (0..<4).map { UInt8(truncatingIfNeeded: bits >> (8 * UInt32($0))) }
            return try convertOne(order == .little ? little : little.reversed(), self.float(bits: 32, order))
        }
        // 0.5 的字节手写一遍，两种字节序。
        XCTAssertEqual(try convertOne([0x00, 0x00, 0x00, 0x3F], float(bits: 32, .little)), 16384)
        XCTAssertEqual(try convertOne([0x3F, 0x00, 0x00, 0x00], float(bits: 32, .big)), 16384)
        XCTAssertEqual(try value(0), 0)
        XCTAssertEqual(try value(1), 32767)
        XCTAssertEqual(try value(-1), -32767)
        XCTAssertEqual(try value(1.5), 32767, "超出满幅的夹住")
        XCTAssertEqual(try value(-7), -32767)
        XCTAssertEqual(try value(.infinity), 32767)
        XCTAssertEqual(try value(-.infinity), -32767)
        XCTAssertEqual(try value(.nan), 0, "不是数的当作静音")
        XCTAssertEqual(try value(1e-9), 0)
        XCTAssertEqual(try value(-0.5, .big), -16384)
        XCTAssertEqual(try value(Float(100) / 32767), 100)
    }

    func testSixtyFourBitFloats() throws {
        // 0.25 = 0x3FD0000000000000。
        XCTAssertEqual(try convertOne([0, 0, 0, 0, 0, 0, 0xD0, 0x3F], float(bits: 64, .little)), 8192)
        XCTAssertEqual(try convertOne([0x3F, 0xD0, 0, 0, 0, 0, 0, 0], float(bits: 64, .big)), 8192)
    }

    // MARK: 同一段声音的各种排法

    private static let layouts: [(name: String, format: @Sendable (Int) -> PCMFormat)] = {
        var all: [(String, @Sendable (Int) -> PCMFormat)] = []
        for order in [PCMFormat.ByteOrder.little, .big] {
            for layout in [PCMFormat.Layout.interleaved, .planar] {
                let integers: [(Int, Int, Bool)] = [
                    (16, 2, true), (24, 3, true), (24, 4, true), (24, 4, false), (32, 4, true),
                ]
                for (bits, bytes, high) in integers {
                    all.append(
                        (
                            "整数 \(bits) 位装 \(bytes) 字节 \(high ? "靠高" : "靠低") \(order) \(layout)",
                            { channels in
                                PCMFormat(
                                    sampleRate: 44100, channels: channels, kind: .signedInteger,
                                    validBits: bits,
                                    bytesPerSample: bytes, alignedHigh: high, byteOrder: order, layout: layout
                                )
                            }
                        ))
                }
                for bits in [32, 64] {
                    all.append(
                        (
                            "浮点 \(bits) 位 \(order) \(layout)",
                            { channels in
                                PCMFormat(
                                    sampleRate: 44100, channels: channels, kind: .float, validBits: bits,
                                    bytesPerSample: bits / 8, byteOrder: order, layout: layout)
                            }
                        ))
                }
            }
        }
        return all
    }()

    func testEveryLayoutOfTheSameSoundConvertsToTheSameBytes() throws {
        XCTAssertEqual(Self.layouts.count, 28)
        // 300 帧起、共 1000 帧：样本值走过正负两端。
        for channels in [1, 2] {
            let expected = SyntheticAudioCapture.expectedPCM(
                firstFrame: 300, frames: 1000, channels: channels)
            for layout in Self.layouts {
                var converter = PCMConverter()
                let chunk = SyntheticAudioCapture.chunk(
                    firstFrame: 300, frames: 1000, ptsNanos: 77, format: layout.format(channels))
                let converted = try XCTUnwrap(try converter.convert(chunk), layout.name)
                XCTAssertEqual(converted.samples, expected, "\(layout.name)，\(channels) 声道")
                XCTAssertEqual(converted.sampleRate, 44100)
                XCTAssertEqual(converted.channels, channels)
                XCTAssertEqual(converted.frameCount, 1000)
                XCTAssertEqual(converted.ptsNanos, 77, "时间戳原样带着")
            }
        }
    }

    func testTheSyntheticSoundCoversBothEndsOfTheRange() {
        let values = (0..<1000).map { SyntheticAudioCapture.sample(frame: 300 + $0, channel: 0) }
        XCTAssertLessThan(values.min() ?? 0, -30000)
        XCTAssertGreaterThan(values.max() ?? 0, 30000)
        XCTAssertNotEqual(
            SyntheticAudioCapture.sample(frame: 5, channel: 0),
            SyntheticAudioCapture.sample(frame: 5, channel: 1),
            "两个声道的值不同，装错声道看得出来")
    }

    // MARK: 声道

    func testMoreThanTwoChannelsKeepsTheFirstTwo() throws {
        let expected = SyntheticAudioCapture.expectedPCM(firstFrame: 0, frames: 200, channels: 2)
        for layout in [PCMFormat.Layout.interleaved, .planar] {
            var converter = PCMConverter()
            let format = PCMFormat.int16(sampleRate: 48000, channels: 6, byteOrder: .big, layout: layout)
            let chunk = SyntheticAudioCapture.chunk(firstFrame: 0, frames: 200, ptsNanos: 0, format: format)
            let converted = try XCTUnwrap(try converter.convert(chunk))
            XCTAssertEqual(converted.channels, 2)
            XCTAssertEqual(converted.samples, expected, "\(layout)")
        }
    }

    private func stereoChunk(_ frames: [(Int16, Int16)]) -> CapturedAudio {
        var data = Data()
        for (left, right) in frames {
            for value in [left, right] {
                let bits = UInt16(bitPattern: value)
                data.append(UInt8(truncatingIfNeeded: bits))
                data.append(UInt8(truncatingIfNeeded: bits >> 8))
            }
        }
        return CapturedAudio(
            format: .int16(sampleRate: 48000, channels: 2), ptsNanos: 0, frameCount: frames.count,
            buffers: [data])
    }

    private func values(_ chunk: PCMChunk) -> [Int16] {
        stride(from: 0, to: chunk.samples.count, by: 2).map {
            Int16(bitPattern: UInt16(chunk.samples[$0]) | UInt16(chunk.samples[$0 + 1]) << 8)
        }
    }

    func testDownmixToMonoAveragesLeftAndRight() throws {
        var converter = PCMConverter(output: PCMOutputShape(channels: 1))
        let chunk = stereoChunk([
            (100, 200), (100, 201), (-3, 0), (32767, 32767), (-32768, -32768), (32767, -32768), (7, 7),
        ])
        let mono = try XCTUnwrap(try converter.convert(chunk))
        XCTAssertEqual(mono.channels, 1)
        XCTAssertEqual(values(mono), [150, 150, -2, 32767, -32768, -1, 7], "和为奇数时向下取整；两端不溢出")
    }

    func testMonoInputStaysMonoWhenOneChannelIsWanted() throws {
        var converter = PCMConverter(output: PCMOutputShape(channels: 1))
        let chunk = SyntheticAudioCapture.chunk(
            firstFrame: 0, frames: 50, ptsNanos: 0, format: .int16(sampleRate: 16000, channels: 1))
        let converted = try XCTUnwrap(try converter.convert(chunk))
        XCTAssertEqual(
            converted.samples, SyntheticAudioCapture.expectedPCM(firstFrame: 0, frames: 50, channels: 1))
    }

    func testMonoToStereoPutsTheSameSoundOnBothSides() throws {
        var converter = PCMConverter(output: PCMOutputShape(channels: 2))
        let chunk = SyntheticAudioCapture.chunk(
            firstFrame: 10, frames: 4, ptsNanos: 0, format: .int16(sampleRate: 16000, channels: 1))
        let stereo = try XCTUnwrap(try converter.convert(chunk))
        XCTAssertEqual(stereo.channels, 2)
        let mono = (10..<14).map { SyntheticAudioCapture.sample(frame: $0, channel: 0) }
        XCTAssertEqual(values(stereo), mono.flatMap { [$0, $0] })
    }

    func testTheOutputShapeIsKeptWithinWhatReceiversTake() {
        XCTAssertEqual(PCMOutputShape(channels: 0).channels, 1)
        XCTAssertEqual(PCMOutputShape(channels: 6).channels, 2)
        XCTAssertNil(PCMOutputShape().channels)
        XCTAssertEqual(PCMOutputShape(rateDivisor: 0).rateDivisor, 1)
        XCTAssertEqual(PCMOutputShape(rateDivisor: 9).rateDivisor, 4)
        XCTAssertEqual(PCMOutputShape.asCaptured, PCMOutputShape(channels: nil, rateDivisor: 1))
    }

    // MARK: 不收的块

    func testInconsistentChunksAreRejectedNotGuessed() {
        var converter = PCMConverter()
        let stereo = PCMFormat.int16(sampleRate: 44100, channels: 2)
        let planar = PCMFormat.float32(sampleRate: 48000, channels: 2)
        let bad: [(String, CapturedAudio)] = [
            (
                "字节数比帧数少",
                CapturedAudio(format: stereo, ptsNanos: 0, frameCount: 10, buffers: [Data(count: 39)])
            ),
            (
                "字节数比帧数多",
                CapturedAudio(format: stereo, ptsNanos: 0, frameCount: 10, buffers: [Data(count: 44)])
            ),
            ("帧数为零", CapturedAudio(format: stereo, ptsNanos: 0, frameCount: 0, buffers: [Data()])),
            (
                "交错却给了两段",
                CapturedAudio(format: stereo, ptsNanos: 0, frameCount: 1, buffers: [Data(count: 4), Data()])
            ),
            (
                "每声道一段却只给一段",
                CapturedAudio(format: planar, ptsNanos: 0, frameCount: 4, buffers: [Data(count: 16)])
            ),
            (
                "两段不等长",
                CapturedAudio(
                    format: planar, ptsNanos: 0, frameCount: 4, buffers: [Data(count: 16), Data(count: 12)])
            ),
            (
                "采样率为零",
                CapturedAudio(
                    format: .int16(sampleRate: 0, channels: 1), ptsNanos: 0, frameCount: 1,
                    buffers: [Data(count: 2)])
            ),
        ]
        for (name, chunk) in bad {
            XCTAssertNotNil(chunk.inconsistency, name)
            XCTAssertThrowsError(try converter.convert(chunk), name) { error in
                guard case PCMConverter.Rejection.inconsistent = error else {
                    return XCTFail("\(name)：应当报「自相矛盾」，实际 \(error)")
                }
            }
        }
    }

    func testUnsupportedLayoutsAreRejectedWithAReason() {
        func format(_ kind: PCMFormat.SampleKind, bits: Int, bytes: Int) -> PCMFormat {
            PCMFormat(
                sampleRate: 44100, channels: 1, kind: kind, validBits: bits, bytesPerSample: bytes,
                byteOrder: .little, layout: .interleaved)
        }
        let unsupported: [(String, PCMFormat)] = [
            ("8 位整数", format(.signedInteger, bits: 8, bytes: 1)),
            ("12 位装 2 字节", format(.signedInteger, bits: 12, bytes: 2)),
            ("有效位数比容器还多", format(.signedInteger, bits: 24, bytes: 2)),
            ("8 字节整数", format(.signedInteger, bits: 64, bytes: 8)),
            ("16 位浮点", format(.float, bits: 16, bytes: 2)),
            ("32 位浮点装 8 字节", format(.float, bits: 32, bytes: 8)),
        ]
        var converter = PCMConverter()
        for (name, format) in unsupported {
            XCTAssertNotNil(PCMConverter.unsupportedReason(format), name)
            let chunk = CapturedAudio(
                format: format, ptsNanos: 0, frameCount: 1, buffers: [Data(count: format.bytesPerSample)])
            XCTAssertNil(chunk.inconsistency, "\(name)：这一块本身对得上，只是排法不认")
            XCTAssertThrowsError(try converter.convert(chunk), name) { error in
                guard case PCMConverter.Rejection.unsupported = error else {
                    return XCTFail("\(name)：应当报「不认」，实际 \(error)")
                }
            }
        }
        for layout in Self.layouts {
            XCTAssertNil(PCMConverter.unsupportedReason(layout.format(2)), layout.name)
        }
    }

    func testARejectedChunkDoesNotDisturbTheNextOne() throws {
        var converter = PCMConverter()
        let format = PCMFormat.int16(sampleRate: 44100, channels: 2, byteOrder: .big)
        XCTAssertThrowsError(
            try converter.convert(
                CapturedAudio(format: format, ptsNanos: 0, frameCount: 3, buffers: [Data(count: 5)])))
        let good = SyntheticAudioCapture.chunk(firstFrame: 0, frames: 30, ptsNanos: 9, format: format)
        XCTAssertEqual(
            try converter.convert(good)?.samples,
            SyntheticAudioCapture.expectedPCM(firstFrame: 0, frames: 30, channels: 2))
    }

    // MARK: 合成器自己的装法（它是别的用例的尺子）

    func testTheSyntheticEncoderPacksSamplesAsDocumented() {
        func bytes(_ value: Int16, _ format: PCMFormat) -> [UInt8] {
            SyntheticAudioCapture.bytes(of: value, format: format)
        }
        XCTAssertEqual(bytes(0x1234, integer(bits: 16, bytes: 2, .big)), [0x12, 0x34])
        XCTAssertEqual(bytes(0x1234, integer(bits: 16, bytes: 2, .little)), [0x34, 0x12])
        XCTAssertEqual(bytes(0x1234, integer(bits: 24, bytes: 3, .big)), [0x12, 0x34, 0x00])
        XCTAssertEqual(
            bytes(0x1234, integer(bits: 24, bytes: 4, .big, alignedHigh: true)), [0x12, 0x34, 0x00, 0x00])
        XCTAssertEqual(
            bytes(0x1234, integer(bits: 24, bytes: 4, .big, alignedHigh: false)), [0x00, 0x12, 0x34, 0x00])
        XCTAssertEqual(
            bytes(-1, integer(bits: 24, bytes: 4, .little, alignedHigh: false)), [0x00, 0xFF, 0xFF, 0xFF],
            "靠低位时高位做符号扩展")
        XCTAssertEqual(bytes(0x1234, integer(bits: 32, bytes: 4, .little)), [0x00, 0x00, 0x34, 0x12])
        XCTAssertEqual(bytes(32767, float(bits: 32, .little)), [0x00, 0x00, 0x80, 0x3F], "满幅是 1.0")
        XCTAssertEqual(bytes(-32767, float(bits: 32, .big)), [0xBF, 0x80, 0x00, 0x00])
        XCTAssertEqual(bytes(32767, float(bits: 64, .big)), [0x3F, 0xF0, 0, 0, 0, 0, 0, 0])
    }
}
