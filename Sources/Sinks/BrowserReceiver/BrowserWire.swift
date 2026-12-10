import CastLinkCore
import Foundation

/// 自建浏览器接收端的线级编解码（纯函数式，无 I/O）。
///
/// 线上的约定：
/// 手机端起 WebSocket `/stream`，文本帧 = JSON 控制，二进制帧 = 媒体（首字节为操作码）。
/// 这里实现**手机（服务端）**方向：编码要发的视频/音频/控制，解码浏览器回来的 ready/ping/touches。
///
/// 时间戳统一为 64-bit 大端微秒。采用 WebCodecs 路径操作码：1=视频关键帧、2=视频差分帧、3=音频。
public enum BrowserWire {
    public static let opVideoKey: UInt8 = 1
    public static let opVideoDelta: UInt8 = 2
    public static let opAudio: UInt8 = 3
    /// MSE 回退路径（fragmented MP4）：4=init 段、5=关键帧片段(带 ts)、6=差分帧片段(带 ts)。
    public static let opFmp4Init: UInt8 = 4
    public static let opFmp4Key: UInt8 = 5
    public static let opFmp4Delta: UInt8 = 6

    static let maxMedia = 16 * 1024 * 1024

    // MARK: - 媒体模型

    public struct VideoPacket: Equatable, Sendable {
        public let keyframe: Bool
        public let timestampMicros: UInt64
        public let data: Data
        public init(keyframe: Bool, timestampMicros: UInt64, data: Data) {
            self.keyframe = keyframe
            self.timestampMicros = timestampMicros
            self.data = data
        }
    }

    public struct AudioPacket: Equatable, Sendable {
        public let timestampMicros: UInt64
        public let sampleRate: Int
        public let channels: Int
        public let streamID: Int
        public let pcm16: Data
        public init(
            timestampMicros: UInt64, sampleRate: Int, channels: Int, streamID: Int, pcm16: Data
        ) {
            self.timestampMicros = timestampMicros
            self.sampleRate = sampleRate
            self.channels = channels
            self.streamID = streamID
            self.pcm16 = pcm16
        }
    }

    public enum Media: Equatable, Sendable {
        case video(VideoPacket)
        case audio(AudioPacket)
        /// MSE 回退：init 段（ftyp+moov）。
        case fmp4Init(Data)
        /// MSE 回退：一帧 moof+mdat 片段。
        case fmp4Fragment(keyframe: Bool, timestampMicros: UInt64, data: Data)
    }

    // MARK: - 媒体编码

    public static func encode(_ media: Media) -> Data {
        switch media {
        case .video(let video):
            var out = Data([video.keyframe ? opVideoKey : opVideoDelta])
            out += bigEndian(video.timestampMicros)
            out += video.data
            return out
        case .audio(let audio):
            var out = Data([opAudio])
            out += bigEndian(audio.timestampMicros)
            out += bigEndian32(UInt32(clamping: audio.sampleRate))
            out.append(UInt8(audio.channels & 0xFF))
            out.append(UInt8(audio.streamID & 0xFF))
            out += audio.pcm16
            return out
        case .fmp4Init(let data):
            return Data([opFmp4Init]) + data
        case .fmp4Fragment(let keyframe, let ts, let data):
            var out = Data([keyframe ? opFmp4Key : opFmp4Delta])
            out += bigEndian(ts)
            out += data
            return out
        }
    }

