import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

final class BrowserWireTests: XCTestCase {

    func testVideoRoundTrip() throws {
        for keyframe in [true, false] {
            let packet = BrowserWire.VideoPacket(
                keyframe: keyframe, timestampMicros: 0x0102_0304_0506_0708,
                data: Data([0xAA, 0xBB, 0xCC]))
            let encoded = BrowserWire.encode(.video(packet))
            XCTAssertEqual(encoded.first, keyframe ? 1 : 2)
            XCTAssertEqual(try BrowserWire.decodeMedia(encoded), .video(packet))
        }
    }

    func testAudioRoundTrip() throws {
        let packet = BrowserWire.AudioPacket(
            timestampMicros: 123_456, sampleRate: 48000, channels: 2, streamID: 7,
            pcm16: Data([0, 1, 2, 3, 4, 5, 6, 7]))  // 2 帧 * 2 声道 * 2 字节
        let encoded = BrowserWire.encode(.audio(packet))
        XCTAssertEqual(encoded.first, 3)
        XCTAssertEqual(try BrowserWire.decodeMedia(encoded), .audio(packet))
    }

    func testTimestampBigEndian() {
        let data = BrowserWire.bigEndian(0x0102_0304_0506_0708)
        XCTAssertEqual(Array(data), [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(BrowserWire.readBigEndian(data, at: 0), 0x0102_0304_0506_0708)
    }

    func testDecodeRejectsBadMedia() {
        XCTAssertThrowsError(try BrowserWire.decodeMedia(Data()))  // 空
        XCTAssertThrowsError(try BrowserWire.decodeMedia(Data([9, 0, 0])))  // 未知操作码
        XCTAssertThrowsError(try BrowserWire.decodeMedia(Data([1, 0, 0])))  // 视频头截断
        XCTAssertThrowsError(try BrowserWire.decodeMedia(Data([1] + Array(repeating: 0, count: 8))))  // 空负载
    }

    func testDecodeRejectsBadAudio() {
        func audio(rate: UInt32, ch: UInt8, pcmLen: Int) -> Data {
            var d = Data([3]) + BrowserWire.bigEndian(0)
            d += BrowserWire.bigEndian32(rate)
            d.append(ch)
            d.append(0)  // stream
            d += Data(count: pcmLen)
            return d
        }
        XCTAssertThrowsError(try BrowserWire.decodeMedia(audio(rate: 100, ch: 2, pcmLen: 4)))  // 采样率
        XCTAssertThrowsError(try BrowserWire.decodeMedia(audio(rate: 48000, ch: 3, pcmLen: 6)))  // 声道
        XCTAssertThrowsError(try BrowserWire.decodeMedia(audio(rate: 48000, ch: 2, pcmLen: 5)))  // 不对齐
        XCTAssertThrowsError(try BrowserWire.decodeMedia(audio(rate: 48000, ch: 2, pcmLen: 0)))  // 空 PCM
        XCTAssertThrowsError(try BrowserWire.decodeMedia(Data([3, 0, 0])))  // 头截断
    }

    func testDecodeControlReady() throws {
        let json = Data("{\"type\":\"ready\",\"decoder\":\"webcodecs\",\"viewer\":\"abc\"}".utf8)
        XCTAssertEqual(
            try BrowserWire.decodeControl(json), .ready(decoder: "webcodecs", viewer: "abc", h265: false),
            "没报 h265 能力按「不能解」算")
    }

    /// 页面要一个关键帧（它得跳到最新，缓冲里离上一个关键帧又太远）：一条不带别的东西的消息。
    func testDecodeControlKeyframeRequest() throws {
        XCTAssertEqual(try BrowserWire.decodeControl(Data(#"{"type":"keyframe"}"#.utf8)), .keyframe)
        XCTAssertEqual(
            try BrowserWire.decodeControl(Data(#"{"type":"keyframe","extra":[1,2,3]}"#.utf8)), .keyframe,
            "多带的东西不看")
    }

    func testDecodeControlReadyCarriesH265Capability() throws {
        func ready(_ extra: String) throws -> BrowserWire.Inbound {
            try BrowserWire.decodeControl(
                Data(#"{"type":"ready","decoder":"webcodecs","viewer":"v"\#(extra)}"#.utf8))
        }
        XCTAssertEqual(try ready(#","h265":true"#), .ready(decoder: "webcodecs", viewer: "v", h265: true))
        XCTAssertEqual(try ready(#","h265":false"#), .ready(decoder: "webcodecs", viewer: "v", h265: false))
        XCTAssertEqual(
            try ready(#","h265":"yes""#), .ready(decoder: "webcodecs", viewer: "v", h265: false),
            "不是布尔值的不认")
    }

    /// 回归：触点 id 是 JSON 里的任意数。`Int(1e300)` 这种直接转换是运行时陷阱——实测对着真实服务发一条
    /// `{"type":"touches","points":[{"id":1e300,…}]}`，整个进程就崩了（SIGILL）。
    func testDecodeControlSurvivesOutOfRangeTouchIDs() throws {
        for id in ["1e300", "-1e300", "9223372036854775808", "-1e19", "1.5", "1e19"] {
            let json = Data(#"{"type":"touches","points":[{"id":\#(id),"x":0.5,"y":0.25}]}"#.utf8)
            XCTAssertEqual(
                try BrowserWire.decodeControl(json), .touches([BrowserWire.Touch(id: 0, x: 0.5, y: 0.25)]),
                "id=\(id)：表示不了的 id 当 0")
        }
        // 表示得了的照常保留（含负数与大数）。
        for id in [0, 1, 2, 77, -3, 4_000_000_000, 1 << 53] {
            let json = Data(#"{"type":"touches","points":[{"id":\#(id),"x":0.5,"y":0.25}]}"#.utf8)
            XCTAssertEqual(
                try BrowserWire.decodeControl(json), .touches([BrowserWire.Touch(id: id, x: 0.5, y: 0.25)]))
        }
        // id 不是数（老式鼠标回退路径发的是 "m"）→ 0。
        let mouse = Data(#"{"type":"touches","points":[{"id":"m","x":0.5,"y":0.25}]}"#.utf8)
        XCTAssertEqual(
            try BrowserWire.decodeControl(mouse), .touches([BrowserWire.Touch(id: 0, x: 0.5, y: 0.25)]))
    }

    func testDecodeControlCapsTouchPointCount() throws {
        let many = (0..<500).map { #"{"id":\#($0),"x":0.5,"y":0.5}"# }.joined(separator: ",")
        let json = Data(#"{"type":"touches","points":[\#(many)]}"#.utf8)
        guard case .touches(let points) = try BrowserWire.decodeControl(json) else {
            return XCTFail("应解析为 touches")
        }
        XCTAssertEqual(points.map(\.id), Array(0..<10), "只认前十个触点")
    }

    /// 结构化模糊：随机字节几乎凑不出合法 JSON，根本走不到字段解析（上面那个「模糊」测不到这一层）。
    /// 这里生成**合法 JSON**、字段取各种刁钻的值，要求解析永不崩；解析出的触点再喂给状态机。
    func testStructuredControlFuzzNeverCrashes() {
        var rng = SeededGenerator()
        let scalars = [
            "0", "1", "-1", "2", "0.5", "1e300", "-1e300", "1e-300", "1e19", "-1e19", "9223372036854775807",
            "9223372036854775808", "-9223372036854775808", "18446744073709551616",
            "123456789012345678901234567890",
            "1.7976931348623157e308", "4.9e-324", "true", "false", "null", "\"m\"", "\"\"", "\"1e300\"", "[]",
            "{}", "[1,2]", "{\"id\":1}", "0.1", "255", "256", "65536", "4294967296", "-0", "-0.0", "3.0",
        ]
        func scalar() -> String { scalars.randomElement(using: &rng) ?? "0" }
        func point() -> String {
            var fields: [String] = []
            for key in ["id", "x", "y"] where Int.random(in: 0..<8, using: &rng) != 0 {
                fields.append("\"\(key)\":\(scalar())")
            }
            return "{" + fields.joined(separator: ",") + "}"
        }
        var tracker = TouchTracker()
        var decoded = 0
        for _ in 0..<20000 {
            let json: String
            switch Int.random(in: 0..<5, using: &rng) {
            case 0:
                let count = Int.random(in: 0...14, using: &rng)
                let points =
                    Int.random(in: 0..<10, using: &rng) == 0
                    ? scalar() : "[" + (0..<count).map { _ in point() }.joined(separator: ",") + "]"
                json = "{\"type\":\"touches\",\"points\":\(points)}"
            case 1:
                json = "{\"type\":\"ping\",\"t0\":\(scalar())}"
            case 2:
                json =
                    "{\"type\":\"ready\",\"decoder\":\(scalar()),\"viewer\":\(scalar()),\"h265\":\(scalar())}"
            case 3:
                var fields = ["\"type\":\"report\""]
                for key in [
                    "viewer", "decoder", "secure", "codec", "width", "height", "framesIn", "framesShown",
                    "framesFit", "audio",
                    "audioPlayed", "errors", "lastError", "viewW", "viewH", "dpr",
                ] where Int.random(in: 0..<6, using: &rng) != 0 {
                    fields.append("\"\(key)\":\(scalar())")
                }
                json = "{" + fields.joined(separator: ",") + "}"
            default:
                json = "{\"type\":\(scalar()),\"points\":\(scalar()),\"t0\":\(scalar())}"
            }
            guard let inbound = try? BrowserWire.decodeControl(Data(json.utf8)) else { continue }
            decoded += 1
            switch inbound {
            case .touches(let points):
                XCTAssertLessThanOrEqual(points.count, 10)
                for point in points { XCTAssertTrue(point.x.isFinite && point.y.isFinite, json) }
                for event in tracker.update(points) {
                    guard case .touch(let touch) = event else { continue }
                    XCTAssertTrue((0..<10).contains(touch.pointerID), "槽位越界：\(json)")
                }
            case .ping(let t0):
                XCTAssertTrue(t0.isFinite, json)
                XCTAssertFalse(BrowserWire.encodePong(t0: t0, serverMicros: 1).isEmpty, json)
            case .ready, .keyframe:
                break
            case .report(let report):
                for value in [
                    report.width, report.height, report.framesReceived, report.framesShown,
                    report.audioPacketsPlayed, report.errorCount, report.framesFit ?? 0,
                ] {
                    XCTAssertTrue((0...1_000_000_000_000).contains(value), json)
                }
                XCTAssertLessThanOrEqual(report.lastError.count, 200, json)
                XCTAssertTrue((0...BrowserWire.maxViewSide).contains(report.viewWidth), json)
                XCTAssertTrue((0...BrowserWire.maxViewSide).contains(report.viewHeight), json)
                XCTAssertTrue((0.25...8).contains(report.pixelRatio), json)
                if let pixels = report.viewPixels {
                    XCTAssertTrue(pixels.width > 0 && pixels.height > 0, json)
                }
            }
        }
        XCTAssertGreaterThan(decoded, 5000, "大部分用例应当走到了字段解析这一层，否则这个模糊没测到东西")
    }

    func testDecodeViewerReport() throws {
        let json = Data(
            #"""
            {"type":"report","viewer":"v-1","decoder":"mse","secure":false,"visible":false,"codec":"hvc1.1.6.L93.B0",
             "width":1280,"height":720,"framesIn":300,"framesShown":298,"audio":"suspended","audioPlayed":0,
             "errors":1,"lastError":"解码出错：boom","status":"CastLink 1280x720 30fps MSE",
             "viewW":954,"viewH":672,"dpr":1.5}
            """#.utf8)
        XCTAssertEqual(
            try BrowserWire.decodeControl(json),
            .report(
                BrowserWire.ViewerReport(
                    viewer: "v-1", decoder: "mse", secureContext: false, visible: false,
                    codec: "hvc1.1.6.L93.B0",
                    width: 1280,
                    height: 720, framesReceived: 300, framesShown: 298, audio: "suspended",
                    audioPacketsPlayed: 0,
                    errorCount: 1, lastError: "解码出错：boom", status: "CastLink 1280x720 30fps MSE",
                    viewWidth: 954, viewHeight: 672, pixelRatio: 1.5)))
    }

    /// 「按帧到的间隔屏上最多画得下几帧」：报了才有；老页面不报、报的不是数，都是「不知道」，不是 0。
    func testViewerReportFramesThatCouldHaveBeenShown() throws {
        func fit(_ fields: String) throws -> Int? {
            guard
                case .report(let report) = try BrowserWire.decodeControl(
                    Data(#"{"type":"report","framesIn":300,"framesShown":250\#(fields)}"#.utf8))
            else { throw ProtocolError.malformed("应解析为 report") }
            return report.framesFit
        }
        XCTAssertEqual(try fit(#","framesFit":298"#), 298)
        XCTAssertEqual(try fit(#","framesFit":0"#), 0, "报的就是 0")
        XCTAssertEqual(try fit(#","framesFit":-7"#), 0, "负数按 0 算")
        XCTAssertEqual(try fit(#","framesFit":1e300"#), 1_000_000_000_000, "过大封顶")
        XCTAssertNil(try fit(""), "老页面不报：不知道")
        XCTAssertNil(try fit(#","framesFit":"298""#), "不是数：不知道")
        XCTAssertNil(try fit(#","framesFit":null"#))
    }

    /// 窗口的屏幕像素数 = CSS 像素 × 设备像素比。老页面不报窗口大小：未知，不是「0×0 的窗口」。
    func testViewerReportWindowSize() throws {
        func report(_ fields: String) throws -> BrowserWire.ViewerReport {
            guard
                case .report(let report) = try BrowserWire.decodeControl(
                    Data(#"{"type":"report"\#(fields)}"#.utf8))
            else { throw ProtocolError.malformed("应解析为 report") }
            return report
        }
        let wide = try report(#","viewW":1908,"viewH":672"#)
        XCTAssertEqual(wide.pixelRatio, 1, "没报设备像素比按 1 算")
        XCTAssertEqual(wide.viewPixels?.width, 1908)
        XCTAssertEqual(wide.viewPixels?.height, 672)
        let dense = try report(#","viewW":640,"viewH":360,"dpr":2.625"#)
        XCTAssertEqual(dense.viewPixels?.width, 1680)
        XCTAssertEqual(dense.viewPixels?.height, 945)
        XCTAssertNil(try report("").viewPixels, "老页面不报：未知")
        XCTAssertNil(try report(#","viewW":0,"viewH":672"#).viewPixels, "有一边是 0：未知")

        // 来自网络的数：离谱的设备像素比按 1 算，离谱的边长封顶。
        for ratio in ["0", "-2", "0.1", "9", "1e300", #""2""#, "null"] {
            XCTAssertEqual(try report(#","viewW":100,"viewH":100,"dpr":\#(ratio)"#).pixelRatio, 1, ratio)
        }
        let huge = try report(#","viewW":1e12,"viewH":-5,"dpr":8"#)
        XCTAssertEqual(huge.viewWidth, BrowserWire.maxViewSide)
        XCTAssertEqual(huge.viewHeight, 0)
        XCTAssertEqual(huge.pixelRatio, 8)
    }

    /// 自报的内容来自网络：缺字段、类型不对、数值离谱、字符串超长都不能出事。
    func testViewerReportToleratesGarbage() throws {
        let long = String(repeating: "x", count: 5000)
        let json = Data(
            #"{"type":"report","viewer":7,"decoder":"\#(long)","width":-5,"height":1e300,"framesIn":"3","lastError":"\#(long)"}"#
                .utf8)
        guard case .report(let report) = try BrowserWire.decodeControl(json) else {
            return XCTFail("应解析为 report")
        }
        XCTAssertEqual(report.viewer, "", "不是字符串按空串算")
        XCTAssertEqual(report.decoder.count, 16, "过长截断")
        XCTAssertEqual(report.width, 0, "负数按 0 算")
        XCTAssertEqual(report.height, 1_000_000_000_000, "过大封顶")
        XCTAssertEqual(report.framesReceived, 0, "不是数按 0 算")
        XCTAssertEqual(report.lastError.count, 200)
        XCTAssertEqual(report.audio, "")
    }

    /// 不认得的控制消息：错误里只说类型名多长，不带对面发来的那个字（错误会被记进诊断）。
    func testAnUnknownControlMessageIsReportedWithoutItsName() {
        let json = Data("{\"type\":\"SECRET-TYPE-NAME\",\"x\":1}".utf8)
        XCTAssertThrowsError(try BrowserWire.decodeControl(json)) { error in
            XCTAssertEqual(error as? ProtocolError, .malformed("未知控制消息（类型名 16 字节）"))
            XCTAssertFalse("\(error)".contains("SECRET"))
        }
    }

    func testDecodeControlPing() throws {
        let json = Data("{\"type\":\"ping\",\"t0\":12345.5}".utf8)
        XCTAssertEqual(try BrowserWire.decodeControl(json), .ping(t0: 12345.5))
    }

    func testDecodeControlTouches() throws {
        let json = Data(
            "{\"type\":\"touches\",\"points\":[{\"id\":1,\"x\":0.5,\"y\":0.25},{\"id\":2,\"x\":0,\"y\":1}]}"
                .utf8)
        XCTAssertEqual(
            try BrowserWire.decodeControl(json),
            .touches([
                BrowserWire.Touch(id: 1, x: 0.5, y: 0.25),
                BrowserWire.Touch(id: 2, x: 0, y: 1),
            ]))
    }

    /// 页面拿滚轮 / 触控板合成的手指编号是 -1、-2：负数照原样读出来，不当成坏编号归到 0（那样两根就成了一根）。
    func testDecodeControlKeepsTheNegativeIDsOfFingersSynthesizedFromTheWheel() throws {
        let json = Data(
            "{\"type\":\"touches\",\"points\":[{\"id\":-1,\"x\":0.4,\"y\":0.5},{\"id\":-2,\"x\":0.6,\"y\":0.5}]}"
                .utf8)
        XCTAssertEqual(
            try BrowserWire.decodeControl(json),
            .touches([
                BrowserWire.Touch(id: -1, x: 0.4, y: 0.5),
                BrowserWire.Touch(id: -2, x: 0.6, y: 0.5),
            ]))
    }

    func testDecodeControlTouchesFiltersBadPoints() throws {
        // 第一个点缺 y 被过滤；第二个点缺 id 用默认 0；t0 用整型。
        let json = Data(
            "{\"type\":\"touches\",\"points\":[{\"id\":9,\"x\":0.1},{\"x\":0.2,\"y\":0.3}]}".utf8)
        XCTAssertEqual(
            try BrowserWire.decodeControl(json), .touches([BrowserWire.Touch(id: 0, x: 0.2, y: 0.3)]))
    }

    func testDecodeControlPingInteger() throws {
        XCTAssertEqual(
            try BrowserWire.decodeControl(Data("{\"type\":\"ping\",\"t0\":42}".utf8)), .ping(t0: 42))
    }

    func testDecodeAudioTooManyFrames() {
        var d = Data([3]) + BrowserWire.bigEndian(0) + BrowserWire.bigEndian32(48000)
        d.append(2)  // channels
        d.append(0)  // stream
        d += Data(count: 4097 * 4)  // 4097 帧 > 上限 4096
        XCTAssertThrowsError(try BrowserWire.decodeMedia(d))
    }

    func testDecodeControlEmptyTouches() throws {
        XCTAssertEqual(
            try BrowserWire.decodeControl(Data("{\"type\":\"touches\",\"points\":[]}".utf8)),
            .touches([]))
    }

    func testDecodeControlRejectsUnknownAndBad() {
        XCTAssertThrowsError(try BrowserWire.decodeControl(Data("{\"type\":\"nope\"}".utf8)))
        XCTAssertThrowsError(try BrowserWire.decodeControl(Data("not json".utf8)))
        XCTAssertThrowsError(try BrowserWire.decodeControl(Data("{\"type\":\"ping\"}".utf8)))  // 缺 t0
    }

    func testEncodeControlJSON() throws {
        let format = BrowserWire.encodeFormat(
            decoder: "webcodecs", codec: "avc1.42E01E", descriptionBase64: "AAA=",
            width: 1920, height: 720, fps: 30, name: "H.264")
        let parsed = try JSONSerialization.jsonObject(with: format) as? [String: Any]
        XCTAssertEqual(parsed?["type"] as? String, "format")
        XCTAssertEqual(parsed?["width"] as? Int, 1920)

        let pong = BrowserWire.encodePong(t0: 1, serverMicros: 2)
        XCTAssertEqual(
            (try JSONSerialization.jsonObject(with: pong) as? [String: Any])?["type"] as? String,
            "pong")

        let hello = BrowserWire.encodeHello(
            page: "v1", showTouches: true, audio: true, securePort: 443)
        XCTAssertEqual(
            (try JSONSerialization.jsonObject(with: hello) as? [String: Any])?["securePort"] as? Int,
            443)
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<3000 {
            let n = Int.random(in: 0...40, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? BrowserWire.decodeMedia(data)
            _ = try? BrowserWire.decodeControl(data)
        }
    }
}
