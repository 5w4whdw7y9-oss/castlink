import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

/// 真车机在意的那些规矩（`EasyConnCarRules`）本身对不对。
final class EasyConnCarRulesTests: XCTestCase {
    private typealias Rules = EasyConnCarRules

    private func packet(_ command: UInt32, _ body: Data = Data()) -> EasyConnFraming.Packet {
        EasyConnFraming.Packet(command: command, body: body)
    }

    // MARK: 握手里业务口的应答

    func testTheHelloOnEitherBusinessConnectionMustBeAnsweredWithItsOwnReply() {
        XCTAssertNil(Rules.handshakeReplyProblem(toBusinessRequest: 0x10000, reply: packet(0x10001)))
        XCTAssertNil(Rules.handshakeReplyProblem(toBusinessRequest: 0x20000, reply: packet(0x20001)))
        // 「不支持」对这两条不算答复：车机只认它自己的回执号。
        XCTAssertNotNil(Rules.handshakeReplyProblem(toBusinessRequest: 0x10000, reply: packet(0x8000_0010)))
        XCTAssertNotNil(Rules.handshakeReplyProblem(toBusinessRequest: 0x20000, reply: packet(0x20000)))
        let problem = Rules.handshakeReplyProblem(toBusinessRequest: 0x10000, reply: packet(0x10011))
        XCTAssertEqual(problem, "0x10000 的应答是 0x10011，车机只认 0x10001")
    }

