import BrowserReceiver
import CastLinkPorts
import Foundation
import Simulation
import VideoFraming

/// 受用例驱动的一群车机浏览器（仿真里的对端，直连内存网络）。每个观众走真实的协议栈：
/// HTTP 升级 + WebSocket 帧，连到产品的 `BrowserHTTPListener`。观众随时可以加入、离开、直接掉线。
final class ScriptedBrowserViewers: @unchecked Sendable {
    private let fabric: InMemoryFabric
    private let endpoint: String
    private let address: String?
    private let lock = NSLock()
    private var browsers: [VirtualCarBrowser] = []
    private var channels: [WebSocketClientChannel] = []
    private var links: [any Transport] = []

    /// - Parameter address: 这群浏览器从哪个地址连过来（产品那一侧看到的对端地址）；不给就是报不出地址的连接。
    init(fabric: InMemoryFabric, endpoint: String = "phone:8080", address: String? = nil) {
        self.fabric = fabric
        self.endpoint = endpoint
        self.address = address
    }

    var count: Int { lock.withLock { browsers.count } }

    /// 一个新观众打开接收页的推流连接：连上、升级成 WebSocket、报告就绪。返回它的序号。
    /// 握手被打断（连接中途没了）时抛错。
    ///
    /// - Parameters:
    ///   - window: 它的窗口有多大（屏幕像素），随「就绪」那条消息一起报；不给就是不报窗口的老页面。
    ///   - named: 页面给自己起的编号（真页面存在浏览器里，重连、重开都是同一个）；不给就每位各不相同。
    @discardableResult
    func join(
        decoder: String = "webcodecs", window: (width: Int, height: Int)? = nil, named: String? = nil
    ) async throws -> Int {
        let transport = try await fabric.connect(to: TransportEndpoint(endpoint), from: address)
        let index = lock.withLock { () -> Int in
            links.append(transport)
            return links.count - 1
        }
        let channel = try await WebSocketClientChannel.connect(
            over: transport, host: endpoint, random: DeterministicRandom(seed: UInt64(index) + 7))
        let browser = VirtualCarBrowser(channel: channel, viewerID: named ?? "viewer-\(index)")
        await browser.start()
        await browser.sendReady(
            decoder: decoder, h265: false, window: window.map { ($0.width, $0.height, 1) })
        lock.withLock {
            // 握手失败的观众不占序号：links 里留着它的连接只为了收尾时关掉。
            browsers.append(browser)
            channels.append(channel)
        }
        return lock.withLock { browsers.count - 1 }
    }

    func browser(_ index: Int) -> VirtualCarBrowser { lock.withLock { browsers[index] } }

    /// 这位观众按次序收到的画面。
    func frames(_ index: Int) async -> ReceivedFrames {
        var received = ReceivedFrames()
        for packet in await browser(index).videoFrames { received.accept(packet.data) }
        return received
    }

    /// 这位观众的窗口变了（车机上拉动分屏）：页面马上自报一次。
    func resize(_ index: Int, width: Int, height: Int) async {
        await browser(index).sendReport(windowWidth: width, windowHeight: height)
    }

    /// 这位观众先后收到的关键帧的画面尺寸（从关键帧自带的参数集里读），写成 `1280x720`；相邻相同的并成一个。
    func pictureSizes(_ index: Int) async -> [String] {
        var sizes: [String] = []
        for packet in await browser(index).videoFrames where packet.keyframe {
            guard let units = try? AnnexB.units(in: packet.data),
                let sps = units.first(where: { ($0.first ?? 0) & 0x1F == 7 }),
                let parsed = try? H264SPS.parse(sps)
            else { continue }
            let size = "\(parsed.width)x\(parsed.height)"
            if sizes.last != size { sizes.append(size) }
        }
        return sizes
    }

    func audioPackets(_ index: Int) async -> [Data] {
        await browser(index).audioFrames.map(\.pcm16)
    }

    /// 服务端已经把这位观众的连接关了（或它自己走了）。
    func isClosed(_ index: Int) async -> Bool { await browser(index).closed }

    /// 正常离开（发关闭帧）。
    func leave(_ index: Int) async {
        await lock.withLock { channels[index] }.close()
    }

    /// 直接掉线（不发关闭帧，连接说没就没）。
    func drop(_ index: Int) async {
        let transport = lock.withLock { () -> (any Transport)? in
            // 观众序号与连接序号在没有握手失败时一致；有失败时按通道找不到，就关最后一条。
            index < links.count ? links[index] : links.last
        }
        await transport?.close()
    }

    /// 全部观众离开，连握手失败留下的连接也关掉。
    func shutdown() async {
        for transport in lock.withLock({ links }) { await transport.close() }
    }
}
