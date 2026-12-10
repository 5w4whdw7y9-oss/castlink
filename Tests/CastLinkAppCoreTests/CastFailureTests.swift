import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkAppCore

/// 失败归因：同一个错误，出在连上之前还是之后，指向不同的阶段。
final class CastFailureTests: XCTestCase {
    private struct Unrecognized: Error {}
    /// 某个内容源自己的错误类型：遵循了 `ContentSourceFailure`，归因就认它是内容这一头的。
    private struct SourceOwnFailure: ContentSourceFailure {}
    /// 同上，而且说得出是哪一种。
    private struct SourceFailureThatSaysWhy: ContentSourceFailure {
        let endingBeforeFirstPicture: ContentSourceEnding?
    }

    private func diagnose(_ error: any Error, afterConnected: Bool) -> (CastStage, CastFailure.Reason) {
        let failure = CastFailure.diagnose(error, afterConnected: afterConnected)
        return (failure.stage, failure.reason)
    }

    func testBeforeTheConnectionIsUp() {
        let cases: [(any Error, CastStage, CastFailure.Reason)] = [
            (ServiceDiscoveryError.permissionDenied, .discovery, .localNetworkPermissionDenied),
            (ServiceDiscoveryError.unavailable("x"), .discovery, .unknown),
            (TransportError.refused, .link, .receiverUnreachable),
            // 本机的端口被占着：是手机这一头的事，不是车机连不上。
            (TransportError.addressInUse, .link, .localPortInUse),
            (TransportError.timedOut, .link, .receiverNotResponding),
            (TransportError.closed, .link, .connectionLost),
            // 一开始就没有网络、等到时限也没来：手机这一头没有网络，不是接收端连不上。
            (SessionCoordinator.LinkNeverCameUp(waited: .seconds(30)), .link, .phoneHasNoLocalNetwork),
            (ProtocolError.authenticationFailed("车机拒绝邀请"), .handshake, .rejectedByReceiver),
            (ProtocolError.negotiationFailed("无共同视频编码"), .negotiation, .formatNotSupported),
            (ProtocolError.timedOut("等待业务通道反连"), .handshake, .receiverNotResponding),
            (ProtocolError.closed, .handshake, .connectionLost),
            (ProtocolError.malformed("坏包"), .handshake, .protocolViolation),
            (ProtocolError.limitExceeded("超长"), .handshake, .protocolViolation),
            (VideoEncoderError.sessionInvalidated, .media, .encoderUnavailable),
            // 本机的监听口开不起来：宿明确报「已被占用」才归到「端口被占用」，别的原因仍算「连不上」。
            (SinkConnectError.localPortUnavailable(port: 10922, inUse: true), .link, .localPortInUse),
            (SinkConnectError.localPortUnavailable(port: 10922, inUse: false), .link, .receiverUnreachable),
            (
                SinkConnectError.invitedButNoCallback(invitesSent: 3, invitesAccepted: 3), .handshake,
                .receiverDidNotCallBack
            ),
            (SinkConnectError.receiverNotActivated, .handshake, .receiverNotActivated),
            (Unrecognized(), .handshake, .unknown),
            // 内容源这一头的失败不看时机：接收端那边没有问题，卡在内容上。
            (ContentSourceError.unavailable("没有导入证书"), .media, .contentDidNotStart),
            (SourceOwnFailure(), .media, .contentDidNotStart),
        ]
        for (error, stage, reason) in cases {
            let (gotStage, gotReason) = diagnose(error, afterConnected: false)
            XCTAssertEqual(gotStage, stage, "\(error)")
            XCTAssertEqual(gotReason, reason, "\(error)")
        }
    }