    func testTheClientInfoReplyMustCarryAJSONObject() {
        let object = Data(#"{"token":0}"#.utf8)
        XCTAssertNil(Rules.handshakeReplyProblem(toBusinessRequest: 0x10010, reply: packet(0x10011, object)))
        XCTAssertNil(
            Rules.handshakeReplyProblem(toBusinessRequest: 0x10010, reply: packet(0x10011, Data("{}".utf8))))
        for body in [Data(), Data("[1,2]".utf8), Data("\"x\"".utf8), Data([0xFF, 0x00]), Data("{".utf8)] {
            XCTAssertNotNil(
                Rules.handshakeReplyProblem(toBusinessRequest: 0x10010, reply: packet(0x10011, body)),
                "载荷 \(Array(body)) 不是 JSON 对象，车机握手失败")
        }
        // 认证被拒、要客户端信息这两个特殊答复，以及「不支持」，对车机都是握手失败。
        for command: UInt32 in [0x8000_0030, 0x7000_0020, 0x8000_0010, 0x10013] {
            XCTAssertNotNil(
                Rules.handshakeReplyProblem(toBusinessRequest: 0x10010, reply: packet(command, object)))
        }
    }

    func testTheBandwidthRequestAtTheEndOfTheHandshakeMayBeDeclined() {
        XCTAssertNil(Rules.handshakeReplyProblem(toBusinessRequest: 0x10690, reply: packet(0x10691)))
        XCTAssertNil(Rules.handshakeReplyProblem(toBusinessRequest: 0x10690, reply: packet(0x8000_0010)))
        XCTAssertNotNil(Rules.handshakeReplyProblem(toBusinessRequest: 0x10690, reply: packet(0x10690)))
        XCTAssertNotNil(Rules.handshakeReplyProblem(toBusinessRequest: 0x10690, reply: packet(0x10001)))
    }

    // MARK: 运行期业务口的应答

    func testARuntimeReplyIsTheRequestPlusOneOrUnsupported() {
        for request: UInt32 in [0x10460, 0x10600, 0x10750, 0x10350, 0x10200, 0x10060, 0x10020] {
            XCTAssertNil(Rules.runtimeReplyProblem(toBusinessRequest: request, replyCommand: request + 1))
            XCTAssertNil(Rules.runtimeReplyProblem(toBusinessRequest: request, replyCommand: 0x8000_0010))
            XCTAssertNotNil(
                Rules.runtimeReplyProblem(toBusinessRequest: request, replyCommand: request),
                "把请求号原样发回来不是应答")
            XCTAssertNotNil(Rules.runtimeReplyProblem(toBusinessRequest: request, replyCommand: request + 2))
        }
    }

    func testTheBusinessHeartbeatAcceptsOnlyItsOwnReply() {
        XCTAssertNil(Rules.runtimeReplyProblem(toBusinessRequest: 0x7000_0000, replyCommand: 0x7000_0001))
        XCTAssertNotNil(
            Rules.runtimeReplyProblem(toBusinessRequest: 0x7000_0000, replyCommand: 0x8000_0010),
            "心跳答「不支持」，车机的心跳线程就此退出")
        XCTAssertNotNil(Rules.runtimeReplyProblem(toBusinessRequest: 0x7000_0000, replyCommand: 0x10461))
    }

    func testTheOneWayCommandsAreTheFourTheCarNeverReadsARepliesFor() {
        XCTAssertEqual(Rules.oneWayBusinessCommands, [0x102B0, 0x10310, 0x10320, 0x10330])
        XCTAssertTrue(Rules.oneWayBusinessCommands.isDisjoint(with: Rules.optionalBusinessCommands))
        XCTAssertTrue(Rules.optionalBusinessCommands.contains(0x10690))
        XCTAssertTrue(Rules.optionalBusinessCommands.contains(0x10750))
    }

    // MARK: 控制口的应答

    func testTheVideoConfigReplyGivesTheStreamSize() throws {
        // encoder(4) + 宽(2) + 高(2)，小端。
        let body = Data([2, 0, 0, 0, 0x70, 0x07, 0xA0, 0x02])
        let reply = try Rules.videoConfigReply(packet(0x11, body)).get()
        XCTAssertEqual(reply.width, 1904)
        XCTAssertEqual(reply.height, 672)
        XCTAssertFalse(reply.wantsExtendedConfig)

        let nine = try Rules.videoConfigReply(packet(0x11, body + Data([0]))).get()
        XCTAssertFalse(nine.wantsExtendedConfig, "第 8 字节是 0：不走扩展配置")
        let extended = try Rules.videoConfigReply(packet(0x11, body + Data([1]))).get()
        XCTAssertTrue(extended.wantsExtendedConfig)
        // 载荷前面有别的字节（切片的起点不是 0）也读得对。
        let sliced = (Data([9, 9, 9]) + body).dropFirst(3)
        XCTAssertEqual(try Rules.videoConfigReply(packet(0x11, sliced)).get().width, 1904)
    }

    func testAVideoConfigReplyTheCarCannotUseIsAProblem() {
        func problem(_ command: UInt32, _ body: [UInt8]) -> String? {
            if case .failure(let violation) = Rules.videoConfigReply(packet(command, Data(body))) {
                return violation.description
            }
            return nil
        }
        XCTAssertNotNil(problem(0x7F03, [2, 0, 0, 0, 0x70, 0x07, 0xA0, 0x02]), "鉴权失败")
        XCTAssertNotNil(problem(0x10, [2, 0, 0, 0, 0x70, 0x07, 0xA0, 0x02]), "把请求原样发回来")
        XCTAssertNotNil(problem(0x11, []), "空载荷：车机报「没有数据」")
        XCTAssertNotNil(problem(0x11, [2, 0, 0, 0, 0x70, 0x07]), "不足 8 字节，读不出高")
        XCTAssertNotNil(problem(0x11, [2, 0, 0, 0, 0, 0, 0xA0, 0x02]), "宽是 0")
        XCTAssertNotNil(problem(0x11, [2, 0, 0, 0, 0x70, 0x07, 0, 0]), "高是 0")
    }

    func testTheControlHeartbeatReplyMustBeBare() {
        XCTAssertNil(Rules.controlHeartbeatReplyProblem(packet(0x41)))
        XCTAssertNotNil(Rules.controlHeartbeatReplyProblem(packet(0x40)))
        XCTAssertNotNil(Rules.controlHeartbeatReplyProblem(packet(0x11)))
        let padded = Rules.controlHeartbeatReplyProblem(packet(0x41, Data([0, 0, 0, 0])))
        XCTAssertNotNil(padded, "带载荷的心跳应答会让车机的下一条控制报文读错位")
        XCTAssertTrue(padded?.contains("4 字节") ?? false)
    }

    func testTheStartReply() {
        XCTAssertEqual(Rules.startReply(packet(0x71)), .started)
        XCTAssertEqual(Rules.startReply(packet(0x71, Data([1, 2, 3]))), .started, "带了载荷车机也读完、不看")
        XCTAssertEqual(Rules.startReply(packet(0x7F05)), .notReady)
        for command: UInt32 in [0x7F03, 0x7F02, 0x70, 0x11, 0x41] {
            guard case .failed = Rules.startReply(packet(command)) else {
                return XCTFail("0x\(String(command, radix: 16)) 应当算握手失败")
            }
        }
        XCTAssertEqual(Rules.startAttempts, 3)
        XCTAssertEqual(Rules.startRetryDelay, .milliseconds(100))
    }

    // MARK: 单帧上限

    func testTheFrameLimitIsOneUncompressedPicture() {
        XCTAssertEqual(Rules.frameLimit(repliedWidth: 1904, repliedHeight: 672), 1_919_232)
        XCTAssertNil(
            Rules.oversizedFrameProblem(byteCount: 1_919_232, repliedWidth: 1904, repliedHeight: 672))
        XCTAssertNotNil(
            Rules.oversizedFrameProblem(byteCount: 1_919_233, repliedWidth: 1904, repliedHeight: 672))
        XCTAssertNil(Rules.oversizedFrameProblem(byteCount: 0, repliedWidth: 16, repliedHeight: 16))
        XCTAssertNil(Rules.oversizedFrameProblem(byteCount: 384, repliedWidth: 16, repliedHeight: 16))
        XCTAssertNotNil(Rules.oversizedFrameProblem(byteCount: 385, repliedWidth: 16, repliedHeight: 16))
    }

    // MARK: 第一帧

    private func keyframe(_ width: Int = 1904, _ height: Int = 672) -> Data {
        SyntheticH264.keyframe(displayWidth: width, displayHeight: height)
    }

    func testAKeyframeLedByItsParameterSetAtTheRepliedSizeIsAccepted() {
        XCTAssertNil(Rules.firstFrameProblem(keyframe(), repliedWidth: 1904, repliedHeight: 672))
        // 显示尺寸不是 16 的倍数时，参数集里的宏块尺寸是向上取整的那个：车机不管裁剪，按宏块尺寸比。
        XCTAssertNil(Rules.firstFrameProblem(keyframe(1908, 672), repliedWidth: 1920, repliedHeight: 672))
        XCTAssertNotNil(Rules.firstFrameProblem(keyframe(1908, 672), repliedWidth: 1908, repliedHeight: 672))
    }

    func testTheFirstFrameMustMatchTheRepliedSize() {
        let problem = Rules.firstFrameProblem(keyframe(1280, 720), repliedWidth: 1904, repliedHeight: 672)
        XCTAssertEqual(problem, "第一帧参数集里的尺寸是 1280×720（宏块数 × 16），和应答的 1904×672 对不上")
    }

    func testTheFirstFrameMustStartWithAFourByteStartCode() {
        // 同一帧，开头换成 3 字节起始码：车机照样跳过 5 个字节，读到的就不是参数集了。
        let threeByte = keyframe().dropFirst()
        let problem = Rules.firstFrameProblem(Data(threeByte), repliedWidth: 1904, repliedHeight: 672)
        XCTAssertTrue(problem?.contains("4 字节起始码") ?? false, problem ?? "没有报")
    }

    func testNothingMayComeBeforeTheParameterSet() {
        let startCode = SyntheticH264.startCode
        let delimiter = startCode + Data([0x09, 0xF0])
        let enhancement = startCode + Data([0x06, 0x05, 0x01, 0x00, 0x80])
        for (name, lead) in [("定界符", delimiter), ("增强信息", enhancement)] {
            let problem = Rules.firstFrameProblem(lead + keyframe(), repliedWidth: 1904, repliedHeight: 672)
            XCTAssertTrue(problem?.contains("不是序列参数集") ?? false, "\(name)打头：\(problem ?? "没有报")")
        }
        // 增量帧（没有参数集）当第一帧同样不行。
        let delta = startCode + Data([0x41, 0x9A, 0x00, 0x10])
        XCTAssertNotNil(Rules.firstFrameProblem(delta, repliedWidth: 1904, repliedHeight: 672))
        // 图像参数集打头也不行。
        let ppsFirst = startCode + SyntheticH264.pps + keyframe()
        XCTAssertNotNil(Rules.firstFrameProblem(ppsFirst, repliedWidth: 1904, repliedHeight: 672))
    }

    func testOnlyTheProfilesTheCarsDecoderKnowsAreAccepted() {
        // 合成的参数集是基线档（66）、没有高档次才有的那几项；把档次那个字节换掉。
        // 77 和它布局相同，照样读得出尺寸；244、44、88、83 车机不认。
        var frame = keyframe()
        XCTAssertEqual(frame[5], 66)
        frame[5] = 77
        XCTAssertNil(Rules.firstFrameProblem(frame, repliedWidth: 1904, repliedHeight: 672))
        for profile: UInt8 in [244, 44, 88, 83, 86, 118, 128, 0, 255] {
            frame[5] = profile
            let problem = Rules.firstFrameProblem(frame, repliedWidth: 1904, repliedHeight: 672)
            XCTAssertTrue(problem?.contains("档次") ?? false, "档次 \(profile)：\(problem ?? "没有报")")
        }
        XCTAssertEqual(Rules.acceptedProfiles, [66, 77, 100, 110, 122, 144])
    }

    func testAFrameTooShortToHoldAParameterSetIsRejected() {
        for length in 0..<6 {
            XCTAssertNotNil(
                Rules.firstFrameProblem(
                    Data(keyframe().prefix(length)), repliedWidth: 1904, repliedHeight: 672))
        }
    }

    /// 随便什么字节都不崩；判为合规的一定是 4 字节起始码加参数集打头。
    func testArbitraryBytesNeverCrashTheFirstFrameRule() {
        var generator = SeededGenerator()
        for round in 0..<2000 {
            let length = Int.random(in: 0...96, using: &generator)
            var bytes = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
            // 一半的样本给它一个合规的开头，好走到读参数集的那一段。
            if round % 2 == 0, length >= 6 {
                bytes.replaceSubrange(0..<6, with: [0, 0, 0, 1, 0x67, 100])
            }
            let frame = Data(bytes)
            let problem = Rules.firstFrameProblem(frame, repliedWidth: 1904, repliedHeight: 672)
            if problem == nil {
                XCTAssertEqual(
                    Array(frame.prefix(5)), [0, 0, 0, 1, 0x67],
                    "种子 \(SeededGenerator.baseSeed) 第 \(round) 份：\(bytes.map { String(format: "%02x", $0) }.joined())"
                )
            }
            _ = Rules.isRecoveryPoint(frame)
        }
    }

    // MARK: 等关键帧

    func testARecoveryPointIsAParameterSetOrAnInstantRefreshPicture() {
        let startCode = SyntheticH264.startCode
        XCTAssertTrue(Rules.isRecoveryPoint(keyframe()))
        XCTAssertTrue(Rules.isRecoveryPoint(startCode + Data([0x65, 0x88])), "只有即时刷新图像")
        XCTAssertTrue(Rules.isRecoveryPoint(startCode + SyntheticH264.pps), "只有图像参数集")
        XCTAssertTrue(Rules.isRecoveryPoint(Data([0, 0, 1, 0x65, 0x88])), "3 字节起始码也认")
        XCTAssertTrue(
            Rules.isRecoveryPoint(startCode + Data([0x09, 0xF0]) + startCode + Data([0x65, 0x88])),
            "前面有定界符，后面有即时刷新图像")
        XCTAssertFalse(Rules.isRecoveryPoint(startCode + Data([0x41, 0x9A, 0x00])), "增量帧")
        XCTAssertFalse(
            Rules.isRecoveryPoint(startCode + Data([0x09, 0xF0]) + startCode + Data([0x41, 0x9A])))
        XCTAssertFalse(Rules.isRecoveryPoint(Data()))
        XCTAssertFalse(Rules.isRecoveryPoint(Data([0, 0, 0, 1])))
        XCTAssertFalse(Rules.isRecoveryPoint(Data([0x65, 0x88, 0x84])), "没有起始码")
    }

    func testTheTimingsAreTheOnesReadFromTheCar() {
        XCTAssertEqual(Rules.handshakeReplyTimeout, .seconds(1))
        XCTAssertEqual(Rules.runtimeReplyTimeout, .seconds(10))
        XCTAssertEqual(Rules.businessHeartbeatInterval, .seconds(3))
        XCTAssertEqual(Rules.controlHeartbeatInterval, .seconds(1))
        XCTAssertEqual(Rules.pollInterval, .seconds(2))
        XCTAssertEqual(Rules.emptyFrameBackoff, .milliseconds(30))
    }
}
