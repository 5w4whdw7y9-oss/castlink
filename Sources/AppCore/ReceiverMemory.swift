import CastLinkCore
import CastLinkPorts
import Foundation

/// 记住的一台接收端：哪种协议、什么身份、叫什么名字。
public struct RememberedReceiver: Sendable, Equatable, Codable {
    public let sinkID: String
    public let identity: String
    public let name: String

    public init(sinkID: String, identity: String, name: String) {
        self.sinkID = sinkID
        self.identity = identity
        self.name = name
    }

    /// 这个接收端是不是记住的那一台。按身份认，不按地址认——地址会变。
    public func matches(_ peer: DiscoveredPeer) -> Bool {
        peer.sinkID.raw == sinkID && peer.identity == identity
    }
}

/// 「上次用的是哪台」的存取，外加最近连成功过的端点、各台接收端上次谈成的画面格式。
public struct ReceiverMemory: Sendable {
    /// 每种协议最多记这么多个端点。
    public static let maxRecentAddresses = 3
    /// 最多记这么多台接收端的画面格式（最近出过画面的在前，多了的忘掉最久没用的）。
    public static let maxRememberedFormats = 8

    private let store: any KeyValueStore
    private let key: String
    private let addressesKey: String
    private let formatsKey: String

    public init(
        store: any KeyValueStore, key: String = "castlink.lastReceiver",
        addressesKey: String = "castlink.recentAddresses", formatsKey: String = "castlink.receiverFormats"
    ) {
        self.store = store
        self.key = key
        self.addressesKey = addressesKey
        self.formatsKey = formatsKey
    }

    public func lastUsed() -> RememberedReceiver? {
        store.data(forKey: key).flatMap { try? JSONDecoder().decode(RememberedReceiver.self, from: $0) }
    }

    /// 记下这台接收端。没有稳定身份的记不了（下次认不出来），返回 false，原来记的那台保持不变。
    @discardableResult
    public func remember(_ peer: DiscoveredPeer) -> Bool {
        guard let identity = peer.identity else { return false }
        let receiver = RememberedReceiver(sinkID: peer.sinkID.raw, identity: identity, name: peer.name)
        store.set(try? JSONEncoder().encode(receiver), forKey: key)
        return true
    }

    /// 忘掉记着的接收端，连同最近连成功过的端点、记着的画面格式。
    public func forget() {
        store.set(nil, forKey: key)
        store.set(nil, forKey: addressesKey)
        store.set(nil, forKey: formatsKey)
    }

