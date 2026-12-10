import Foundation

/// 亿连「蓝牙建网」走低功耗蓝牙的那一层的字节：特征怎么选、帧、分片、重组。
///
/// 手机经低功耗蓝牙向车机协商热点名称和密码时的线上格式，只负责字节编解码，不涉及蓝牙连接与平台接口。
/// 建网的几条报文见 `EasyConnBluetoothNet.swift`。
///
/// 实车验证现状：已在一版真车上走通 `b364` 单特征变换模式下的蓝牙发现、身份帧（`0x30` → 车机回 `0x59` 并推 `ftBindSuccess`）、
/// 请建网（`0x50` → 车机返回热点凭据）与后续 Wi‑Fi 入网；其余分支（明文特征摆法 `b362`/`b363`、`0x50` 返回 `status=-1` 重试、
/// 车机用手机热点 `0x52`/`0x53` 以及 `0x50` 是否影响既有热点）尚未在实车上验证。
public enum EasyConnBluetooth {
    // MARK: - 特征怎么选

    /// 车机的建网服务。
    public static let service = "0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC"
    public static let characteristicB362 = "0000B362-D6D8-C7EC-BDF0-EAB1BFC6BCBC"
    public static let characteristicB363 = "0000B363-D6D8-C7EC-BDF0-EAB1BFC6BCBC"
    public static let characteristicB364 = "0000B364-D6D8-C7EC-BDF0-EAB1BFC6BCBC"

    /// 建网服务下发现到的一条特征：标识，能不能通知，能不能写。
    public struct Characteristic: Sendable, Equatable {
        public var uuid: String
        public var notifies: Bool
        public var writes: Bool

        public init(uuid: String, notifies: Bool, writes: Bool) {
            self.uuid = uuid
            self.notifies = notifies
            self.writes = writes
        }
    }

    /// 往哪条特征写、订哪条的通知。
    public enum Wiring: Sendable, Equatable {
        /// 内容是明文的两种摆法：`b362` 一条又写又通知；或者 `b363` 写、`b364` 通知。
        case plain(write: String, notify: String)
        /// `b364` 单特征又写又通知的摆法：帧的内容另经一层变换
        /// （`PayloadCoding.transformed`），写和通知都在这一条上。
        case transformed(characteristic: String)

        /// 这种摆法下帧的内容怎么上线。
        public var coding: PayloadCoding {
            switch self {
            case .plain: return .plain
            case .transformed: return .transformed
            }
        }
    }

    /// 按以下固定优先级三选一；一种都对不上（不是这个服务，或者特征不全）返回 nil。标识不分大小写。
    ///
    /// 优先级次序：
    /// 1. `b364` 一条又能通知又能写 → 只用它，内容过变换；
    /// 2. `b364` 能通知、`b363` 能写 → 两条分开，明文；
    /// 3. `b362` 一条又能通知又能写 → 只用它，明文。
    /// 若车机同时暴露三条特征且 `b364` 可写，须优先走变换模式而非明文 `b362`。
    public static func wiring(of characteristics: [Characteristic]) -> Wiring? {
        func find(_ uuid: String) -> Characteristic? {
            characteristics.first { $0.uuid.caseInsensitiveCompare(uuid) == .orderedSame }
        }
        if let notify = find(characteristicB364), notify.notifies {
            if notify.writes { return .transformed(characteristic: characteristicB364) }
            if let write = find(characteristicB363), write.writes {
                return .plain(write: characteristicB363, notify: characteristicB364)
            }
        }
        if let both = find(characteristicB362), both.notifies, both.writes {
            return .plain(write: characteristicB362, notify: characteristicB362)
        }
        return nil
    }

    // MARK: - 内容的变换（只有 `b364` 一条特征的那种摆法）

    /// 帧的内容怎么上线。
    public enum PayloadCoding: Sendable, Equatable {
        /// 原样。
        case plain
        /// 过一层变换再上线，收到的照样变回来（两个方向一样）。
        case transformed
    }

    /// `b364` 单特征模式下的载荷编码变换：
    /// - 每 3 个字节一组（末尾不足 3 个的残组也算），每组的头一个字节先异或 `0x66`；
    /// - 然后照 Base64 的切法每 6 位查一次表，表是协议固定的 64 个字符，补位用 `W`（`=` 在表里，不是补位）；
    /// - 只变换帧的内容；空内容不变换；帧里的长度和校验按变换之后的字节算。
    /// 不是加密——没有密钥，表是写死的。
    public enum Transform {
        static let alphabet = [UInt8]("mLV6J0=uApH7gDztwaKlZ5/UQXqjfPShRoGiBnYy9cb2FC81E3kd4vMeO+sITxNr".utf8)
        static let padding = UInt8(ascii: "W")
        static let mask: UInt8 = 0x66
        /// 变换之后还放得进一帧（251 字节）的内容，变换之前最长这么多。
        public static let maximumPlainPayload = EasyConnBluetooth.maximumPayload / 4 * 3

