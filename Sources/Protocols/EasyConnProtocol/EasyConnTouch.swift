// 本文件的一部分——`0x40010` 那一种触控的解码和坐标反映射——改写自开源项目 DashCast.Ford
// （https://github.com/ccb6d/DashCast.Ford，对照的提交 4d4a4e2）的 `App/EasyConnWire.swift`。
// 那个文件没有文件头；它所在仓库的 `NOTICE` 原文（节选，照抄）：
//
//     This repository is a modified derivative of shaoqilan/DashCast.Haojue:
//     https://github.com/shaoqilan/DashCast.Haojue (base commit 76f193d, version 1.0.0, build 50),
//     which itself is an independently maintained derivative of thomasdye12/tds-car-kit:
//     https://github.com/thomasdye12/tds-car-kit
//     ...
//     This combined project continues to be distributed under GPL-3.0-or-later.
//
// 改写自上游的文件一览见仓库根目录的 `THIRD_PARTY_NOTICES.md`。

import CastLinkCore
import Foundation

/// 亿连触控与坐标反映射。
///
/// 主路径：车机在**控制通道**（iOS Wi-Fi 是 10711，安卓 Wi-Fi 是 10921）发控制包命令 `0x20`，
/// body 18 字节：`[0]eventType(2) [2]x(2) [4]y(2) [6]slot(2) [8]keyCode(2) [10]时间戳(8,小端)`。
/// 时间戳那 8 个字节可有可无（见 `minimumControlBody`）。
/// eventType：1=UP、2=DOWN、3=MOVE、4=系统按键；
/// 触控包的 keyCode 字段未定义（须忽略），按键包的 x/y/slot 无意义。
/// x / y 是**有符号** 16 位。它不是视图内坐标本身，而是「视图内坐标 − 视图在屏区里的留边偏移」：
/// 车机多减了一次偏移（见 `EasyConnCapture.viewOffset`），因此在视图最左边缘可能发来负值（如 -2 / -1）。
/// 解析保留线上原值；把偏移加回去、再把落在画面外的贴回边上，由 `inputEvent` 负责。
/// 多指时每根手指各发一包，`slot` 是手指编号，原样带到上层作 `pointerID`；
/// 能表达几根手指由内容源决定（CarPlay 的触控描述符声明 2 指）。
///
/// 旧参考工程（DashCast）还有业务通道 `0x40010` 的 10 字节触控（本内核保留解析以兼容）。
public enum EasyConnTouch {
    /// 旧参考工程（DashCast）的路径：业务通道命令。
    public static let command: UInt32 = 0x40010
    /// 主路径：控制通道命令。
    public static let controlCommand: UInt32 = 0x20

    /// 收的手指编号：0–9。我们见过的一版车机最多 5 根手指（编号 0–4）；更大的编号不是正常的触控，丢掉。
    public static let slots = 0...9

    public struct Event: Equatable, Sendable {
        public enum Phase: Equatable, Sendable { case down, move, up }
        public let phase: Phase
        /// 线上的原值，有符号，可能为负（见类型说明）。
        public let x: Int
        public let y: Int
        public let slot: Int
    }

    /// 控制通道 0x20 的统一事件：触控（eventType 1..3）或系统按键（eventType 4）。
    /// 注意：触控包的 keyCode 字段（body[8..10)）未定义，须忽略。
    public enum ControlEvent: Equatable, Sendable {
        case touch(Event)
        case key(UInt16)
    }

    /// 系统按键线上码 → 统一按键（HOME=0x412 依次到 RIGHT=0x429）。
    public static let keyCodes: [UInt16: KeyEvent.Key] = [
        0x412: .home, 0x413: .menu, 0x414: .back,
        0x415: .volumeUp, 0x416: .volumeDown,
        0x417: .play, 0x418: .pause, 0x419: .stop,
        0x420: .next, 0x421: .previous, 0x422: .rewind, 0x423: .fastForward,
        0x424: .mute, 0x425: .power,
        0x426: .up, 0x427: .down, 0x428: .left, 0x429: .right,
    ]

    /// 读一个坐标字段：有符号 16 位，原样返回。
    /// 按无符号读的话 -2 会变成 65534，被后面的上界钳到另一侧边缘——点左缘却落在右缘。
    /// 这里不贴边：负值要先加回视图偏移才知道是不是真的出界（-2 加上偏移 2 正好是第 0 列）。
    private static func coordinate(_ body: Data, _ offset: Int) -> Int {
        Int(Int16(truncatingIfNeeded: EasyConnFraming.readLE(body, offset, 2)))
    }

    /// 控制通道 `0x20` 的包最短 10 字节（五个 16 位字段）；末尾 8 字节时间戳可有可无（本端不用时间戳）。
    /// 实测见到的接收端发 18 字节（带时间戳）；按最短 10 字节解析以容忍不带时间戳的格式（10 字节格式未实测）。
    public static let minimumControlBody = 10

