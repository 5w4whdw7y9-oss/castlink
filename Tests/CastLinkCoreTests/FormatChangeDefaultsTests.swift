import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

/// 「接收端要的格式变了」这两个协议入口的默认实现：不会中途换格式的源和宿什么都不用写。
final class FormatChangeDefaultsTests: XCTestCase {
    private struct PlainSource: ProjectionSource {
        let id = SourceID("plain")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, providesAudio: false)
        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            AsyncStream { $0.finish() }
        }
        func inject(_ event: InputEvent) async {}
        func stop() async {}
    }

    private struct PlainSession: SinkSession {
        let negotiated = NegotiatedFormat(
            width: 1904, height: 672, fps: 30, videoCodec: .h264, hasAudio: false)
        var inputEvents: AsyncStream<InputEvent> { AsyncStream { $0.finish() } }
        func send(_ frame: MediaFrame) async throws {}
        func teardown() async {}
    }

    /// 知道自己为什么没出画面就结束的源。
    private struct TellingSource: ProjectionSource {
        let id = SourceID("telling")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, providesAudio: false)
        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            AsyncStream { $0.finish() }
        }
        func inject(_ event: InputEvent) async {}
        func stop() async {}
        func endingBeforeFirstPicture() async -> ContentSourceEnding? { .phoneDidNotConnect }
    }

    /// 没实现 `endingBeforeFirstPicture` 的源：不知道原因。实现了的，隔着 `any ProjectionSource` 问到的也是
    /// 它自己的回答——上层手里拿的都是这个类型，要是只问得到默认实现，源说了也白说。
    func testASourceMayTellWhyItEndedBeforeAPictureAndByDefaultDoesNot() async {
        let plain: any ProjectionSource = PlainSource()
        let unknown = await plain.endingBeforeFirstPicture()
        XCTAssertNil(unknown)
        let telling: any ProjectionSource = TellingSource()
        let told = await telling.endingBeforeFirstPicture()
        XCTAssertEqual(told, .phoneDidNotConnect)
    }

    /// 没实现 `reformat` 的源：说自己换不了。
    func testASourceThatDoesNotImplementReformatSaysItCannot() async {
        let source: any ProjectionSource = PlainSource()
        let changed = await source.reformat(to: .hd1080p30)
        XCTAssertFalse(changed)
    }

    /// 没实现 `formatChanges` 的宿：每次订阅都先拿到当前的格式，然后流结束。
    func testASessionThatNeverChangesFormatGivesTheCurrentOneAndEnds() async {
        let session: any SinkSession = PlainSession()
        for _ in 1...2 {
            var seen: [NegotiatedFormat] = []
            for await format in session.formatChanges { seen.append(format) }
            XCTAssertEqual(seen, [session.negotiated])
        }
    }
}
