import CarPlayReceiverControl
import EasyConnProtocol
import XCTest

/// 亿连那一头答应车机的画面尺寸上限，和车载界面那一头报给手机的屏幕尺寸上限，是同一个数。
///
/// 内容源只有车载界面这一个：亿连答应了车机多宽，内容源就得出多宽。两处的上限不一样的话（原来一处 4096、
/// 一处 3840），屏区比小的那个宽的车机会拿到一个内容源出不了的尺寸，首帧校验对不上，一直黑着。
final class StreamSizeLimitAgreementTests: XCTestCase {
    func testTheEasyConnAnswerNeverExceedsWhatTheCarPlaySourceCanProduce() {
        XCTAssertEqual(EasyConnCapture.maximumStreamDimension, CarPlayReceiverInfo.maxDisplaySide)
        // 已知最宽的整屏：亿连答应的尺寸，车载界面那一头原样接得住（不用再缩）。
        let stream = EasyConnCapture.streamSize(requestedWidth: 4032, requestedHeight: 756)
        XCTAssertLessThanOrEqual(stream.width, CarPlayReceiverInfo.maxDisplaySide)
        XCTAssertLessThanOrEqual(stream.height, CarPlayReceiverInfo.maxDisplaySide)
        XCTAssertLessThanOrEqual(stream.width * stream.height, CarPlayReceiverInfo.maxDisplayArea)
    }
}
