import CastLinkCore
import Foundation

/// 亿连「正在播放」下行（手机→车机）：musicInfo `0x202B0` + 封面 `0x20450`。
/// 当前仅接至协议与仿真/测试，App 运行时尚未接入数据源、未在实车上验证。
///
/// 线格式：
/// - `0x202B0`：UTF-8 JSON，键为 `status`（int）、`title`/`artist`/`album`/`albumArtist`（string）、
///   `length`（uint64）、`page`（int），本端解析时缺失或类型不符降级为默认值。
/// - `0x20450`：二进制 `[format:int32 LE][dataLen:int32 LE][图像字节]`，且须满足 `dataLen == 总长 - 8`。
public enum EasyConnMusic {
    public static let infoCommand = EasyConnCommand.P2C.musicInfo  // 0x202B0
    public static let coverCommand = EasyConnCommand.P2C.notifyMusicInfoCover  // 0x20450

    /// musicInfo body = UTF-8 JSON 对象。键序无关（车机按键取值），此处用 `.sortedKeys` 产出确定字节。
    public static func encodeInfo(_ info: NowPlayingInfo) -> Data {
        let object: [String: Any] = [
            "status": info.status,
            "title": info.title,
            "artist": info.artist,
            "album": info.album,
            "albumArtist": info.albumArtist,
            "length": info.lengthMillis,
            "page": info.page,
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    /// 宽松解析：逐键类型校验，缺失/类型不符时降级（字符串→""、数值→0）。
    public static func decodeInfo(_ body: Data) throws -> NowPlayingInfo {
        guard let object = try? JSONSerialization.jsonObject(with: body),
            let root = object as? [String: Any]
        else {
            throw ProtocolError.malformed("musicInfo 非合法 JSON 对象")
        }
        return NowPlayingInfo(
            status: Self.int(root, "status"),
            title: Self.string(root, "title"),
            artist: Self.string(root, "artist"),
            album: Self.string(root, "album"),
            albumArtist: Self.string(root, "albumArtist"),
            lengthMillis: Self.int(root, "length"),
            page: Self.int(root, "page"))
    }

    /// 封面 body = `[format:int32 LE][dataLen:int32 LE][图像字节]`。
    public static func encodeCover(format: Int, data: Data) -> Data {
        var out = Data()
        putInt32LE(&out, format)
        putInt32LE(&out, data.count)
        out.append(data)
        return out
    }

    public static func decodeCover(_ body: Data) throws -> (format: Int, data: Data) {
        var reader = Reader(body)
        let format = try reader.int32LE()
        let dataLen = try reader.int32LE()
        let data = reader.rest()
        guard dataLen >= 0, data.count == dataLen else {
            throw ProtocolError.malformed("封面 dataLen(\(dataLen)) 与实际(\(data.count))不符")
        }
        return (format, data)
    }

    // MARK: - 私有

    private static func string(_ root: [String: Any], _ key: String) -> String {
        (root[key] as? String) ?? ""
    }

    private static func int(_ root: [String: Any], _ key: String) -> Int {
        switch root[key] {
        case let number as NSNumber: return number.intValue
        case let value as Int: return value
        default: return 0
        }
    }

    private static func putInt32LE(_ out: inout Data, _ value: Int) {
        let v = UInt32(bitPattern: Int32(truncatingIfNeeded: value))
        out.append(contentsOf: [
            UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF),
        ])
    }

    private struct Reader {
        private let data: Data
        private var offset: Int

        init(_ data: Data) {
            self.data = data
            self.offset = data.startIndex
        }

        mutating func int32LE() throws -> Int {
            guard offset + 4 <= data.endIndex else {
                throw ProtocolError.malformed("封面截断(int32)")
            }
            var value: UInt32 = 0
            for i in 0..<4 {
                value |= UInt32(data[offset + i]) << (8 * UInt32(i))
            }
            offset += 4
            return Int(Int32(bitPattern: value))
        }

        mutating func rest() -> Data {
            let slice = data[offset..<data.endIndex]
            offset = data.endIndex
            return Data(slice)
        }
    }
}
