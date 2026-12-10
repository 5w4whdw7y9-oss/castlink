import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

struct EventuallyTimedOut: Error {}

/// 轮询直到条件成立；超时则**失败**（不跳过，也不会挂住）。
func eventually(
    _ what: String, seconds: Double = 20, file: StaticString = #filePath, line: UInt = #line,
    _ condition: () async -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !(await condition()) {
        if Date() >= deadline {
            XCTFail("等待超时：\(what)", file: file, line: line)
            throw EventuallyTimedOut()
        }
        try await Task.sleep(nanoseconds: 2_000_000)
    }
}

/// 「某件事做完了没有」的标志。配合 `eventually` 给可能卡住的操作限时：把操作放进独立任务、做完置位，
/// 测试轮询这个标志——操作真卡住时测试干净地失败，而不是跟着挂住。
final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func set() { lock.withLock { done = true } }
    var isSet: Bool { lock.withLock { done } }
}

/// 手动推进的微秒时钟。
final class ManualMicroClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double = 1_000_000

    var now: Double { lock.withLock { value } }
    func advance(seconds: Double) { lock.withLock { value += seconds * 1_000_000 } }
}

/// 给用例里的每个假页面发一个不重样的页面编号。真页面的编号是它自己起的、存在浏览器的本地存储里（一个浏览器
/// 一个）；同一个编号五秒之内只为「刚连上」向内容源要一次关键帧（`BrowserJoinAskSpacing`），用例里的几位观众
/// 要是都报同一个编号，后来的几位就要不到了。
final class TestPageNumbers: @unchecked Sendable {
    static let shared = TestPageNumbers()
    private let lock = NSLock()
    private var issued = 0

    func next() -> String {
        lock.withLock {
            issued += 1
            return "page-\(issued)"
        }
    }
}

/// 记下回注内容源的输入事件。
final class RecordedInputs: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [InputEvent] = []
    private var ended = false

    func record(_ event: InputEvent) { lock.withLock { events.append(event) } }
    func markFinished() { lock.withLock { ended = true } }

    var all: [InputEvent] { lock.withLock { events } }
    /// 输入流已结束（会话收尾了）。
    var finished: Bool { lock.withLock { ended } }
    var keyframeRequests: Int { all.filter { $0 == .keyframeRequest }.count }

    /// 触控事件，标成「相位:槽位@x」。
    var touches: [String] {
        all.compactMap {
            guard case .touch(let touch) = $0 else { return nil }
            return "\(touch.phase):\(touch.pointerID)@\(touch.point.x)"
        }
    }
}

/// 可以「堵住」的浏览器通道：模拟对端不再收数据（TCP 窗口塞满）。堵住期间 `send` 挂起，直到放行或被关闭。
final class GatedBrowserChannel: BrowserChannel, @unchecked Sendable {
    struct Closed: Error {}

    let incoming: AsyncStream<BrowserMessage>
    private let continuation: AsyncStream<BrowserMessage>.Continuation
    private let lock = NSLock()
    private var blocked = false
    private var closed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var deliveredStorage: [BrowserMessage] = []
    private var closeCalls = 0
    private var silentStorage = false

    init() {
        var continuation: AsyncStream<BrowserMessage>.Continuation!
        self.incoming = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    /// 真正送达对端的消息，按到达顺序。
    var delivered: [BrowserMessage] { lock.withLock { deliveredStorage } }
    var deliveredCount: Int { lock.withLock { deliveredStorage.count } }
    /// 服务端主动断开这条连接的次数。
    var closeCount: Int { lock.withLock { closeCalls } }
    /// 正卡在堵住的通道上的发送个数（= 已经交给网络、对端还没收的消息数）。
    var parkedSends: Int { lock.withLock { waiters.count } }

    func block() { lock.withLock { blocked = true } }

    func unblock() {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            blocked = false
            let list = waiters
            waiters = []
            return list
        }
        parked.forEach { $0.resume() }
    }

    /// 浏览器 → 手机的一条控制消息。
    func push(_ json: String) { continuation.yield(.text(Data(json.utf8))) }

    /// 浏览器那头断开。
    func hangUp() { continuation.finish() }

    /// 它太久没有任何动静，监听口把这条连接关了（`BrowserViewerSilence`）。
    func goSilent() {
        lock.withLock { silentStorage = true }
        continuation.finish()
    }

    var wentSilent: Bool { lock.withLock { silentStorage } }

