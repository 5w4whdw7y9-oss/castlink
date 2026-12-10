import Foundation

/// HID 报告描述符里声明的一个输入字段：手机读到的「这几位是什么、取值从几到几」。
struct HIDInputField: Equatable {
    var usagePage: Int
    /// 填充位（常量项）没有用途，是 nil。
    var usage: Int?
    var bits: Int
    var logicalMinimum: Int
    var logicalMaximum: Int
    /// 常量项（填充）。
    var constant: Bool
    /// 在第几个逻辑集合里（从 0 数，触控屏里一根手指一个）；不在逻辑集合里是 nil。
    var logicalCollection: Int?
}

/// 把一段 HID 报告描述符照规范读成一个个输入字段。用例拿它核「我们声明给手机的到底是什么」——只对着字节比
/// 看不出毛病：取值范围、位宽这些是**一路带下去**的，出了一个集合也不清，前一项写的范围会落到后一项头上
/// （触控屏第二根手指的那一项就是这样拿到了一个装不下的范围）。
///
/// 只认短项，只管输入项要用到的那几样：用途页、用途、取值范围、位宽、个数、集合。
enum HIDDescriptorReading {
    enum Problem: Error, Equatable {
        case cutShort(at: Int)
        case longItem(at: Int)
        case collectionsDoNotBalance
    }

    static func inputFields(_ descriptor: Data) throws -> [HIDInputField] {
        let bytes = [UInt8](descriptor)
        var fields: [HIDInputField] = []
        // 一路带下去的。
        var usagePage = 0
        var logicalMinimum = 0
        var logicalMaximum = 0
        var reportSize = 0
        var reportCount = 0
        // 只管到下一个主项的。
        var usages: [Int] = []
        // 一层一层的集合：这一层在第几个逻辑集合里。
        var enclosing: [Int?] = []
        var logicalCollections = 0

        var index = 0
        while index < bytes.count {
            let prefix = bytes[index]
            guard prefix != 0xFE else { throw Problem.longItem(at: index) }
            let size = [0, 1, 2, 4][Int(prefix & 0x03)]
            guard index + 1 + size <= bytes.count else { throw Problem.cutShort(at: index) }
            var unsigned = 0
            for offset in 0..<size { unsigned |= Int(bytes[index + 1 + offset]) << (8 * offset) }
            var signed = unsigned
            if size > 0 {
                let half: Int = 1 << (8 * size - 1)
                if unsigned >= half { signed = unsigned - 2 * half }
            }
            let type = Int(prefix >> 2) & 0x03
            let tag = Int(prefix >> 4)
            index += 1 + size

            switch (type, tag) {
            case (1, 0): usagePage = unsigned
            case (1, 1): logicalMinimum = signed
            case (1, 2): logicalMaximum = signed
            case (1, 7): reportSize = unsigned
            case (1, 9): reportCount = unsigned
            case (2, 0): usages.append(unsigned)
            case (0, 8):
                let constant = unsigned & 0x01 != 0
                for position in 0..<reportCount {
                    var usage: Int?
                    if !constant, !usages.isEmpty { usage = usages[min(position, usages.count - 1)] }
                    fields.append(
                        HIDInputField(
                            usagePage: usagePage, usage: usage, bits: reportSize,
                            logicalMinimum: logicalMinimum, logicalMaximum: logicalMaximum,
                            constant: constant, logicalCollection: enclosing.last ?? nil))
                }
                usages = []
            case (0, 10):
                if unsigned == 0x02 {
                    enclosing.append(logicalCollections)
                    logicalCollections += 1
                } else {
                    enclosing.append(enclosing.last ?? nil)
                }
                usages = []
            case (0, 12):
                guard !enclosing.isEmpty else { throw Problem.collectionsDoNotBalance }
                enclosing.removeLast()
                usages = []
            case (0, _):
                usages = []
            default:
                break
            }
        }
        guard enclosing.isEmpty else { throw Problem.collectionsDoNotBalance }
        return fields
    }

    /// 照描述符把一份报告读成一个个字段的值：字段一个挨一个排，每个字段最低位在前（不带报告编号的那种）。
    /// 报告比描述符说的短、或者长出来，是 nil。只按不带符号的读——触控屏那几项都不带符号。
    static func values(in report: Data, fields: [HIDInputField]) -> [Int]? {
        let bytes = [UInt8](report)
        guard fields.reduce(0, { $0 + $1.bits }) == bytes.count * 8 else { return nil }
        var position = 0
        return fields.map { field in
            var value = 0
            for offset in 0..<field.bits {
                if (bytes[position / 8] >> UInt8(position % 8)) & 1 == 1 { value |= 1 << offset }
                position += 1
            }
            return value
        }
    }
}
