#if canImport(AVFoundation) && canImport(CoreMedia)
import AVFoundation
import CastLinkPorts
import CoreMedia
import Foundation
import XCTest

@testable import AppleMedia

/// 显示层「要先清一下才能接着解」的那几种情形。真的层不会听话地进这些状态，
/// 所以换一个假的：只看 `SampleBufferVideoDisplay` 在每种状态下先清没清、送没送、跟上层怎么说。
/// 真的层在退后台再回来之后是不是真的置这个标记，只有真机看得到，这里验不了。
@MainActor
final class SampleBufferVideoDisplayRecoveryTests: XCTestCase {
    private final class FakeLayer {
        var failed = false
        var requiresFlush = false
        /// 清了也不好（系统一直说要清 / 一直是失败）。
        var staysBroken = false
        var ready = true
        var events: [String] = []
    }

    private func surface(_ fake: FakeLayer) -> SampleBufferDisplaySurface {
        SampleBufferDisplaySurface(
            hasFailed: { fake.failed },
            requiresFlush: { fake.requiresFlush },
            isReadyForMore: { fake.ready },
            flush: {
                fake.events.append("flush")
                if !fake.staysBroken {
                    fake.failed = false
                    fake.requiresFlush = false
                }
            },
            flushAndRemoveImage: { fake.events.append("clear") },
            enqueue: { _ in fake.events.append("enqueue") })
    }

    private func display(_ fake: FakeLayer, recoveries: Counter? = nil) -> SampleBufferVideoDisplay {
        SampleBufferVideoDisplay(
            layer: AVSampleBufferDisplayLayer(), surface: surface(fake),
            onNeedsRecovery: recoveries.map { counter in { counter.count += 1 } })
    }

    private final class Counter {
        var count = 0
    }

    // 真实 libx265 1920×1080 的参数集（同 `SampleBufferVideoDisplayTests`），后面跟一个假的切片：这里不解码，
    // 只要封包器认得出「关键帧 / 非关键帧」、格式描述建得出来。
    private var keyframe: VideoFrame {
        let vps = hex("40010c01ffff022000000300900000030000030078928090")
        let sps = hex("420101022000000300900000030000030078a003c08010e4d964a924caf0168080000003008000000f04")
        let pps = hex("4401c172b46240")
        let start = Data([0x00, 0x00, 0x00, 0x01])
        let slice = Data([0x26, 0x01, 0xAF, 0x05, 0x06, 0x07])
        return VideoFrame(
            codec: .h265, annexB: start + vps + start + sps + start + pps + start + slice,
            ptsNanos: 1_000_000,
            keyframe: true)
    }

    private var delta: VideoFrame {
        VideoFrame(
            codec: .h265, annexB: Data([0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0xD0, 0x05, 0x06, 0x07]),
            ptsNanos: 2_000_000, keyframe: false)
    }

