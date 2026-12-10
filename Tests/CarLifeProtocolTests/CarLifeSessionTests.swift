import BigInteger
import CastLinkCore
import Foundation
import XCTest

@testable import CarLifeProtocol

/// CarLife 会话状态机：以车机视角在消息层驱动完整时序。
final class CarLifeSessionTests: XCTestCase {
    private let sps = Data([0x67, 0x42, 0x00, 0x1F])
    private let pps = Data([0x68, 0xCE, 0x3C])
    private let idr = Data([0x65, 0x88, 0x01])
    private let delta = Data([0x41, 0x9A, 0x02])

    private nonisolated static func fixedRandom(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(($0 % 254) + 1) })
    }

    private func makeSession() -> CarLifeSession {
        CarLifeSession(width: 1280, height: 720, maxFPS: 30, random: Self.fixedRandom)
    }

    private func sends(_ outputs: [CarLifeSession.Output]) -> [CarLifeMessage] {
        outputs.compactMap {
            if case .send(let message) = $0 { return message }
            return nil
        }
    }
    private func events(_ outputs: [CarLifeSession.Output]) -> [CarLifeSession.Event] {
        outputs.compactMap {
            if case .event(let event) = $0 { return event }
            return nil
        }
    }

    /// 跑到认证通过（4.x 车机）。
    private func authenticate(_ session: CarLifeSession) throws {
        let version = try session.receive(
            CarLifeMessage(
                channel: 1, id: 98305, payload: CarLifeProtoWriter().number(1, 4).data))
        XCTAssertEqual(sends(version).first?.id, 65538)
        let device = try session.receive(CarLifeMessage(channel: 1, id: 98307))
        XCTAssertEqual(sends(device).first?.id, 65540)
        let challenge = try session.receive(
            CarLifeMessage(
                channel: 1, id: 98376,
                payload: CarLifeProtoWriter().text(1, "2.0;abc123").data))
        let answer = try CarLifeProto(parsing: sends(challenge)[0].payload).text(1)
        XCTAssertEqual(answer, "bc149261d3348126f9406aab4eb0c8eb", "MD5 应答（python hashlib 独立核对）")
        let accepted = try session.receive(
            CarLifeMessage(channel: 1, id: 98378, payload: CarLifeProtoWriter().number(1, 1).data))
        XCTAssertEqual(sends(accepted).first?.id, 65611)
        let done = try session.receive(CarLifeMessage(channel: 1, id: 98380))
        XCTAssertTrue(events(done).contains(.established("认证通过")))
        XCTAssertEqual(sends(done).first?.id, 65617)
        XCTAssertTrue(session.authenticated)
    }

    func testFullFlowWithVideoAndTouch() throws {
        let session = makeSession()
        try authenticate(session)

        // 视频协商：车机屏 800x480@60 → 回 65544 带手机输出 1280x720@30（上限钳制）。
        let display = try session.receive(
            CarLifeMessage(
                channel: 2, id: 98311,
                payload: CarLifeProtoWriter().number(1, 800).number(2, 480).number(3, 60).data))
        XCTAssertTrue(
            events(display).contains(
                .displayNegotiated(width: 800, height: 480, fps: 30, channel: 2)))
        let reply = try XCTUnwrap(sends(display).first)
        XCTAssertEqual(reply.id, 65544)
        let negotiated = try CarLifeProto(parsing: reply.payload)
        XCTAssertEqual(negotiated.number(1), 1280)
        XCTAssertEqual(negotiated.number(3), 30)

        // 开始投屏：等关键帧。
        let start = try session.receive(CarLifeMessage(channel: 1, id: 98313))
        XCTAssertTrue(events(start).contains(.streamingStarted))
        XCTAssertTrue(events(start).contains(.keyframeRequested("车机请求画面")))
        XCTAssertEqual(session.video(picture: [delta], keyframe: false, parameterSets: []), [])
        let frame = sends(
            session.video(picture: [idr], keyframe: true, parameterSets: [sps, pps]))
        XCTAssertEqual(frame.count, 1)
        XCTAssertEqual(frame[0].channel, 2)
        XCTAssertEqual(frame[0].id, 131073)
        let startCode = Data([0, 0, 0, 1])
        XCTAssertEqual(frame[0].payload, startCode + sps + startCode + pps + startCode + idr)

        // 4.x：下一个关键帧仍带参数集。
        let second = sends(
            session.video(picture: [idr], keyframe: true, parameterSets: [sps, pps]))
        XCTAssertEqual(second[0].payload.prefix(4 + sps.count), startCode + sps)

        // 积压 → 跳到下一关键帧并请求 IDR。
        let backlog = session.video(
            picture: [delta], keyframe: false, parameterSets: [], pendingBytes: 2_000_000)
        XCTAssertEqual(events(backlog), [.keyframeRequested("网络积压")])
        XCTAssertEqual(session.video(picture: [delta], keyframe: false, parameterSets: []), [])

        // 触控（raw 425998）：down (0,  640, 360) → 归一化 (0.5, 0.5)。
        var touchPayload = Data([0, 0, 0, 0])  // action down
        touchPayload += Data([0, 0x02, 0x80, 0x01, 0x68])  // id 0, x 640, y 360
        let down = try session.receive(
            CarLifeMessage(channel: 6, id: 425998, payload: touchPayload))
        guard case .touches(let points)? = events(down).last else { return XCTFail("应有触点") }
        XCTAssertEqual(points, [CarLifeSession.TouchPoint(id: 0, x: 0.5, y: 0.5)])
        // 抬起（action 1，带坐标）。
        var upPayload = Data([0, 0, 0, 1])
        upPayload += Data([0, 0x02, 0x80, 0x01, 0x68])
        let up = try session.receive(CarLifeMessage(channel: 6, id: 425998, payload: upPayload))
        XCTAssertEqual(events(up).last, .touches([]), "抬起后清空")

        // 按键（425992）：Android 4 = back。
        let key = try session.receive(
            CarLifeMessage(
                channel: 6, id: 425992, payload: CarLifeProtoWriter().number(1, 4).data))
        XCTAssertEqual(events(key), [.input(.key(KeyEvent(.back)))])

        // 暂停。
        let pause = try session.receive(CarLifeMessage(channel: 1, id: 98314))
        XCTAssertTrue(events(pause).contains(.streamingPaused))
        XCTAssertFalse(session.streaming)
    }

    func testLegacyProfileParameterSetsOnce() throws {
        let session = makeSession()
        // 3.x：版本 1，无挑战；视频协商时直接建立会话。
        _ = try session.receive(
            CarLifeMessage(channel: 1, id: 98305, payload: CarLifeProtoWriter().number(1, 1).data))
        let display = try session.receive(
            CarLifeMessage(
                channel: 2, id: 98311,
                payload: CarLifeProtoWriter().number(1, 800).number(2, 480).data))
        XCTAssertTrue(events(display).contains(.established("车机无需认证")))
        _ = try session.receive(CarLifeMessage(channel: 1, id: 98313))
        let startCode = Data([0, 0, 0, 1])
        // 第一个关键帧带参数集且 IDR 在首 NAL。
        let first = sends(
            session.video(picture: [idr, delta], keyframe: true, parameterSets: [sps, pps]))
        XCTAssertEqual(
            first[0].payload,
            startCode + sps + startCode + pps + startCode + idr + startCode + delta)
        // 第二个关键帧不再带参数集。
        let second = sends(
            session.video(picture: [idr], keyframe: true, parameterSets: [sps, pps]))
        XCTAssertEqual(second[0].payload, startCode + idr)
    }

    func testEncryptionNegotiation() throws {
        let session = makeSession()
        try authenticate(session)
        // 车机能力里要求加密 → 回 65642。
        let wants = CarLifeProtoWriter().number(1, 1)
            .bytes(2, CarLifeProtoWriter().text(1, "CONTENT_ENCRYPTION").number(2, 1).data).data
        let request = try session.receive(
            CarLifeMessage(channel: 1, id: 98386, payload: wants))
        XCTAssertEqual(sends(request).first?.id, 65642)
        // 车机发 RSA 公钥 → 回 65644（RSA 包好的 AES 密钥）。
        let spki =
            "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDMOMCNCvrdxpwayTSikDZU8mZ36pVpeoPW9FqKxd6FaTst"
            + "xssRU/exWfXY+EpqX5GenHpFbwhsYMEoYPEMopJxymveUa1uOGd3CkRS5PniWTrwIKApPaakuqQe39QIhEXJ"
            + "spQ95RhLVYwJczcArFA12tnGuMHMEHgYfrdrw3pTYQIDAQAB"
        let keyReply = try session.receive(
            CarLifeMessage(
                channel: 1, id: 98411, payload: CarLifeProtoWriter().text(1, spki).data))
        XCTAssertEqual(sends(keyReply).first?.id, 65644)
        _ = try session.receive(CarLifeMessage(channel: 1, id: 98413))
        let active = try session.receive(CarLifeMessage(channel: 1, id: 98415))
        XCTAssertEqual(events(active), [.encryptionEnabled])

        // 生效后出站消息载荷被 AES 加密（能用已知密钥解回）。
        let aesKey = Self.fixedRandom(16)
        let device = CarLifeMessage(channel: 1, id: 65540, payload: Data([1, 2, 3]))
        _ = device  // 引导：下面用视频协商触发出站。
        let display = try session.receive(
            CarLifeMessage(
                channel: 2, id: 98311,
                payload: try AES128ECB.encrypt(
                    CarLifeProtoWriter().number(1, 800).number(2, 480).data, key: aesKey)))
        let reply = try XCTUnwrap(sends(display).first)
        let plain = try AES128ECB.decrypt(reply.payload, key: aesKey)
        XCTAssertEqual(try CarLifeProto(parsing: plain).number(1), 1280)
    }

    func testMultiFingerRawTouch() throws {
        let session = makeSession()
        try authenticate(session)
        // 双指按下（action 5 = pointer-down），两个触点。
        var payload = Data([0, 0, 0, 5])
        payload += Data([0, 0x01, 0x00, 0x01, 0x00])  // id0 (256,256)
        payload += Data([1, 0x02, 0x00, 0x02, 0x00])  // id1 (512,512)
        let down = try session.receive(
            CarLifeMessage(channel: 6, id: 425998, payload: payload))
        guard case .touches(let two)? = events(down).last else { return XCTFail("应有两指") }
        XCTAssertEqual(two.count, 2)
        // pointer-up 索引 1（高 8 位）：先报抬起位置，再移除 id1。
        var upPayload = Data([0, 0, 1, 6])
        upPayload += Data([0, 0x01, 0x00, 0x01, 0x00])
        upPayload += Data([1, 0x02, 0x00, 0x02, 0x00])
        let up = try session.receive(
            CarLifeMessage(channel: 6, id: 425998, payload: upPayload))
        let lists = events(up).compactMap { event -> [CarLifeSession.TouchPoint]? in
            if case .touches(let points) = event { return points }
            return nil
        }
        XCTAssertEqual(lists.count, 2, "先报位置再移除")
        XCTAssertEqual(lists[0].count, 2)
        XCTAssertEqual(lists[1].count, 1)
        XCTAssertEqual(lists[1][0].id, 0)
    }

    func testProtoFormatTouchWithSecondPoint() throws {
        let session = makeSession()
        try authenticate(session)
        // proto 格式（425985）：action down + 主点 + 副点(字段4/5)。
        let payload = CarLifeProtoWriter().number(1, 0).number(2, 640).number(3, 360)
            .number(4, 320).number(5, 180).data
        let outputs = try session.receive(
            CarLifeMessage(channel: 6, id: 425985, payload: payload))
        guard case .touches(let points)? = events(outputs).last else {
            return XCTFail("应有触点")
        }
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(points[0], CarLifeSession.TouchPoint(id: 0, x: 0.5, y: 0.5))
        XCTAssertEqual(points[1].id, 1)
        // 坏触控（action 非法）：按参考实现忽略而不抛（会话继续）。
        XCTAssertEqual(
            try session.receive(
                CarLifeMessage(
                    channel: 6, id: 425998, payload: Data([0, 0, 0, 9, 0, 0, 1, 0, 1]))),
            [])
    }

    func testHeartbeatAndMisc() throws {
        let session = makeSession()
        XCTAssertEqual(session.heartbeat(hasVideoChannel: true), [], "未协商不发心跳")
        try authenticate(session)
        let viaVideo = sends(session.heartbeat(hasVideoChannel: true))
        XCTAssertEqual(viaVideo.first?.channel, 2)
        XCTAssertEqual(viaVideo.first?.id, 131074)
        let viaCommand = sends(session.heartbeat(hasVideoChannel: false))
        XCTAssertEqual(viaCommand.first?.channel, 1)
        // 未知消息忽略；未认证时触控忽略。
        XCTAssertEqual(try session.receive(CarLifeMessage(channel: 1, id: 123456)), [])
        let fresh = makeSession()
        _ = try fresh.receive(
            CarLifeMessage(channel: 1, id: 98305, payload: CarLifeProtoWriter().number(1, 4).data))
        XCTAssertEqual(
            try fresh.receive(CarLifeMessage(channel: 6, id: 425998, payload: Data(count: 9))),
            [])
    }

    func testAuthRejectedAndBadDisplay() throws {
        let session = makeSession()
        _ = try session.receive(
            CarLifeMessage(channel: 1, id: 98305, payload: CarLifeProtoWriter().number(1, 4).data))
        _ = try session.receive(CarLifeMessage(channel: 1, id: 98307))
        _ = try session.receive(
            CarLifeMessage(
                channel: 1, id: 98376, payload: CarLifeProtoWriter().text(1, "2.0;x").data))
        XCTAssertThrowsError(
            try session.receive(
                CarLifeMessage(
                    channel: 1, id: 98378, payload: CarLifeProtoWriter().number(1, 0).data)),
            "认证被拒抛错")

        let other = makeSession()
        try authenticate(other)
        XCTAssertThrowsError(
            try other.receive(
                CarLifeMessage(
                    channel: 2, id: 98311,
                    payload: CarLifeProtoWriter().number(1, 5).number(2, 480).data)),
            "屏宽 < 16 非法")
    }

    func testSequenceViolationsThrow() throws {
        let session = makeSession()
        XCTAssertThrowsError(
            try session.receive(
                CarLifeMessage(
                    channel: 1, id: 98305,
                    payload: CarLifeProtoWriter().number(1, 2).data)), "版本 2 不支持")
        let fresh = makeSession()
        // 未版本协商：其它消息被忽略（不抛）。
        XCTAssertEqual(try fresh.receive(CarLifeMessage(channel: 1, id: 98313)), [])
        _ = try fresh.receive(
            CarLifeMessage(channel: 1, id: 98305, payload: CarLifeProtoWriter().number(1, 4).data))
        XCTAssertThrowsError(
            try fresh.receive(
                CarLifeMessage(
                    channel: 1, id: 98376, payload: CarLifeProtoWriter().text(1, "2.0;x").data)),
            "未发设备信息就挑战 → 时序错误")
    }

    /// 耳机键（79）和播放/暂停合并键（85）发切换而非纯播放，播着的时候按它停得下来。
    func testPlayPauseKeysEmitToggle() throws {
        let session = makeSession()
        try authenticate(session)
        for code: Int64 in [79, 85] {
            let out = try session.receive(
                CarLifeMessage(
                    channel: 6, id: 425992, payload: CarLifeProtoWriter().number(1, code).data))
            XCTAssertEqual(events(out), [.input(.key(KeyEvent(.playPause)))], "keycode \(code) 应送切换")
        }
    }
}
