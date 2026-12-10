import BrowserReceiver
import CastLinkCore
import Foundation

/// 内存消息通道（WebSocket 的仿真）：两端交叉连线，一端 `send` 落到另一端 `incoming`。
public final class InMemoryBrowserChannel: BrowserChannel, @unchecked Sendable {
    public let incoming: AsyncStream<BrowserMessage>
    private let incomingContinuation: AsyncStream<BrowserMessage>.Continuation
    fileprivate let lock = NSLock()
    fileprivate var peer: InMemoryBrowserChannel?

    public init() {
        var cont: AsyncStream<BrowserMessage>.Continuation!
        self.incoming = AsyncStream { cont = $0 }
        self.incomingContinuation = cont
    }

    public func send(_ message: BrowserMessage) async throws {
        let target = lock.withLock { peer }
        target?.incomingContinuation.yield(message)
    }

    /// 关闭本端入站流。
    public func finish() { incomingContinuation.finish() }

    public func close() async { disconnect() }

    /// 断开连接：两端的入站流都结束（相当于 TCP 断开），对端会话随之收尾。
    public func disconnect() {
        let target = lock.withLock { peer }
        incomingContinuation.finish()
        target?.incomingContinuation.finish()
    }

    /// 建一对交叉连线的通道（phone ↔ browser）。
    public static func pair() -> (phone: InMemoryBrowserChannel, browser: InMemoryBrowserChannel) {
        let phone = InMemoryBrowserChannel()
        let browser = InMemoryBrowserChannel()
        phone.lock.withLock { phone.peer = browser }
        browser.lock.withLock { browser.peer = phone }
        return (phone, browser)
    }
}

/// 浏览器观众接入监听口的内存实现：`connectViewer` 模拟一个车机浏览器连上来。
public final class InMemoryBrowserListener: BrowserChannelListener, @unchecked Sendable {
    public let viewers: AsyncStream<any BrowserChannel>
    private let viewersContinuation: AsyncStream<any BrowserChannel>.Continuation

    private let lock = NSLock()
    /// 接进来过的连接（手机这一侧）。关监听口时一并关掉。
    private var accepted: [InMemoryBrowserChannel] = []
    private var closed = false

    public init() {
        var cont: AsyncStream<any BrowserChannel>.Continuation!
        self.viewers = AsyncStream { cont = $0 }
        self.viewersContinuation = cont
    }

    /// 模拟一个车机浏览器连上来：phone 侧交给 Sink（经 viewers 流），返回 browser 侧供 `VirtualCarBrowser` 用。
    /// 监听口已经关了的话连不上：返回的那一侧当场就是断的。
    @discardableResult
    public func connectViewer() -> InMemoryBrowserChannel {
        let (phone, browser) = InMemoryBrowserChannel.pair()
        let refused = lock.withLock { () -> Bool in
            if closed { return true }
            accepted.append(phone)
            return false
        }
        if refused { phone.disconnect() } else { viewersContinuation.yield(phone) }
        return browser
    }

    /// 关监听口：不再接新的，已经接进来的连接一并关掉——真的监听口就是这样（`BrowserHTTPListener.close`）。
    /// 不关的话，「收场之后观众那头的连接断没断」在仿真里和真机上是两个样子。
    public func close() async {
        let open = lock.withLock { () -> [InMemoryBrowserChannel] in
            closed = true
            defer { accepted = [] }
            return accepted
        }
        viewersContinuation.finish()
        for channel in open { channel.disconnect() }
    }
}

