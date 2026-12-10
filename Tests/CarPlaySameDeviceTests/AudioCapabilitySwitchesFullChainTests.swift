import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CarPlayReceiverControl
import CarPlaySameDevice
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import RTSPMessage
import XCTest

@testable import Simulation

/// 声音设置与全链行为的端到端用例（设置里「投屏时传输声音」开关、手机不开声音流的状态、车机占音自动恢复，
/// 以及撤掉旧实验开关 `usePhoneMicForVoice` 后旧存档升级兼容）。
/// 真实串联 假手机（`VirtualCarPlayPhone`）→ `CarPlaySameDeviceSource.liveIAP2` → `CastController` →
/// `EasyConnReverseSink` → 假亿连车机（`VirtualEasyConnCar`）。「投屏时传输声音」是存在设置里、由控制器在开投那一刻
/// 带给内容源（`SourceRequest.carriesAudio`）和接收端（`AudioLeftToPhoneAware`）的——这里造内容源的那一句和 App 的
/// 组合根是同一句（有用例拿源码对着）。真机 / 实车 0 遍。
final class AudioCapabilitySwitchesFullChainTests: XCTestCase {
    private static let carAddress = "192.168.43.77"
    private static let phoneAddress = "192.168.43.2"
    private let startCode = Data([0x00, 0x00, 0x00, 0x01])
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])

    /// 撤掉旧实验开关 `usePhoneMicForVoice` 后的升级兼容（改回去必红）：
    /// 旧版本存档里即便存着 `"usePhoneMicForVoice": "on"`，新版解码不崩、自动忽略该未知开关，
    /// 正常开投（声音经投屏走）时 `/info` 的 `audioFormats` 恒保留全部 4 项 `audioInputFormats`
    /// （含 `speechRecognition`），不记 `micInput`，声音照常建立。
    func testLegacyUsePhoneMicForVoiceInSavedSettingsIsIgnoredAndInfoKeepsSiriAudioInput() async throws {
        /// `/info` 里带着输入格式的那几项，写成「类型 类目」。
        func inputs(_ info: [String: BinaryPlist.Value]) throws -> [String] {
            guard case .array(let entries)? = info["audioFormats"] else {
                XCTFail("audioFormats 应为数组")
                return []
            }
            return entries.compactMap { entry -> String? in
                guard case .dict(let fields) = entry, fields["audioInputFormats"] != nil,
                    case .integer(let type)? = fields["type"],
                    case .string(let audioType)? = fields["audioType"]
                else { return nil }
                return "\(type) \(audioType)"
            }
        }

        // 1. 直接把旧版本存档 JSON（含已撤开关 usePhoneMicForVoice=on 及未知旧开关名）解码成 ExperimentChoices：不崩且均算关。
        let legacyJSON = Data(#"{"usePhoneMicForVoice":"on","unknownLegacySwitch":"on"}"#.utf8)
        let decoded = try JSONDecoder().decode(ExperimentChoices.self, from: legacyJSON)
        XCTAssertFalse(decoded.isOn("usePhoneMicForVoice"), "已撤开关旧存档为 on 时自动失效")
        XCTAssertFalse(decoded.isOn("unknownLegacySwitch"), "不认识的旧开关名不崩且为关")
        XCTAssertTrue(decoded.pruned().summary().isEmpty, "存盘清理时已撤与未知开关被自动丢弃")

        // 2. 带着这份旧存档正常开投（声音经投屏走）：/info 四项输入全在（含 speechRecognition），Siri 下行默认不转发。
        let result = try await runFullChain(
            sendsAudio: true, sendSiriReplyAudio: true, legacyExperiments: decoded)
        XCTAssertEqual(result.carBluetoothAcquires, [], "「投屏时传输声音」开着：不请车机切蓝牙音乐")
        XCTAssertEqual(
            try inputs(result.infoDict),
            ["100 compatibility", "100 default", "100 telephony", "100 speechRecognition"],
            "旧版存着 usePhoneMicForVoice=on 时，新版 /info 的 Siri 一项仍必须带着 audioInputFormats")
        XCTAssertGreaterThanOrEqual(result.carVideoFrames, 1)
        XCTAssertEqual(result.carAudioStarts, 0, "默认不把 Siri 下行语音转发给车机")
        XCTAssertEqual(result.carAudioFrames, 0)
        XCTAssertEqual(result.startedNote?["audio"], "1")
        XCTAssertNil(result.startedNote?["micInput"])
        XCTAssertEqual(result.startedNote?["voiceAudio"], "0")
        XCTAssertNotEqual(result.sessionAudio, .off(.phoneSendsNone), "手机开了音乐那一路：不是「手机没交声音」")
    }

    /// 报了投屏音频、手机却一路声音都没开（实车上见过：开着「投屏时传输声音」，首页一直「暂无声音」，声音其实
    /// 留在了蓝牙上）：画面那一路起来之后，控制器快照里的声音是「手机没交来」
    /// （`.off(.phoneSendsNone)`），不是「暂无声音」（`.idle`）；手机后来开了一路声音，就不再是它。真手机声音好的时候
    /// 音乐那一路排在画面前面就开了——对照在上一条用例里（假手机开了 102，快照不是这一种）。
    func testAPhoneThatOpensNoAudioStreamIsSaidToBeSendingNoAudioUntilItOpensOne() async throws {
        let result = try await runFullChain(
            sendsAudio: true, sendSiriReplyAudio: false, phoneOpensMusic: false
        ) { opened, _, controller, _ in
            let withheld = await self.waitUntil {
                await controller.snapshot.session?.audio == .off(.phoneSendsNone)
            }
            XCTAssertTrue(withheld, "画面起来了、手机一路声音都没开：快照说手机没把声音交来")
            let activity = await controller.snapshot.session?.sourceActivity
            XCTAssertEqual(activity?.phoneWithholdsAudio, true)
            // 手机这才开了一路声音（音乐）。
            _ = try await opened.ask(
                "SETUP", "rtsp://carplay-receiver/1",
                body: .dict([
                    "streams": .array([
                        .dict([
                            "type": .integer(102), "audioType": .string("media"),
                            "streamConnectionID": .uint64(909), "audioFormat": .integer(0x0000_0040),
                        ])
                    ])
                ]),
                what: "音乐那一路的 SETUP")
            let offered = await self.waitUntil { await controller.snapshot.session?.audio == .idle }
            XCTAssertTrue(offered, "手机开了声音流：回到「暂无声音」（这会儿没在放东西）")
        }
        XCTAssertEqual(result.sessionAudio, .idle)
        XCTAssertEqual(
            result.notes.filter { $0.topic == "carplay.receiver" && $0["event"] == "audioSetUp" }.map {
                $0["type"]
            },
            ["102"])
    }

    /// 设置里「投屏时传输声音」关着开的投（「关」= 原来实验项开着时的全部行为）全链：
    /// 1. 假手机经真实 RTSP `GET /info` 拿到的 plist 无 `audioFormats` / `audioLatencies`（且盖过开关甲：不转语音、
    /// 不报麦克风）——不向手机声明投屏音频，手机的声音照它自己的去向走；
    /// 2. 画面正常送达假亿连车机，假车机全程收不到任何 `0x20090` 声音声明（`audioStarts == 0`）或声音包；
    /// 3. 开投连成之后假车机收到一次「请切到蓝牙音乐」（`0x20210`，`sendPlayEvent=false`）；
    /// 4. 控制器快照音频态为 `.off(.leftToPhone)`，`carplay.same_device.started` 记 `audio=0`。
    func testWithSendingAudioOffThePhoneIsToldNothingAboutAudioAndTheCarIsAskedToSwitchToBluetooth()
        async throws
    {
        let result = try await runFullChain(sendsAudio: false, sendSiriReplyAudio: false)
        XCTAssertNil(result.infoDict["audioFormats"], "关着开的投 /info 不得声明 audioFormats")
        XCTAssertNil(result.infoDict["audioLatencies"], "关着开的投 /info 不得声明 audioLatencies")
        if case .dict(let modes)? = result.infoDict["modes"],
            case .array(let resources)? = modes["resources"]
        {
            let resourceIDs: [Int64] = resources.compactMap { item in
                guard case .dict(let d) = item, case .integer(let id)? = d["resourceID"] else {
                    return nil
                }
                return id
            }
            XCTAssertEqual(resourceIDs, [1], "关着开的投仅声明屏幕资源（1），不声明主音频资源（2）")
        } else {
            XCTFail("/info 缺少 modes.resources")
        }
        XCTAssertGreaterThanOrEqual(result.carVideoFrames, 2, "关着开的投画面应照常送达假车机")
        XCTAssertEqual(result.carAudioStarts, 0, "关着开的投假车机不得收到任何声音声明（0x20090）")
        XCTAssertEqual(result.carAudioFrames, 0, "关着开的投假车机不得收到任何声音包")
        XCTAssertEqual(result.carAudioDiscarded, 0)
        XCTAssertEqual(result.carBluetoothAcquires, [false], "开投连成之后请车机切到蓝牙音乐一次（0x20210）")
        XCTAssertEqual(
            result.notes.filter { $0.topic == "easyconn.bluetooth.acquire" && $0["state"] == "sent" }
                .map { $0["why"] }, ["start"])
        XCTAssertEqual(result.sessionAudio, .off(.leftToPhone))
        XCTAssertEqual(
            result.phoneWithholdsAudio, false,
            "没向手机报投屏音频的那一遍谈不上「手机没把声音交来」：画面起来了、声音流一路没有，内容源也不报")
        XCTAssertEqual(result.castStartNote?["audio"], "leftToPhone", "这一遍的声音走哪条路直接记在 cast.start 上")
        XCTAssertEqual(result.startedNote?["audio"], "0")
        XCTAssertNil(result.startedNote?["micInput"])
        XCTAssertNil(result.startedNote?["voiceAudio"])
        XCTAssertTrue(
            result.notes.contains {
                $0.topic == "carplay.receiver.display" && $0["audio"] == "0"
            }, "关着开的投 GET /info 出口 carplay.receiver.display 须记 audio=0")
    }

    /// App 的组合根只在 Mac 上编，这里拿源码对着（Linux 上跑不到它）：造内容源的那一句读的是控制器带来的
    /// `request.carriesAudio`——和上面全链用例里造内容源的那一句是同一句；亿连宿那一头不在组合根里接（控制器在开投
    /// 那一刻拿 `leavingAudioToThePhone` 换），所以组合根里不该再有 `acquiresBluetoothAudio:`，也不再读撤下了的
    /// 那一项实验功能。
    func testTheAppCompositionRootBuildsTheSourceFromTheRequestAndLeavesTheSinkToTheController() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let registration = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/ExperimentalCarPlayRegistration.swift"),
            encoding: .utf8)
        XCTAssertTrue(
            registration.contains("leavesAudioToThePhone: !request.carriesAudio"),
            "组合根造内容源时必须照 SourceRequest.carriesAudio 配「声音留给手机」")
        let live = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/LiveEnvironment.swift"), encoding: .utf8)
        for source in [registration, live] {
            XCTAssertFalse(source.contains("audioViaCarBluetooth"), "撤下了的实验功能不该还有人读")
            XCTAssertFalse(source.contains("usePhoneMicForVoice"), "撤下了的 Siri 手机麦克风开关不该还有人读")
            XCTAssertFalse(source.contains("-CastLinkNoMicInput"), "已删的调试参数不该再出现")
            XCTAssertFalse(source.contains("applyNoCarMicVoiceFallback"), "未启用的旧备用策略已删")
            XCTAssertFalse(source.contains("acquiresBluetoothAudio:"), "亿连宿那一头由控制器在开投那一刻换，不在组合根里接")
        }
    }

    /// 「车机改放它自己的声音时让手机暂停、手机来要再把声音要回来」（默认生效）
    /// 全链——经过控制器里包在内容源外面的每一层：
    /// 1. 假车机报「声音永久让给了别的音源」→ 假手机在事件通道上收到 `changeModes`（把主声音拿走），控制器的
    /// 快照是「被占」；
    /// 2. 假手机说照办了（主声音归配件）→ 还是被占；
    /// 3. 假手机说主声音归它自己（用户在车载界面上按了播放）→ 控制器的快照不再是被占，记了
    /// `session.audio.returned by=source`。
    /// 对照（构造时关掉）：不向手机发 `changeModes`，手机说什么都还是被占。
    /// 假手机是照协议摆的：真手机认不认这条命令、按播放会不会这样来要，0 遍。
    func testTheCarTakingTheSoundTakesTheMainAudioAndGivesTheSoundBackWhenThePhoneAsksForIt() async throws {
        for enabled in [true, false] {
            let result = try await runFullChain(
                sendsAudio: true, sendSiriReplyAudio: false,
                yieldsMainAudio: enabled
            ) { opened, car, controller, heard in
                await car.changeAudioFocus(.lostPermanently)
                let displaced = await self.waitUntil {
                    await controller.snapshot.session?.audio == .displaced
                }
                XCTAssertTrue(displaced, "控制器的快照应是「被占」")
                if enabled {
                    let asked = await self.waitUntil { heard.modeChanges == [CarPlayModes.takeMainAudio()] }
                    XCTAssertTrue(asked, "手机应收到「把主声音拿走」：\(heard.modeChanges)")
                }
                _ = try await opened.ask(
                    "POST", "/command", body: CarPlayModes.modesChanged(mainAudio: .accessory),
                    what: "手机说主声音归配件")
                let stillDisplaced = await controller.snapshot.session?.audio
                XCTAssertEqual(stillDisplaced, .displaced, "手机说照办了：还是被占")
                _ = try await opened.ask(
                    "POST", "/command", body: CarPlayModes.modesChanged(mainAudio: .controller),
                    what: "手机说主声音归它自己")
                if enabled {
                    let back = await self.waitUntil { await controller.snapshot.session?.audio != .displaced }
                    XCTAssertTrue(back, "手机把主声音要回去了：不再是被占")
                } else {
                    XCTAssertEqual(heard.modeChanges, [], "关着：不向手机发改模式的命令")
                }
            }
            let returned = result.notes.filter { $0.topic == "session.audio.returned" }.map { $0["by"] }
            let modes = result.notes.filter { $0.topic == "carplay.receiver.modes" }.map { $0["event"] }
            if enabled {
                XCTAssertEqual(returned, ["source"])
                XCTAssertEqual(modes, ["take", "said", "reclaimed"])
                XCTAssertNotEqual(result.sessionAudio, .displaced)
            } else {
                XCTAssertEqual(returned, [])
                XCTAssertEqual(modes, ["said", "said"], "手机说的两句记下来了，别的没有")
                XCTAssertEqual(result.sessionAudio, .displaced, "关着：手机说什么都还是被占")
            }
        }
    }

    // MARK: - 全链台子

    /// 假手机在事件通道上收到的命令。
    private final class HeardCommands: @unchecked Sendable {
        private let lock = NSLock()
        private var commands: [BinaryPlist.Value] = []
        func add(_ command: BinaryPlist.Value) { lock.withLock { commands.append(command) } }
        /// 其中的「改模式」（`changeModes`），按先后。
        var modeChanges: [BinaryPlist.Value] {
            lock.withLock {
                commands.filter {
                    if case .dict(let fields) = $0 { return fields["type"] == .string("changeModes") }
                    return false
                }
            }
        }
    }

    private struct ChainResult {
        let infoDict: [String: BinaryPlist.Value]
        let carVideoFrames: Int
        let carAudioStarts: Int
        let carAudioFrames: Int
        let carAudioDiscarded: Int
        let carMicrophoneRequests: [Int]
        let carBluetoothAcquires: [Bool?]
        let sessionAudio: SessionAudio?
        /// 收场前内容源报的「手机这一通里画面起来了、声音一路都没开」（`SourceActivity.phoneWithholdsAudio`）。
        let phoneWithholdsAudio: Bool?
        let startedNote: DiagnosticNote?
        let castStartNote: DiagnosticNote?
        let notes: [DiagnosticNote]
    }

    /// - Parameters:
    /// - sendsAudio: 设置里「投屏时传输声音」开没开（存进设置，控制器开投时读）。
    /// - phoneOpensMusic: 假手机在画面之前开不开音乐那一路（102）——真手机声音好的时候都开。不给就是「报了投屏
    /// 音频就开」；给 false 模拟手机未将声音交给投屏的情形。
    /// - yieldsMainAudio: 车机把声音切走时让不让手机暂停（内容源和亿连宿各一半；产品里默认开着）。
    /// - afterPicture: 假车机上有画面之后要做的事：假手机打通的那一通、假车机、控制器、假手机听到的命令。
    private func runFullChain(
        sendsAudio: Bool, sendSiriReplyAudio: Bool,
        yieldsMainAudio: Bool = true, phoneOpensMusic: Bool? = nil,
        legacyExperiments: ExperimentChoices = ExperimentChoices(),
        afterPicture: (
            (inout VirtualCarPlayPhone.Opened, VirtualEasyConnCar, CastController, HeardCommands) async throws
                -> Void
        )? = nil
    ) async throws -> ChainResult {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let directory = InMemoryServiceDirectory()
        let datagramNet = InMemoryDatagramNetwork()
        let receiverDatagrams = datagramNet.host(Self.phoneAddress)
        let phoneDatagrams = datagramNet.host("192.168.43.1")
        let notes = SwitchChainNotes()

        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(host: Self.carAddress, port: 10930),
            width: 1904, height: 672, pullCount: 100)
        car.start(
            env: RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 2), fabric: fabric.host(Self.carAddress)))

        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-audio-switches".utf8)
        let iap2Host = SwitchChainIAP2Host()

        var config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-AudioSwitch",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        config.yieldsMainAudio = yieldsMainAudio
        let base = config

        // 每次投屏照控制器带来的请求造一个：这一遍的声音经不经投屏走看 `request.carriesAudio`——和 App 的组合根
        // （`ExperimentalCarPlayRegistration.makeSourceOption`）是同一句。
        let sourceOption = SourceOption(id: SourceID("carplay.same-device")) { (request: SourceRequest) in
            var forThisCast = base
            forThisCast.applyAudioSwitches(leavesAudioToThePhone: !request.carriesAudio)
            return CarPlaySameDeviceSource.liveIAP2(
                identityStore: SwitchChainIdentityStore(),
                transport: iap2Host,
                signer: SwitchChainAuthSigner(),
                localAddress: Self.phoneAddress,
                clock: clock,
                config: forThisCast,
                notes: notes)
        }
        let sink = EasyConnReverseSink(audioCushion: nil, playsPromptsWhileDisplaced: yieldsMainAudio)
        let store = InMemoryKeyValueStore()
        SettingsStore(store: store).save(
            CastSettings(sendsAudio: sendsAudio, experiments: legacyExperiments))

        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(seed: 1),
            fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory,
            datagrams: receiverDatagrams, notes: notes)
        let controller = CastController(
            CastEnvironment(
                runtime: runtime,
                sinks: [sink],
                sources: [sourceOption],
                store: store,
                localAddresses: SwitchChainLocalAddresses(address: Self.phoneAddress)))

        await controller.startDiscovery()
        directory.publish(
            ServiceInstance(
                id: ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp")),
                addresses: [Self.carAddress], port: 49850,
                txt: ["ec_name": "测试车机", "port": "10930", "huid": "HU-AUDIO-1"]))
        let foundCar = await waitUntil { await controller.snapshot.receivers.rows.count == 1 }
        XCTAssertTrue(foundCar, "假车机应出现在控制器列表里")
        let carRowOpt = await controller.snapshot.receivers.rows.first
        let carRow = try XCTUnwrap(carRowOpt)

        await controller.cast(to: carRow)
        let sourceStarted = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.same_device.started" }
        }
        XCTAssertTrue(sourceStarted, "同机源应启动完成")
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await iap2Host.hasStartSession() }
        XCTAssertTrue(requested, "iAP2 握手应发出 0x4301")

        // 假手机经真实 RTSP /pair-verify + GET /info + SETUP + RECORD 连入同机源。
        let heard = HeardCommands()
        var opened = try await VirtualCarPlayPhone.open(
            env: runtime, controlEndpoint: config.controlEndpoint, host: "carplay-receiver",
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 201,
            wantsAudio: phoneOpensMusic ?? sendsAudio, audioStreamType: 102,
            order: .observed, answersCommands: true
        ) { heard.add($0) }

        guard case .dict(let infoDict)? = opened.info else {
            struct MissingInfo: Error {}
            XCTFail("未收到 /info 应答")
            throw MissingInfo()
        }

        // 推两帧 H.264 画面，确保假车机真实收到并上屏。
        let media = try await runtime.fabric.connect(
            to: TransportEndpoint("carplay-receiver:\(opened.dataPort)"))
        let mediaKey = VirtualCarPlayPhone.streamKey(secret: opened.secret, connectionID: 201)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        let delta = startCode + Data([0x41, 0x9A, 0x02])
        try await media.send(VirtualCarPlayPhone.configRecord(sps: sps, pps: pps))
        try await media.send(try VirtualCarPlayPhone.sealedRecord(idr, counter: 0, key: mediaKey))
        try await media.send(try VirtualCarPlayPhone.sealedRecord(delta, counter: 1, key: mediaKey))

        let sawTwoVideoFrames = await waitUntil { await car.recorder.videoCount() >= 2 }
        XCTAssertTrue(sawTwoVideoFrames, "假车机应收到至少 2 帧 H.264 画面")
        if let afterPicture { try await afterPicture(&opened, car, controller, heard) }

        var phoneAudioSocket: (any DatagramSocket)?
        if sendSiriReplyAudio {
            // 假手机建立 Siri 下行语音流（stream 100, speechRecognition, 24 kHz mono PCM）并发加密 RTP。
            let siriConnID: UInt64 = 707
            let siriSetup = try await opened.ask(
                "SETUP", "rtsp://carplay-receiver/1",
                body: .dict([
                    "streams": .array([
                        .dict([
                            "type": .integer(100),
                            "audioType": .string("speechRecognition"),
                            "streamConnectionID": .uint64(siriConnID),
                            "audioFormat": .integer(0x0000_0040),
                        ])
                    ])
                ]),
                what: "Siri 下行语音 SETUP")
            var siriPort: UInt16?
            if case .dict(let replyDict) = try BinaryPlist.parse(siriSetup.body),
                case .array(let streams)? = replyDict["streams"]
            {
                for entry in streams {
                    if case .dict(let granted) = entry, granted["type"] == .integer(100),
                        case .integer(let port)? = granted["dataPort"]
                    {
                        siriPort = UInt16(port)
                    }
                }
            }
            let udpPort = try XCTUnwrap(siriPort, "Siri 语音流 SETUP 应返回接收端 UDP 端口")
            let socket = try phoneDatagrams.bind(port: 0, options: DatagramOptions())
            phoneAudioSocket = socket
            let siriSamples = Data((0..<960).map { UInt8(($0 &* 11) & 0xFF) })
            let siriKey = VirtualCarPlayPhone.streamKey(secret: opened.secret, connectionID: siriConnID)
            for seq in UInt16(1)...3 {
                let pkt = try VirtualCarPlayPhone.audioRTPPacket(
                    siriSamples, counter: UInt64(seq), timestamp: UInt32(seq) * 480, key: siriKey)
                try await socket.send(
                    pkt, to: DatagramEndpoint(host: Self.phoneAddress, port: udpPort))
            }
            // 默认不转发 Siri 下行语音：发包后推一帧新视频并等其到达假车机作确定性栅栏，确认期间 0 音频到达。
            try await media.send(
                try VirtualCarPlayPhone.sealedRecord(delta, counter: 2, key: mediaKey))
            let sawThirdVideo = await waitUntil { await car.recorder.videoCount() >= 3 }
            XCTAssertTrue(sawThirdVideo)
        }

        let sessionAudio = await controller.snapshot.session?.audio
        let phoneWithholdsAudio = await controller.snapshot.session?.sourceActivity.phoneWithholdsAudio
        let carVideoFrames = await car.recorder.videoCount()
        let carAudioFrames = await car.recorder.audioCount()
        let carAudioStarts = await car.mirror.audioStarts
        let carAudioDiscarded = await car.mirror.audioPacketsDiscarded
        let carMicRequests = await car.mirror.microphoneRequests
        if !sendsAudio {
            let asked = await waitUntil { await !car.mirror.bluetoothAudioAcquires.isEmpty }
            XCTAssertTrue(asked, "关着开的投：假车机应收到「请切到蓝牙音乐」")
        }
        let carBluetoothAcquires = await car.mirror.bluetoothAudioAcquires
        let startedNote = notes.snapshot().last { $0.topic == "carplay.same_device.started" }
        let castStartNote = notes.snapshot().last { $0.topic == "cast.start" }

        await phoneAudioSocket?.close()
        await media.close()
        opened.eventTask?.cancel()
        await opened.event?.close()
        await opened.control.close()
        await controller.stopCasting()
        XCTAssertEqual(datagramNet.activeSocketCount, 0, "收场后不得泄漏 UDP 套接字")

        return ChainResult(
            infoDict: infoDict,
            carVideoFrames: carVideoFrames,
            carAudioStarts: carAudioStarts,
            carAudioFrames: carAudioFrames,
            carAudioDiscarded: carAudioDiscarded,
            carMicrophoneRequests: carMicRequests,
            carBluetoothAcquires: carBluetoothAcquires,
            sessionAudio: sessionAudio,
            phoneWithholdsAudio: phoneWithholdsAudio,
            startedNote: startedNote,
            castStartNote: castStartNote,
            notes: notes.snapshot())
    }

    private func waitUntil(
        timeout: TimeInterval = 5, _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await condition()
    }
}

