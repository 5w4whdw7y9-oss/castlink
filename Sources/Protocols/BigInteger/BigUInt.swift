import Foundation

/// 任意精度无符号大整数（SRP-6a 的 3072-bit 模幂用）。纯 Swift，无依赖。
/// 内部用 `[UInt32]` 小端存储（words[0] 为最低位）。实现只覆盖 SRP 所需：
/// 加/减/乘/除模/模幂/比较，以及大端字节互转。正确性对 Python 随机向量验证。
public struct BigUInt: Equatable, Comparable, Sendable {
    /// 小端 32-bit 字；无前导零字（除了值 0 时为空）。
    private(set) var words: [UInt32]

    public init() { words = [] }

    init(words: [UInt32]) {
        self.words = words
        normalize()
    }

    public init(_ value: UInt64) {
        self.words = [UInt32(value & 0xFFFF_FFFF), UInt32(value >> 32)]
        normalize()
    }

    /// 从大端字节构造。
    public init(bigEndian bytes: Data) {
        var result: [UInt32] = []
        var acc: UInt32 = 0
        var shift: UInt32 = 0
        for byte in bytes.reversed() {
            acc |= UInt32(byte) << shift
            shift += 8
            if shift == 32 {
                result.append(acc)
                acc = 0
                shift = 0
            }
        }
        if shift > 0 { result.append(acc) }
        self.words = result
        normalize()
    }

