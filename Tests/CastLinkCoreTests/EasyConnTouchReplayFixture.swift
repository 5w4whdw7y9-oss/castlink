import Foundation

/// 录下来的 46 条亿连控制通道 0x20 触控报文，供回放用例使用（由脚本逐条转成 Swift 常量）。
/// 请求尺寸 1908×672，码流（视图）尺寸 1904×672。
///
/// 每条报文 26 字节 = 8 字节头（命令 0x0020、体长 18、4 字节 0）+ 18 字节体：
/// `[0:2] eventType（1 抬起 / 2 按下 / 3 移动）  [2:4] x（**有符号** 16 位）  [4:6] y（有符号 16 位）
/// [6:8] slot  [8:10] keyCode（占位 0xffff，须忽略）  [10:18] 时间戳`。`x` / `y` 是按有符号读出的实测值。
enum EasyConnTouchReplayFixture {
    struct Packet {
        let rawHex: String
        let phase: String
        let x: Int
        let y: Int
        let slot: Int

        var bytes: Data {
            var out = Data()
            var index = rawHex.startIndex
            while index < rawHex.endIndex {
                let next = rawHex.index(index, offsetBy: 2)
                out.append(UInt8(rawHex[index..<next], radix: 16) ?? 0)
                index = next
            }
            return out
        }
    }

    struct Case {
        let name: String
        let note: String
        let packets: [Packet]
    }

    static let streamWidth = 1904
    static let streamHeight = 672
    static let requestedWidth = 1908
    static let requestedHeight = 672

    static func named(_ name: String) -> Case {
        guard let found = cases.first(where: { $0.name == name }) else { fatalError("夹具里没有 \(name)") }
        return found
    }