    private func hex(_ text: String) -> Data {
        var out = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            out.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    func testAHealthyLayerJustTakesFrames() {
        let fake = FakeLayer()
        let display = display(fake)
        XCTAssertEqual(display.enqueue(delta), .skipped, "头一帧不是关键帧：等关键帧")
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        XCTAssertEqual(display.enqueue(delta), .enqueued)
        XCTAssertEqual(fake.events, ["enqueue", "enqueue"])
    }

    /// 回前台后头一幅关键帧：系统说要先清、层的状态却不是失败。先清再送，这一幅不能被吞。
    func testAKeyframeIsNotSwallowedWhenTheSystemWantsAFlushFirst() {
        let fake = FakeLayer()
        let recoveries = Counter()
        let display = display(fake, recoveries: recoveries)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        fake.events = []

        fake.requiresFlush = true
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        XCTAssertEqual(fake.events, ["flush", "enqueue"], "先清，再送")
        XCTAssertEqual(recoveries.count, 1)
    }

    /// 系统说要先清的时候来的是非关键帧：清掉，告诉上层「恢复过」（上层据此重新订、要关键帧），不送。
    func testADeltaFrameAfterAFlushAsksTheCallerToRecover() {
        let fake = FakeLayer()
        let display = display(fake)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        fake.events = []

        fake.requiresFlush = true
        XCTAssertEqual(display.enqueue(delta), .recoveredFromFailure)
        XCTAssertEqual(fake.events, ["flush"])
        XCTAssertEqual(display.enqueue(delta), .skipped, "只报一次；之后等关键帧")
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        XCTAssertEqual(fake.events, ["flush", "enqueue"])
    }

    /// 重新订之前叫的那一下：解码层坏了要清，系统说要先清也要清；都不是就不动。
    func testRecoverBeforeResubscribingFlushesForEitherReason() {
        let fake = FakeLayer()
        let display = display(fake)
        display.recoverIfFailed()
        XCTAssertEqual(fake.events, [])

        fake.requiresFlush = true
        display.recoverIfFailed()
        XCTAssertEqual(fake.events, ["flush"])
        XCTAssertEqual(display.enqueue(keyframe), .enqueued, "清过了：头一幅关键帧照常送")
        XCTAssertEqual(fake.events, ["flush", "enqueue"])

        fake.failed = true
        display.recoverIfFailed()
        XCTAssertEqual(fake.events, ["flush", "enqueue", "flush"])
        XCTAssertEqual(display.enqueue(delta), .skipped, "清过之后要等关键帧")
    }

    /// 清了也不好：报「恢复过」，什么都不送（上层连着三次就退回暂停）。
    func testALayerThatStaysBrokenTakesNothing() {
        let fake = FakeLayer()
        fake.staysBroken = true
        let display = display(fake)
        fake.requiresFlush = true
        XCTAssertEqual(display.enqueue(keyframe), .recoveredFromFailure)
        fake.requiresFlush = false
        fake.failed = true
        XCTAssertEqual(display.enqueue(keyframe), .recoveredFromFailure)
        XCTAssertEqual(fake.events, ["flush", "flush"])
    }

    /// 系统的通知到了、确实要清：当场清；下一帧（非关键帧）要报「恢复过」而不是悄悄跳过——不然没人去要关键帧。
    func testTheSystemNoticeFlushesAtOnceAndTheNextFrameReportsIt() {
        let fake = FakeLayer()
        let recoveries = Counter()
        let display = display(fake, recoveries: recoveries)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        fake.events = []

        fake.requiresFlush = true
        post(to: display)
        XCTAssertEqual(fake.events, ["flush"])
        XCTAssertEqual(recoveries.count, 0, "还没有帧来：先不惊动上层")

        XCTAssertEqual(display.enqueue(delta), .recoveredFromFailure)
        XCTAssertEqual(recoveries.count, 1)
        XCTAssertEqual(display.enqueue(delta), .skipped)
        XCTAssertEqual(fake.events, ["flush"], "只清一次")
    }

    /// 通知到了、接着来的正好是关键帧：照常送。
    func testAKeyframeRightAfterTheNoticeIsShown() {
        let fake = FakeLayer()
        let display = display(fake)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        fake.events = []
        fake.requiresFlush = true
        post(to: display)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        XCTAssertEqual(fake.events, ["flush", "enqueue"])
    }

    /// 通知说的是「不用清了」（标记变回去）：不动。别的层的通知也不理。
    func testNoticesThatDoNotAskForAFlushAreIgnored() {
        let fake = FakeLayer()
        let display = display(fake)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        fake.events = []

        post(to: display)
        XCTAssertEqual(fake.events, [])
        XCTAssertEqual(display.enqueue(delta), .enqueued)

        fake.requiresFlush = true
        NotificationCenter.default.post(
            name: .AVSampleBufferDisplayLayerRequiresFlushToResumeDecodingDidChange,
            object: AVSampleBufferDisplayLayer())
        XCTAssertEqual(fake.events, ["enqueue"], "别的层的通知不算")
    }

    /// 通知清过之后上层自己重新订了（暂停 / 重新订之前那一下）：不再多报一次「恢复过」。
    func testPausingOrRecoveringAfterTheNoticeDoesNotReportTwice() {
        let fake = FakeLayer()
        let display = display(fake)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        fake.requiresFlush = true
        post(to: display)
        display.recoverIfFailed()
        XCTAssertEqual(display.enqueue(delta), .skipped)

        fake.requiresFlush = true
        post(to: display)
        display.pause()
        XCTAssertEqual(display.enqueue(delta), .skipped)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
    }

    /// 显示对象没了之后通知再到：登记已经注销，不出事。
    func testTheNoticeIsUnregisteredWithTheDisplay() {
        let fake = FakeLayer()
        let layer = AVSampleBufferDisplayLayer()
        var display: SampleBufferVideoDisplay? = SampleBufferVideoDisplay(
            layer: layer, surface: surface(fake))
        XCTAssertNotNil(display)
        display = nil
        fake.requiresFlush = true
        NotificationCenter.default.post(
            name: .AVSampleBufferDisplayLayerRequiresFlushToResumeDecodingDidChange, object: layer)
        XCTAssertEqual(fake.events, [])
    }

    /// 真的层：平常不要求先清，包着它的那一份照实说。
    func testTheRealLayerDoesNotAskForAFlushWhenFresh() {
        let layer = AVSampleBufferDisplayLayer()
        let real = SampleBufferDisplaySurface.layer(layer)
        XCTAssertFalse(real.requiresFlush())
        XCTAssertFalse(real.hasFailed())
    }

    private func post(to display: SampleBufferVideoDisplay) {
        NotificationCenter.default.post(
            name: .AVSampleBufferDisplayLayerRequiresFlushToResumeDecodingDidChange, object: display.layer)
    }
}
#endif