    /// 解析二进制媒体帧；非法操作码/截断/越界抛错。与浏览器端校验一致。
    public static func decodeMedia(_ data: Data) throws -> Media {
        guard let op = data.first else { throw ProtocolError.malformed("空媒体帧") }
        switch op {
        case opVideoKey, opVideoDelta:
            guard data.count >= 9 else { throw ProtocolError.malformed("视频帧头截断") }
            let ts = readBigEndian(data, at: data.startIndex + 1)
            let payload = Data(data[(data.startIndex + 9)...])
            guard !payload.isEmpty else { throw ProtocolError.malformed("空视频负载") }
            guard payload.count <= maxMedia else { throw ProtocolError.limitExceeded("视频帧") }
            return .video(
                VideoPacket(keyframe: op == opVideoKey, timestampMicros: ts, data: payload))
        case opAudio:
            guard data.count >= 15 else { throw ProtocolError.malformed("音频帧头截断") }
            let ts = readBigEndian(data, at: data.startIndex + 1)
            let rate = Int(readBigEndian32(data, at: data.startIndex + 9))
            let channels = Int(data[data.startIndex + 13])
            let streamID = Int(data[data.startIndex + 14])
            let pcm = Data(data[(data.startIndex + 15)...])
            guard (8000...48000).contains(rate) else {
                throw ProtocolError.malformed("采样率不支持：\(rate)")
            }
            guard (1...2).contains(channels) else {
                throw ProtocolError.malformed("声道数不支持：\(channels)")
            }
            let frameBytes = 2 * channels
            guard !pcm.isEmpty, pcm.count % frameBytes == 0 else {
                throw ProtocolError.malformed("PCM 长度与声道不对齐")
            }
            let frames = pcm.count / frameBytes
            guard (1...4096).contains(frames) else {
                throw ProtocolError.malformed("帧数越界：\(frames)")
            }
            return .audio(
                AudioPacket(
                    timestampMicros: ts, sampleRate: rate, channels: channels, streamID: streamID,
                    pcm16: pcm))
        case opFmp4Init:
            let payload = Data(data[(data.startIndex + 1)...])
            guard !payload.isEmpty else { throw ProtocolError.malformed("空 fMP4 init") }
            guard payload.count <= maxMedia else { throw ProtocolError.limitExceeded("fMP4 init") }
            return .fmp4Init(payload)
        case opFmp4Key, opFmp4Delta:
            guard data.count >= 9 else { throw ProtocolError.malformed("fMP4 片段头截断") }
            let ts = readBigEndian(data, at: data.startIndex + 1)
            let payload = Data(data[(data.startIndex + 9)...])
            guard !payload.isEmpty else { throw ProtocolError.malformed("空 fMP4 片段") }
            guard payload.count <= maxMedia else { throw ProtocolError.limitExceeded("fMP4 片段") }
            return .fmp4Fragment(keyframe: op == opFmp4Key, timestampMicros: ts, data: payload)
        default:
            throw ProtocolError.malformed("未知媒体操作码：\(op)")
        }
    }

    // MARK: - 控制消息（文本 JSON）

    public struct Touch: Equatable, Sendable {
        public let id: Int
        public let x: Double
        public let y: Double
        public init(id: Int, x: Double, y: Double) {
            self.id = id
            self.x = x
            self.y = y
        }
    }

    /// 接收页自报的播放情况（每隔几秒一份）。车机浏览器没法接调试器，手机这头只能靠它知道
    /// 「对面到底有没有在放」：走的哪条解码路径、收了多少帧、上屏多少帧、有没有报错。
    public struct ViewerReport: Equatable, Sendable {
        public var viewer: String
        /// `webcodecs` 或 `mse`。
        public var decoder: String
        /// 页面是否处在安全上下文（否则浏览器不给 WebCodecs）。
        public var secureContext: Bool
        /// 页面此刻是否在前台可见。不可见时浏览器会停掉画面刷新，上屏帧数不涨是正常的。
        public var visible: Bool
        /// 正在解的编码串（如 `avc1.64002A`、`hvc1.1.6.L93.B0`）；还没出画面时为空。
        public var codec: String
        public var width: Int
        public var height: Int
        public var framesReceived: Int
        public var framesShown: Int
        /// 按帧到的间隔算，屏上最多画得下几帧（按每秒刷新 60 次；一帧离上一帧不到一个刷新周期的，按隔了几成算）。
        /// 拿它和 `framesShown` 比，分得出「本来就画不下」和「浏览器收到了没画」。老页面不报，为 nil。
        public var framesFit: Int?
        /// 声音状态：`running` / `suspended`（等用户点一下）/ `none`（没有声音）。
        public var audio: String
        public var audioPacketsPlayed: Int
        public var errorCount: Int
        public var lastError: String
        /// 页面状态栏此刻显示的那行字（含「此浏览器解不了 H.265」之类的提示）。
        public var status: String
        /// 浏览器窗口此刻能用来放画面的大小（CSS 像素）；老页面不报，为 0。
        /// 窗口变了（车机上拉动分屏、横竖屏切换）页面会马上再报一次。
        public var viewWidth: Int
        public var viewHeight: Int
        /// 一个 CSS 像素合几个屏幕像素。窗口的屏幕像素数 = 上面两个数各乘它。
        public var pixelRatio: Double

