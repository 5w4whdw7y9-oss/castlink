import CastLinkPorts
import Foundation
import PortContracts
import Simulation
import XCTest

/// 声音采集的仿真实现过契约；契约本身也要抓得住错。
final class AudioCaptureContractTests: XCTestCase {
    /// 合成采集：四种排法各送一块，中途换一次格式，然后结束。
    private func simulated() -> AudioCaptureContract.Setup {
        let capture = SyntheticAudioCapture()
        return AudioCaptureContract.Setup(capture: capture) {
            let big = PCMFormat.int16(sampleRate: 44100, channels: 2, byteOrder: .big)
            capture.emit(frames: 1024, ptsNanos: 0, format: big)
            capture.emit(frames: 1024, ptsNanos: 23_219_954, format: big)
            capture.emit(frames: 480, ptsNanos: 46_439_909, format: .float32(sampleRate: 48000, channels: 2))
            capture.emit(
                frames: 7, ptsNanos: 46_439_909,
                format: PCMFormat(
                    sampleRate: 48000, channels: 6, kind: .signedInteger, validBits: 24, bytesPerSample: 4,
                    alignedHigh: false, byteOrder: .little, layout: .planar))
            capture.finish()
        }
    }

    func testSyntheticAudioCaptureMeetsEveryClause() async throws {
        XCTAssertEqual(AudioCaptureContract.clauses.count, 3)
        for clause in AudioCaptureContract.clauses {
            do {
                try await clause.run(simulated())
            } catch {
                XCTFail("条款「\(clause.name)」：\(error)")
            }
        }
    }

    func testTheSyntheticChunksHaveTheDocumentedSizes() async {
        let capture = SyntheticAudioCapture()
        let first = capture.emit(
            frames: 10, ptsNanos: 5, format: .int16(sampleRate: 44100, channels: 2, byteOrder: .big))
        let second = capture.emit(frames: 4, ptsNanos: 9, format: .float32(sampleRate: 48000, channels: 3))
        capture.finish()
        XCTAssertEqual([first, second], [0, 10], "帧号接着上一块往下走")
        var chunks: [CapturedAudio] = []
        for await chunk in capture.chunks { chunks.append(chunk) }
        XCTAssertEqual(chunks.map(\.frameCount), [10, 4])
        XCTAssertEqual(chunks.map(\.ptsNanos), [5, 9])
        XCTAssertEqual(chunks[0].buffers.map(\.count), [40], "交错：一段，10 帧 × 2 声道 × 2 字节")
        XCTAssertEqual(chunks[1].buffers.map(\.count), [16, 16, 16], "每声道一段：3 段，各 4 帧 × 4 字节")
        XCTAssertNil(chunks[0].inconsistency)
        XCTAssertNil(chunks[1].inconsistency)
    }

    // MARK: 契约抓得住错

    /// 按脚本吐块的采集；`finishes` 为假时永远不结束流。
    private func scripted(_ chunks: [CapturedAudio], finishes: Bool = true) -> AudioCaptureContract.Setup {
        let capture = SyntheticAudioCapture()
        return AudioCaptureContract.Setup(capture: capture, patience: 0.3) {
            for chunk in chunks { capture.emit(chunk) }
            if finishes { capture.finish() }
        }
    }

    private func good(_ pts: Int64) -> CapturedAudio {
        SyntheticAudioCapture.chunk(
            firstFrame: 0, frames: 100, ptsNanos: pts, format: .int16(sampleRate: 44100, channels: 2))
    }

    private func assertViolation(
        _ clause: @Sendable (AudioCaptureContract.Setup) async throws -> Void,
        _ setup: AudioCaptureContract.Setup, _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await clause(setup)
            XCTFail("\(what)：契约应当报违约", file: file, line: line)
        } catch is ContractViolation {
        } catch {
            XCTFail("\(what)：应当是 ContractViolation，实际 \(error)", file: file, line: line)
        }
    }

    func testAStreamThatNeverEndsIsCaught() async {
        await assertViolation(
            AudioCaptureContract.streamEndsWhenCaptureEnds,
            scripted([good(0), good(1), good(2)], finishes: false),
            "采集结束了流却不结束")
    }

    func testTooFewChunksIsCaught() async {
        await assertViolation(
            AudioCaptureContract.streamEndsWhenCaptureEnds, scripted([good(0), good(1)]), "交出的块数不够")
    }

    func testAnInconsistentChunkIsCaught() async {
        var short = good(1)
        short.buffers[0].removeLast()
        await assertViolation(
            AudioCaptureContract.chunksAreConsistent, scripted([good(0), short, good(2)]), "字节数和帧数对不上")
        var planarInOnePiece = good(1)
        planarInOnePiece.format.layout = .planar
        await assertViolation(
            AudioCaptureContract.chunksAreConsistent, scripted([good(0), planarInOnePiece, good(2)]),
            "说是每声道一段却只有一段")
    }

    func testTimestampsGoingBackwardsIsCaught() async {
        await assertViolation(
            AudioCaptureContract.timestampsDoNotGoBackwards, scripted([good(10), good(20), good(19)]),
            "时间戳倒退")
    }

    func testEqualTimestampsAreAllowed() async throws {
        try await AudioCaptureContract.timestampsDoNotGoBackwards(scripted([good(10), good(10), good(11)]))
    }
}