    /// 仅忘掉指定车机键（`ReceiverInterfaceSize.key`）对应的记忆：若正是上次用的则清掉并清该协议最近端点，
    /// 并从画面格式表里移除它。
    public func forget(receiverKey: String) {
        if let last = lastUsed(),
            ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity) == receiverKey
        {
            store.set(nil, forKey: key)
            var addresses = allAddresses()
            if addresses.removeValue(forKey: last.sinkID) != nil {
                store.set(
                    addresses.isEmpty ? nil : try? JSONEncoder().encode(addresses), forKey: addressesKey)
            }
        }
        var formats = allFormats()
        let before = formats.count
        formats.removeAll {
            ReceiverInterfaceSize.key(sinkID: $0.sinkID, identity: $0.identity) == receiverKey
        }
        if formats.count != before {
            store.set(formats.isEmpty ? nil : try? JSONEncoder().encode(formats), forKey: formatsKey)
        }
    }

    func hasData(for receiverKey: String) -> Bool {
        if let last = lastUsed(),
            ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity) == receiverKey
        {
            return true
        }
        return allFormats().contains {
            ReceiverInterfaceSize.key(sinkID: $0.sinkID, identity: $0.identity) == receiverKey
        }
    }

    // MARK: 最近连成功过的端点

    /// 最近连成功过的端点（连接用的标识，网络类接收端是「地址:端口」），最近的在前，最多 `maxRecentAddresses` 个。
    /// 按协议分开记。给「没发现接收端时先试哪个地址」用；它不带身份，不能据此自动连接。
    public func recentAddresses(for sink: SinkID) -> [String] {
        allAddresses()[sink.raw] ?? []
    }

    /// 记下这台接收端的端点：一次投屏出了画面时调。不分来源——宣告出来的、探测到的、手填的都记。
    /// 已经记着的挪到最前面。
    public func rememberAddress(of peer: DiscoveredPeer) {
        var all = allAddresses()
        var addresses = all[peer.sinkID.raw] ?? []
        guard addresses.first != peer.id else { return }
        addresses.removeAll { $0 == peer.id }
        addresses.insert(peer.id, at: 0)
        all[peer.sinkID.raw] = Array(addresses.prefix(Self.maxRecentAddresses))
        store.set(try? JSONEncoder().encode(all), forKey: addressesKey)
    }

    /// 读不出来（没存过、存档损坏）就当没有。
    private func allAddresses() -> [String: [String]] {
        store.data(forKey: addressesKey).flatMap {
            try? JSONDecoder().decode([String: [String]].self, from: $0)
        }
            ?? [:]
    }

    // MARK: 上次谈成的画面格式

    /// 这台接收端上次出画面时谈成的画面格式。没有稳定身份的、没记过的、存档读不出来的，为 nil。
    ///
    /// 同一台车机每次要的尺寸是固定的，只在司机换布局时变。记着它，内容源就可以在
    /// 连上这台接收端之前按这个尺寸先起来（车载界面要先让手机的系统连过来，那一步不必等车机）。
    public func lastFormat(of peer: DiscoveredPeer) -> NegotiatedFormat? {
        guard let identity = peer.identity else { return nil }
        return lastFormat(sinkID: peer.sinkID.raw, identity: identity)
    }

    public func lastFormat(of receiver: RememberedReceiver) -> NegotiatedFormat? {
        lastFormat(sinkID: receiver.sinkID, identity: receiver.identity)
    }

    /// 记下这台接收端谈成的画面格式：一次投屏出了画面时、出着画面时接收端中途换了格式时调。
    /// 没有稳定身份的记不了。和已经记着的一样（而且已经排在最前面）就不重写。
    public func rememberFormat(_ format: NegotiatedFormat, of peer: DiscoveredPeer) {
        guard let identity = peer.identity else { return }
        let entry = RememberedFormat(sinkID: peer.sinkID.raw, identity: identity, format: format)
        var all = allFormats()
        guard all.first != entry else { return }
        all.removeAll { $0.sinkID == entry.sinkID && $0.identity == entry.identity }
        all.insert(entry, at: 0)
        let kept = Array(all.prefix(Self.maxRememberedFormats))
        store.set(try? JSONEncoder().encode(kept), forKey: formatsKey)
    }

    /// 记着画面格式的那几台接收端（协议、身份），最近出过画面的在前。
    func receiversWithFormats() -> [(sinkID: String, identity: String)] {
        allFormats().map { ($0.sinkID, $0.identity) }
    }

    /// 记着的画面格式全部忘掉（「上次用的接收端」不动）。
    public func forgetFormats() {
        store.set(nil, forKey: formatsKey)
    }

    private func lastFormat(sinkID: String, identity: String) -> NegotiatedFormat? {
        allFormats().first { $0.sinkID == sinkID && $0.identity == identity }?.format
    }

    /// 读不出来（没存过、存档损坏、里面有认不得的编码）就当没有。
    private func allFormats() -> [RememberedFormat] {
        guard let stored = store.data(forKey: formatsKey) else { return [] }
        return (try? JSONDecoder().decode([RememberedFormat].self, from: stored)) ?? []
    }

    /// 存进去的样子：哪台接收端（协议 + 身份），宽、高、帧率、编码、带不带声音。
    private struct RememberedFormat: Codable, Equatable {
        let sinkID: String
        let identity: String
        let width: Int
        let height: Int
        let fps: Int
        let codec: String
        let hasAudio: Bool

        init(sinkID: String, identity: String, format: NegotiatedFormat) {
            self.sinkID = sinkID
            self.identity = identity
            width = format.width
            height = format.height
            fps = format.fps
            codec = format.videoCodec == .h265 ? "h265" : "h264"
            hasAudio = format.hasAudio
        }

        /// 认不得的编码（以后的版本写的）不硬猜：这一条当没记过。
        var format: NegotiatedFormat? {
            guard codec == "h264" || codec == "h265", width > 0, height > 0, fps > 0 else { return nil }
            return NegotiatedFormat(
                width: width, height: height, fps: fps, videoCodec: codec == "h265" ? .h265 : .h264,
                hasAudio: hasAudio)
        }
    }
}