        /// 窗口的屏幕像素数：画面编得比它大，多出来的像素谁也看不见。窗口大小未知时为 nil。
        public var viewPixels: (width: Int, height: Int)? {
            ViewPixels(cssWidth: viewWidth, cssHeight: viewHeight, pixelRatio: pixelRatio).map {
                ($0.width, $0.height)
            }
        }

        public init(
            viewer: String = "", decoder: String = "", secureContext: Bool = false, visible: Bool = true,
            codec: String = "",
            width: Int = 0, height: Int = 0, framesReceived: Int = 0, framesShown: Int = 0,
            framesFit: Int? = nil, audio: String = "none", audioPacketsPlayed: Int = 0, errorCount: Int = 0,
            lastError: String = "",
            status: String = "", viewWidth: Int = 0, viewHeight: Int = 0, pixelRatio: Double = 1
        ) {
            self.viewer = viewer
            self.decoder = decoder
            self.secureContext = secureContext
            self.visible = visible
            self.codec = codec
            self.width = width
            self.height = height
            self.framesReceived = framesReceived
            self.framesShown = framesShown
            self.framesFit = framesFit
            self.audio = audio
            self.audioPacketsPlayed = audioPacketsPlayed
            self.errorCount = errorCount
            self.lastError = lastError
            self.status = status
            self.viewWidth = viewWidth
            self.viewHeight = viewHeight
            self.pixelRatio = pixelRatio
        }
    }