    func testAfterTheConnectionIsUp() {
        let cases: [(any Error, CastStage, CastFailure.Reason)] = [
            (TransportError.refused, .media, .receiverUnreachable),
            (TransportError.addressInUse, .media, .localPortInUse),
            (TransportError.timedOut, .media, .receiverNotResponding),
            (TransportError.closed, .media, .connectionLost),
            (ProtocolError.timedOut("拉帧超时"), .media, .receiverNotResponding),
            (ProtocolError.closed, .media, .connectionLost),
            (ProtocolError.malformed("坏包"), .media, .protocolViolation),
            (VideoEncoderError.failed("硬件编码器被占用"), .media, .encoderUnavailable),
            (VideoEncoderError.unsupportedConfiguration("奇数宽"), .media, .encoderUnavailable),
            (SinkConnectError.localPortUnavailable(port: 10710, inUse: false), .media, .receiverUnreachable),
            // 重连时端口被占着（别的投屏应用趁这一会儿占了去）：原因照样点明，阶段跟着时机走。
            (SinkConnectError.localPortUnavailable(port: 10710, inUse: true), .media, .localPortInUse),
            (Unrecognized(), .media, .unknown),
            (ContentSourceError.endedBeforeFirstPicture, .media, .contentDidNotStart),
            (SourceOwnFailure(), .media, .contentDidNotStart),
            // 这几类不看时机：鉴权、协商、邀请被答应却没连回来，出问题就是那一步的问题。
            (
                SinkConnectError.invitedButNoCallback(invitesSent: 1, invitesAccepted: 1), .handshake,
                .receiverDidNotCallBack
            ),
            (ProtocolError.authenticationFailed("x"), .handshake, .rejectedByReceiver),
            (SinkConnectError.receiverNotActivated, .handshake, .receiverNotActivated),
            (ProtocolError.negotiationFailed("x"), .negotiation, .formatNotSupported),
            (ServiceDiscoveryError.permissionDenied, .discovery, .localNetworkPermissionDenied),
        ]
        for (error, stage, reason) in cases {
            let (gotStage, gotReason) = diagnose(error, afterConnected: true)
            XCTAssertEqual(gotStage, stage, "\(error)")
            XCTAssertEqual(gotReason, reason, "\(error)")
        }
    }

    /// 内容源没出画面就结束时，它自己说的原因就是失败原因，名字一字不差（诊断日志与历史记录使用同一套词）；
    /// 说不出来时和以前一样，是笼统的「投屏内容未能开始」。细节那一项两种情况相同。
    func testWhatTheSourceSaysAboutEndingBeforeAPictureBecomesTheReason() {
        var told: [CastFailure.Reason] = []
        for ending in ContentSourceEnding.allCases {
            let failure = CastFailure.sourceEndedBeforeFirstPicture(ending)
            XCTAssertEqual(failure.stage, .media)
            XCTAssertEqual(failure.reason, CastFailure.Reason(ending))
            XCTAssertEqual("\(failure.reason)", "\(ending)", "名字要和内容源那一头的一样")
            XCTAssertEqual(failure.detail, "ContentSourceError.endedBeforeFirstPicture")
            told.append(failure.reason)
        }
        XCTAssertEqual(Set(told.map { "\($0)" }).count, ContentSourceEnding.allCases.count, "各归各的，不合并")
        XCTAssertFalse(told.contains(.contentDidNotStart))
        // Wi‑Fi 的五项：名字钉住——「投屏记录」按名字认，改名等于改记录的格式。
        let wifi: [ContentSourceEnding] = [
            .wifiNameMismatch, .wifiCredentialsFailed, .wifiRejoinTimedOut,
            .wifiRejoinedWithoutConnection, .phoneDidNotConnectOnHotspot,
        ]
        XCTAssertEqual(
            wifi.map { "\(CastFailure.Reason($0))" },
            [
                "wifiNameMismatch", "wifiCredentialsFailed", "wifiRejoinTimedOut",
                "wifiRejoinedWithoutConnection", "phoneDidNotConnectOnHotspot",
            ])
        XCTAssertTrue(wifi.allSatisfy { CastFailure.Reason($0).meansCastNeverStarted })

        XCTAssertEqual(
            CastFailure.sourceEndedBeforeFirstPicture(nil),
            CastFailure.diagnose(ContentSourceError.endedBeforeFirstPicture, afterConnected: true),
            "源说不出原因：和加这个入口之前一模一样")
    }

    /// 内容源出过画面之后自己结束、说是断掉的：出画面那一步的失败，原因的名字和内容源那一头的一样；
    /// 不算「根本没开始」（界面说「已中断」，不说「未能开始」）。
    func testWhatTheSourceSaysAboutBeingInterruptedBecomesTheReason() {
        for interruption in ContentSourceInterruption.allCases {
            let failure = CastFailure.sourceInterrupted(interruption)
            XCTAssertEqual(failure.stage, .media)
            XCTAssertEqual("\(failure.reason)", "\(interruption)", "名字要和内容源那一头的一样")
            XCTAssertEqual(failure.detail, "ContentSourceInterruption.\(interruption)")
            XCTAssertFalse(failure.reason.meansCastNeverStarted, "\(interruption)")
        }
        XCTAssertEqual(CastFailure.sourceInterrupted(.phoneDidNotReturn).reason, .phoneDidNotReturn)
    }