/// 虚拟车机浏览器：连上手机的浏览器接收端，按 `Receiver` 协议发 ready/ping/touches、
/// 收 hello/format/pong/notice 与二进制媒体帧（供测试断言整链）。
///
/// 通道可以是内存通道，也可以是 `WebSocketClientChannel`（走真实的 HTTP 升级 + WebSocket 帧，
/// 架在内存传输或真 TCP 上）——同一个虚拟浏览器覆盖三种层次。它**不解码**视频，
/// 解码正确性由 `Tools/browser-e2e` 用真浏览器验证。
public actor VirtualCarBrowser {
    public private(set) var helloReceived = false
    public private(set) var formatCodec: String?
    public private(set) var formatDecoder: String?
    public private(set) var formatWidth: Int?
    public private(set) var formatHeight: Int?
    public private(set) var formatCount = 0
    /// 收到的 `notice` 的 code，按到达顺序。
    public private(set) var notices: [String] = []
    /// 手机说这一次投屏收场了时带的代号（`not-started` / `stopped`）；没收到是 nil。
    public private(set) var endCode: String?
    /// 收到「收场」之后还来了几条消息（应当是 0：它是连接上的最后一条）。
    public private(set) var messagesAfterEnd = 0
    public private(set) var videoFrames: [BrowserWire.VideoPacket] = []
    public private(set) var audioFrames: [BrowserWire.AudioPacket] = []
    public private(set) var fmp4InitSegments: [Data] = []
    public private(set) var fmp4Fragments: [Data] = []
    /// 与 `fmp4Fragments` 一一对应：该片段是否关键帧。
    public private(set) var fmp4KeyFlags: [Bool] = []
    public private(set) var pongCount = 0
    /// 通道已被对端关闭。
    public private(set) var closed = false
    private let channel: any BrowserChannel
    private let viewerID: String

    public var fmp4InitSegment: Data? { fmp4InitSegments.last }

    public init(channel: any BrowserChannel, viewerID: String = "viewer-1") {
        self.channel = channel
        self.viewerID = viewerID
    }

    /// 后台读入站并记录；返回后可继续 send*。
    public func start() {
        Task { [channel] in
            for await message in channel.incoming {
                self.handle(message)
            }
            self.closed = true
        }
    }

    private func handle(_ message: BrowserMessage) {
        if endCode != nil { messagesAfterEnd += 1 }
        switch message {
        case .text(let data):
            guard let object = try? JSONSerialization.jsonObject(with: data),
                let dict = object as? [String: Any], let type = dict["type"] as? String
            else { return }
            switch type {
            case "end":
                endCode = dict["code"] as? String ?? ""
            case "hello":
                helloReceived = true
            case "format":
                formatCount += 1
                formatCodec = dict["codec"] as? String
                formatDecoder = dict["decoder"] as? String
                formatWidth = dict["width"] as? Int
                formatHeight = dict["height"] as? Int
            case "pong":
                pongCount += 1
            case "notice":
                notices.append(dict["code"] as? String ?? "")
            default:
                break
            }
        case .binary(let data):
            guard let media = try? BrowserWire.decodeMedia(data) else { return }
            switch media {
            case .video(let v): videoFrames.append(v)
            case .audio(let a): audioFrames.append(a)
            case .fmp4Init(let d): fmp4InitSegments.append(d)
            case .fmp4Fragment(let keyframe, _, let d):
                fmp4Fragments.append(d)
                fmp4KeyFlags.append(keyframe)
            }
        }
    }

    /// - Parameters:
    ///   - h265: 自报能不能用 WebCodecs 解 H.265（真页面发的是探测结果）。
    ///   - window: 窗口大小（CSS 像素）与设备像素比；真页面在这第一条消息里就带上。不给就是不带的老页面。
    /// - Parameter follows: false = 页面地址带 `follow=0` 的观众（只是来看的，画面多大不跟它的屏幕走）。
    public func sendReady(
        decoder: String = "webcodecs", h265: Bool = true,
        window: (width: Int, height: Int, pixelRatio: Double)? = nil, follows: Bool = true
    ) async {
        let view =
            window.map { #","viewW":\#($0.width),"viewH":\#($0.height),"dpr":\#($0.pixelRatio)"# } ?? ""
        let follow = follows ? "" : #","follow":false"#
        let json =
            #"{"type":"ready","decoder":"\#(decoder)","viewer":"\#(viewerID)","h265":\#(h265)\#(view)\#(follow)}"#
        try? await channel.send(.text(Data(json.utf8)))
    }

    /// 自报一次播放情况，带着此刻的窗口大小（窗口变了真页面会马上报一次）。
    public func sendReport(windowWidth: Int, windowHeight: Int, pixelRatio: Double = 1) async {
        let json =
            #"{"type":"report","viewer":"\#(viewerID)","decoder":"webcodecs","viewW":\#(windowWidth),"#
            + #""viewH":\#(windowHeight),"dpr":\#(pixelRatio)}"#
        try? await channel.send(.text(Data(json.utf8)))
    }

    public func fmp4FragmentCount() -> Int { fmp4Fragments.count }

    public func sendTouch(id: Int, x: Double, y: Double) async {
        let json = #"{"type":"touches","points":[{"id":\#(id),"x":\#(x),"y":\#(y)}]}"#
        try? await channel.send(.text(Data(json.utf8)))
    }

    public func sendTouchRelease() async {
        try? await channel.send(.text(Data(#"{"type":"touches","points":[]}"#.utf8)))
    }

    public func sendPing(t0: Double) async {
        try? await channel.send(.text(Data(#"{"type":"ping","t0":\#(t0)}"#.utf8)))
    }

    public func videoCount() -> Int { videoFrames.count }
}
