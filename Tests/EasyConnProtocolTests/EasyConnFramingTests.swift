import CastLinkCore
import XCTest

@testable import EasyConnProtocol

final class EasyConnFramingTests: XCTestCase {

    /// 少分配的 business/control 构造必须与朴素 `+` 拼接逐字节一致（含空体、大体、各种 extra）。
    func testBuildersMatchNaiveConcat() {
        func le(_ value: UInt32, _ count: Int) -> Data {
            Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        func naiveBusiness(_ command: UInt32, _ body: Data, _ extra: UInt32) -> Data {
            let size = UInt32(body.count + 16)
            return le(command, 4) + le(size, 4) + le(command ^ size, 4) + le(extra, 4) + body
        }
        func naiveControl(_ command: UInt32, _ body: Data) -> Data {
            le(command, 2) + le(UInt32(body.count), 2) + le(0, 4) + body
        }
        let bodies = [Data(), Data([1]), Data(repeating: 0xAB, count: 4096)]
        let commands: [UInt32] = [0, 0x10350, 0x7000_0000, 0xFFFF_FFFF, 0x72]
        for body in bodies {
            for command in commands {
                for extra: UInt32 in [0, 7, 0xDEAD_BEEF] {
                    XCTAssertEqual(
                        EasyConnFraming.business(command, body, extra: extra),
                        naiveBusiness(command, body, extra))
                }
                XCTAssertEqual(
                    EasyConnFraming.control(command, body), naiveControl(command, body))
            }
        }
        // le 各宽度一致。
        for count in 1...4 {
            XCTAssertEqual(EasyConnFraming.le(0x1234_5678, count), le(0x1234_5678, count))
        }
    }

    func testBusinessRoundTrip() throws {
        let body = Data([1, 2, 3, 4, 5])
        var buffer = EasyConnFraming.business(0x10350, body, extra: 7)
        let packet = try XCTUnwrap(try EasyConnFraming.next(&buffer, business: true))
        XCTAssertEqual(packet.command, 0x10350)
        XCTAssertEqual(packet.body, body)
        XCTAssertEqual(packet.extra, 7)
        XCTAssertTrue(buffer.isEmpty, "完整消费后缓冲应为空")
    }

    func testControlRoundTrip() throws {
        let body = Data([0xAA, 0xBB])
        var buffer = EasyConnFraming.control(0x0010, body)
        let packet = try XCTUnwrap(try EasyConnFraming.next(&buffer, business: false))
        XCTAssertEqual(packet.command, 0x0010)
        XCTAssertEqual(packet.body, body)
    }

    /// 控制包头的后 4 字节车机会写东西（0x70、0x72 里是手机报的 token），不能因为它不是 0 就判坏包：
    /// 原样带在 `extra` 里。
    func testControlHeaderTrailingWordIsCarriedNotRejected() throws {
        var buffer = EasyConnFraming.control(0x0072)
        buffer[buffer.startIndex + 4] = 0x78
        buffer[buffer.startIndex + 5] = 0x56
        buffer[buffer.startIndex + 6] = 0x34
        buffer[buffer.startIndex + 7] = 0x12
        let packet = try XCTUnwrap(try EasyConnFraming.next(&buffer, business: false))
        XCTAssertEqual(packet.command, 0x0072)
        XCTAssertEqual(packet.extra, 0x1234_5678)
        XCTAssertTrue(packet.body.isEmpty)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testBusinessHeaderChecksumRejected() {
        var buffer = EasyConnFraming.business(0x10350, Data([9]))
        // 破坏校验字段（偏移 8..12）
        buffer[buffer.startIndex + 8] ^= 0xFF
        XCTAssertThrowsError(try EasyConnFraming.next(&buffer, business: true))
    }

    func testPartialBufferReturnsNil() throws {
        let full = EasyConnFraming.business(0x10350, Data([1, 2, 3]))
        var half = Data(full.prefix(full.count - 2))
        XCTAssertNil(try EasyConnFraming.next(&half, business: true), "半包应返回 nil、不消费")
        XCTAssertEqual(half.count, full.count - 2)
    }

    func testTwoPacketsBackToBack() throws {
        var buffer =
            EasyConnFraming.business(0x1, Data([1]))
            + EasyConnFraming.business(0x2, Data([2, 2]))
        let p1 = try XCTUnwrap(try EasyConnFraming.next(&buffer, business: true))
        let p2 = try XCTUnwrap(try EasyConnFraming.next(&buffer, business: true))
        XCTAssertEqual(p1.command, 0x1)
        XCTAssertEqual(p2.command, 0x2)
        XCTAssertEqual(p2.body, Data([2, 2]))
        XCTAssertNil(try EasyConnFraming.next(&buffer, business: true))
    }

    func testTouchParse() {
        // eventType=0(down) x=100 y=200 slot=0 keyCode=0
        var body = Data()
        body += EasyConnFraming.le(0, 2)
        body += EasyConnFraming.le(100, 2)
        body += EasyConnFraming.le(200, 2)
        body += EasyConnFraming.le(0, 2)
        body += EasyConnFraming.le(0, 2)
        let packet = EasyConnFraming.Packet(command: EasyConnTouch.command, body: body)
        let event = EasyConnTouch.parse(packet)
        XCTAssertEqual(event, EasyConnTouch.Event(phase: .down, x: 100, y: 200, slot: 0))
    }

    func testTouchRejectsKey() {
        var body = Data()
        body += EasyConnFraming.le(0, 2)
        body += EasyConnFraming.le(1, 2)
        body += EasyConnFraming.le(1, 2)
        body += EasyConnFraming.le(0, 2)
        body += EasyConnFraming.le(4224, 2)  // keyCode != 0（返回键）
        let packet = EasyConnFraming.Packet(command: EasyConnTouch.command, body: body)
        XCTAssertNil(EasyConnTouch.parse(packet))
    }

    func testTouchLetterboxMapping() throws {
        // 车机 2016×756 承载 1920×1080 源，居中等比缩放
        let mapped = EasyConnTouch.mapToSource(
            x: 1008, y: 378,
            captureWidth: 2016, captureHeight: 756,
            sourceWidth: 1920, sourceHeight: 1080
        )
        let point = try XCTUnwrap(mapped)
        // scale=0.7, originX=336, originY=0 → 车机中心(1008,378) 映射到源中心(960,540)
        XCTAssertEqual(point.x, 960)
        XCTAssertEqual(point.y, 540)
    }

    /// 手工按偏移摆出 32 字节视频配置（不经 `encode`，独立于被测实现）：
    /// width@0 height@2 fps@4 encoder@8 supportCodec@12 quality@20
    /// capMode@24 touchMode@25 orientation@26 extflag@29。
    private func captureBody(
        width: UInt32 = 2016, height: UInt32 = 756, fps: UInt32 = 0, quality: UInt32 = 0x40_0000,
        encoder: UInt32 = 2, capMode: UInt32 = 0, touchMode: UInt32 = 1,
        orientation: UInt32 = 0, trailing: Int = 0
    ) -> Data {
        var body = Data(count: 32 + trailing)
        func put(_ v: UInt32, _ off: Int, _ n: Int) {
            let bytes = EasyConnFraming.le(v, n)
            for i in 0..<n { body[body.startIndex + off + i] = bytes[bytes.startIndex + i] }
        }
        put(width, 0, 2)
        put(height, 2, 2)
        put(fps, 4, 4)
        put(encoder, 8, 4)
        put(encoder, 12, 4)
        put(quality, 20, 4)
        put(capMode, 24, 1)
        put(touchMode, 25, 1)
        put(orientation, 26, 1)
        return body
    }

    func testCaptureRejectsOnlyWhatMakesTheSessionImpossible() throws {
        XCTAssertThrowsError(try EasyConnCapture.parse(Data(count: 16)))  // 长度不足 32
        XCTAssertThrowsError(try EasyConnCapture.parse(captureBody(width: 8)))  // 尺寸过小
        XCTAssertThrowsError(try EasyConnCapture.parse(captureBody(encoder: 1)))  // 非 H.264

        // 帧率/码率/采集偏好/方向都是提示：不认识的取值照样完成协商，不能因此放弃连接。
        XCTAssertEqual(try EasyConnCapture.parse(captureBody(fps: 240)).fps, 240)
        XCTAssertEqual(
            try EasyConnCapture.parse(captureBody(quality: 50_000_000)).quality, 50_000_000)
        XCTAssertEqual(try EasyConnCapture.parse(captureBody(capMode: 0x10)).capScreenMode, 0x10)
        XCTAssertEqual(try EasyConnCapture.parse(captureBody(orientation: 9)).orientation, 9)
    }

    /// 宽屏车机配置：fps 字段是 0（按需拉帧），偏移 20 是 4 Mbps 的码率提示。
    /// 把偏移 20 当帧率、再按「帧率 ≤ 120」校验，就会拒掉真车的配置、协商永远完不成。
    func testCaptureParsesRealCarConfig() throws {
        let config = try EasyConnCapture.parse(
            captureBody(width: 1908, height: 672, fps: 0, quality: 0x40_0000, touchMode: 1))
        XCTAssertEqual(config.width, 1908)
        XCTAssertEqual(config.height, 672)
        XCTAssertEqual(config.fps, 0, "0 = 按需拉帧")
        XCTAssertEqual(config.quality, 4_194_304, "码率提示（bit/s）")
        XCTAssertEqual(config.encoder, 2)
        XCTAssertEqual(config.touchMode, 1)
    }

    func testCaptureParsesExplicitFrameRate() throws {
        let config = try EasyConnCapture.parse(captureBody(width: 1024, height: 600, fps: 30))
        XCTAssertEqual(config.fps, 30)
    }

    func testCaptureEncodeMatchesCarLayout() throws {
        let config = EasyConnCapture.Config(
            width: 1908, height: 672, fps: 0, encoder: 2, quality: 0x40_0000, capScreenMode: 2,
            touchMode: 1, orientation: 1, supportExtendedProtocol: 0)
        XCTAssertEqual(
            EasyConnCapture.encode(config),
            captureBody(
                width: 1908, height: 672, fps: 0, quality: 0x40_0000, capMode: 2, touchMode: 1,
                orientation: 1))
        XCTAssertEqual(try EasyConnCapture.parse(EasyConnCapture.encode(config)), config)
    }

    func testCaptureAllowsTrailingHUID() throws {
        // 32 字节结构后跟一段 HUID，应能解析（只取前 32）。
        let config = try EasyConnCapture.parse(captureBody(trailing: 40))
        XCTAssertEqual(config.quality, 0x40_0000)
    }

    func testCaptureReplyExtendedProtocol() throws {
        var body = captureBody()
        body[body.startIndex + 29] = 1  // supportExtendedProtocol != 0
        let config = try EasyConnCapture.parse(body)
        let reply = EasyConnCapture.reply(config, width: 1920, height: 720)
        XCTAssertEqual(reply.count, 9, "有扩展位时回复追加一个 0")
        XCTAssertEqual(reply.last, 0)
    }

    func testCaptureParseAndReply() throws {
        let config = try EasyConnCapture.parse(captureBody(width: 2016, height: 756))
        XCTAssertEqual(config.width, 2016)
        XCTAssertEqual(config.height, 756)
        XCTAssertEqual(config.encoder, 2)
        let reply = EasyConnCapture.reply(config, width: 2016, height: 752)
        XCTAssertEqual(reply.count, 8)  // encoder(4)+w(2)+h(2)，无扩展
        // 应答的 body[4..6) / body[6..8) 为协商后的码流宽高。
        XCTAssertEqual(EasyConnFraming.readLE(reply, 4, 2), 2016)
        XCTAssertEqual(EasyConnFraming.readLE(reply, 6, 2), 752)
    }
}