    func send(_ message: BrowserMessage) async throws {
        while true {
            let step = lock.withLock { () -> Int in
                if closed { return 2 }
                if blocked { return 1 }
                deliveredStorage.append(message)
                return 0
            }
            if step == 0 { return }
            if step == 2 { throw Closed() }
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if closed || !blocked { return true }
                    waiters.append(waiter)
                    return false
                }
                if resumeNow { waiter.resume() }
            }
        }
    }

    func close() async {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            closeCalls += 1
            closed = true
            let list = waiters
            waiters = []
            return list
        }
        continuation.finish()
        parked.forEach { $0.resume() }
    }

    /// 已送达的消息标成简短的名字：`text:<type>` / `key` / `delta` / `audio` / `init` / `fkey` / `fdelta`。
    var deliveredKinds: [String] { delivered.map(Self.kind) }

    /// 只看画面：`key` / `delta` / `fkey` / `fdelta`。
    var deliveredVideoKinds: [String] {
        deliveredKinds.filter { ["key", "delta", "fkey", "fdelta"].contains($0) }
    }

    /// 已送达的某类控制消息（解析后的 JSON）。
    func deliveredTexts(ofType type: String) -> [[String: Any]] {
        delivered.compactMap { message in
            guard case .text(let data) = message,
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                object["type"] as? String == type
            else { return nil }
            return object
        }
    }

    private static func kind(_ message: BrowserMessage) -> String {
        switch message {
        case .text(let data):
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return "text:" + ((object?["type"] as? String) ?? "?")
        case .binary(let data):
            guard let opcode = data.first else { return "?" }
            switch opcode {
            case BrowserWire.opVideoKey: return "key"
            case BrowserWire.opVideoDelta: return "delta"
            case BrowserWire.opAudio: return "audio"
            case BrowserWire.opFmp4Init: return "init"
            case BrowserWire.opFmp4Key: return "fkey"
            case BrowserWire.opFmp4Delta: return "fdelta"
            default: return "?"
            }
        }
    }
}

/// 测试用的视频帧。会话层与规范化都只看 NAL 类型，负载用填充字节即可。
enum ReviewFrames {
    static let startCode = Data([0, 0, 0, 1])
    static let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    static let pps = Data([0x68, 0xCE, 0x3C, 0x80])

    private static func annexB(_ units: [Data]) -> Data {
        var out = Data()
        for unit in units {
            out.append(startCode)
            out.append(unit)
        }
        return out
    }

    /// 自带参数集的 H.264 关键帧，负载约 `size` 字节。
    static func key(_ size: Int = 64) -> MediaFrame {
        let slice = Data([0x65]) + Data(repeating: 0xAA, count: size)
        return .video(
            VideoFrame(codec: .h264, annexB: annexB([sps, pps, slice]), ptsNanos: 0, keyframe: true))
    }

    /// H.264 差分帧，负载约 `size` 字节。
    static func delta(_ size: Int = 64) -> MediaFrame {
        let slice = Data([0x41]) + Data(repeating: 0xBB, count: size)
        return .video(VideoFrame(codec: .h264, annexB: annexB([slice]), ptsNanos: 0, keyframe: false))
    }

    /// 一帧 H.265（只给会话层用：它不解析 H.265 负载，只看编码与关键帧标志）。
    static func h265(key: Bool) -> MediaFrame {
        let slice = Data([key ? 0x26 : 0x02, 0x01, 0xAA])
        return .video(VideoFrame(codec: .h265, annexB: annexB([slice]), ptsNanos: 0, keyframe: key))
    }
}

/// 一个观众会话 + 可堵住的通道 + 手动时钟 + 输入记录。
final class ViewerFixture: @unchecked Sendable {
    let channel: GatedBrowserChannel
    let clock: ManualMicroClock
    let inputs: RecordedInputs
    let session: BrowserReceiverSession

    /// - Parameter negotiatedCodec: 协商出的编码（`ready` 时先告诉浏览器的那个）。
    init(negotiatedCodec: String = "h264") {
        let channel = GatedBrowserChannel()
        let clock = ManualMicroClock()
        let inputs = RecordedInputs()
        let session = BrowserReceiverSession(
            channel: channel,
            format: BrowserReceiverSession.VideoFormat(
                codec: negotiatedCodec, descriptionBase64: "", width: 1280, height: 720, fps: 30, name: "t"),
            videoBytes: .annexB, nowMicros: { clock.now })
        self.channel = channel
        self.clock = clock
        self.inputs = inputs
        self.session = session
        Task { await session.run() }
        Task {
            for await event in session.inputEvents { inputs.record(event) }
            inputs.markFinished()
        }
    }

    /// 浏览器发 `ready`，等会话处理完、hello 与 format 都送达。
    func ready(
        decoder: String = "webcodecs", h265: Bool = true, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let before = inputs.keyframeRequests
        let page = TestPageNumbers.shared.next()
        channel.push(#"{"type":"ready","decoder":"\#(decoder)","viewer":"\#(page)","h265":\#(h265)}"#)
        try await eventually("会话处理 ready", file: file, line: line) { self.inputs.keyframeRequests > before }
        try await settle(file: file, line: line)
    }

    /// 等发送队列发空（会话的 `send` 只入队、不等网络）。
    func settle(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await eventually("发送队列发空", file: file, line: line) { self.session.pendingOutboundBytes == 0 }
    }

    func send(_ frame: MediaFrame) async { await session.send(frame) }
}
