import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

/// 什么都不另外实现的内容源和会话：麦克风那几样用到的是协议的默认实现。
private struct PlainSource: ProjectionSource {
    let id = SourceID("plain")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 30, providesAudio: false)
    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { $0.finish() }
    }
    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

private struct PlainSession: SinkSession {
    let negotiated = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
    var inputEvents: AsyncStream<InputEvent> { AsyncStream { $0.finish() } }
    func send(_ frame: MediaFrame) async throws {}
    func teardown() async {}
}

/// 麦克风那几个口子的默认说法：不另外实现的内容源「不要」，不另外实现的接收端「没有」。
final class MicrophonePortsTests: XCTestCase {
    /// 内容源默认不要麦克风：订一次，给一次「不要」就结束（订的人不会一直挂着）；给它声音它不理会。
    func testASourceThatSaysNothingDoesNotWantTheMicrophone() async {
        let source = PlainSource()
        var wanted: [MicrophoneRequest?] = []
        for await request in source.microphoneRequests() { wanted.append(request) }
        XCTAssertEqual(wanted, [nil])
        source.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: 24000, pcm: Data(count: 960)))
    }

    /// 接收端默认没有麦克风：开录得到的是「没有」，停录什么都不做。
    func testASessionThatSaysNothingHasNoMicrophone() async {
        let session = PlainSession()
        let recorded = await session.startMicrophone(sampleRate: 24000)
        XCTAssertNil(recorded)
        await session.stopMicrophone()
    }

    /// 一块是整 20 毫秒：单声道 16 位，所以 24 千赫是 960 字节、16 千赫 640、48 千赫 1920、8 千赫 320。
    func testAChunkIsTwentyMillisecondsOfMonoSixteenBitSound() {
        XCTAssertEqual(MicrophoneAudio.chunkMilliseconds, 20)
        XCTAssertEqual(MicrophoneAudio.chunkBytes(sampleRate: 24000), 960)
        XCTAssertEqual(MicrophoneAudio.chunkBytes(sampleRate: 16000), 640)
        XCTAssertEqual(MicrophoneAudio.chunkBytes(sampleRate: 48000), 1920)
        XCTAssertEqual(MicrophoneAudio.chunkBytes(sampleRate: 8000), 320)
        XCTAssertEqual(MicrophoneAudio.chunkBytes(sampleRate: 0), 0)
        XCTAssertEqual(MicrophoneAudio.chunkBytes(sampleRate: -1), 0)
    }
}
