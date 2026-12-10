import Foundation

/// 接收端那头，这条会话的声音现在是什么情况。
public enum SinkAudioOutput: Sendable, Equatable {
    /// 没有在往接收端送声音：这条会话还没有声明过声音（源不出声）、被 `pauseAudio()` 停着，
    /// 或者刚被要求重新出声、下一包声音还没到。
    case idle
    /// 已经向接收端声明了声音，数据在送。
    case playing
    /// 接收端把声音让给了它自己的别的音源（收音机、本地音乐）。这期间声音数据不发。
    /// 接收端不会主动还回来；由编排器的自动恢复通路调 `SinkSession.resumeAudio()` 重新声明。
    /// 这个状态只在发生它的那条会话里报：重连之后的新会话从 `.idle` 开始，上层要是不想让它把声音
    /// 抢回来，得自己记着，并在新会话发第一帧之前调 `pauseAudio()`。
    case displaced
}

extension SinkSession {
    /// 没有「声音被接收端别的音源占用」这回事的宿：一个值都不出，流直接结束。
    public var audioOutputChanges: AsyncStream<SinkAudioOutput> {
        AsyncStream { $0.finish() }
    }

    public func pauseAudio() async {}

    public func displaceAudio() async { await pauseAudio() }

    public func resumeAudio() async {}
}