    static let cases: [Case] = [
        Case(
            name: "surface_left_edge_0",
            note: "videoSurfaceView local x=0 -> double-subtract offsetX=2 yields -2 (0xfffe)",
            packets: [
                Packet(
                    rawHex: "20001200000000000200feff00000000ffffa19cc40200000000", phase: "down", x: -2,
                    y: 0, slot: 0),
                Packet(
                    rawHex: "20001200000000000100feff00000000ffffa19cc40200000000", phase: "up", x: -2, y: 0,
                    slot: 0),
            ]),
        Case(
            name: "surface_left_edge_1",
            note: "videoSurfaceView local x=1 -> double-subtract offsetX=2 yields -1 (0xffff)",
            packets: [
                Packet(
                    rawHex: "20001200000000000200ffff00000000fffff99dc40200000000", phase: "down", x: -1,
                    y: 0, slot: 0),
                Packet(
                    rawHex: "20001200000000000100ffff00000000fffff99dc40200000000", phase: "up", x: -1, y: 0,
                    slot: 0),
            ]),
        Case(
            name: "top_left_origin", note: "first non-negative x=0, y=0",
            packets: [
                Packet(
                    rawHex: "20001200000000000200000000000000ffff6d9fc40200000000", phase: "down", x: 0, y: 0,
                    slot: 0),
                Packet(
                    rawHex: "20001200000000000100000000000000ffff6e9fc40200000000", phase: "up", x: 0, y: 0,
                    slot: 0),
            ]),
        Case(
            name: "quarter_476_168", note: "1:1 in 1904x672 space -> (476, 168)",
            packets: [
                Packet(
                    rawHex: "20001200000000000200dc01a8000000ffffc5a0c40200000000", phase: "down", x: 476,
                    y: 168, slot: 0),
                Packet(
                    rawHex: "20001200000000000100dc01a8000000ffffc6a0c40200000000", phase: "up", x: 476,
                    y: 168, slot: 0),
            ]),
        Case(
            name: "center_952_336", note: "center of 1904x672 stream -> (952, 336)",
            packets: [
                Packet(
                    rawHex: "20001200000000000200b80350010000ffff1aa2c40200000000", phase: "down", x: 952,
                    y: 336, slot: 0),
                Packet(
                    rawHex: "20001200000000000100b80350010000ffff1aa2c40200000000", phase: "up", x: 952,
                    y: 336, slot: 0),
            ]),
        Case(
            name: "top_right_edge", note: "rightmost pixel of videoSurfaceView -> (1901, 0)",
            packets: [
                Packet(
                    rawHex: "200012000000000002006d0700000000ffff71a3c40200000000", phase: "down", x: 1901,
                    y: 0, slot: 0),
                Packet(
                    rawHex: "200012000000000001006d0700000000ffff71a3c40200000000", phase: "up", x: 1901,
                    y: 0, slot: 0),
            ]),
        Case(
            name: "bottom_left_corner", note: "bottom-left -> (0, 671)",
            packets: [
                Packet(
                    rawHex: "2000120000000000020000009f020000ffffc6a4c40200000000", phase: "down", x: 0,
                    y: 671, slot: 0),
                Packet(
                    rawHex: "2000120000000000010000009f020000ffffc7a4c40200000000", phase: "up", x: 0, y: 671,
                    slot: 0),
            ]),
        Case(
            name: "bottom_right_corner", note: "bottom-right -> (1901, 671)",
            packets: [
                Packet(
                    rawHex: "200012000000000002006d079f020000ffff1aa6c40200000000", phase: "down", x: 1901,
                    y: 671, slot: 0),
                Packet(
                    rawHex: "200012000000000001006d079f020000ffff1aa6c40200000000", phase: "up", x: 1901,
                    y: 671, slot: 0),
            ]),
        Case(
            name: "single_finger_swipe", note: "DOWN (200,200) -> MOVE* -> UP (600,400)",
            packets: [
                Packet(
                    rawHex: "20001200000000000200c800c8000000ffffe9a8c40200000000", phase: "down", x: 200,
                    y: 200, slot: 0),
                Packet(
                    rawHex: "20001200000000000300ec00da000000ffff08a9c40200000000", phase: "move", x: 236,
                    y: 218, slot: 0),
                Packet(
                    rawHex: "200012000000000003000801e8000000ffff19a9c40200000000", phase: "move", x: 264,
                    y: 232, slot: 0),
                Packet(
                    rawHex: "200012000000000003002301f5000000ffff29a9c40200000000", phase: "move", x: 291,
                    y: 245, slot: 0),
                Packet(
                    rawHex: "200012000000000003003e0103010000ffff3aa9c40200000000", phase: "move", x: 318,
                    y: 259, slot: 0),
                Packet(
                    rawHex: "20001200000000000300590110010000ffff4ba9c40200000000", phase: "move", x: 345,
                    y: 272, slot: 0),
                Packet(
                    rawHex: "2000120000000000030073011d010000ffff5ca9c40200000000", phase: "move", x: 371,
                    y: 285, slot: 0),
                Packet(
                    rawHex: "200012000000000003008e012b010000ffff6da9c40200000000", phase: "move", x: 398,
                    y: 299, slot: 0),
                Packet(
                    rawHex: "20001200000000000300a90138010000ffff7ea9c40200000000", phase: "move", x: 425,
                    y: 312, slot: 0),
                Packet(
                    rawHex: "20001200000000000300c40146010000ffff8ea9c40200000000", phase: "move", x: 452,
                    y: 326, slot: 0),
                Packet(
                    rawHex: "20001200000000000300de0153010000ffff9fa9c40200000000", phase: "move", x: 478,
                    y: 339, slot: 0),
                Packet(
                    rawHex: "20001200000000000300f90160010000ffffb0a9c40200000000", phase: "move", x: 505,
                    y: 352, slot: 0),
                Packet(
                    rawHex: "2000120000000000030014026e010000ffffc1a9c40200000000", phase: "move", x: 532,
                    y: 366, slot: 0),
                Packet(
                    rawHex: "200012000000000003002f027b010000ffffd2a9c40200000000", phase: "move", x: 559,
                    y: 379, slot: 0),
                Packet(
                    rawHex: "200012000000000003004b0289010000ffffe3a9c40200000000", phase: "move", x: 587,
                    y: 393, slot: 0),
                Packet(
                    rawHex: "20001200000000000100580290010000ffffe4a9c40200000000", phase: "up", x: 600,
                    y: 400, slot: 0),
            ]),
        Case(
            name: "two_finger_gesture_and_lift_quirk",
            note:
                "slot 0 down -> slot 1 down -> slot 1 move (slot 0 deduped) -> both move (same ts) -> slot 0 up -> slot 1 move (suppressed by the receiver!) -> slot 1 up at final moved coords",
            packets: [
                Packet(
                    rawHex: "20001200000000000200dc01a7000000ffffd1abc40200000000", phase: "down", x: 476,
                    y: 167, slot: 0),
                Packet(
                    rawHex: "20001200000000000200e80390010100ffff26adc40200000000", phase: "down", x: 1000,
                    y: 400, slot: 1),
                Packet(
                    rawHex: "200012000000000003004c04c2010100ffff5caec40200000000", phase: "move", x: 1100,
                    y: 450, slot: 1),
                Packet(
                    rawHex: "200012000000000003000402c7000000ffff44b0c40200000000", phase: "move", x: 516,
                    y: 199, slot: 0),
                Packet(
                    rawHex: "20001200000000000300af04f4010100ffff44b0c40200000000", phase: "move", x: 1199,
                    y: 500, slot: 1),
                Packet(
                    rawHex: "200012000000000001000402c7000000ffff22b1c40200000000", phase: "up", x: 516,
                    y: 199, slot: 0),
                Packet(
                    rawHex: "20001200000000000100140508020100ffff7bb3c40200000000", phase: "up", x: 1300,
                    y: 520, slot: 1),
            ]),
        Case(
            name: "three_finger_slots", note: "3 simultaneous pointers carry slot=0,1,2",
            packets: [
                Packet(
                    rawHex: "200012000000000002002b01c7000000ffff81b5c40200000000", phase: "down", x: 299,
                    y: 199, slot: 0),
                Packet(
                    rawHex: "2000120000000000020020032c010100ffffe9b6c40200000000", phase: "down", x: 800,
                    y: 300, slot: 1),
                Packet(
                    rawHex: "20001200000000000200780590010200ffff35b8c40200000000", phase: "down", x: 1400,
                    y: 400, slot: 2),
                Packet(
                    rawHex: "20001200000000000300db05c2010200ffff47b9c40200000000", phase: "move", x: 1499,
                    y: 450, slot: 2),
                Packet(
                    rawHex: "20001200000000000100db05c2010200ffff5bbac40200000000", phase: "up", x: 1499,
                    y: 450, slot: 2),
                Packet(
                    rawHex: "2000120000000000010020032c010100ffff7ebbc40200000000", phase: "up", x: 800,
                    y: 300, slot: 1),
                Packet(
                    rawHex: "200012000000000001002b01c7000000ffff7abcc40200000000", phase: "up", x: 299,
                    y: 199, slot: 0),
            ]),
    ]
}
