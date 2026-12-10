# 结构图

---

## 1. 分层架构

```mermaid
flowchart TB
    UI["应用组合根 (App/CastLinkApp) · 界面 (CastLinkAppUI)<br/>展示层 (CastLinkPresentation)"]
    APPCORE["应用核心 (CastLinkAppCore · CastController)<br/>设备列表 · 设置 · 失败归因"]
    ORCH["会话编排 (SessionCoordinator)<br/>连接内容源与接收端 · 重连 · 音频 · 输入回注"]
    SRC["内容源插件<br/>CarPlayLoopbackSource · CarPlaySameDeviceSource（可裁剪）"]
    SNK["接收端插件<br/>EasyConnReverseSink · CarLifeSink · BrowserReceiverSink"]
    KERNEL["协议模块（无 I/O）<br/>IAP2 / RTSPMessage / CarPlayPairing / CarPlayCrypto / CarPlayScreenStream · EasyConnProtocol · CarLifeProtocol · WebSocketCodec · VideoFraming"]
    PORTS["端口 (CastLinkPorts)<br/>TimeSource · TransportFabric · DatagramFabric · ServiceDiscovery · LocalAddressProvider"]
    REAL["真实适配器<br/>AppleNetworking · PosixNetworking · AppleMedia · SystemRuntime"]
    SIM["仿真适配器 (Simulation)<br/>InMemoryFabric · InMemoryDatagramNetwork · VirtualClock · 虚拟车机"]

    UI --> APPCORE
    APPCORE --> ORCH
    ORCH --> SRC
    ORCH --> SNK
    SRC --> KERNEL
    SNK --> KERNEL
    KERNEL --> PORTS
    REAL -. 实现 .-> PORTS
    SIM -. 实现 .-> PORTS
```

---

## 2. 内容源与接收端

```mermaid
flowchart LR
    subgraph SOURCES["内容源"]
        S1["CarPlaySameDeviceSource（可裁剪）"]
        S2["CarPlayLoopbackSource"]
    end
    subgraph PIPE["会话编排<br/>MediaFrame + InputEvent"]
        P["SessionCoordinator"]
    end
    subgraph SINKS["接收端"]
        K1["EasyConnReverseSink"]
        K2["CarLifeSink"]
        K3["BrowserReceiverSink"]
    end

    S1 --> P
    S2 --> P
    P --> K1
    P --> K2
    P --> K3
```

---

## 3. 投屏会话时序

```mermaid
sequenceDiagram
    participant App
    participant Coord as SessionCoordinator
    participant Sink as ProjectionSink
    participant Src as ProjectionSource
    participant HU as 车机 / 浏览器

    App->>Coord: run(source, sink, peer, env)
    Coord->>Sink: connect(peer)
    Sink->>HU: 发现、握手与鉴权
    HU-->>Sink: 协商结果（分辨率、帧率、编码）
    Sink-->>Coord: SinkSession(negotiated)
    Coord->>Src: start(prefer: negotiated)
    loop 媒体
        Src-->>Coord: MediaFrame
        Coord->>Sink: send(frame)
        Sink->>HU: 按协议封包发送
    end
    loop 输入回传
        HU-->>Sink: 触控、旋钮、按键
        Sink-->>Coord: InputEvent
        Coord->>Src: inject(event)
    end
    App->>Coord: 停止
    Coord->>Sink: teardown()
```

---

## 4. 端口与适配器

```mermaid
flowchart LR
    CORE["协议模块与插件<br/>（仅依赖端口）"]
    subgraph P["端口"]
        PC["TimeSource"]
        PT["TransportFabric"]
        PV["VideoEncoderFactory"]
        PB["ServiceBrowser"]
    end
    CORE --> P

    subgraph RA["真实适配器"]
        RC["系统单调时钟"]
        RT["NWConnection"]
        RV["VideoToolbox"]
        RB["Bonjour"]
    end
    subgraph SA["仿真适配器"]
        SC["VirtualClock"]
        ST["InMemoryFabric"]
        SV["SyntheticVideoEncoderFactory"]
        SB["InMemoryServiceDirectory"]
    end

    RC -. 实现 .-> PC
    RT -. 实现 .-> PT
    RV -. 实现 .-> PV
    RB -. 实现 .-> PB
    SC -. 实现 .-> PC
    ST -. 实现 .-> PT
    SV -. 实现 .-> PV
    SB -. 实现 .-> PB
```

---

## 5. 测试层级

```mermaid
flowchart TB
    L6["L6 设备测试（iPhone 与车机）"]
    L5["L5 仿真端到端测试（虚拟车机、故障注入）"]
    L4["L4 契约测试（端口与插件接口）"]
    L3["L3 参照向量"]
    L2["L2 属性测试与模糊测试"]
    L1["L1 单元测试（协议模块）"]

    L6 --> L5 --> L4 --> L3 --> L2 --> L1
```

---

## 6. 仿真的真实度分层

```mermaid
flowchart LR
    A["协议模块<br/>无时钟、无传输"] --> B["内存仿真<br/>虚拟时钟、故障注入、合成编码、虚拟对端"]
    B --> D["本机联调<br/>本机 TCP、castlink-preview"]
    D --> E["设备<br/>Wi-Fi、蓝牙、车机"]
```

---

## 7. 目标依赖规则

```mermaid
flowchart TB
    PORTS["CastLinkPorts（无依赖）"]
    CORE["CastLinkCore"]
    PROTO["Protocols/* · MediaSources/* · Sinks/*"]
    APPLE["苹果平台适配器 Adapters/Apple*"]
    SIMMOD["Simulation"]
    APP["App"]
    TESTS["Tests/*"]

    CORE --> PORTS
    PROTO --> PORTS
    PROTO --> CORE
    APPLE --> PORTS
    SIMMOD --> PORTS
    APP --> CORE
    APP --> PROTO
    APP --> APPLE
    TESTS --> SIMMOD
    TESTS --> PROTO

    PROTO -. 禁止 import .-> APPLE
    PROTO -. 禁止 import .-> SIMMOD
```

虚线表示禁止的依赖：协议模块、内容源与接收端不得依赖苹果平台适配器与 `Simulation`。该规则由目标划分在编译期保证。
