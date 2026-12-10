import Foundation

/// 「标签、长度、内容」里的一个元素在原数据里占的位置。
struct BERElement: Equatable {
    let tag: UInt8
    /// 整个元素：标签 + 长度 + 内容（不定长的连结尾那两个 0 也算）。
    let whole: Range<Int>
    /// 内容（不定长的不含结尾那两个 0）。
    let content: Range<Int>

    var isConstructed: Bool { tag & 0x20 != 0 }
}

/// 只读的小解析器，只做「标签、长度、内容」这一层，给认证书、读证书链用。
///
/// 读的是用户选进来的文件，当成不可信的输入：每一步都先量过再读，嵌套有上限，读不懂就抛错、不猜。
/// 认定长的写法（DER），也认不定长的（BER，证书链外面那一层有的工具会这样写）；多字节的标签不认。
struct BERReader {
    struct Malformed: Error {}

    static let maximumDepth = 12

    let bytes: UnsafeRawBufferPointer

    func element(at offset: Int, upTo end: Int, depth: Int = 0) throws -> BERElement {
        guard depth <= Self.maximumDepth, offset >= 0, end <= bytes.count, offset <= end, end - offset >= 2
        else {
            throw Malformed()
        }
        let tag = bytes[offset]
        guard tag & 0x1f != 0x1f else { throw Malformed() }
        let first = bytes[offset + 1]
        var cursor = offset + 2

        if first < 0x80 {
            let length = Int(first)
            guard length <= end - cursor else { throw Malformed() }
            return BERElement(
                tag: tag, whole: offset..<(cursor + length), content: cursor..<(cursor + length))
        }

        if first == 0x80 {
            // 不定长：只有构造类型可以这样写；一个个子元素读下去，读到两个 0 为止。
            guard tag & 0x20 != 0 else { throw Malformed() }
            let start = cursor
            while true {
                guard end - cursor >= 2 else { throw Malformed() }
                if bytes[cursor] == 0, bytes[cursor + 1] == 0 {
                    return BERElement(tag: tag, whole: offset..<(cursor + 2), content: start..<cursor)
                }
                cursor = try element(at: cursor, upTo: end, depth: depth + 1).whole.upperBound
            }
        }

        let lengthBytes = Int(first & 0x7f)
        guard (1...4).contains(lengthBytes), lengthBytes <= end - cursor else { throw Malformed() }
        var length = 0
        for index in 0..<lengthBytes {
            length = length << 8 | Int(bytes[cursor + index])
        }
        cursor += lengthBytes
        guard length <= end - cursor else { throw Malformed() }
        return BERElement(tag: tag, whole: offset..<(cursor + length), content: cursor..<(cursor + length))
    }

    /// 一个构造类型里面的各个子元素（只下一层）。多过 `limit` 个的不要。
    func children(of parent: BERElement, atMost limit: Int = 64) throws -> [BERElement] {
        guard parent.isConstructed else { throw Malformed() }
        var list: [BERElement] = []
        var cursor = parent.content.lowerBound
        while cursor < parent.content.upperBound {
            guard list.count < limit else { throw Malformed() }
            let child = try element(at: cursor, upTo: parent.content.upperBound)
            list.append(child)
            cursor = child.whole.upperBound
        }
        return list
    }

    func content(of element: BERElement) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(rebasing: bytes[element.content])
    }
}