    /// 内容源 `start` 抛的错说得出是哪一种：失败原因就是它说的那一项，不看时机；它答 nil 的还是笼统的那一句。
    /// 细节那一项是这个错误自己，和以前一样。
    func testAStartErrorThatSaysWhyIsFiledUnderThatReason() {
        for ending in ContentSourceEnding.allCases {
            for afterConnected in [false, true] {
                let failure = CastFailure.diagnose(
                    SourceFailureThatSaysWhy(endingBeforeFirstPicture: ending),
                    afterConnected: afterConnected)
                XCTAssertEqual(failure.stage, .media, "\(ending)")
                XCTAssertEqual(failure.reason, CastFailure.Reason(ending))
                XCTAssertTrue(failure.detail.contains("SourceFailureThatSaysWhy"), failure.detail)
            }
        }
        let silent = CastFailure.diagnose(
            SourceFailureThatSaysWhy(endingBeforeFirstPicture: nil), afterConnected: true)
        XCTAssertEqual(silent.reason, .contentDidNotStart)
        // 没有自己的错误类型的源用的那一种，说不出原因：照旧。
        XCTAssertNil(ContentSourceError.unavailable("x").endingBeforeFirstPicture)
        XCTAssertNil(ContentSourceError.endedBeforeFirstPicture.endingBeforeFirstPicture)
    }

    /// 「这次投屏根本没能开始」：笼统的那一项、内容源说得出原因的那几项，加上控制器照「车机这一回哪里都没
    /// 露面」换上的「没找到车机」，别的都不是。
    func testWhichReasonsMeanTheCastNeverStarted() {
        let never = CastFailure.Reason.allCases.filter(\.meansCastNeverStarted)
        let expected =
            [CastFailure.Reason.contentDidNotStart, .carNotFound]
            + ContentSourceEnding.allCases.map(CastFailure.Reason.init)
        XCTAssertEqual(Set(never.map { "\($0)" }), Set(expected.map { "\($0)" }))
        XCTAssertEqual(never.count, expected.count)
    }

    /// 车机哪里都没露面时，哪几种原因说的其实是「没找到车机」：连不上它、等不来它、它的热点连不上或对不上；
    /// 出在手机这一头的（证书、权限、端口……）不是。「没找到车机」不自动再试——车都不在，试也白试。
    func testWhichReasonsAreWhatAnAbsentCarLooksLike() {
        let absent = CastFailure.Reason.allCases.filter(\.isWhatAnAbsentCarLooksLike)
        XCTAssertEqual(
            Set(absent.map { "\($0)" }),
            [
                "receiverUnreachable", "receiverNotResponding", "receiverDidNotCallBack",
                "phoneDidNotConnect",
                "wifiNameMismatch", "wifiCredentialsFailed", "wifiRejoinTimedOut",
                "wifiRejoinedWithoutConnection",
                "phoneHasNoLocalNetwork",
            ])
        XCTAssertFalse(CastFailure.Reason.carNotFound.mayPassByItself)
        XCTAssertFalse(CastFailure.Reason.carNotFound.isWhatAnAbsentCarLooksLike)
    }

    func testDetailKeepsTheOriginalErrorText() {
        let failure = CastFailure.diagnose(
            ProtocolError.authenticationFailed("车机拒绝邀请"), afterConnected: false)
        XCTAssertTrue(failure.detail.contains("车机拒绝邀请"), failure.detail)
        // 邀请发了几个、几个被答应，留在细节里给诊断看。
        let noCallback = CastFailure.diagnose(
            SinkConnectError.invitedButNoCallback(invitesSent: 5, invitesAccepted: 4), afterConnected: false)
        XCTAssertTrue(noCallback.detail.contains("5"), noCallback.detail)
        XCTAssertTrue(noCallback.detail.contains("4"), noCallback.detail)
    }
}
