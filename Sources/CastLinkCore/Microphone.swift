import Foundation

/// 内容源要接收端那头的麦克风声音时说的话：要什么样的。
///
/// 声音的方向和画面反着：从接收端（车机的麦克风）到内容源（手机里的语音助手、电话）。格式只有一种：
/// 单声道、16 位、小端 PCM；可以挑的只有采样率。编码、打包、加密都是内容源自己的事。
public struct MicrophoneRequest: Sendable, Equatable {
    /// 采样率（赫兹）。
    public var sampleRate: Int

    public init(sampleRate: Int) {
        self.sampleRate = sampleRate
    }
}

/// 交给内容源的一块麦克风声音：单声道、16 位、小端 PCM，整 `chunkMilliseconds` 毫秒。
public struct MicrophoneAudio: Sendable, Equatable {
    /// 每一块多长（毫秒）。车载界面那一头按 20 毫秒一包发给手机，所以交过去的每一块都是整 20 毫秒。
    public static let chunkMilliseconds = 20

    public var sampleRate: Int
    public var pcm: Data

    public init(sampleRate: Int, pcm: Data) {
        self.sampleRate = sampleRate
        self.pcm = pcm
    }

    /// 这个采样率下整一块有多少字节（单声道、16 位）。
    public static func chunkBytes(sampleRate: Int) -> Int {
        max(0, sampleRate) * chunkMilliseconds / 1000 * 2
    }
}

extension ProjectionSource {
    public func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        AsyncStream { continuation in
            continuation.yield(nil)
            continuation.finish()
        }
    }

    public func deliverMicrophoneAudio(_ audio: MicrophoneAudio) {}
}

extension SinkSession {
    public func startMicrophone(sampleRate: Int) async -> AsyncStream<Data>? { nil }
    public func stopMicrophone() async {}
}
