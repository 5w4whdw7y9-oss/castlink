import CastLinkPorts

/// 运行环境：一袋 Port。真机注真实 Adapter，测试/仿真注仿真 Adapter。
/// 这是「同一套业务代码既能上车又能全自动仿真」的关键。
public struct RuntimeEnv: Sendable {
    public let clock: any TimeSource
    public let random: any RandomSource
    /// 双向传输网络：连出 + 监听（亿连需手机监听、车机反连）。
    public let fabric: any TransportFabric
    /// 可选的链路（热点/Wi‑Fi）连通性监听。给了它，编排器就能在热点掉线的瞬间主动拆链、
    /// 恢复即重连，而不是干等 socket 超时（真机=NWPathMonitor，仿真=VirtualConnectivityMonitor）。
    public let connectivity: (any ConnectivityMonitor)?
    /// 可选的服务浏览（真机=Bonjour，仿真=InMemoryServiceDirectory）。给了它，Sink 的 `peerEvents`
    /// 才能真正发现局域网里的车机；没给就回落到构造时写死的端点。
    public let serviceBrowser: (any ServiceBrowser)?
    /// 可选的服务广播（本机作为被发现的一方时用，如 CarPlay 环回的接收端）。
    public let serviceAdvertiser: (any ServiceAdvertiser)?
    /// 可选的视频编码器工厂（真机=VideoToolbox，仿真=SyntheticVideoEncoderFactory）。
    /// 自己出画面的内容源（调试用的测试画面、演示用的内容源）需要它；转发现成码流的源（CarPlay 环回）不需要。
    public let videoEncoders: (any VideoEncoderFactory)?
    /// 可选的数据报（UDP）端口（真机=PosixDatagramFabric，仿真=InMemoryDatagramNetwork 的一台主机）。
    /// 靠 UDP 互相找到对方的协议（CarLife 的发现）需要它；没给就回落到各 Sink 自己的兜底做法。
    public let datagrams: (any DatagramFabric)?
    /// 可选的本机地址查询。往本网段广播、逐台单播时要知道自己在哪个网段。
    public let localAddresses: (any LocalAddressProvider)?
    /// 可选的「记一笔」端口（真机 = 现场诊断记录器，仿真 = `RecordingNotes`）。
    /// 插件把查问题用得上、而快照里没有的事记在这里；没给就什么都不记。规矩见 `DiagnosticNotes`。
    public let notes: (any DiagnosticNotes)?
    public init(
        clock: any TimeSource, random: any RandomSource, fabric: any TransportFabric,
        connectivity: (any ConnectivityMonitor)? = nil,
        serviceBrowser: (any ServiceBrowser)? = nil,
        serviceAdvertiser: (any ServiceAdvertiser)? = nil,
        videoEncoders: (any VideoEncoderFactory)? = nil,
        datagrams: (any DatagramFabric)? = nil,
        localAddresses: (any LocalAddressProvider)? = nil,
        notes: (any DiagnosticNotes)? = nil
    ) {
        self.clock = clock
        self.random = random
        self.fabric = fabric
        self.connectivity = connectivity
        self.serviceBrowser = serviceBrowser
        self.serviceAdvertiser = serviceAdvertiser
        self.videoEncoders = videoEncoders
        self.datagrams = datagrams
        self.localAddresses = localAddresses
        self.notes = notes
    }

    /// 记一笔（没接记录器时什么都不做）。`env.note("link.lost")`
    public func note(_ topic: String, _ fields: KeyValuePairs<String, String> = [:]) {
        notes?.note(topic, fields)
    }
}
