import Foundation

/// 一张证书里我们用得着的三样：它自己的字节、公钥那一段、起止日期。
///
/// 只读结构，不验签名、不看信任链——认不认这张证书是手机的事。这里读它只为三件：从证书链里找出
/// 「公钥和私钥对得上」的那一张（叶证书）；核对另外给的叶证书在不在链里；把有效期标给用户看。
public struct AccessoryCertificate: Equatable, Sendable {
    /// 整张证书（DER）。
    public let der: Data
    /// 公钥位串的内容。P-256 是 65 个字节：`04` 加两个坐标——和 97 字节私钥的前 65 个字节是同一段。
    public let publicKey: Data
    public let validity: AccessoryIdentityValidity

    /// 把一段字节当成一张 X.509 证书读。不是证书、读不出公钥，返回 nil。前后不许有多出来的字节。
    public init?(der: Data) {
        let parsed: Parsed? = der.withUnsafeBytes { bytes in
            let reader = BERReader(bytes: bytes)
            guard let element = try? reader.element(at: 0, upTo: bytes.count),
                element.whole.count == bytes.count
            else { return nil }
            return Self.parse(element, in: reader)
        }
        guard let parsed else { return nil }
        self.init(der: der, parsed: parsed, base: der.startIndex)
    }

    init(der: Data, parsed: Parsed, base: Data.Index) {
        self.der = der
        publicKey = Data(der[(base + parsed.publicKey.lowerBound)..<(base + parsed.publicKey.upperBound)])
        validity = AccessoryIdentityValidity(notBefore: parsed.notBefore, notAfter: parsed.notAfter)
    }

    struct Parsed {
        /// 公钥位串的内容相对这张证书开头的位置。
        var publicKey: Range<Int>
        var notBefore: Int64?
        var notAfter: Int64?
    }

    /// 证书 = 序列 { 正文, 签名算法, 签名 }；正文 = 序列 { [0] 版本（可没有）, 序列号, 签名算法, 签发者,
    /// 有效期 { 起, 止 }, 主体, 公钥 { 算法, 位串 }, … }。位置都换算成相对 `element` 开头的。
    static func parse(_ element: BERElement, in reader: BERReader) -> Parsed? {
        guard element.tag == 0x30,
            let outer = try? reader.children(of: element), outer.count == 3,
            outer[0].tag == 0x30, outer[1].tag == 0x30, outer[2].tag == 0x03,
            var fields = try? reader.children(of: outer[0])
        else { return nil }
        if fields.first?.tag == 0xa0 { fields.removeFirst() }
        guard fields.count >= 6, fields[0].tag == 0x02,
            fields[1...5].allSatisfy({ $0.tag == 0x30 }),
            let times = try? reader.children(of: fields[3]), times.count == 2,
            let key = try? reader.children(of: fields[5]), key.count == 2,
            key[0].tag == 0x30, key[1].tag == 0x03,
            // 位串的头一个字节是「末尾有几位不用」，公钥这里必是 0。
            key[1].content.count >= 2, reader.bytes[key[1].content.lowerBound] == 0
        else { return nil }
        let start = element.whole.lowerBound
        return Parsed(
            publicKey: (key[1].content.lowerBound + 1 - start)..<(key[1].content.upperBound - start),
            notBefore: AccessoryIdentityValidity.seconds(of: times[0], in: reader),
            notAfter: AccessoryIdentityValidity.seconds(of: times[1], in: reader))
    }
}

