import BrowserReceiver
import CastLinkPorts
import Foundation
import VideoFraming

/// `castlink-preview mux <输入.h264> <输出.mp4>`：把 H.264 基本流离线复用成 fragmented MP4。
///
/// 用的是浏览器会话下发 MSE 时的同一个 `Fmp4StreamPackager`，所以这里的产物就是浏览器
/// `SourceBuffer` 收到的字节，可以拿 ffprobe / 任意播放器独立检查。
enum MuxCommand {
    static func run(_ raw: [String]) throws {
        let arguments = try Arguments(raw, valueOptions: ["fps"], flagOptions: [])
        guard arguments.positional.count == 2 else {
            throw ToolError("用法：castlink-preview mux <输入.h264> <输出.mp4> [--fps 30]")
        }
        let fps = try arguments.int("fps", default: 30, in: 1...240)
        let input = URL(fileURLWithPath: arguments.positional[0])
        let output = URL(fileURLWithPath: arguments.positional[1])

        guard let stream = try? Data(contentsOf: input) else {
            throw ToolError("读不了输入文件：\(input.path)")
        }
        // 按扩展名认编码：.h265 / .hevc / .265 是 H.265，其余按 H.264。
        let isHEVC = ["h265", "hevc", "265"].contains(input.pathExtension.lowercased())
        let codec: VideoCodec = isHEVC ? .h265 : .h264
        struct Frame {
            let annexB: Data
            let isKeyframe: Bool
            let hasBSlice: Bool
        }
        let units: [Frame]
        if isHEVC {
            units = HEVCAccessUnitSplitter.split(stream).map {
                Frame(annexB: $0.annexB, isKeyframe: $0.isKeyframe, hasBSlice: false)
            }
        } else {
            var splitter = H264AccessUnitSplitter()
            units = (splitter.append(stream) + splitter.finish()).map {
                Frame(annexB: $0.annexB, isKeyframe: $0.isKeyframe, hasBSlice: $0.hasBSlice)
            }
        }
        guard !units.isEmpty else {
            throw ToolError("没切出任何帧：\(input.path) 不是 Annex-B 基本流？")
        }

        let timescale: UInt32 = 90000
        var packager = Fmp4StreamPackager(
            fallbackWidth: 0, fallbackHeight: 0, frameDuration: timescale / UInt32(fps),
            timescale: timescale, codec: codec)
        var mp4 = Data()
        var fragments = 0
        var keyframes = 0
        var initSegments: [String] = []
        for unit in units {
            for item in packager.push(annexB: unit.annexB, keyframe: unit.isKeyframe) {
                switch item {
                case .initSegment(let data, let codec, let width, let height):
                    mp4 += data
                    initSegments.append("\(codec) \(width)x\(height)")
                case .fragment(let data, let keyframe):
                    mp4 += data
                    fragments += 1
                    if keyframe { keyframes += 1 }
                }
            }
        }
        guard fragments > 0 else {
            throw ToolError("码流里没有带 SPS/PPS 的关键帧，无法生成 init 段")
        }
        do {
            try mp4.write(to: output)
        } catch {
            throw ToolError("写不了输出文件：\(output.path)")
        }

        let dropped = units.count - fragments
        let bFrames = units.filter(\.hasBSlice).count
        log("输入 \(units.count) 帧 → 输出 \(fragments) 片（关键帧 \(keyframes)），\(mp4.count) 字节 → \(output.path)")
        log("init 段 \(initSegments.count) 个：\(initSegments.joined(separator: "；"))")
        if dropped > 0 { log("首个关键帧之前有 \(dropped) 帧无法起解，已丢弃") }
        if bFrames > 0 {
            log("⚠ 有 \(bFrames) 帧含 B 切片：码流有帧重排，本复用器按解码序即显示序处理（投屏码流不该有 B 帧），画面顺序会错。")
            log("  重新编码时加 -bf 0（x264）即可。")
        }
    }
}
