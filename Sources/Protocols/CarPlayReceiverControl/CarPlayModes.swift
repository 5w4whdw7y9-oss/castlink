import BinaryPlist
import Foundation

/// 车载协议里「模式」那一块中和**主声音**有关的两样：配件把主声音拿走 / 放回去的命令（`changeModes`），
/// 和手机说「现在各样归谁」的通知（`modesChanged`）里主声音那一项。
///
/// 原厂车机切到收音机时就是这样做的：配件发 `changeModes` 把主声音拿走，手机随之把正在放的暂停；用户在
/// 车载界面上按播放，手机把主声音要回去、发 `modesChanged` 告诉配件，配件这才把车里的声音切回手机。
/// 我们的「车机」是亿连那一头：它报「声音永久让给了别的音源」时照这个办
/// （`ProjectionSource.setReceiverHoldsAudio`）。
///
/// **依据到哪一步**：键名和取值照 `GET /info` 里那份初始模式的写法（`CarPlayReceiverInfo`：
/// `resourceID` 2 是主声音、`transferType` 1 是拿、约束 100 是随时），加上这套协议公开的常数：
/// `transferType` 2 是放回、`transferPriority` / 约束 500 是「用户发起的」、`entity` 1 是手机、2 是配件。
/// `modesChanged` 里每一项资源带 `resourceID`、`entity`、`permanentEntity`，这是三个参考实现记日志时读的
/// 那几个键。**我们自己从没向真手机发过 `changeModes`，手机认不认、认了暂不暂停，没验**；真手机发来的
/// `modesChanged` 以前也只回空的 200、没看过里面的值。手机不认 `changeModes` 的话什么都不会变：声音照旧
/// 停着，由静默再起播通路兜底恢复。
public enum CarPlayModes {
    /// 一样资源归谁。
    public enum Entity: Int64, Sendable, Equatable {
        /// 手机。
        case controller = 1
        /// 配件（车机这一头）。
        case accessory = 2
    }

    /// 主声音这一样资源的编号。
    public static let mainAudio: Int64 = 2

    private static let take: Int64 = 1
    private static let untake: Int64 = 2
    private static let userInitiated: Int64 = 500
    private static let anytime: Int64 = 100

    /// 配件把主声音拿走：车里别的音源要出声了。手机要拿回去得是用户发起的（按了播放）；借用（来电、
    /// 语音助手）随时可以。
    public static func takeMainAudio() -> BinaryPlist.Value {
        changeModes([
            "resourceID": .integer(mainAudio), "transferType": .integer(take),
            "transferPriority": .integer(userInitiated), "takeConstraint": .integer(userInitiated),
            "borrowConstraint": .integer(anytime),
        ])
    }

    /// 配件把主声音放回去：车里的声音又归手机了，手机随时可以用。
    public static func untakeMainAudio() -> BinaryPlist.Value {
        changeModes(["resourceID": .integer(mainAudio), "transferType": .integer(untake)])
    }

    private static func changeModes(_ resource: [String: BinaryPlist.Value]) -> BinaryPlist.Value {
        .dict([
            "type": .string("changeModes"),
            "params": .dict(["resources": .array([.dict(resource)])]),
        ])
    }

    /// 手机说的主声音归谁。
    public struct MainAudio: Sendable, Equatable {
        /// 此刻在谁手上（被借走的时候是借的那一方）。
        public let entity: Entity?
        /// 长期归谁（借走不改它）。没带这一项时为 nil。
        public let permanentEntity: Entity?

        public init(entity: Entity?, permanentEntity: Entity?) {
            self.entity = entity
            self.permanentEntity = permanentEntity
        }

        /// 长期归谁；没说长期的就看此刻的。认「手机把主声音要回去了」看它：语音助手、来电只是借，不算要回去。
        public var owner: Entity? { permanentEntity ?? entity }
    }

    /// 从手机发来的一条命令里读主声音归谁。不是 `modesChanged`、里面没有主声音那一项，返回 nil。
    public static func mainAudio(in command: BinaryPlist.Value) -> MainAudio? {
        guard case .dict(let fields) = command, fields["type"] == .string("modesChanged"),
            case .dict(let params)? = fields["params"], case .array(let resources)? = params["resources"]
        else { return nil }
        for resource in resources {
            guard case .dict(let item) = resource, item["resourceID"] == .integer(mainAudio) else { continue }
            return MainAudio(entity: entity(item["entity"]), permanentEntity: entity(item["permanentEntity"]))
        }
        return nil
    }

    private static func entity(_ value: BinaryPlist.Value?) -> Entity? {
        guard case .integer(let number)? = value else { return nil }
        return Entity(rawValue: number)
    }

    /// `modesChanged` 的写法（假手机和用例用）：主声音此刻在谁手上、长期归谁。
    public static func modesChanged(mainAudio entity: Entity, permanently permanent: Entity? = nil)
        -> BinaryPlist.Value
    {
        .dict([
            "type": .string("modesChanged"),
            "params": .dict([
                "resources": .array([
                    .dict([
                        "resourceID": .integer(mainAudio), "entity": .integer(entity.rawValue),
                        "permanentEntity": .integer((permanent ?? entity).rawValue),
                    ])
                ])
            ]),
        ])
    }
}
