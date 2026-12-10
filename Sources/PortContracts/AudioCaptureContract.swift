import CastLinkPorts
import Foundation

/// 声音采集端口（`AudioCapture`）的契约。仿真与真适配器共用。
///
/// 真适配器由平台驱动（屏幕广播的声音回调），测试里用自己造的系统缓冲去喂它：`drive` 做的就是这件事。
/// 契约管的是交出来的每一块对不对得上、先后顺不顺、流收不收尾。声音内容对不对、
/// 真机上系统实际给什么格式，这里验不了。
public enum AudioCaptureContract {
    public struct Setup: Sendable {
        public var capture: any AudioCapture
        /// 让被测的采集交出至少 `minimumChunks` 块声音，然后结束采集。
        public var drive: @Sendable () async -> Void
        public var minimumChunks: Int
        /// 等流结束，最多等多少秒。
        public var patience: Double

        public init(
            capture: any AudioCapture, minimumChunks: Int = 3, patience: Double = 5,
            drive: @escaping @Sendable () async -> Void
        ) {
            self.capture = capture
            self.minimumChunks = minimumChunks
            self.patience = patience
            self.drive = drive
        }
    }

    /// 全部条款，带名字。每条都要一个新的 `Setup`（采集只能被驱动一遍）。
    public static let clauses: [(name: String, run: @Sendable (Setup) async throws -> Void)] = [
        ("采集结束后流结束，块一块不少", streamEndsWhenCaptureEnds),
        ("每一块的段数、字节数和格式、帧数对得上", chunksAreConsistent),
        ("时间戳不倒退", timestampsDoNotGoBackwards),
    ]

    // MARK: 条款

    public static func streamEndsWhenCaptureEnds(_ setup: Setup) async throws {
        let chunks = try await collect(setup)
        try require(
            chunks.count >= setup.minimumChunks,
            "驱动之后应交出至少 \(setup.minimumChunks) 块，实际 \(chunks.count) 块")
    }

    public static func chunksAreConsistent(_ setup: Setup) async throws {
        for (index, chunk) in try await collect(setup).enumerated() {
            if let problem = chunk.inconsistency {
                throw ContractViolation("第 \(index) 块：\(problem)")
            }
        }
    }

    public static func timestampsDoNotGoBackwards(_ setup: Setup) async throws {
        var last: Int64?
        for (index, chunk) in try await collect(setup).enumerated() {
            if let last {
                try require(
                    chunk.ptsNanos >= last, "第 \(index) 块的时间戳 \(chunk.ptsNanos) 比上一块的 \(last) 还早")
            }
            last = chunk.ptsNanos
        }
    }

    // MARK: 辅助

    /// 驱动采集，把流读到结束。流迟迟不结束算违约。
    private static func collect(_ setup: Setup) async throws -> [CapturedAudio] {
        let stream = setup.capture.chunks
        let reader = Task { () -> [CapturedAudio] in
            var chunks: [CapturedAudio] = []
            for await chunk in stream { chunks.append(chunk) }
            return chunks
        }
        await setup.drive()
        do {
            return try await within(setup.patience, "采集结束后流应当结束") { await reader.value }
        } catch {
            reader.cancel()
            throw ContractViolation("\(error)")
        }
    }
}