        private static let values: [UInt8: UInt8] = {
            var table: [UInt8: UInt8] = [:]
            for (index, character) in alphabet.enumerated() { table[character] = UInt8(index) }
            return table
        }()

        /// 变换。空的还是空的。
        public static func encode(_ plain: Data) -> Data {
            let bytes = [UInt8](plain)
            var wire: [UInt8] = []
            wire.reserveCapacity((bytes.count + 2) / 3 * 4)
            var index = 0
            while index < bytes.count {
                let b0 = bytes[index] ^ mask
                let b1 = index + 1 < bytes.count ? bytes[index + 1] : 0
                let b2 = index + 2 < bytes.count ? bytes[index + 2] : 0
                let left = bytes.count - index
                wire.append(alphabet[Int(b0 >> 2)])
                wire.append(alphabet[Int((b0 & 0x03) << 4 | b1 >> 4)])
                wire.append(left > 1 ? alphabet[Int((b1 & 0x0F) << 2 | b2 >> 6)] : padding)
                wire.append(left > 2 ? alphabet[Int(b2 & 0x3F)] : padding)
                index += 3
            }
            return Data(wire)
        }

        /// 变回来。长度不是 4 的倍数、有表里没有的字符、补位不在最后一组的末尾：返回 nil。
        public static func decode(_ wire: Data) -> Data? {
            let bytes = [UInt8](wire)
            guard bytes.count % 4 == 0 else { return nil }
            var plain: [UInt8] = []
            plain.reserveCapacity(bytes.count / 4 * 3)
            var index = 0
            while index < bytes.count {
                let group = bytes[index..<(index + 4)]
                let last = index + 4 == bytes.count
                let padded = group.reversed().prefix { $0 == padding }.count
                guard padded <= 2, padded == 0 || last else { return nil }
                var sextets: [UInt8] = []
                for character in group.dropLast(padded) {
                    guard let value = values[character] else { return nil }
                    sextets.append(value)
                }
                let b0 = sextets[0] << 2 | sextets[1] >> 4
                plain.append(b0 ^ mask)
                if sextets.count > 2 { plain.append((sextets[1] & 0x0F) << 4 | sextets[2] >> 2) }
                if sextets.count > 3 { plain.append((sextets[2] & 0x03) << 6 | sextets[3]) }
                index += 4
            }
            return Data(plain)
        }
    }

    // MARK: - 帧

    /// 一帧：一个字节的命令号和内容。
    public struct Frame: Sendable, Equatable {
        public var command: UInt8
        public var payload: Data

        public init(command: UInt8, payload: Data = Data()) {
            self.command = command
            self.payload = payload
        }
    }

    /// 帧头 `$`、帧尾换行。
    public static let head: UInt8 = 0x24
    public static let tail: UInt8 = 0x0A
    /// 内容最多这么多字节：长度那一格只有一个字节，记的是「内容长度 + 4」。
    public static let maximumPayload = 251
    /// 内容之外的五个字节：帧头、命令号、长度、校验、帧尾。
    public static let overhead = 5

    /// 校验：帧头、命令号、长度、内容逐字节异或。
    static func checksum(command: UInt8, length: UInt8, payload: some Sequence<UInt8>) -> UInt8 {
        payload.reduce(head ^ command ^ length, ^)
    }

    /// 编成线上的字节：`$`、命令号、长度（内容长度 + 4）、内容、校验、换行。内容（上线的样子）超过 251 字节
    /// 编不了，返回 nil。`coding` 是 `.transformed` 时内容先过那一层变换（空内容不变换），长度和校验按变换之后的算。
    public static func encode(_ frame: Frame, coding: PayloadCoding = .plain) -> Data? {
        let payload = coding == .transformed ? Transform.encode(frame.payload) : frame.payload
        guard payload.count <= maximumPayload else { return nil }
        let length = UInt8(payload.count + 4)
        var wire = Data([head, frame.command, length])
        wire.append(payload)
        wire.append(checksum(command: frame.command, length: length, payload: payload))
        wire.append(tail)
        return wire
    }

    /// 重组器拼出来的一帧（内容还是线上的样子）读成内容原样的一帧。`.transformed` 而内容变不回来的返回 nil。
    public static func decoded(_ frame: Frame, coding: PayloadCoding) -> Frame? {
        guard coding == .transformed, !frame.payload.isEmpty else { return frame }
        guard let plain = Transform.decode(frame.payload) else { return nil }
        return Frame(command: frame.command, payload: plain)
    }

    // MARK: - 分片

    /// 本端固定按 20 字节上限切分（低功耗蓝牙默认单次写分片上限；仅在已测车机上验证过，未尝试更大分片）。
    public static let officialChunk = 20