    /// 输出大端字节，至少 `minCount` 字节（左侧补零）。
    public func bytes(minCount: Int = 0) -> Data {
        var out: [UInt8] = []
        for word in words {
            out.append(UInt8(word & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 24) & 0xFF))
        }
        while out.count > 1 && out.last == 0 { out.removeLast() }  // 去高位零（小端末尾）
        out.reverse()  // 转大端
        while out.count < minCount { out.insert(0, at: 0) }
        return Data(out)
    }

    /// 从十六进制字符串构造（无前缀，小写/大写均可）。
    public init?(hex: String) {
        var words: [UInt32] = []
        var chars = Array(hex)
        if chars.isEmpty { return nil }
        var end = chars.count
        while end > 0 {
            let start = Swift.max(0, end - 8)
            let chunk = String(chars[start..<end])
            guard let value = UInt32(chunk, radix: 16) else { return nil }
            words.append(value)
            end = start
        }
        _ = chars
        chars = []
        self.words = words
        normalize()
    }

    /// 十六进制字符串（无前导零，值 0 输出 "0"）。
    public var hexString: String {
        if words.isEmpty { return "0" }
        var s = String(words.last!, radix: 16)
        var i = words.count - 2
        while i >= 0 {
            s += String(format: "%08x", words[i])
            i -= 1
        }
        return s
    }

    public var isZero: Bool { words.isEmpty }

    private mutating func normalize() {
        while let last = words.last, last == 0 { words.removeLast() }
    }

    // MARK: - 比较

    public static func < (lhs: BigUInt, rhs: BigUInt) -> Bool { compare(lhs, rhs) < 0 }

    static func compare(_ a: BigUInt, _ b: BigUInt) -> Int {
        if a.words.count != b.words.count { return a.words.count < b.words.count ? -1 : 1 }
        var i = a.words.count - 1
        while i >= 0 {
            if a.words[i] != b.words[i] { return a.words[i] < b.words[i] ? -1 : 1 }
            i -= 1
        }
        return 0
    }

    // MARK: - 加减乘

    public static func + (a: BigUInt, b: BigUInt) -> BigUInt {
        var result: [UInt32] = []
        var carry: UInt64 = 0
        let n = Swift.max(a.words.count, b.words.count)
        for i in 0..<n {
            let sum =
                UInt64(i < a.words.count ? a.words[i] : 0)
                + UInt64(i < b.words.count ? b.words[i] : 0) + carry
            result.append(UInt32(sum & 0xFFFF_FFFF))
            carry = sum >> 32
        }
        if carry > 0 { result.append(UInt32(carry)) }
        return BigUInt(words: result)
    }

    /// 要求 a >= b。
    public static func - (a: BigUInt, b: BigUInt) -> BigUInt {
        var result: [UInt32] = []
        var borrow: Int64 = 0
        for i in 0..<a.words.count {
            let diff = Int64(a.words[i]) - Int64(i < b.words.count ? b.words[i] : 0) - borrow
            if diff < 0 {
                result.append(UInt32(diff + 0x1_0000_0000))
                borrow = 1
            } else {
                result.append(UInt32(diff))
                borrow = 0
            }
        }
        return BigUInt(words: result)
    }

    public static func * (a: BigUInt, b: BigUInt) -> BigUInt {
        if a.isZero || b.isZero { return BigUInt() }
        var result = [UInt32](repeating: 0, count: a.words.count + b.words.count)
        for i in 0..<a.words.count {
            var carry: UInt64 = 0
            let ai = UInt64(a.words[i])
            for j in 0..<b.words.count {
                let cur = UInt64(result[i + j]) + ai * UInt64(b.words[j]) + carry
                result[i + j] = UInt32(cur & 0xFFFF_FFFF)
                carry = cur >> 32
            }
            result[i + b.words.count] += UInt32(carry)
        }
        return BigUInt(words: result)
    }

    // MARK: - 除法与取模（Knuth Algorithm D）

    public func divMod(_ divisor: BigUInt) -> (quotient: BigUInt, remainder: BigUInt) {
        precondition(!divisor.isZero, "除以零")
        if BigUInt.compare(self, divisor) < 0 { return (BigUInt(), self) }
        if divisor.words.count == 1 {
            return divModSingle(divisor.words[0])
        }

        // 规范化：把除数最高字移到 ≥ 2^31。
        let shift = divisor.words.last!.leadingZeroBitCount
        let v = divisor.shiftedLeft(bits: shift)
        var u = self.shiftedLeft(bits: shift).words
        let n = v.words.count
        let m = u.count - n
        u.append(0)  // 额外高位

        var q = [UInt32](repeating: 0, count: m + 1)
        let base: UInt64 = 0x1_0000_0000
        let vTop = UInt64(v.words[n - 1])
        let vNext = UInt64(v.words[n - 2])

        var j = m
        while j >= 0 {
            let numerator = UInt64(u[j + n]) * base + UInt64(u[j + n - 1])
            var qhat = numerator / vTop
            var rhat = numerator % vTop
            while qhat >= base || qhat * vNext > rhat * base + UInt64(u[j + n - 2]) {
                qhat -= 1
                rhat += vTop
                if rhat >= base { break }
            }
            // multiply & subtract
            var borrow: Int64 = 0
            var carry: UInt64 = 0
            for i in 0..<n {
                let p = qhat * UInt64(v.words[i]) + carry
                carry = p >> 32
                let sub = Int64(u[j + i]) - Int64(p & 0xFFFF_FFFF) - borrow
                if sub < 0 {
                    u[j + i] = UInt32(sub + Int64(base))
                    borrow = 1
                } else {
                    u[j + i] = UInt32(sub)
                    borrow = 0
                }
            }
            let sub = Int64(u[j + n]) - Int64(carry) - borrow
            if sub < 0 {
                u[j + n] = UInt32(sub + Int64(base))
                // 借位：qhat 多估了 1，加回 v
                qhat -= 1
                var addCarry: UInt64 = 0
                for i in 0..<n {
                    let s = UInt64(u[j + i]) + UInt64(v.words[i]) + addCarry
                    u[j + i] = UInt32(s & 0xFFFF_FFFF)
                    addCarry = s >> 32
                }
                u[j + n] = UInt32((UInt64(u[j + n]) + addCarry) & 0xFFFF_FFFF)
            } else {
                u[j + n] = UInt32(sub)
            }
            q[j] = UInt32(qhat)
            j -= 1
        }

        let quotient = BigUInt(words: q)
        let remainder = BigUInt(words: Array(u[0..<n])).shiftedRight(bits: shift)
        return (quotient, remainder)
    }

    public static func % (a: BigUInt, m: BigUInt) -> BigUInt { a.divMod(m).remainder }

    private func divModSingle(_ d: UInt32) -> (BigUInt, BigUInt) {
        var q = [UInt32](repeating: 0, count: words.count)
        var rem: UInt64 = 0
        var i = words.count - 1
        while i >= 0 {
            let cur = (rem << 32) | UInt64(words[i])
            q[i] = UInt32(cur / UInt64(d))
            rem = cur % UInt64(d)
            i -= 1
        }
        return (BigUInt(words: q), BigUInt(rem))
    }

    // MARK: - 位移（按位）

    func shiftedLeft(bits: Int) -> BigUInt {
        if bits == 0 || isZero { return self }
        let wordShift = bits / 32
        let bitShift = bits % 32
        var result = [UInt32](repeating: 0, count: words.count + wordShift + 1)
        for i in 0..<words.count {
            let value = UInt64(words[i]) << bitShift
            result[i + wordShift] |= UInt32(value & 0xFFFF_FFFF)
            result[i + wordShift + 1] |= UInt32(value >> 32)
        }
        return BigUInt(words: result)
    }

    func shiftedRight(bits: Int) -> BigUInt {
        if bits == 0 || isZero { return self }
        let wordShift = bits / 32
        let bitShift = bits % 32
        if wordShift >= words.count { return BigUInt() }
        var result = [UInt32](repeating: 0, count: words.count - wordShift)
        for i in 0..<result.count {
            var value = UInt64(words[i + wordShift]) >> bitShift
            if bitShift > 0 && i + wordShift + 1 < words.count {
                value |= UInt64(words[i + wordShift + 1]) << (32 - bitShift)
            }
            result[i] = UInt32(value & 0xFFFF_FFFF)
        }
        return BigUInt(words: result)
    }

    // MARK: - 模幂（平方-乘）

    public func modPow(_ exponent: BigUInt, _ modulus: BigUInt) -> BigUInt {
        precondition(!modulus.isZero, "模为零")
        if modulus == BigUInt(1) { return BigUInt() }
        var result = BigUInt(1)
        var base = self % modulus
        var exp = exponent
        while !exp.isZero {
            if exp.words[0] & 1 == 1 { result = (result * base) % modulus }
            exp = exp.shiftedRight(bits: 1)
            if !exp.isZero { base = (base * base) % modulus }
        }
        return result
    }
}
