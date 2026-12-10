import CastLinkCore
import XCTest

@testable import EasyConnProtocol

/// L2 健壮性/模糊：对任意字节，解析器永不崩溃、不死循环，只能返回结果或抛 ProtocolError。
final class EasyConnFuzzTests: XCTestCase {

    private func randomData(_ rng: inout SeededGenerator, maxLen: Int) -> Data {
        let n = Int.random(in: 0...maxLen, using: &rng)
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
    }

    /// 业务包增量解析：对任意缓冲反复调用 next，必须终止，且只抛 ProtocolError。
    func testBusinessParserNeverCrashesOrHangs() throws {
        var rng = SeededGenerator()
        for _ in 0..<2000 {
            var buffer = randomData(&rng, maxLen: 80)
            var guardCounter = 0
            loop: while true {
                guardCounter += 1
                XCTAssertLessThan(guardCounter, 10_000, "解析必须终止，不能死循环")
                do {
                    guard (try EasyConnFraming.next(&buffer, business: true)) != nil else { break loop }
                } catch let error as ProtocolError {
                    _ = error
                    break loop
                } catch {
                    return XCTFail("只应抛 ProtocolError，实际 \(error)")
                }
            }
        }
    }

    func testControlParserNeverCrashesOrHangs() throws {
        var rng = SeededGenerator()
        for _ in 0..<2000 {
            var buffer = randomData(&rng, maxLen: 80)
            var guardCounter = 0
            while true {
                guardCounter += 1
                XCTAssertLessThan(guardCounter, 10_000)
                do {
                    guard (try EasyConnFraming.next(&buffer, business: false)) != nil else { break }
                } catch is ProtocolError {
                    break
                } catch {
                    return XCTFail("只应抛 ProtocolError，实际 \(error)")
                }
            }
        }
    }

    /// 视频配置解析：任意长度/内容都只返回配置或抛 ProtocolError。
    func testCaptureParseNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<3000 {
            let body = randomData(&rng, maxLen: 48)
            do {
                _ = try EasyConnCapture.parse(body)
            } catch is ProtocolError {
            } catch {
                XCTFail("只应抛 ProtocolError，实际 \(error)")
            }
        }
    }

    /// 触控解析：任意包都只返回事件或 nil，绝不崩溃。
    func testTouchParseNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<3000 {
            let body = randomData(&rng, maxLen: 20)
            let command = UInt32.random(in: 0...0x50000, using: &rng)
            _ = EasyConnTouch.parse(EasyConnFraming.Packet(command: command, body: body))
        }
    }

    /// 坐标反映射对退化输入（0 尺寸）返回 nil，不除零崩溃。
    func testTouchMappingDegenerate() {
        XCTAssertNil(
            EasyConnTouch.mapToSource(
                x: 1, y: 1, captureWidth: 0, captureHeight: 10, sourceWidth: 10, sourceHeight: 10))
        XCTAssertNil(
            EasyConnTouch.mapToSource(
                x: 1, y: 1, captureWidth: 10, captureHeight: 10, sourceWidth: 0, sourceHeight: 10))
    }
}
