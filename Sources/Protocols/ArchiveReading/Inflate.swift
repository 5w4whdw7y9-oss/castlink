/// 只解不压的 deflate（RFC 1951）。输出有上限：到线当场停，不会先解出来再量。
///
/// 收什么、拒什么照 zlib 的规矩来（同一份输入，zlib 解得开的这里解出一样的字节，zlib 拒的这里也拒），
/// 这样拿 zlib 当对照去测才对得上。不求快：一位一位地认码，证书就几 KB。
enum Inflate {
    enum Failure: Error, Equatable {
        /// 码流不对，或者没完就断了。
        case damaged
        /// 再解下去就超过给的上限了。
        case overLimit
    }

    /// 从 `input[start..<end]` 解一条完整的码流，接在 `output` 后面；`output` 总长不许超过 `limit`。
    /// 返回码流结束的位置（下一个没用到的字节的下标）。回头引用只够得着这一次解出来的那一段。
    @discardableResult
    static func inflate(
        _ input: [UInt8], from start: Int, to end: Int, into output: inout [UInt8], limit: Int
    ) throws(Failure) -> Int {
        guard start >= 0, start <= end, end <= input.count else { throw .damaged }
        var reader = BitReader(input: input, next: start, end: end)
        let base = output.count
        var isLastBlock = false
        repeat {
            isLastBlock = try reader.bits(1) == 1
            switch try reader.bits(2) {
            case 0:
                try stored(&reader, into: &output, limit: limit)
            case 1:
                try compressed(
                    &reader, into: &output, base: base, limit: limit, literals: fixedLiterals,
                    distances: fixedDistances)
            case 2:
                let (literals, distances) = try dynamicCodes(&reader)
                try compressed(
                    &reader, into: &output, base: base, limit: limit, literals: literals,
                    distances: distances)
            default:
                throw .damaged
            }
        } while !isLastBlock
        return reader.next
    }

    // MARK: - 三种块

    /// 不压缩的块：从整字节开始，长度、长度的反码，然后原样的字节。
    private static func stored(
        _ reader: inout BitReader, into output: inout [UInt8], limit: Int
    ) throws(Failure) {
        reader.dropPartialByte()
        let length = try reader.bits(16)
        let complement = try reader.bits(16)
        guard length == ~complement & 0xFFFF else { throw .damaged }
        guard length <= reader.end - reader.next else { throw .damaged }
        guard length <= limit - output.count else { throw .overLimit }
        output.append(contentsOf: reader.input[reader.next..<(reader.next + length)])
        reader.next += length
    }

    /// 压缩的块：一个个符号解，直到块结束的那个符号（256）。
    private static func compressed(
        _ reader: inout BitReader, into output: inout [UInt8], base: Int, limit: Int, literals: Code,
        distances: Code
    ) throws(Failure) {
        while true {
            let symbol = try literals.next(&reader)
            if symbol < 256 {
                guard output.count < limit else { throw .overLimit }
                output.append(UInt8(symbol))
                continue
            }
            if symbol == 256 { return }
            // 257…285 是「往回抄一段」的长度；286、287 码表里有位置，可是不许出现。
            guard symbol <= 285 else { throw .damaged }
            let length = lengthBase[symbol - 257] + (try reader.bits(lengthExtraBits[symbol - 257]))
            let code = try distances.next(&reader)
            // 距离只有 0…29 这三十种；定长码表里的 30、31 不许出现。
            guard code <= 29 else { throw .damaged }
            let distance = distanceBase[code] + (try reader.bits(distanceExtraBits[code]))
            guard distance <= output.count - base else { throw .damaged }
            guard length <= limit - output.count else { throw .overLimit }
            // 一个字节一个字节抄：距离比长度短时，抄的就是刚抄出来的。
            for _ in 0..<length { output.append(output[output.count - distance]) }
        }
    }

    /// 块自带的两张码表（字面和长度一张、距离一张）：先读一张「码长的码表」，再用它读出两张表里每个符号的码长。
    private static func dynamicCodes(_ reader: inout BitReader) throws(Failure) -> (Code, Code) {
        let literalCount = try reader.bits(5) + 257
        let distanceCount = try reader.bits(5) + 1
        let lengthCodeCount = try reader.bits(4) + 4
        guard literalCount <= 286, distanceCount <= 30 else { throw .damaged }

        var lengthCodeLengths = [UInt8](repeating: 0, count: 19)
        for index in 0..<lengthCodeCount {
            lengthCodeLengths[lengthCodeOrder[index]] = UInt8(try reader.bits(3))
        }
        let lengthCode = Code(lengths: lengthCodeLengths[...])
        guard lengthCode.shape == .complete else { throw .damaged }

        var lengths = [UInt8](repeating: 0, count: literalCount + distanceCount)
        var filled = 0
        while filled < lengths.count {
            let symbol = try lengthCode.next(&reader)
            if symbol < 16 {
                lengths[filled] = UInt8(symbol)
                filled += 1
                continue
            }
            var repeated: UInt8 = 0
            let times: Int
            switch symbol {
            case 16:
                // 把前一个码长再抄 3…6 遍：前面得有一个。
                guard filled > 0 else { throw .damaged }
                repeated = lengths[filled - 1]
                times = 3 + (try reader.bits(2))
            case 17:
                times = 3 + (try reader.bits(3))
            default:
                times = 11 + (try reader.bits(7))
            }
            guard times <= lengths.count - filled else { throw .damaged }
            for _ in 0..<times {
                lengths[filled] = repeated
                filled += 1
            }
        }
        // 块结束的那个符号得有码，不然这一块永远完不了。
        guard lengths[256] != 0 else { throw .damaged }
        let literals = Code(lengths: lengths[..<literalCount])
        let distances = Code(lengths: lengths[literalCount...])
        guard literals.isUsable, distances.isUsable else { throw .damaged }
        return (literals, distances)
    }

