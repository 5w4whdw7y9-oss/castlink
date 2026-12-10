import CastLinkCore
import CastLinkPorts
import Foundation

/// 用过的一台车机：首页那张清单里「没搜到也列着」的那些。按网络身份认（协议加身份），地址会变。
public struct RememberedCar: Sendable, Equatable, Codable {
    public var sinkID: String
    public var identity: String
    /// 最近一次见到它时它报的名字。记下的那一刻不知道名字的（只给它存了热点、它不在清单里）为空。
    public var name: String
    /// 最近一次投出画面的时刻（墙上的钟）。没投成过（只给它存过热点）为 nil。
    public var lastUsedAt: Date?
    /// 最近一次出画面时它的端点（「地址:端口」）：它没搜到的时候，拿来看手机此刻在不在它的网段上。
    public var endpoint: String?

    public init(
        sinkID: String, identity: String, name: String, lastUsedAt: Date? = nil, endpoint: String? = nil
    ) {
        self.sinkID = sinkID
        self.identity = identity
        self.name = name
        self.lastUsedAt = lastUsedAt
        self.endpoint = endpoint
    }

    /// 这台车名下存东西用的键（热点、屏幕 DPI、「自动连接」开关），也是它在清单里的 `id`。
    public var key: String { ReceiverInterfaceSize.key(sinkID: sinkID, identity: identity) }

    public func matches(_ peer: DiscoveredPeer) -> Bool {
        peer.sinkID.raw == sinkID && peer.identity == identity
    }
}

/// 「用过的车机」那张表（JSON 进键值存储）。最近碰过的在前——投出了画面、刚给它存了热点。最多 `limit` 台，
/// 多了挤掉排在最后的。
///
/// 挤掉不是只从表里拿走：调用的人要把那一台名下存的东西一起删掉（`CarDataRegistry.delete`）——表里看不见的
/// 车机名下不留东西。所以挤掉了谁，这里说出来。
///
/// 表是这一版新加的（`AppDataSchema` 的格式号跟着加了一），没有从旧版本带东西过来的那一手：发布前不做旧数据
/// 兼容，格式一改启动时全清。
public struct RememberedCars: Sendable {
    public static let key = "castlink.rememberedCars"
    /// 最多记这么多台。每台车机名下那几份（热点、屏幕 DPI、「自动连接」开关、按着不自动连、有没有麦克风）的
    /// 上限都跟着它：表里列着的车机，名下的东西不该先被别的表挤掉。
    public static let limit = 32

    private let store: any KeyValueStore

    public init(store: any KeyValueStore) {
        self.store = store
    }

    /// 全部记着的，最近碰过的在前。
    public func all() -> [RememberedCar] {
        guard let data = store.data(forKey: Self.key),
            let cars = try? JSONDecoder().decode([RememberedCar].self, from: data)
        else { return [] }
        return cars
    }

    /// 这台车机投出了画面：记下——已经记着的更新名字、时刻、端点，挪到最前。没有稳定身份的记不了，返回 nil。
    /// - Returns: 因为超出上限被挤掉的那几台（平常是空的）。
    @discardableResult
    public func used(_ peer: DiscoveredPeer, at time: Date) -> [RememberedCar]? {
        guard let identity = peer.identity else { return nil }
        var cars = all()
        cars.removeAll { $0.matches(peer) }
        cars.insert(
            RememberedCar(
                sinkID: peer.sinkID.raw, identity: identity, name: peer.name, lastUsedAt: time,
                endpoint: peer.id),
            at: 0)
        return write(cars)
    }

    /// 刚给这台车机存了热点、它还没投成过：补一台没有时刻的，排在最前。已经记着的不动（返回 nil）。
    /// - Returns: 因为超出上限被挤掉的那几台（平常是空的）。
    @discardableResult
    public func adopt(sinkID: String, identity: String, name: String, endpoint: String? = nil)
        -> [RememberedCar]?
    {
        var cars = all()
        guard !cars.contains(where: { $0.sinkID == sinkID && $0.identity == identity }) else { return nil }
        cars.insert(RememberedCar(sinkID: sinkID, identity: identity, name: name, endpoint: endpoint), at: 0)
        return write(cars)
    }

    /// 忘掉这一台。本来就没记着的返回 false。
    @discardableResult
    public func forget(key: String) -> Bool {
        var cars = all()
        let before = cars.count
        cars.removeAll { $0.key == key }
        guard cars.count != before else { return false }
        _ = write(cars)
        return true
    }

    private func write(_ cars: [RememberedCar]) -> [RememberedCar] {
        let kept = Array(cars.prefix(Self.limit))
        store.set(kept.isEmpty ? nil : try? JSONEncoder().encode(kept), forKey: Self.key)
        return Array(cars.dropFirst(Self.limit))
    }
}