/// 证书链文件（PKCS#7「签名数据」，`certificate.p7b` 那一种）里带着的各张证书。
public enum AccessoryCertificateChain {
    /// 「签名数据」的对象标识 1.2.840.113549.1.7.2。
    static let signedData: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, 0x02]
    static let maximumCertificates = 16

    /// 一段字节开头像不像证书链：序列，里面头一项是「签名数据」的对象标识。
    static func looksLikeChain(_ reader: BERReader) -> Bool {
        guard let top = try? reader.element(at: 0, upTo: reader.bytes.count), top.tag == 0x30,
            let first = try? reader.element(at: top.content.lowerBound, upTo: top.content.upperBound),
            first.tag == 0x06
        else { return false }
        return reader.content(of: first).elementsEqual(signedData)
    }

    /// 读出里面的各张证书。不是这种文件、读不下去、前后有多出来的字节，返回 nil；里面一张证书都没带是空的。
    ///
    /// 结构：序列 { 对象标识, [0] { 序列 { 版本, 摘要算法的集合, 内容, [0] 证书们（可没有）, … } } }。
    /// 证书们里不是序列的（别种证书的写法）、读不出公钥的，跳过。
    public static func certificates(in chain: Data) -> [AccessoryCertificate]? {
        let found: [(Range<Int>, AccessoryCertificate.Parsed)]? = chain.withUnsafeBytes { bytes in
            let reader = BERReader(bytes: bytes)
            guard looksLikeChain(reader),
                let top = try? reader.element(at: 0, upTo: bytes.count), top.whole.count == bytes.count,
                let outer = try? reader.children(of: top), outer.count == 2, outer[1].tag == 0xa0,
                let wrapped = try? reader.children(of: outer[1]), wrapped.count == 1, wrapped[0].tag == 0x30,
                let fields = try? reader.children(of: wrapped[0]), fields.count >= 4,
                fields[0].tag == 0x02, fields[1].tag == 0x31, fields[2].tag == 0x30
            else { return nil }
            guard fields[3].tag == 0xa0 else { return [] }
            guard let items = try? reader.children(of: fields[3], atMost: maximumCertificates) else {
                return nil
            }
            return items.compactMap { item in
                AccessoryCertificate.parse(item, in: reader).map { (item.whole, $0) }
            }
        }
        guard let found else { return nil }
        let base = chain.startIndex
        return found.map { range, parsed in
            let der = Data(chain[(base + range.lowerBound)..<(base + range.upperBound)])
            return AccessoryCertificate(der: der, parsed: parsed, base: der.startIndex)
        }
    }
}

/// 证书的起止时刻（1970 年起的秒数，协调世界时）。读不懂日期写法的那一头是 nil。
public struct AccessoryIdentityValidity: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case valid
        case expired(since: Int64)
        case notYetValid(from: Int64)
        /// 两头的日期都读不出。
        case unknown
    }

    public let notBefore: Int64?
    public let notAfter: Int64?

    public init(notBefore: Int64?, notAfter: Int64?) {
        self.notBefore = notBefore
        self.notAfter = notAfter
    }

    /// 过期、还没生效都只标出来，不拦导入。
    public func state(at now: Int64) -> State {
        if let notAfter, now > notAfter { return .expired(since: notAfter) }
        if let notBefore, now < notBefore { return .notYetValid(from: notBefore) }
        return notBefore == nil && notAfter == nil ? .unknown : .valid
    }

    /// 两种写法都认：两位年份的（`UTCTime`，`YYMMDDHHMMSSZ`：50–99 算 19xx，00–49 算 20xx）和四位年份的
    /// （`GeneralizedTime`，`YYYYMMDDHHMMSSZ`）。别的写法（不带秒、带小数、带时差）证书里不该有，读成 nil。
    static func seconds(of element: BERElement, in reader: BERReader) -> Int64? {
        let text = reader.content(of: element)
        let yearDigits: Int
        switch (element.tag, text.count) {
        case (0x17, 13): yearDigits = 2
        case (0x18, 15): yearDigits = 4
        default: return nil
        }
        guard text[text.count - 1] == UInt8(ascii: "Z") else { return nil }
        var numbers: [Int] = []
        var cursor = 0
        for width in [yearDigits, 2, 2, 2, 2, 2] {
            var value = 0
            for index in cursor..<(cursor + width) {
                let digit = Int(text[index]) - 48
                guard (0...9).contains(digit) else { return nil }
                value = value * 10 + digit
            }
            numbers.append(value)
            cursor += width
        }
        var year = numbers[0]
        if yearDigits == 2 { year += year >= 50 ? 1900 : 2000 }
        let (month, day, hour, minute, second) = (numbers[1], numbers[2], numbers[3], numbers[4], numbers[5])
        guard (1...12).contains(month), hour <= 23, minute <= 59, second <= 60 else { return nil }
        // 日子不能超过那个月的天数（2 月 31 日这种不往下一个月滚，读成「没有」）。
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...lengths[month - 1]).contains(day) else { return nil }
        let days = CivilDate(year: year, month: month, day: day).daysSince1970
        return days * 86_400 + Int64(hour * 3_600 + minute * 60 + second)
    }
}

/// 公历的年月日（协调世界时）。换算只用整数算，不经系统的日历和地区设置——手机设成别的历法时系统的日历会算岔。
public struct CivilDate: Equatable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    public init(secondsSince1970 seconds: Int64) {
        let days = Int((seconds >= 0 ? seconds : seconds - 86_399) / 86_400)
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
    }

    /// 从 1970-01-01 数起的天数。年份从三月算起，闰日落在一年的最后一天，好数。
    var daysSince1970: Int64 {
        let shiftedYear = month <= 2 ? year - 1 : year
        let era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400
        let yearOfEra = shiftedYear - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return Int64(era * 146_097 + dayOfEra - 719_468)
    }
}