private struct SwitchChainIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private struct SwitchChainAuthSigner: CarPlayAuthSigner {
    func certificateChain() throws -> Data { Data([0xDE, 0xAD, 0xBE, 0xEF]) }
    func sign(challenge: Data) throws -> Data { Data([0x53, 0x49, 0x47]) + challenge }
}

private struct SwitchChainLocalAddresses: LocalAddressProvider {
    let address: String
    func currentAddresses() -> [LocalAddress] {
        [LocalAddress(interfaceName: "en0", address: address, prefixLength: 24)]
    }
}

private final class SwitchChainNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DiagnosticNote] = []
    func record(_ note: DiagnosticNote) { lock.withLock { items.append(note) } }
    func snapshot() -> [DiagnosticNote] { lock.withLock { items } }
}

private actor SwitchChainIAP2Host: IAP2ByteTransport {
    private var decoder = IAP2LinkDecoder()
    private var continuation: AsyncStream<Data>.Continuation?
    private var hostSeq: UInt8 = 1
    private var sentStartSession = false

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        let (stream, cont) = AsyncStream<Data>.makeStream()
        continuation = cont
        return stream
    }

    func send(_ data: Data) async throws {
        for event in try decoder.append(data) {
            switch event {
            case .presence:
                continuation?.yield(IAP2LinkPacket.presence)
            case .packet(let packet):
                if (packet.control & IAP2LinkPacket.Control.syn) != 0 {
                    let syn = try IAP2LinkPacket(
                        control: IAP2LinkPacket.Control.syn, sequence: nextSeq(),
                        acknowledgement: packet.sequence, session: 0,
                        payload: IAP2AccessoryMessages.initialSYNPayload
                    ).encoded()
                    continuation?.yield(syn)
                    try sendHostMessage(IAP2ControlMessage(id: IAP2AccessoryMessages.requestCertificate))
                } else if !packet.payload.isEmpty {
                    let msg = try IAP2ControlMessage.decode(packet.payload)
                    switch msg.id {
                    case IAP2AccessoryMessages.certificateResponse:
                        try sendHostMessage(
                            IAP2ControlMessage(
                                id: IAP2AccessoryMessages.requestChallenge,
                                parameters: [IAP2ControlParam(id: 0, value: Data([9, 8, 7, 6]))]))
                    case IAP2AccessoryMessages.challengeResponse:
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.authenticationSucceeded))
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.startIdentification))
                    case IAP2AccessoryMessages.identificationInformation:
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.identificationAccepted))
                        let stateParam = try IAP2ControlParam(id: 0, value: Data([1])).encoded()
                        try sendHostMessage(
                            IAP2ControlMessage(
                                id: IAP2AccessoryMessages.carPlayAvailable,
                                parameters: [
                                    IAP2ControlParam(id: 0, value: stateParam),
                                    IAP2ControlParam(id: 1, value: stateParam),
                                ]))
                    case IAP2AccessoryMessages.startCarPlaySession:
                        sentStartSession = true
                    default:
                        break
                    }
                }
            }
        }
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }

    func hasStartSession() -> Bool { sentStartSession }

    private func nextSeq() -> UInt8 {
        defer { hostSeq &+= 1 }
        return hostSeq
    }

    private func sendHostMessage(_ message: IAP2ControlMessage) throws {
        let frame = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: nextSeq(),
            acknowledgement: 0x10, session: 1, payload: try message.encoded()
        ).encoded()
        continuation?.yield(frame)
    }
}
