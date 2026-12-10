import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import VideoFraming
import XCTest

@testable import Simulation

final class EndToEndTests: XCTestCase {

    private func makeEnv() -> RuntimeEnv {
        RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(seed: 42),
            fabric: InMemoryFabric())
    }
    /// 全仿真端到端：合成源 -> 管道/编排 -> 虚拟车机。断言帧数与顺序。
    func testSyntheticSourceToVirtualSink() async throws {
        let env = makeEnv()
        let recorder = FrameRecorder()
        let source = SyntheticVideoSource(frameCount: 30, keyframeEvery: 15)
        let sink = VirtualRecordingSink(recorder: recorder)

        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        let coordinator = SessionCoordinator()
        try await coordinator.run(source: source, sink: sink, peer: peer, env: env)

        let got = await recorder.videoCount()
        XCTAssertEqual(got, 30, "应收到全部 30 帧视频")

        // 第一帧应是关键帧，且字节与合成规则一致。
        let frames = await recorder.frames
        guard case .video(let first) = frames.first else {
            return XCTFail("首帧应为视频")
        }
        XCTAssertTrue(first.keyframe)
        XCTAssertEqual(first.annexB, SyntheticVideoSource.syntheticAnnexB(frameIndex: 0))
    }

    /// 格式协商：取源与宿能力交集。
    func testNegotiationIntersectsCapabilities() throws {
        let source = SourceCapabilities(
            codecs: [.h265, .h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: true)
        let sink = SinkCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, wantsAudio: false,
            sendsInput: true)
        let fmt = try FormatNegotiator.negotiate(source: source, sink: sink)
        XCTAssertEqual(fmt.videoCodec, .h264)
        XCTAssertEqual(fmt.width, 1920)
        XCTAssertEqual(fmt.height, 1080)
        XCTAssertEqual(fmt.fps, 30)
        XCTAssertFalse(fmt.hasAudio)
    }

    func testNegotiationFailsWithoutCommonCodec() {
        let source = SourceCapabilities(
            codecs: [.h265], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, providesAudio: false)
        let sink = SinkCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, wantsAudio: false,
            sendsInput: false)
        XCTAssertThrowsError(try FormatNegotiator.negotiate(source: source, sink: sink))
    }

    /// 虚拟时钟：推进时间触发排期任务。
    func testVirtualClockFiresScheduled() {
        final class Flag: @unchecked Sendable { var value = false }
        let clock = VirtualClock()
        let flag = Flag()
        _ = clock.schedule(after: .milliseconds(500)) { flag.value = true }
        clock.advance(by: .milliseconds(499))
        XCTAssertFalse(flag.value)
        clock.advance(by: .milliseconds(1))
        XCTAssertTrue(flag.value)
    }

    /// 内存传输：一端发送，另一端收到。
    func testInMemoryTransportDelivers() async throws {
        let (a, b) = InMemoryTransport.pair()
        try await a.send(Data([1, 2, 3]))
        var received: Data?
        for await d in b.incoming {
            received = d
            break
        }
        XCTAssertEqual(received, Data([1, 2, 3]))
    }

    /// 全仿真端到端：EasyConnSink → 内存网络 → 虚拟亿连车机；视频送达 + 触控回传。
    func testEasyConnSinkEndToEnd() async throws {
        let fabric = InMemoryFabric()
        let endpoint = TransportEndpoint("headunit-A")
        let headUnit = VirtualEasyConnHeadUnit(width: 2016, height: 756)
        fabric.serve(endpoint) { transport in headUnit.serve(transport) }
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(),
            fabric: fabric)

        let sink = EasyConnSink(endpoint: endpoint)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        let session = try await sink.connect(to: peer, env: env)
        XCTAssertEqual(session.negotiated.width, 2016)
        XCTAssertEqual(session.negotiated.height, 756)

        for i in 0..<10 {
            try await session.send(
                .video(
                    VideoFrame(
                        codec: .h264, annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: i),
                        ptsNanos: 0, keyframe: i == 0)))
        }
        try await waitUntil { await headUnit.recorder.videoCount() == 10 }
        let count = await headUnit.recorder.videoCount()
        XCTAssertEqual(count, 10, "车机应收到全部 10 帧视频")

        await headUnit.injectTouch(x: 1008, y: 378, phase: .down)
        var received: InputEvent?
        for await event in session.inputEvents {
            received = event
            break
        }
        guard case .touch(let touch)? = received else {
            return XCTFail("应收到触控事件")
        }
        XCTAssertEqual(touch.phase, .began)

        await session.teardown()
    }

    /// 忠实反向连接流程：手机监听三端口 → 邀请 → 车机反连 → 握手/协商 → 拉帧 → 触控回传。
    func testEasyConnReverseFlow() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, fps: 30, pullCount: 5)
        car.start(env: env)

        // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
        let sink = EasyConnReverseSink(audioCushion: nil)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        let session = try await sink.connect(to: peer, env: env)
        // 码流尺寸 = 车机请求向下取到 16 的倍数（车机会拿它校验首帧 SPS 的宏块尺寸）。
        XCTAssertEqual(session.negotiated.width, 2016)
        XCTAssertEqual(session.negotiated.height, 752)
        XCTAssertEqual(session.negotiated.fps, 30, "车机 fps=0（按需拉帧）时按本端上限出帧")
        // 车机能力信息应已解析暴露。
        let carInfo = (session as? EasyConnReverseSession)?.carInfo
        XCTAssertEqual(carInfo?.huid, "HU-SIM-001")
        XCTAssertEqual(carInfo?.carBrand, "DemoBrand")
        XCTAssertEqual(carInfo?.socketTimeoutPeriodWifi, 15)

        for i in 0..<5 {
            try await session.send(
                .video(
                    VideoFrame(
                        codec: .h264, annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: i),
                        ptsNanos: 0, keyframe: i == 0)))
        }
        try await waitUntil { await car.recorder.videoCount() == 5 }
        let got = await car.recorder.videoCount()
        XCTAssertEqual(got, 5, "车机应拉到 5 帧")

        var received: [InputEvent] = []
        for await event in session.inputEvents {
            received.append(event)
            if received.count == 4 { break }
        }
        // 控制通道（触控、系统按键）与业务通道（实体按键、昼夜）是两条独立的连接、各有一个读循环：
        // 同一通道内的先后有保证，跨通道没有——所以不能断言触控是四个事件里的第一个。
        let touchIndex = received.firstIndex {
            if case .touch = $0 { return true }
            return false
        }
        guard let touchIndex, case .touch(let touch) = received[touchIndex] else {
            return XCTFail("应收到触控回传，实际：\(received)")
        }
        // 车机点的是镜像视图正中（视图 2016×752，上下各留 2 像素黑边）→ 归一化后仍是正中。
        XCTAssertEqual(touch.point.x, 0.5, accuracy: 0.001)
        XCTAssertEqual(touch.point.y, 0.5, accuracy: 0.001)
        let backIndex = received.firstIndex(of: .key(KeyEvent(.back)))
        let playIndex = received.firstIndex(of: .key(KeyEvent(.play)))
        let nightIndex = received.firstIndex(of: .nightMode(true))
        XCTAssertNotNil(backIndex, "控制通道系统按键应到达")
        XCTAssertNotNil(playIndex, "业务通道实体按键(0x10350)应到达")
        XCTAssertNotNil(nightIndex, "昼夜切换(0x10200)应到达")
        if let backIndex {
            XCTAssertLessThan(touchIndex, backIndex, "同在控制通道：触控先于系统按键，实际：\(received)")
        }
        if let playIndex, let nightIndex {
            XCTAssertLessThan(playIndex, nightIndex, "同在业务通道：实体按键先于昼夜切换，实际：\(received)")
        }

        // 音频：业务通道 AudioStart(JSON) + AudioData(0x6000_0030, 裸 PCM)。
        let pcm = Data((0..<16).map { UInt8($0) })
        for _ in 0..<2 {
            try await session.send(
                .audio(
                    AudioFrame(
                        encoding: .pcm, payload: pcm, ptsNanos: 0, sampleRate: 48000,
                        channels: 2)))
        }
        try await waitUntil { await car.recorder.audioCount() == 2 }
        let audio = await car.recorder.frames.compactMap { frame -> AudioFrame? in
            if case .audio(let value) = frame { return value }
            return nil
        }
        XCTAssertEqual(audio.first?.payload, pcm)
        XCTAssertEqual(audio.first?.sampleRate, 48000, "采样率应取自 AudioStart 协商")

        await session.teardown()
    }

    /// 正在播放信息经业务通道 musicInfo(0x202B0)+封面(0x20450) 推到车机（线格式待真机核对）。
    func testEasyConnNowPlayingReachesCar() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, fps: 30, pullCount: 1)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        let info = NowPlayingInfo(
            status: 1, title: "歌名", artist: "歌手", album: "单曲",
            albumArtist: "歌手", lengthMillis: 231_000, page: 0,
            coverFormat: 2, coverData: Data([0xFF, 0xD8, 0xFF, 0x00]))
        try await session.send(.meta(StreamMeta(.nowPlaying(info))))

        // 封面是 info(0x202B0) 之后的第二条消息(0x20450)，两条分别处理：等到封面也落地再断言，
        // 否则会在「info 已记录、封面未附」的窗口里读到 nil。
        try await waitUntil { await car.nowPlaying.infos.first?.coverData != nil }
        let infos = await car.nowPlaying.infos
        let got = try XCTUnwrap(infos.first)
        XCTAssertEqual(got.title, "歌名")
        XCTAssertEqual(got.artist, "歌手")
        XCTAssertEqual(got.album, "单曲")
        XCTAssertEqual(got.lengthMillis, 231_000)
        XCTAssertEqual(got.coverFormat, 2)
        XCTAssertEqual(got.coverData, Data([0xFF, 0xD8, 0xFF, 0x00]), "封面随 0x20450 附上")
        await session.teardown()
    }

    /// 导航 HUD 端到端：源 `updateNavHud` → MediaFrame(.meta(.navigation)) → 协调器 → EasyConn sink
    /// 编码 appHud(0x20110) 发业务通道 → 虚拟车机按真线格式解出同一 `NavHudInfo`。
    func testEasyConnNavHudReachesCar() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, fps: 30, pullCount: 1)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        let info = NavHudInfo(
            status: 1, naviIcon: 3, carDirection: 90,
            currentRoad: "人民路", nextRoad: "中山大道",
            roadRemainingDistance: 320, roadRemainingTime: 45,
            destinationRemainingDistance: 12_600, destinationRemainingTime: 1_380,
            arriveTime: 1_733_300_000_000, arriveTimeZone: "GMT+8",
            cameraType: 2, cameraDistance: 150, cameraSpeed: 60)
        try await session.send(.meta(StreamMeta(.navigation(info))))

        try await waitUntil { await car.navHud.count() >= 1 }
        let infos = await car.navHud.infos
        let got = try XCTUnwrap(infos.first)
        XCTAssertEqual(got, info, "14 字段经 0x20110 JSON 往返一致")
        await session.teardown()
    }

    /// 控制面下行端到端：会话的 sendPhoneCall/sendVRText/sendInputStart/sendInputText 按真线格式
    /// 发业务通道 → 虚拟车机解回一致。把这几种格式做成可用的功能。
    func testEasyConnControlPlaneReachesCar() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, fps: 30, pullCount: 1)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let anySession = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        let session = try XCTUnwrap(anySession as? EasyConnReverseSession)

        try await session.sendPhoneCall(
            EasyConnPhoneCall.CallInfo(callType: .dial, number: "123", name: "张三"))
        try await session.sendVRText(
            EasyConnVRText.Info(htmlText: "<b>导航</b>", plainText: "导航", sequence: 1, type: 0))
        try await session.sendInputStart(
            EasyConnInput.FieldInfo(inputType: 1, imeOptions: 6, rawText: "初始", maxLength: 100))
        try await session.sendInputText("已输入")
        try await session.sendWeather(#"{"temp":26,"cond":"晴"}"#)
        try await session.sendVRTips("请说出目的地")

        try await waitUntil { await car.phoneCalls.count() >= 1 }
        try await waitUntil { await car.vrTexts.count() >= 1 }
        try await waitUntil { await car.inputStarts.count() >= 1 }
        try await waitUntil { await car.inputTexts.count() >= 1 }
        try await waitUntil { await car.weatherPayloads.count() >= 1 }
        try await waitUntil { await car.vrTips.count() >= 1 }

        let calls = await car.phoneCalls.items
        XCTAssertEqual(calls.first?.callType, 0)
        XCTAssertEqual(calls.first?.number, "123")
        XCTAssertEqual(calls.first?.name, "张三")
        let vr = await car.vrTexts.items
        XCTAssertEqual(vr.first?.plainText, "导航")
        let starts = await car.inputStarts.items
        XCTAssertEqual(starts.first?.rawText, "初始")
        XCTAssertEqual(starts.first?.maxLength, 100)
        let texts = await car.inputTexts.items
        XCTAssertEqual(texts.first, "已输入")
        let weather = await car.weatherPayloads.items
        XCTAssertEqual(weather.first, #"{"temp":26,"cond":"晴"}"#)
        let tips = await car.vrTips.items
        XCTAssertEqual(tips.first, "请说出目的地")
        await anySession.teardown()
    }

    /// 车麦上行端到端（双向）：会话 requestCarMic(0x200F0) → 虚拟车回发 0x10060 裸 PCM
    /// → 会话 carMicAudio 流收到。完成 Siri/通话语音回传这一环。
    func testEasyConnCarMicUplinkRoundTrip() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, fps: 30, pullCount: 1)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let anySession = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        let session = try XCTUnwrap(anySession as? EasyConnReverseSession)

        try await session.requestCarMic(
            EasyConnMicUplink.StartConfig(sampleRate: 16000, channel: .mono, format: .s16le))

        var mic: [AudioFrame] = []
        for await frame in session.carMicAudio {
            mic.append(frame)
            if mic.count == 2 { break }
        }
        XCTAssertEqual(mic[0].payload, Data([0x11, 0x22, 0x33, 0x44]))
        XCTAssertEqual(mic[0].encoding, .pcm)
        XCTAssertEqual(mic[0].sampleRate, 16000, "按请求 config 的采样率")
        XCTAssertEqual(mic[0].channels, 1)
        XCTAssertEqual(mic[1].payload, Data([0x55, 0x66, 0x77, 0x88]))
        await anySession.teardown()
    }

    /// 路口放大图端到端：会话 sendHudPicture 分帧发 0x203E0 → 虚拟车按序重组回整图一致。
    /// 取 3000B 图确保走多包重组路径（非单包）。
    func testEasyConnHudPictureReachesCar() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, fps: 30, pullCount: 1)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let anySession = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        let session = try XCTUnwrap(anySession as? EasyConnReverseSession)

        let img = Data((0..<3000).map { UInt8($0 & 0xFF) })
        let info = EasyConnHudPicture.PictureInfo(format: 1, status: 0, data: img)
        try await session.sendHudPicture(info, kind: .junction)

        try await waitUntil { await car.hudPictures.count() >= 1 }
        let pics = await car.hudPictures.items
        XCTAssertEqual(pics.first, info, "分帧→按序重组, 整图一致")
        await anySession.teardown()
    }

    /// VideoFraming 接入亿连反向流程：编码器产出 avcC（长度前缀）帧，经 `VideoFraming` 转 Annex-B
    /// 后走拉帧式送到虚拟车机。验证两个内核在真实拓扑里协作。
    func testEasyConnReverseFlowWithAvccConversion() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 1280, height: 720, fps: 30, pullCount: 4)
        car.start(env: env)

        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        for i in 0..<4 {
            // 模拟编码器的 avcC 输出（4 字节长度前缀 + NAL），转 Annex-B 再送。
            let nal = Data([0x65, UInt8(i), 0xAA])
            let avcc = Data([0, 0, 0, UInt8(nal.count)]) + nal
            let annexB = try AnnexB.avccToAnnexB(avcc)
            try await session.send(
                .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: i == 0)))
        }
        try await waitUntil { await car.recorder.videoCount() == 4 }
        let got = await car.recorder.videoCount()
        XCTAssertEqual(got, 4, "avcC→AnnexB 转换后应拉到 4 帧")
        await session.teardown()
    }

    /// 长稳 soak：持续投 300 帧（每 30 帧一个关键帧），车机全部按序收到且字节一致。
    /// 覆盖 PullQueue 背压、Fubs264 编解码在长会话下的状态正确性。
    func testEasyConnReverseSoak() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let total = 300
        let car = VirtualEasyConnCar(width: 1280, height: 720, fps: 30, pullCount: total)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let startCode = Data([0, 0, 0, 1])
        var expected: [Data] = []
        for i in 0..<total {
            let keyframe = i % 30 == 0
            var annexB = Data()
            if keyframe { annexB += startCode + sps + startCode + pps }
            annexB += startCode + Data([keyframe ? 0x65 : 0x41, UInt8(i & 0xFF), UInt8(i >> 8)])
            expected.append(annexB)
            try await session.send(
                .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: keyframe)))
            // 供给与拉取交错，避免背压清队（soak 验证的是长会话稳定而非丢帧策略）。
            if i % 4 == 3 { await Task.yield() }
            while await car.recorder.videoCount() < i - 4 { await Task.yield() }
        }
        try await waitUntil("车机收齐 \(total) 帧") { await car.recorder.videoCount() == total }
        let frames = await car.recorder.frames.compactMap { frame -> VideoFrame? in
            if case .video(let video) = frame { return video }
            return nil
        }
        XCTAssertEqual(frames.count, total)
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(frame.annexB, expected[index], "第 \(index) 帧应按序且字节一致")
        }
        await session.teardown()
    }

    /// 弱网丢包（确定性）：每 5 个丢 1 个，10 发应收到 8。
    func testEasyConnWithPacketLoss() async throws {
        let fabric = InMemoryFabric()
        let endpoint = TransportEndpoint("headunit-lossy")
        let headUnit = VirtualEasyConnHeadUnit()
        fabric.serve(endpoint, impairment: NetworkImpairment(dropEvery: 5)) { transport in
            headUnit.serve(transport)
        }
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(),
            fabric: fabric)
        let sink = EasyConnSink(endpoint: endpoint)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        for i in 0..<10 {
            try await session.send(
                .video(
                    VideoFrame(
                        codec: .h264, annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: i),
                        ptsNanos: 0, keyframe: false)))
        }
        try await waitUntil { await headUnit.recorder.videoCount() == 8 }
        let count = await headUnit.recorder.videoCount()
        XCTAssertEqual(count, 8, "每 5 个丢 1 个 → 10 发 8 收")
        await session.teardown()
    }

    /// 弱网重复（确定性）：每 5 个重复 1 次，10 发 → 第 5、10 帧各发两次 → 收到 12。
    func testEasyConnWithPacketDuplication() async throws {
        let fabric = InMemoryFabric()
        let endpoint = TransportEndpoint("headunit-dup")
        let headUnit = VirtualEasyConnHeadUnit()
        fabric.serve(endpoint, impairment: NetworkImpairment(duplicateEvery: 5)) { transport in
            headUnit.serve(transport)
        }
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let sink = EasyConnSink(endpoint: endpoint)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        for i in 0..<10 {
            try await session.send(
                .video(
                    VideoFrame(
                        codec: .h264, annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: i),
                        ptsNanos: 0, keyframe: false)))
        }
        try await waitUntil { await headUnit.recorder.videoCount() == 12 }
        let count = await headUnit.recorder.videoCount()
        XCTAssertEqual(count, 12, "每 5 个重复 1 次 → 10 发 12 收")
        await session.teardown()
    }

    /// 断线重连：第一条会话发 3 帧后断开。断着的时候内容源交出来的帧不留到重连之后补发——这个源一次把
    /// 10 帧都排好了，剩下的 6 帧在断着的时候被取走丢掉，源也就结束了；重连上之后编排器得知源已经结束，
    /// 正常收场。
    ///
    /// 原来的规矩是「重连后续传，10 帧送达 9 帧」。真手机上它的后果是：断了 10 秒，接上时把
    /// 这 10 秒里攒的声音补发给车机，车机的声音从此比画面慢。重连之后**新出**的帧照常送达，在
    /// `FramesMadeWhileReconnectingScenarioTests` 和各条场景用例里。
    func testCoordinatorReconnects() async throws {
        let clock = VirtualClock()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric())
        let source = SyntheticVideoSource(frameCount: 10)
        let recorder = FrameRecorder()
        let sink = FlakySink(failAfter: 3, recorder: recorder)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        let coordinator = SessionCoordinator()
        let ended = Ending()
        let runTask = Task {
            do {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env,
                    maxReconnects: 2, backoff: .milliseconds(10))
                ended.note(nil)
            } catch {
                ended.note(error)
            }
        }

        // 第一条会话发满 3 帧后进入重连退避。
        try await waitUntil { await recorder.videoCount() == 3 }
        // 退避的工夫里，剩下的 6 帧被取出来丢掉、源结束——编排器当场知道，不等退避完、不连第二次。不拨钟：
        // 拨了的话退避可能抢在「发现源结束」之前到点，编排器照规矩去连第二次（快的等待下撞得到）。
        try await waitUntil { ended.isDone }
        XCTAssertEqual(clock.now().nanos, 0, "钟一下没拨：不是等退避到点才收的场")
        await runTask.value
        XCTAssertNil(ended.error, "源结束是正常收场，不是失败")
        let total = await recorder.videoCount()
        XCTAssertEqual(total, 3, "断着的时候交出来的 6 帧不补发（断开时正在发的那一帧也没到）")
        // 「这一次投屏开始了」在头一次连接之前说一次（这一条里退避完源已经结束，没有连第二次）。
        XCTAssertEqual(sink.history, ["castBegins", "connect"])

        // 同一个接收端再投一次：又说一次。
        try await coordinator.run(
            source: SyntheticVideoSource(frameCount: 2), sink: sink, peer: peer, env: env, maxReconnects: 0)
        XCTAssertEqual(sink.history, ["castBegins", "connect", "castBegins", "connect"])
    }

    /// 重连后应向源补一个关键帧：否则宿侧新解码器会一直等 IDR、黑屏。
    /// 用 RecordingSource（记录注入事件）+ FlakySink（首会话断开）验证重连后收到 keyframeRequest。
    func testCoordinatorRequestsKeyframeAfterReconnect() async throws {
        let clock = VirtualClock()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric())
        let source = RecordingSource(frameCount: 10, keepOpen: true)
        let sink = FlakySink(failAfter: 3)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        let coordinator = SessionCoordinator()
        let runTask = Task {
            try await coordinator.run(
                source: source, sink: sink, peer: peer, env: env,
                maxReconnects: 2, backoff: .milliseconds(10))
        }
        // 驱动退避到期触发重连，直到源收到 keyframeRequest（超时按断言失败，而非跳过）。
        var got = false
        for _ in 0..<2000 {
            clock.advance(by: .milliseconds(10))
            if await source.inputRecorder.events.contains(.keyframeRequest) {
                got = true
                break
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(got, "重连后应向源注入 keyframeRequest")
        // 「这一次投屏开始了」只在头一次连接之前说一次，中途重连的那一次不说——接收端靠它分清「这一次投屏」
        // 和「这一条会话」（浏览器接收端收场时说的「出没出过画面」是按投屏算的）。
        XCTAssertEqual(sink.history, ["castBegins", "connect", "connect"])
        runTask.cancel()
        _ = try? await runTask.value
    }

    /// 虚拟时钟驱动的确定性延迟：发帧后未推进时钟不投递，推进 100ms 后到达。
    func testLatencyViaVirtualClock() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let endpoint = TransportEndpoint("headunit-latency")
        let headUnit = VirtualEasyConnHeadUnit()
        fabric.serve(endpoint, impairment: NetworkImpairment(latency: .milliseconds(100))) {
            transport in headUnit.serve(transport)
        }
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let sink = EasyConnSink(endpoint: endpoint)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        try await session.send(
            .video(
                VideoFrame(
                    codec: .h264, annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: 0),
                    ptsNanos: 0, keyframe: true)))

        // 未推进虚拟时钟：不应投递。
        let before = await headUnit.recorder.videoCount()
        XCTAssertEqual(before, 0, "延迟期内不应投递")

        clock.advance(by: .milliseconds(100))
        try await waitUntil { await headUnit.recorder.videoCount() == 1 }
        let after = await headUnit.recorder.videoCount()
        XCTAssertEqual(after, 1, "推进 100ms 后应投递")
        await session.teardown()
    }

    /// 编排器级端到端：SessionCoordinator 把车机触控经 Sink 回注到 Source。
    func testCoordinatorForwardsInputToSource() async throws {
        let fabric = InMemoryFabric()
        let endpoint = TransportEndpoint("headunit-coord")
        let headUnit = VirtualEasyConnHeadUnit()
        fabric.serve(endpoint) { transport in headUnit.serve(transport) }
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        let source = RecordingSource(frameCount: 2, keepOpen: true)
        let sink = EasyConnSink(endpoint: endpoint)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        let coordinator = SessionCoordinator()
        let runTask = Task {
            try await coordinator.run(source: source, sink: sink, peer: peer, env: env)
        }

        // 会话建立、媒体流动：车机收到 2 帧。
        try await waitUntil { await headUnit.recorder.videoCount() == 2 }
        // 车机注入触控，应经 Sink→编排器→Source 回注。
        await headUnit.injectTouch(x: 100, y: 50, phase: .down)
        try await waitUntil { await source.inputRecorder.count() == 1 }
        let injected = await source.inputRecorder.count()
        XCTAssertEqual(injected, 1, "触控应回注到 Source")

        runTask.cancel()
        _ = try? await runTask.value
    }
}

/// 记下一次 `run` 是怎么收场的。
private final class Ending: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var failure: (any Error)?
    func note(_ error: (any Error)?) {
        lock.withLock {
            done = true
            failure = error
        }
    }
    var isDone: Bool { lock.withLock { done } }
    var error: (any Error)? { lock.withLock { failure } }
}