    /// 解析控制通道事件（10 字节，或者带时间戳的 18 字节）；未知 eventType 返回 nil。
    public static func parseControlEvent(_ packet: EasyConnFraming.Packet) -> ControlEvent? {
        guard packet.command == controlCommand, packet.body.count >= minimumControlBody else { return nil }
        let eventType = Int(EasyConnFraming.readLE(packet.body, 0, 2))
        if eventType == 4 {
            return .key(UInt16(EasyConnFraming.readLE(packet.body, 8, 2)))
        }
        let x = coordinate(packet.body, 2)
        let y = coordinate(packet.body, 4)
        let slot = Int(EasyConnFraming.readLE(packet.body, 6, 2))
        let phase: Event.Phase
        switch eventType {
        case 1: phase = .up
        case 2: phase = .down
        case 3: phase = .move
        default: return nil
        }
        return .touch(Event(phase: phase, x: x, y: y, slot: slot))
    }

    /// 解析控制通道触控；按键返回 nil。
    public static func parseControl(_ packet: EasyConnFraming.Packet) -> Event? {
        guard case .touch(let event)? = parseControlEvent(packet) else { return nil }
        return event
    }

    /// 系统按键线上码映射到统一 InputEvent；未知码返回 nil。
    public static func keyInputEvent(code: UInt16) -> InputEvent? {
        keyCodes[code].map { .key(KeyEvent($0)) }
    }

    /// 解析旧参考工程的 10 字节单指触摸；按键(keyCode != 0)或多指(slot != 0)返回 nil。
    public static func parse(_ packet: EasyConnFraming.Packet) -> Event? {
        guard packet.command == command, packet.body.count == 10 else { return nil }
        let eventType = Int(EasyConnFraming.readLE(packet.body, 0, 2))
        let x = coordinate(packet.body, 2)
        let y = coordinate(packet.body, 4)
        let slot = Int(EasyConnFraming.readLE(packet.body, 6, 2))
        let keyCode = Int(EasyConnFraming.readLE(packet.body, 8, 2))
        guard keyCode == 0, slot == 0 else { return nil }
        let phase: Event.Phase
        switch eventType & 0xFF {
        case 0: phase = .down
        case 2: phase = .move
        case 1, 3: phase = .up
        default: return nil
        }
        return Event(phase: phase, x: x, y: y, slot: slot)
    }

    /// 把车机画面坐标反映射回等比缩放前的逻辑坐标（居中 letterbox）；宽高一致时 1:1。
    public static func mapToSource(
        x: Int, y: Int,
        captureWidth: Int, captureHeight: Int,
        sourceWidth: Int, sourceHeight: Int
    ) -> (x: Int, y: Int)? {
        guard captureWidth > 0, captureHeight > 0, sourceWidth > 0, sourceHeight > 0 else { return nil }
        let scale = min(
            Double(captureWidth) / Double(sourceWidth),
            Double(captureHeight) / Double(sourceHeight))
        guard scale > 0 else { return nil }
        let originX = (Double(captureWidth) - Double(sourceWidth) * scale) / 2.0
        let originY = (Double(captureHeight) - Double(sourceHeight) * scale) / 2.0
        let mappedX = Int(((Double(x) - originX) / scale).rounded())
        let mappedY = Int(((Double(y) - originY) / scale).rounded())
        return (min(max(mappedX, 0), sourceWidth - 1), min(max(mappedY, 0), sourceHeight - 1))
    }

    /// 映射到统一 InputEvent（归一化坐标）。
    ///
    /// - Parameters:
    ///   - captureWidth/captureHeight: 车机镜像视图的像素尺寸（`EasyConnCapture.viewSize`）。
    ///   - offsetX/offsetY: 视图在屏区里的留边偏移（`EasyConnCapture.viewOffset`）。车机发来的坐标少了
    ///     这么多，这里加回去；加回去之后仍为负的才是真的出界，贴到 0。
    ///     上界不在这里管：归一化之后由各内容源按自己的画面范围处理。
    public static func inputEvent(
        from event: Event,
        captureWidth: Int, captureHeight: Int,
        offsetX: Int = 0, offsetY: Int = 0
    ) -> InputEvent? {
        guard captureWidth > 0, captureHeight > 0 else { return nil }
        let nx = Double(max(0, event.x + offsetX)) / Double(captureWidth)
        let ny = Double(max(0, event.y + offsetY)) / Double(captureHeight)
        let phase: TouchEvent.Phase
        switch event.phase {
        case .down: phase = .began
        case .move: phase = .moved
        case .up: phase = .ended
        }
        return .touch(
            TouchEvent(phase: phase, point: NormalizedPoint(x: nx, y: ny), pointerID: event.slot))
    }
}
