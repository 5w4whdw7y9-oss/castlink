import CastLinkCore
import Foundation

/// TLV8 编码（Apple 配件接口 / HomeKit / AirPlay `application/pairing+tlv8`）。
/// 纯函数式、无 I/O。用于 CarPlay 环回的 pair-setup / pair-verify。
///
/// 规则：
/// - 每项 = `[type:1][length:1][value:length]`，length ≤ 255。
/// - 单个值 > 255 字节时**分片**：拆成多条相同 type 的项（每条 ≤255），解码时把**连续同 type**的项拼回。
/// - 不同逻辑项之间若 type 相同，用一条 length=0 的分隔项（type `separator`）隔开。
public enum TLV8 {
    /// HomeKit/AirPlay 分隔符类型。
    public static let separator: UInt8 = 0xFF

    public struct Item: Equatable, Sendable {
        public let type: UInt8
        public let value: Data
        public init(type: UInt8, value: Data) {
            self.type = type
            self.value = value
        }
    }

    // MARK: - 编码

    /// 把若干项编码成 TLV8 字节流，自动对 >255 的值分片。
    public static func encode(_ items: [Item]) -> Data {
        var output = Data()
        for item in items {
            if item.value.isEmpty {
                output.append(item.type)
                output.append(0)
                continue
            }
            var index = item.value.startIndex
            while index < item.value.endIndex {
                let chunk = min(255, item.value.endIndex - index)
                output.append(item.type)
                output.append(UInt8(chunk))
                output.append(item.value[index..<index + chunk])
                index += chunk
            }
        }
        return output
    }

    public static func encode(_ type: UInt8, _ value: Data) -> Data {
        encode([Item(type: type, value: value)])
    }

    // MARK: - 解码

    /// 解析 TLV8 字节流，把连续同 type 的分片拼回成一个项。截断抛错。
    public static func decode(_ data: Data) throws -> [Item] {
        var items: [Item] = []
        var pendingType: UInt8?
        var pendingValue = Data()
        var index = data.startIndex
        // 跟踪「上一片是否为满 255」，决定下一条同 type 是否属于同一分片值。
        var lastWasFull = false
        while index < data.endIndex {
            let type = data[index]
            guard index + 1 < data.endIndex else {
                throw ProtocolError.malformed("TLV8 缺少长度字节")
            }
            let length = Int(data[index + 1])
            let valueStart = index + 2
            guard valueStart + length <= data.endIndex else {
                throw ProtocolError.malformed("TLV8 值越界：type \(type) 需 \(length) 字节")
            }
            let slice = data[valueStart..<(valueStart + length)]
            if let currentType = pendingType, currentType == type, lastWasFull {
                // 原地追加（摊还 O(n)），避免海量连续 255 字节分片触发 O(n²) 复制膨胀。
                pendingValue.append(slice)
            } else {
                if let currentType = pendingType {
                    items.append(Item(type: currentType, value: pendingValue))
                }
                pendingType = type
                pendingValue = Data(slice)
            }
            lastWasFull = (length == 255)
            index = valueStart + length
        }
        if let currentType = pendingType {
            items.append(Item(type: currentType, value: pendingValue))
        }
        return items
    }

    /// 取第一个指定 type 的值。
    public static func firstValue(_ type: UInt8, in items: [Item]) -> Data? {
        items.first { $0.type == type }?.value
    }
}
