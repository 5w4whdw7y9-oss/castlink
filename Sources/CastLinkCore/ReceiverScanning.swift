import Foundation

/// 扫描找多大的范围。
public enum ReceiverScanReach: String, Sendable, Equatable {
    /// 手机所在的整个局域网网段（一个地址一个地址试，要十几秒）。
    case wholeNetwork
    /// 只试接收端多半在的那几个地址（以前连成功过的、各网段的第一个地址；一批，至多一秒）。不是给用户点的：
    /// 蓝牙起的那一次投屏，手机连上了车机的网、服务浏览却迟迟不报时，控制器自己试这一遍
    /// （`CastController.locateTheCarOnItsWiFi`）。
    case likely
}

/// 找到一半时的进度：已经试了几个地址、这一遍一共要试几个、其中连得上的有几个。
public struct ReceiverScanProgress: Sendable, Equatable {
    public var tried: Int
    public var total: Int
    public var found: Int

    public init(tried: Int, total: Int, found: Int) {
        self.tried = tried
        self.total = total
        self.found = found
    }
}

/// 用户点一下「扫描整个网段」找一遍的结果：试了几个地址、其中几个连得上；没去找的话是为什么。
public struct ReceiverScanOutcome: Sendable, Equatable {
    /// 没去找的几种。
    public enum NotScanned: String, Sendable, Equatable {
        /// 这一种接收端此刻没在找（发现没开着）：没有地方报找到的。
        case notSearching
        /// 已经浏览到接收端了：用不着找。
        case alreadyFound
        /// 这一种接收端正在连、或者连着（这时不去碰别的地址）。
        case busy
        /// 找到一半不要了（用户停了、退到后台了、开投了、网络换了、发现停了）。
        case cancelled
    }

    /// 试了多少个地址。
    public var tried: Int
    /// 其中连得上的有几个（报进了接收端列表）。
    public var found: Int
    /// 没去找、或者没找完：为什么。找完了为 nil。
    public var notScanned: NotScanned?

    public init(tried: Int = 0, found: Int = 0, notScanned: NotScanned? = nil) {
        self.tried = tried
        self.found = found
        self.notScanned = notScanned
    }
}

/// 能应要求「找一遍」的接收端种类：平常靠浏览发现接收端，浏览不到时用户点一下，它去试手机所在整个局域网网段里的
/// 地址（`.wholeNetwork`，先试记着的与车机多半在的地址，再逐一试其余地址）；`.likely` 只试多半在的那几个。找到的照常从
/// `ProjectionSink.peerEvents(env:)` 那条流里报出来（来源标 `.probed`），所以只在那条流开着的时候找得了。
/// **不自己找**：每一遍都是有人叫了才找。
public protocol ReceiverScanning: Sendable {
    /// 找一遍，找完才返回。叫它的任务被取消时当场停下，答 `.cancelled`。
    /// - Parameter progress: 开始时、之后每试完一批地址（以及连上接收端时）叫一次。
    func scanForReceivers(
        _ reach: ReceiverScanReach, progress: @escaping @Sendable (ReceiverScanProgress) -> Void
    ) async -> ReceiverScanOutcome
}