    // MARK: - 码表

    /// 一张前缀码表，照「每种码长有几个码、符号按码长排好」的办法存，解的时候一位一位往下认。
    struct Code {
        enum Shape: Equatable {
            /// 码正好把所有的位串分完。
            case complete
            /// 有位串没有分给任何符号。`longest` 是最长的码长（一个码都没有是 0）。
            case incomplete(longest: Int)
            /// 分出去的比有的还多：不是一张前缀码表。
            case oversubscribed
        }

        let shape: Shape
        /// `counts[n]`：码长是 n 位的符号有几个。
        private let counts: [Int]
        /// 有码的符号，先按码长、同样码长的按符号的号排。
        private let symbols: [Int]

        /// `lengths[i]` 是第 i 个符号的码长（0 是这个符号没有码），都不超过 15。
        init(lengths: ArraySlice<UInt8>) {
            var counts = [Int](repeating: 0, count: 16)
            for length in lengths { counts[Int(length & 15)] += 1 }

            var unassigned = 1
            var longest = 0
            var isOversubscribed = false
            for length in 1...15 {
                unassigned = unassigned * 2 - counts[length]
                if unassigned < 0 {
                    isOversubscribed = true
                    break
                }
                if counts[length] > 0 { longest = length }
            }

            var offsets = [Int](repeating: 0, count: 17)
            for length in 1...15 { offsets[length + 1] = offsets[length] + counts[length] }
            var symbols = [Int](repeating: 0, count: lengths.count)
            for (symbol, length) in lengths.enumerated() where length & 15 != 0 {
                symbols[offsets[Int(length & 15)]] = symbol
                offsets[Int(length & 15)] += 1
            }

            self.counts = counts
            self.symbols = symbols
            if isOversubscribed {
                shape = .oversubscribed
            } else if unassigned == 0 {
                shape = .complete
            } else {
                shape = .incomplete(longest: longest)
            }
        }

        /// 字面和长度的表、距离的表能不能拿来用。zlib 的规矩：分完的可以；没分完的只在「最长的码才 1 位」时
        /// 放行（只有一种距离的块就是这样写的），一个码都没有的也放行——真去解它的时候解不出来，那时再拒。
        var isUsable: Bool {
            switch shape {
            case .complete: return true
            case .incomplete(let longest): return longest <= 1
            case .oversubscribed: return false
            }
        }

        /// 读下一个符号。读到的位串不是任何符号的码，就是码流不对。
        func next(_ reader: inout BitReader) throws(Failure) -> Int {
            guard shape != .oversubscribed else { throw .damaged }
            var value = 0  // 读到现在的位串
            var first = 0  // 这个码长的头一个码
            var index = 0  // 这个码长的头一个符号在 symbols 里排第几
            for length in 1...15 {
                value |= try reader.bits(1)
                let count = counts[length]
                if value - first < count { return symbols[index + (value - first)] }
                index += count
                first = (first + count) * 2
                value *= 2
            }
            throw .damaged
        }
    }

    /// 定长码表（块类型 1）：字面和长度 288 个符号，码长是规定死的；距离 32 个符号，都是 5 位。
    private static let fixedLiterals: Code = {
        var lengths = [UInt8](repeating: 8, count: 288)
        for symbol in 144..<256 { lengths[symbol] = 9 }
        for symbol in 256..<280 { lengths[symbol] = 7 }
        return Code(lengths: lengths[...])
    }()
    private static let fixedDistances = Code(lengths: [UInt8](repeating: 5, count: 32)[...])

    /// RFC 1951 3.2.5 的两张表：长度符号 257…285 各自的起始长度和后面跟的位数；距离符号 0…29 的。
    private static let lengthBase = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163,
        195, 227, 258,
    ]
    private static let lengthExtraBits = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distanceBase = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049,
        3073, 4097, 6145, 8193, 12289, 16385, 24577,
    ]
    private static let distanceExtraBits = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]
    /// RFC 1951 3.2.7：码长的码表里，各个符号的码长是照这个次序写在块头里的。
    private static let lengthCodeOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    // MARK: - 读位

    /// 从低位到高位一位一位地读。只在不够时才多取一个字节，所以手里剩的位永远不满一个字节——
    /// 码流完了以后，`next` 就是下一个没用到的字节。
    struct BitReader {
        let input: [UInt8]
        var next: Int
        let end: Int
        private var buffer = 0
        private var held = 0

        init(input: [UInt8], next: Int, end: Int) {
            self.input = input
            self.next = next
            self.end = end
        }

        /// 读 `count` 位（0…16），先读到的在低位。
        mutating func bits(_ count: Int) throws(Failure) -> Int {
            while held < count {
                guard next < end else { throw .damaged }
                buffer |= Int(input[next]) << held
                next += 1
                held += 8
            }
            let value = buffer & ((1 << count) - 1)
            buffer >>= count
            held -= count
            return value
        }

        /// 丢掉当前这个字节里没读完的位。
        mutating func dropPartialByte() {
            buffer = 0
            held = 0
        }
    }
}