    /// 把一帧的字节切成一块一块写出去的样子：每块最多 `min(maximumChunk, 20)` 字节（至少 1）。
    ///
    /// 除了头一块，哪一块都不以 `$` 开头（内容里的 `$` 正好落在块首时，上一块少切一个字节）：接收端要是按
    /// 「分片以 `$` 开头就丢弃先前缓冲」来收，这样可避免载荷中的 `$` 落在块首导致误丢帧（实车未单独验过）。
    /// 连着一整块都是 `$` 时避不开，照切。
    public static func chunks(of wire: Data, maximumChunk: Int) -> [Data] {
        let size = max(1, min(maximumChunk, officialChunk))
        let bytes = [UInt8](wire)
        var chunks: [Data] = []
        var start = 0
        while start < bytes.count {
            var end = min(start + size, bytes.count)
            if end < bytes.count, bytes[end] == head {
                var earlier = end
                while earlier > start + 1, bytes[earlier] == head { earlier -= 1 }
                if bytes[earlier] != head { end = earlier }
            }
            chunks.append(Data(bytes[start..<end]))
            start = end
        }
        return chunks
    }

    // MARK: - 重组

    /// 把车机一块一块推来的字节拼回一帧一帧。
    ///
    /// 按字节流来拼，不靠「一块正好是一帧的开头」：找到 `$`，读命令号和长度，等够那么多字节，核校验和帧尾；
    /// 不对就从下一个 `$` 重新找。相比「只要块首是 `$` 就丢弃缓冲」的简单做法，这样不会误丢载荷里恰好落在块首的 `$`，
    /// 同时兼容「上一帧未发完、新帧从块首重新开始」的情形（见 `receive`）。
    public struct Reassembler: Sendable {
        public enum Event: Sendable, Equatable {
            case frame(Frame)
            /// 一段字节不成一帧，丢掉了。
            case rejected(Rejection)
        }

        public enum Rejection: Sendable, Equatable {
            /// 长度那一格比 4 小（内容长度成了负数）。
            case length
            /// 校验不对。
            case checksum
            /// 帧尾不是换行。
            case tail
            /// 一帧没收完，下一帧就从块首开始了：没收完的那一帧不要了。
            case abandoned
        }

        private var buffer: [UInt8] = []
        /// 攒着半帧的时候来的、以 `$` 开头的那些块，各自从缓冲的哪里开始：没收完的那一帧要是其实被对方放弃了，
        /// 新的一帧就是从这里起的。
        private var restarts: [Int] = []

        public init() {}

        /// 攒着还没成帧的字节数。到不了一帧的最长（256）：够一帧的长度就当场判了，成不成都不留。
        public var pendingBytes: Int { buffer.count }

        /// 收到一块，返回这一下凑齐的帧和丢掉的段（按先后）。
        public mutating func receive(_ chunk: Data) -> [Event] {
            guard !chunk.isEmpty else { return [] }
            if !buffer.isEmpty, chunk.first == EasyConnBluetooth.head { restarts.append(buffer.count) }
            buffer.append(contentsOf: chunk)

            var events: [Event] = []
            var start = 0
            while true {
                while start < buffer.count, buffer[start] != EasyConnBluetooth.head { start += 1 }
                guard buffer.count - start >= 3 else { break }
                let length = Int(buffer[start + 2])
                guard length >= 4 else {
                    events.append(.rejected(.length))
                    start += 1
                    continue
                }
                let total = length + 1
                guard buffer.count - start >= total else {
                    // 这一帧还没收完。它要是被对方放弃了，后面某一块的块首就是新一帧的开头：那里要是已经有
                    // 完整的一帧，就从那里接着读。
                    if let restart = restarts.first(where: { $0 > start && frame(at: $0) != nil }) {
                        events.append(.rejected(.abandoned))
                        start = restart
                        continue
                    }
                    break
                }
                switch verdict(at: start, total: total) {
                case .frame(let frame):
                    events.append(.frame(frame))
                    start += total
                case .rejected(let rejection):
                    events.append(.rejected(rejection))
                    start += 1
                }
            }
            buffer.removeFirst(start)
            restarts = restarts.compactMap { $0 > start ? $0 - start : nil }
            return events
        }

        /// 缓冲的 `start` 处够一帧的长度了：核校验和帧尾。
        private func verdict(at start: Int, total: Int) -> Event {
            let command = buffer[start + 1]
            let payload = buffer[(start + 3)..<(start + total - 2)]
            let expected = EasyConnBluetooth.checksum(
                command: command, length: buffer[start + 2], payload: payload)
            guard buffer[start + total - 2] == expected else { return .rejected(.checksum) }
            guard buffer[start + total - 1] == EasyConnBluetooth.tail else { return .rejected(.tail) }
            return .frame(Frame(command: command, payload: Data(payload)))
        }

        /// 缓冲的 `start` 处是不是已经有完整、校验对得上的一帧。
        private func frame(at start: Int) -> Frame? {
            guard buffer.count - start >= 3, buffer[start] == EasyConnBluetooth.head else { return nil }
            let length = Int(buffer[start + 2])
            guard length >= 4, buffer.count - start >= length + 1 else { return nil }
            guard case .frame(let frame) = verdict(at: start, total: length + 1) else { return nil }
            return frame
        }
    }
}