    /// 观众的窗口能用来放画面的大小，按屏幕像素算（CSS 像素 × 设备像素比）。
    public struct ViewPixels: Equatable, Sendable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }

        /// 页面报的是 CSS 像素和设备像素比；窗口大小未知（没报、报 0）时为 nil。
        init?(cssWidth: Int, cssHeight: Int, pixelRatio: Double) {
            guard cssWidth > 0, cssHeight > 0 else { return nil }
            width = Int((Double(cssWidth) * pixelRatio).rounded())
            height = Int((Double(cssHeight) * pixelRatio).rounded())
        }
    }

    public enum Inbound: Equatable, Sendable {
        /// - Parameters:
        ///   - h265: 浏览器自报「WebCodecs 能解 H.265」。没报按不能算。
        ///   - view: 窗口大小。页面在这第一条消息里就带上，手机不用等第一份自报就知道该编多大；老页面不带。
        ///   - follows: 画面多大跟不跟它的屏幕走（`BrowserSizing.followsLeadViewer`）。页面地址带 `follow=0`
        ///     的报 false：只是来看的、自动跑的观众，不该由它替用户定尺寸。没报按 true 算。
        case ready(decoder: String, viewer: String, h265: Bool, view: ViewPixels? = nil, follows: Bool = true)
        case ping(t0: Double)
        case touches([Touch])
        case report(ViewerReport)
        /// 页面要一个关键帧：它得跳到最新的画面，而缓冲里离上一个关键帧太远（要从那个关键帧一路解过来）。
        case keyframe
    }

    /// 一条 `touches` 消息里最多认这么多个触点（十指）；多出来的忽略。
    static let maxTouchPoints = 10

    /// 解析浏览器发来的控制 JSON。未知 `type` 抛错。
    ///
    /// 输入来自网络，任何内容都不能让它崩：数值一律先判有限、再做不会越界的转换
    /// （`Int(1e300)` 这类直接转换在 Swift 里是运行时陷阱，一条消息就能带走整个进程）。
    public static func decodeControl(_ json: Data) throws -> Inbound {
        guard
            let object = try? JSONSerialization.jsonObject(with: json),
            let dict = object as? [String: Any],
            let type = dict["type"] as? String
        else {
            throw ProtocolError.malformed("控制消息非法 JSON")
        }
        switch type {
        case "ready":
            let decoder = dict["decoder"] as? String ?? "mse"
            let view = ViewPixels(
                cssWidth: min(count(dict["viewW"]), maxViewSide),
                cssHeight: min(count(dict["viewH"]), maxViewSide),
                pixelRatio: pixelRatio(dict["dpr"]))
            return .ready(
                decoder: decoder, viewer: text(dict["viewer"], limit: 64),
                h265: dict["h265"] as? Bool ?? false, view: view, follows: dict["follow"] as? Bool ?? true)
        case "ping":
            guard let t0 = numeric(dict["t0"]) else { throw ProtocolError.malformed("ping 缺 t0") }
            return .ping(t0: t0)
        case "touches":
            let raw = dict["points"] as? [[String: Any]] ?? []
            let points = raw.prefix(maxTouchPoints).compactMap { entry -> Touch? in
                guard let x = numeric(entry["x"]), let y = numeric(entry["y"]) else { return nil }
                return Touch(id: touchID(entry["id"]), x: x, y: y)
            }
            return .touches(points)
        case "report":
            return .report(
                ViewerReport(
                    viewer: text(dict["viewer"], limit: 64), decoder: text(dict["decoder"], limit: 16),
                    secureContext: dict["secure"] as? Bool ?? false,
                    visible: dict["visible"] as? Bool ?? true,
                    codec: text(dict["codec"], limit: 48),
                    width: count(dict["width"]), height: count(dict["height"]),
                    framesReceived: count(dict["framesIn"]), framesShown: count(dict["framesShown"]),
                    framesFit: numeric(dict["framesFit"]) == nil ? nil : count(dict["framesFit"]),
                    audio: text(dict["audio"], limit: 16), audioPacketsPlayed: count(dict["audioPlayed"]),
                    errorCount: count(dict["errors"]), lastError: text(dict["lastError"], limit: 200),
                    status: text(dict["status"], limit: 120),
                    viewWidth: min(count(dict["viewW"]), maxViewSide),
                    viewHeight: min(count(dict["viewH"]), maxViewSide),
                    pixelRatio: pixelRatio(dict["dpr"])))
        case "keyframe":
            return .keyframe
        default:
            // 类型名是对面发来的字，不带进错误里（错误会被记进诊断）：只说多长。
            throw ProtocolError.malformed("未知控制消息（类型名 \(type.utf8.count) 字节）")
        }
    }

    public static func encodeFormat(
        decoder: String, codec: String, descriptionBase64: String,
        width: Int, height: Int, fps: Int, name: String
    ) -> Data {
        jsonData([
            "type": "format", "decoder": decoder, "codec": codec,
            "description": descriptionBase64, "width": width, "height": height, "fps": fps,
            "name": name,
        ])
    }

    public static func encodePong(t0: Double, serverMicros: Double) -> Data {
        jsonData(["type": "pong", "t0": t0, "s": serverMicros])
    }

    public static func encodeHello(
        page: String, showTouches: Bool, audio: Bool, securePort: Int
    ) -> Data {
        jsonData([
            "type": "hello", "page": page, "showTouches": showTouches, "audio": audio,
            "securePort": securePort,
        ])
    }

    /// 给人看的提示（接收页显示在状态栏）：`code` 供程序判别，`text` 是说明。
    public static func encodeNotice(code: String, text: String) -> Data {
        jsonData(["type": "notice", "code": code, "text": text])
    }

    /// 这一次投屏收场了，是连接上的最后一条消息。`code` 见 `EndCode`：接收页据此说「没能开始」还是
    /// 「已停止」，而不是回到「正在连接手机」干等。
    public static func encodeEnd(code: EndCode) -> Data {
        jsonData(["type": "end", "code": code.rawValue])
    }

    /// 一次投屏是怎么收场的（从接收端这一头看得出来的那一部分）。
    public enum EndCode: String, Sendable {
        /// 一帧画面都没出过就收场了：手机那边这一次没能开始（或者还没开始就被停了）。
        case notStarted = "not-started"
        /// 出过画面之后收场：停止了（用户停的、或者中途断的——哪一种手机上看得到）。
        case stopped
        /// 不是收场：画面要换个尺寸，这条会话拆了马上重来（`BrowserSizing.followsLeadViewer`）。接收页说
        /// 「正在按此屏幕调整画面」并马上重连，不说停止。老页面不认识这个词，按「已停止」处理，随后照样自己接上。
        case resizing
    }

    // MARK: - 私有

    /// JSON 数值 → 有限的 Double；不是数、或是 NaN/无穷，返回 nil。
    /// 自报里的字符串：不是字符串按空串算，过长截断（内容来自网络，不能让它撑大日志或内存）。
    private static func text(_ value: Any?, limit: Int) -> String {
        String((value as? String ?? "").prefix(limit))
    }

    /// 窗口边长的上限（CSS 像素）：再大的数不是屏幕，是页面在乱报。
    static let maxViewSide = 16384

    /// 设备像素比：没报、不是数、不在 0.25…8 之间的都按 1 算。
    private static func pixelRatio(_ value: Any?) -> Double {
        guard let ratio = numeric(value), ratio >= 0.25, ratio <= 8 else { return 1 }
        return ratio
    }

    /// 自报里的计数：非数、负数按 0 算，过大封顶。
    private static func count(_ value: Any?) -> Int {
        guard let number = numeric(value), number > 0 else { return 0 }
        return Int(min(number, 1_000_000_000_000))
    }

    private static func numeric(_ value: Any?) -> Double? {
        let number: Double
        if let d = value as? Double {
            number = d
        } else if let i = value as? Int {
            number = Double(i)
        } else if let n = value as? NSNumber {
            number = n.doubleValue
        } else {
            return nil
        }
        return number.isFinite ? number : nil
    }

    /// 触点 id：浏览器给的是整数（Pointer Events 的 `pointerId` / Touch 的 `identifier`），只用来区分
    /// 同时按着的几根手指。不是整数、或超出 `Int` 范围的，一律当 0。
    private static func touchID(_ value: Any?) -> Int {
        guard let number = numeric(value) else { return 0 }
        return Int(exactly: number) ?? 0
    }

    private static func jsonData(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    static func bigEndian(_ value: UInt64) -> Data {
        var out = Data(count: 8)
        for i in 0..<8 { out[i] = UInt8((value >> (8 * (7 - i))) & 0xFF) }
        return out
    }

    static func bigEndian32(_ value: UInt32) -> Data {
        var out = Data(count: 4)
        for i in 0..<4 { out[i] = UInt8((value >> (8 * (3 - i))) & 0xFF) }
        return out
    }

    static func readBigEndian(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value = (value << 8) | UInt64(data[offset + i]) }
        return value
    }

    static func readBigEndian32(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 { value = (value << 8) | UInt32(data[offset + i]) }
        return value
    }
}
