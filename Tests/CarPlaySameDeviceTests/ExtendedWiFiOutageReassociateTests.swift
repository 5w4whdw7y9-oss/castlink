import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CarPlayReceiverControl
import CarPlaySameDevice
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 长断网重连全链回归：
/// 手机已在车机热点 `Car-AP` 上，但因早先在家网 `Home-5G` 投过导致 `IsCarPlay: N`；
/// 本 App 在 2.5 s 主动踢断 Wi‑Fi 重连后，车机热点 37.8 s 才连回：
/// 1. 踢断期间（12.9 s / 20 s / 35 s）既不在 15 s 报密码错、也不在 30 s 报无网络，首页明示「正在重新连接 Wi‑Fi，可能需半分钟」；
/// 2. 37.8 s 回网后自动补发 `0x4301`（`reassoc=returned`），同一遍投屏自行连回假车机并上屏出画，用户无需重点。
final class ExtendedWiFiOutageReassociateTests: XCTestCase {
    private static let carAddress = "192.168.43.1"
    private static let phoneAddress = "192.168.43.65"
    private let startCode = Data([0x00, 0x00, 0x00, 0x01])
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])

    func testControllerSurvives38SecondWiFiOutageAndResumesCasting() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let directory = InMemoryServiceDirectory()
        let notes = ReassocChainNotes()
        let wifiIP = ReassocAtomicBox<String?>(Self.phoneAddress)
        let connectivity = ReassocConnectivityMonitor(initial: .up)

        // 首条会话冷连 5 s（慢冷连场景），让 2.5 s 的主动踢断恰好撞上首连并走 SessionCoordinator.suspendedLinkLimit。
        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(host: Self.carAddress, port: 10930),
            width: 1904, height: 672, pullCount: 100,
            reconnectable: true,
            tearDownAllOnDrop: true,
            mirrorDelays: [.seconds(5), .seconds(0)])
        car.start(
            env: RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 2), fabric: fabric.host(Self.carAddress)))

        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-080355-reassoc".utf8)
        let iap2Host = ReassocChainIAP2Host()

        let kv = InMemoryKeyValueStore()
        let lastWiFi = CarPlayLastReportedWiFiStore(store: kv)
        lastWiFi.remember(ssid: "Home-5G")
        let carWiFi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true)

        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-080355",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ReassocChainIdentityStore(),
            transport: iap2Host,
            signer: ReassocChainAuthSigner(),
            localAddress: "127.0.0.1",
            wifi: carWiFi,
            clock: clock,
            timings: timings,
            currentWiFiAddress: { wifiIP.get() },
            lastReportedWiFi: lastWiFi,
            config: config,
            notes: notes)
        let sink = EasyConnReverseSink(audioCushion: nil)

        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(seed: 1),
            fabric: fabric, connectivity: connectivity,
            serviceBrowser: directory, serviceAdvertiser: directory,
            notes: notes)
        let controller = CastController(
            CastEnvironment(
                runtime: runtime,
                sinks: [sink],
                sources: [SourceOption(id: source.id) { source }],
                store: kv,
                localAddresses: ReassocChainLocalAddresses(ipBox: wifiIP)))

        await controller.startDiscovery()
        directory.publish(
            ServiceInstance(
                id: ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp")),
                addresses: [Self.carAddress], port: 49850,
                txt: ["ec_name": "测试车机", "port": "10930", "huid": "HU-0001"]))
        let foundCar = await waitUntil { await controller.snapshot.receivers.rows.count == 1 }
        XCTAssertTrue(foundCar)
        let carRowOpt = await controller.snapshot.receivers.rows.first
        let carRow = try XCTUnwrap(carRowOpt)

        // 先记下一次上次谈成的格式，让控制器走 EarlySource 先起内容源。
        let saved = ReceiverMemory(store: kv)
        saved.rememberFormat(
            NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true),
            of: carRow.peer)

        let beforeCast = clock.scheduledCount
        await controller.cast(to: carRow)
        let carEnteredColdConnect = await waitUntil { car.mirrorDelaysBegun == 1 }
        XCTAssertTrue(carEnteredColdConnect, "首连应进入 5 s 冷连等待，确保 2.5 s 踢断真实命中 suspendedLinkLimit")
        let iap2Started = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.started" }
        }
        XCTAssertTrue(iap2Started)
        let presenceTimerArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeCast)
        XCTAssertTrue(presenceTimerArmed)
        let beforePresenceFire = clock.scheduledCount
        clock.advance(by: .milliseconds(100))
        let sawSessionRequested = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.session_requested" }
        }
        XCTAssertTrue(sawSessionRequested)
        let watchArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforePresenceFire)
        XCTAssertTrue(watchArmed)

        // 1. 满 2.5 s 无控制连接接入 → 200 ms pre-delay → 发出占位断开（同时通知编排器 suspendSink）。
        let beforePre = clock.scheduledCount
        let watched25 = await advanceScheduledSteps(25, of: .milliseconds(100), on: clock)
        XCTAssertTrue(watched25)
        let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
        XCTAssertTrue(preArmed)
        let beforeDisassoc = clock.scheduledCount
        clock.advance(by: .milliseconds(200))
        let sawDisassoc = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
            }
        }
        XCTAssertTrue(sawDisassoc)

        // 2. 400 ms 后 en0 掉空、链路转断 → 发出 rejoin。
        let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
        XCTAssertTrue(firstPoll)
        let waited3 = await advanceScheduledSteps(3, of: .milliseconds(100), on: clock, waitAfterLast: true)
        XCTAssertTrue(waited3)
        let beforeRejoin = clock.scheduledCount
        wifiIP.set(nil)
        connectivity.set(.down)
        clock.advance(by: .milliseconds(100))
        let sawRejoin = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
            }
        }
        XCTAssertTrue(sawRejoin)
        let rejoinTimerArmed = await waitForNewTimer(.seconds(55), on: clock, after: beforeRejoin)
        XCTAssertTrue(rejoinTimerArmed)
        let afterRejoinPollArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeRejoin)
        XCTAssertTrue(afterRejoinPollArmed)

        // 3. 模拟 37.8 s 长 Wi‑Fi 离线：在 12.9 s、20 s（过旧 15 s）、37.7 s（过旧 30 s）
        // 三处检查：会话全程存活，且首页明示「正在重新连接 Wi‑Fi，可能需半分钟」。
        let zh = CastPresentation(copy: .chineseSimplified)
        for steps in [129, 71, 177] {
            let ok = await advanceScheduledSteps(
                steps, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(ok)
            let snap = await controller.snapshot
            XCTAssertNotNil(snap.session, "Wi‑Fi 离线 37.7 s 内不得判失败收场")
            XCTAssertNil(snap.lastFailure)
            let row = zh.castHome(snap, receiverProtocol: SinkID("easyconn.reverse")).rows.first
            XCTAssertEqual(row?.subtitle, "正在重新连接 Wi‑Fi，可能需半分钟")
        }

        // 4. 第 37.8 s：手机连回车机热点 Car-AP → 激活器补发 reassoc=returned 0x4301，编排器恢复连上假车机。
        wifiIP.set(Self.phoneAddress)
        connectivity.set(.up)
        clock.advance(by: .milliseconds(100))
        let sawReturned = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.msg" && $0["reassoc"] == "returned"
            }
        }
        XCTAssertTrue(sawReturned, "37.8 s 回网后应立即补发 0x4301")
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "returned"
                    && $0["afterMs"] == "37800" && $0["sameSubnet"] == "1"
            }, "回网补发时应记录等待时长与是否仍在车机原网段")

        // 5. 假手机连入控制口并推 H.264 画面 → 同一遍投屏自行出画到假车机，无需用户重点。
        let opened: VirtualCarPlayPhone.Opened
        do {
            opened = try await VirtualCarPlayPhone.open(
                env: runtime, controlEndpoint: config.controlEndpoint, host: "carplay-receiver",
                controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 301, wantsAudio: false,
                order: .observed, answersCommands: true
            ) { _ in }
        } catch {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let log = notes.snapshot().map { "\($0.topic) \($0.fields)" }.joined(separator: "\n")
            XCTFail("VirtualCarPlayPhone.open failed: \(error)\nnotes:\n\(log)")
            throw error
        }
        let media = try await runtime.fabric.connect(
            to: TransportEndpoint("carplay-receiver:\(opened.dataPort)"))
        let mediaKey = VirtualCarPlayPhone.streamKey(secret: opened.secret, connectionID: 301)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        let delta = startCode + Data([0x41, 0x9A, 0x02])
        let joined = await castJoinedTheSource(notes)
        XCTAssertTrue(joined, "回网后这一遍投屏应连上假车机、接上先起的内容源")
        try await media.send(VirtualCarPlayPhone.configRecord(sps: sps, pps: pps))
        try await media.send(try VirtualCarPlayPhone.sealedRecord(idr, counter: 0, key: mediaKey))
        try await media.send(try VirtualCarPlayPhone.sealedRecord(delta, counter: 1, key: mediaKey))

        let carGotVideo = await waitUntil { await car.recorder.videoCount() >= 2 }
        XCTAssertTrue(carGotVideo, "37.8 s 回网后同一遍投屏应自行连上假车机并出画")
        let finalSnap = await controller.snapshot
        XCTAssertNil(finalSnap.lastFailure)
        let isStreaming: Bool
        if case .streaming? = finalSnap.session?.phase {
            isStreaming = true
        } else {
            isStreaming = false
        }
        XCTAssertTrue(isStreaming, "应进入 streaming 阶段")

        await media.close()
        opened.eventTask?.cancel()
        await opened.event?.close()
        await opened.control.close()
        await controller.stopCasting()
    }

    /// 同上场景，但 Wi‑Fi 断开后满 55 s 仍未连回：
    /// 必须以 `wifiRejoinTimedOut`（而非 `wifiCredentialsFailed`）收场，首页主按钮保持「重试」而不误导为密码必错。
    func testTrue55SecondOutageEndsWithWiFiRejoinTimedOutNotWrongPassword() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let directory = InMemoryServiceDirectory()
        let notes = ReassocChainNotes()
        let wifiIP = ReassocAtomicBox<String?>(Self.phoneAddress)
        let connectivity = ReassocConnectivityMonitor(initial: .up)

        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(host: Self.carAddress, port: 10930),
            width: 1904, height: 672, pullCount: 100,
            reconnectable: true,
            tearDownAllOnDrop: true,
            mirrorDelays: [.seconds(5), .seconds(0)])
        car.start(
            env: RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 2), fabric: fabric.host(Self.carAddress)))

        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-080355-timeout".utf8)
        let iap2Host = ReassocChainIAP2Host()

        let kv = InMemoryKeyValueStore()
        let lastWiFi = CarPlayLastReportedWiFiStore(store: kv)
        lastWiFi.remember(ssid: "Home-5G")
        let carWiFi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true)

        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-080355-Timeout",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ReassocChainIdentityStore(),
            transport: iap2Host,
            signer: ReassocChainAuthSigner(),
            localAddress: "127.0.0.1",
            wifi: carWiFi,
            clock: clock,
            timings: timings,
            currentWiFiAddress: { wifiIP.get() },
            lastReportedWiFi: lastWiFi,
            config: config,
            notes: notes)
        let sink = EasyConnReverseSink(audioCushion: nil)

        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(seed: 1),
            fabric: fabric, connectivity: connectivity,
            serviceBrowser: directory, serviceAdvertiser: directory,
            notes: notes)
        let controller = CastController(
            CastEnvironment(
                runtime: runtime,
                sinks: [sink],
                sources: [SourceOption(id: source.id) { source }],
                store: kv,
                localAddresses: ReassocChainLocalAddresses(ipBox: wifiIP)))

        await controller.startDiscovery()
        directory.publish(
            ServiceInstance(
                id: ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp")),
                addresses: [Self.carAddress], port: 49850,
                txt: ["ec_name": "测试车机", "port": "10930", "huid": "HU-0001"]))
        let foundCar = await waitUntil { await controller.snapshot.receivers.rows.count == 1 }
        XCTAssertTrue(foundCar)
        let carRowOpt = await controller.snapshot.receivers.rows.first
        let carRow = try XCTUnwrap(carRowOpt)
        let saved = ReceiverMemory(store: kv)
        saved.rememberFormat(
            NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true),
            of: carRow.peer)

        let beforeCast = clock.scheduledCount
        await controller.cast(to: carRow)
        let carEnteredColdConnect = await waitUntil { car.mirrorDelaysBegun == 1 }
        XCTAssertTrue(carEnteredColdConnect, "首连应进入 5 s 冷连等待，确保 2.5 s 踢断真实命中 suspendedLinkLimit")
        let iap2Started = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.started" }
        }
        XCTAssertTrue(iap2Started)
        let presenceTimerArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeCast)
        XCTAssertTrue(presenceTimerArmed)
        let beforePresenceFire = clock.scheduledCount
        clock.advance(by: .milliseconds(100))
        let sawSessionRequested = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.session_requested" }
        }
        XCTAssertTrue(sawSessionRequested)
        let watchArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforePresenceFire)
        XCTAssertTrue(watchArmed)

        // 2.5 s 踢断 → 400 ms 掉空发 rejoin。
        let beforePre = clock.scheduledCount
        let watched25 = await advanceScheduledSteps(25, of: .milliseconds(100), on: clock)
        XCTAssertTrue(watched25)
        let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
        XCTAssertTrue(preArmed)
        let beforeDisassoc = clock.scheduledCount
        clock.advance(by: .milliseconds(200))
        let sawDisassoc = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
            }
        }
        XCTAssertTrue(sawDisassoc)
        let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
        XCTAssertTrue(firstPoll)
        let waited3 = await advanceScheduledSteps(3, of: .milliseconds(100), on: clock, waitAfterLast: true)
        XCTAssertTrue(waited3)
        let beforeRejoin = clock.scheduledCount
        wifiIP.set(nil)
        connectivity.set(.down)
        clock.advance(by: .milliseconds(100))
        let sawRejoin = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
            }
        }
        XCTAssertTrue(sawRejoin)
        let rejoinTimerArmed = await waitForNewTimer(.seconds(55), on: clock, after: beforeRejoin)
        XCTAssertTrue(rejoinTimerArmed)
        let afterRejoinPollArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeRejoin)
        XCTAssertTrue(afterRejoinPollArmed)

        // 走满 55 s 仍无 Wi‑Fi → 触发 wifiRejoinTimedOut 收场。
        let waited549 = await advanceScheduledSteps(
            549, of: .milliseconds(100), on: clock, waitAfterLast: true)
        XCTAssertTrue(waited549)
        let stillAliveAt549 = await controller.snapshot
        XCTAssertNotNil(stillAliveAt549.session, "54.9 s 尚未到 55 s 上限")
        clock.advance(by: .milliseconds(100))

        let ended = await waitUntil { await controller.snapshot.lastFailure != nil }
        XCTAssertTrue(ended, "满 55 s 应结束本次投屏")
        let snap = await controller.snapshot
        XCTAssertEqual(snap.lastFailure?.reason, .wifiRejoinTimedOut)
        XCTAssertNil(snap.session)
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.wifi_rejoin_timeout"
                    && $0["wifiBack"] == "0" && $0["secured"] == "1" && $0["carWiFi"] == "1"
            }, "重连超时记录须带 carWiFi=1 区分 55 s 车机热点路径与 15 s 旧路径")

        let zh = CastPresentation(copy: .chineseSimplified)
        let row = zh.castHome(snap, receiverProtocol: SinkID("easyconn.reverse")).rows.first
        XCTAssertEqual(row?.subtitle, "重新连接车机热点超时")
        if case .retry? = row?.action {
            // ok：超时后首页保留「重试」，不把用户拦去改密码
        } else {
            XCTFail("wifiRejoinTimedOut 首页动作应为 .retry，实际为 \(String(describing: row?.action))")
        }
        let detail = zh.castDetail(snap, history: nil, receiver: carRow)
        XCTAssertTrue(detail.explanation?.contains("未能自动重新连接") == true)
    }

    // MARK: - 回来得早一点、晚一点（模拟长断网边界，加两个边）
    //
    // 只在假车机、假手机上走过，真车 0 遍。假手机怎么摆是照记录来的，有两条是假定：
    // - 手机回到车机热点之后自己来连控制口（之前那一遍发过带真名的 `0x4301`，口开着就来）。
    // - 车机这一段没有会话要占（踢之前宿已经好好收了场），邀请到了就执行。

    /// 回来得比 37.8 秒晚、还在 55 秒的顶以内（54 秒）：同一遍投屏等得到、补发 `0x4301`、出画面，首页一直是
    /// 「正在重新连接 Wi‑Fi，可能需半分钟」。
    func testReturnAt54SecondsIsStillWaitedForAndThePictureComes() async throws {
        let rig = try await castKickAndLoseWiFi(named: "54s")
        let zh = CastPresentation(copy: .chineseSimplified)
        // 54 秒里隔一段看一眼：会话都在，首页那一句不变。
        for steps in [150, 150, 150, 89] {
            let ok = await advanceScheduledSteps(
                steps, of: .milliseconds(100), on: rig.clock, waitAfterLast: true)
            XCTAssertTrue(ok)
            let snap = await rig.controller.snapshot
            XCTAssertNotNil(snap.session, "55 秒的顶以内不收场")
            XCTAssertNil(snap.lastFailure)
            let row = zh.castHome(snap, receiverProtocol: SinkID("easyconn.reverse")).rows.first
            XCTAssertEqual(row?.subtitle, "正在重新连接 Wi‑Fi，可能需半分钟")
        }

        // 第 54.0 秒：手机回到车机热点。
        rig.wifiIP.set(Self.phoneAddress)
        rig.connectivity.set(.up)
        rig.clock.advance(by: .milliseconds(100))
        let notes = rig.notes
        let sawReturned = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.msg" && $0["reassoc"] == "returned" }
        }
        XCTAssertTrue(sawReturned, "回网后应补发 0x4301")
        XCTAssertFalse(
            notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_rejoin_timeout" }, "54 秒没到顶，不该记到时限")

        let phone = try await rig.phoneConnectsAndShowsAPicture(streamConnectionID: 541)
        let car = rig.car
        let carGotVideo = await waitUntil { await car.recorder.videoCount() >= 2 }
        XCTAssertTrue(carGotVideo, "54 秒回网后同一遍投屏自己连上假车机并出画")
        let finalSnap = await rig.controller.snapshot
        XCTAssertNil(finalSnap.lastFailure)
        guard case .streaming? = finalSnap.session?.phase else {
            return XCTFail("应进入 streaming，实际 \(String(describing: finalSnap.session?.phase))")
        }
        let last = zh.castHome(finalSnap, receiverProtocol: SinkID("easyconn.reverse")).rows.first?.subtitle
        XCTAssertEqual(last?.hasPrefix("正在投屏"), true, "出画面之后首页回到正在投屏：\(String(describing: last))")
        let asked = notes.snapshot().filter {
            $0.topic == "carplay.iap2.msg" && $0["dir"] == "out" && $0["id"] == "0x4301"
        }.map { $0["reassoc"] ?? $0["retry"].map { "retry=\($0)" } ?? "头一条" }
        print(
            "REPLAY extended-outage（踢了之后 54.0 秒回到车机热点）：同一遍投屏等到了、出了画面；发过的 0x4301：\(asked)；"
                + "等的 54 秒里首页一直是「正在重新连接 Wi‑Fi，可能需半分钟」，出画面后是「\(last ?? "-")」")
        await phone.close()
        await rig.controller.stopCasting()
    }

    /// 回来得比 55 秒的顶晚（56 秒）：55 秒到点以「重新连接车机热点超时」收场、首页给「重试」；1 秒后手机回到
    /// 车机热点，用户再点一次——这一遍投得上。
    ///
    /// 再点的这一遍里，手机是口一开自己连进来的（它回到车机热点之后一直在连）：
    /// 没等我们请、也没等到 2.5 秒那一下踢 Wi‑Fi，所以不会再掉一次网。
    func testReturnAt56SecondsEndsAsRejoinTimedOutAndTappingAgainCasts() async throws {
        let rig = try await castKickAndLoseWiFi(named: "56s")
        let ok = await advanceScheduledSteps(549, of: .milliseconds(100), on: rig.clock, waitAfterLast: true)
        XCTAssertTrue(ok)
        rig.clock.advance(by: .milliseconds(100))
        let controller = rig.controller
        let ended = await waitUntil { await controller.snapshot.lastFailure != nil }
        XCTAssertTrue(ended, "满 55 秒应结束这一遍")
        let failed = await controller.snapshot
        XCTAssertEqual(failed.lastFailure?.reason, .wifiRejoinTimedOut)
        let zh = CastPresentation(copy: .chineseSimplified)
        let row = zh.castHome(failed, receiverProtocol: SinkID("easyconn.reverse")).rows.first
        XCTAssertEqual(row?.subtitle, "重新连接车机热点超时")
        guard case .retry? = row?.action else {
            return XCTFail("首页该给「重试」，实际 \(String(describing: row?.action))")
        }

        // 第 56 秒：手机回到车机热点。用户再点一次。
        rig.clock.advance(by: .seconds(1))
        rig.wifiIP.set(Self.phoneAddress)
        rig.connectivity.set(.up)
        let notes = rig.notes
        let listenedBefore = notes.snapshot().filter { $0.topic == "carplay.receiver.listening" }.count
        let kicksBefore = notes.snapshot().filter {
            $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
        }.count
        await controller.cast(to: rig.carRow)
        let listening = await waitUntil {
            notes.snapshot().filter { $0.topic == "carplay.receiver.listening" }.count == listenedBefore + 1
        }
        XCTAssertTrue(listening, "再点一次：内容源的口重新开了")
        // 口一开手机就自己连进来。
        let phone = try await rig.phoneConnectsAndShowsAPicture(streamConnectionID: 561)
        let car = rig.car
        // 假车机头一条会话冷连 5 秒已经用掉了，这一条不等；别的定时器（配件连接发 SYN 的 100 毫秒、邀请的冷却）
        // 一小步一小步拨过去，拨到出画面为止。
        var streaming = false
        for _ in 0..<80 {
            if case .streaming? = await controller.snapshot.session?.phase,
                await car.recorder.videoCount() >= 2
            {
                streaming = true
                break
            }
            rig.clock.advance(by: .milliseconds(100))
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let phaseNow = await controller.snapshot.session?.phase
        XCTAssertTrue(streaming, "再点的这一遍应当投得上：\(String(describing: phaseNow))")
        let again = await controller.snapshot
        XCTAssertNil(again.lastFailure, "再点的这一遍没有失败")
        let kicksAfter = notes.snapshot().filter {
            $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
        }.count
        XCTAssertEqual(kicksAfter, kicksBefore, "手机自己连进来了，不该再踢一次 Wi‑Fi")
        let last = zh.castHome(again, receiverProtocol: SinkID("easyconn.reverse")).rows.first?.subtitle
        print(
            "REPLAY extended-outage（踢了之后 56 秒才回来）：55 秒到点收场，首页「重新连接车机热点超时」+ 重试；"
                + "再点一次（手机口一开自己连进来）：出了画面，没有再踢 Wi‑Fi，首页「\(last ?? "-")」")
        await phone.close()
        await controller.stopCasting()
    }

    /// 投屏开始 → 2.5 秒没有控制连接进来 → 踢 Wi‑Fi → 0.4 秒后本机 Wi‑Fi 掉空 → 发了带真名的 `0x4301`（rejoin）、
    /// 55 秒的顶挂上了：两条「回来得早 / 晚」的用例从这里接着走。先后和 `testControllerSurvives38SecondWiFiOutageAndResumesCasting`
    /// 前半段一样。
    private struct KickedRig {
        let clock: VirtualClock
        let notes: ReassocChainNotes
        let wifiIP: ReassocAtomicBox<String?>
        let connectivity: ReassocConnectivityMonitor
        let car: VirtualEasyConnCar
        let runtime: RuntimeEnv
        let controller: CastController
        let carRow: ReceiverRow
        let config: CarPlaySameDeviceConfig
        let controllerID: Data
        let controllerLTSK: Data
        let accessoryLTPK: Data

        struct Phone {
            let opened: VirtualCarPlayPhone.Opened
            let media: any Transport
            func close() async {
                await media.close()
                opened.eventTask?.cancel()
                await opened.event?.close()
                await opened.control.close()
            }
        }

        /// 假手机连进控制口，等这一遍投屏接上内容源（见 `castJoinedTheSource`），再推一个关键帧和一个增量帧。
        func phoneConnectsAndShowsAPicture(streamConnectionID: UInt64) async throws -> Phone {
            let opened = try await VirtualCarPlayPhone.open(
                env: runtime, controlEndpoint: config.controlEndpoint, host: "carplay-receiver",
                controllerID: controllerID, controllerLTSK: controllerLTSK, accessoryLTPK: accessoryLTPK,
                streamConnectionID: streamConnectionID, wantsAudio: false, order: .observed,
                answersCommands: true
            ) { _ in }
            let media = try await runtime.fabric.connect(
                to: TransportEndpoint("carplay-receiver:\(opened.dataPort)"))
            let key = VirtualCarPlayPhone.streamKey(secret: opened.secret, connectionID: streamConnectionID)
            let startCode = Data([0x00, 0x00, 0x00, 0x01])
            let joined = await castJoinedTheSource(notes)
            XCTAssertTrue(joined, "这一遍投屏应连上假车机、接上先起的内容源")
            try await media.send(
                VirtualCarPlayPhone.configRecord(
                    sps: Data([0x67, 0x42, 0x00, 0x1F, 0xAB]), pps: Data([0x68, 0xCE, 0x3C, 0x80])))
            try await media.send(
                try VirtualCarPlayPhone.sealedRecord(
                    startCode + Data([0x65, 0x88, 0x01]), counter: 0, key: key))
            try await media.send(
                try VirtualCarPlayPhone.sealedRecord(
                    startCode + Data([0x41, 0x9A, 0x02]), counter: 1, key: key))
            return Phone(opened: opened, media: media)
        }
    }

    private func castKickAndLoseWiFi(named name: String) async throws -> KickedRig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let directory = InMemoryServiceDirectory()
        let notes = ReassocChainNotes()
        let wifiIP = ReassocAtomicBox<String?>(Self.phoneAddress)
        let connectivity = ReassocConnectivityMonitor(initial: .up)

        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(host: Self.carAddress, port: 10930),
            width: 1904, height: 672, pullCount: 100,
            reconnectable: true,
            tearDownAllOnDrop: true,
            mirrorDelays: [.seconds(5), .seconds(0)])
        car.start(
            env: RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 2), fabric: fabric.host(Self.carAddress)))

        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-080355-\(name)".utf8)
        let kv = InMemoryKeyValueStore()
        let lastWiFi = CarPlayLastReportedWiFiStore(store: kv)
        lastWiFi.remember(ssid: "Home-5G")
        let carWiFi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-080355-\(name)",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ReassocChainIdentityStore(),
            transport: ReassocChainIAP2Host(),
            signer: ReassocChainAuthSigner(),
            localAddress: "127.0.0.1",
            wifi: carWiFi,
            clock: clock,
            timings: timings,
            currentWiFiAddress: { wifiIP.get() },
            lastReportedWiFi: lastWiFi,
            config: config,
            notes: notes)
        let sink = EasyConnReverseSink(audioCushion: nil)
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(seed: 1),
            fabric: fabric, connectivity: connectivity,
            serviceBrowser: directory, serviceAdvertiser: directory,
            notes: notes)
        let controller = CastController(
            CastEnvironment(
                runtime: runtime,
                sinks: [sink],
                sources: [SourceOption(id: source.id) { source }],
                store: kv,
                localAddresses: ReassocChainLocalAddresses(ipBox: wifiIP)))

        await controller.startDiscovery()
        directory.publish(
            ServiceInstance(
                id: ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp")),
                addresses: [Self.carAddress], port: 49850,
                txt: ["ec_name": "测试车机", "port": "10930", "huid": "HU-0001"]))
        let foundCar = await waitUntil { await controller.snapshot.receivers.rows.count == 1 }
        XCTAssertTrue(foundCar)
        let firstRow = await controller.snapshot.receivers.rows.first
        let carRow = try XCTUnwrap(firstRow)
        ReceiverMemory(store: kv).rememberFormat(
            NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true),
            of: carRow.peer)

        let beforeCast = clock.scheduledCount
        await controller.cast(to: carRow)
        let carEnteredColdConnect = await waitUntil { car.mirrorDelaysBegun == 1 }
        XCTAssertTrue(carEnteredColdConnect)
        let iap2Started = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.started" }
        }
        XCTAssertTrue(iap2Started)
        let presenceTimerArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeCast)
        XCTAssertTrue(presenceTimerArmed)
        let beforePresenceFire = clock.scheduledCount
        clock.advance(by: .milliseconds(100))
        let sawSessionRequested = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.session_requested" }
        }
        XCTAssertTrue(sawSessionRequested)
        let watchArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforePresenceFire)
        XCTAssertTrue(watchArmed)

        // 2.5 秒没有控制连接进来 → 200 毫秒之后发占位名（踢）→ 0.4 秒后本机 Wi‑Fi 掉空 → 发真名（rejoin）。
        let beforePre = clock.scheduledCount
        let watched25 = await advanceScheduledSteps(25, of: .milliseconds(100), on: clock)
        XCTAssertTrue(watched25)
        let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
        XCTAssertTrue(preArmed)
        let beforeDisassoc = clock.scheduledCount
        clock.advance(by: .milliseconds(200))
        let sawDisassoc = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
            }
        }
        XCTAssertTrue(sawDisassoc)
        let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
        XCTAssertTrue(firstPoll)
        let waited3 = await advanceScheduledSteps(3, of: .milliseconds(100), on: clock, waitAfterLast: true)
        XCTAssertTrue(waited3)
        let beforeRejoin = clock.scheduledCount
        wifiIP.set(nil)
        connectivity.set(.down)
        clock.advance(by: .milliseconds(100))
        let sawRejoin = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin" }
        }
        XCTAssertTrue(sawRejoin)
        let rejoinTimerArmed = await waitForNewTimer(.seconds(55), on: clock, after: beforeRejoin)
        XCTAssertTrue(rejoinTimerArmed, "带真名的 0x4301 发出去之后，55 秒的顶要挂上")
        let afterRejoinPollArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeRejoin)
        XCTAssertTrue(afterRejoinPollArmed)
        return KickedRig(
            clock: clock, notes: notes, wifiIP: wifiIP, connectivity: connectivity, car: car,
            runtime: runtime,
            controller: controller, carRow: carRow, config: config, controllerID: controllerID,
            controllerLTSK: controllerKey.privateKey, accessoryLTPK: accessory.publicKey)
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

    private func waitForNewTimer(
        _ delay: TimeSpan, on clock: VirtualClock, after count: Int
    ) async -> Bool {
        await clock.newTimer(since: count, lasting: delay)
    }

    private func advanceScheduledSteps(
        _ count: Int, of step: TimeSpan, on clock: VirtualClock, waitAfterLast: Bool = false
    ) async -> Bool {
        for index in 0..<count {
            let needsNext = (index + 1 < count) || waitAfterLast
            if needsNext {
                guard await clock.advance(by: step, thenAwaitTimer: step) else { return false }
            } else {
                clock.advance(by: step)
            }
        }
        return true
    }
}

final class ReassocAtomicBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
}

final class ReassocConnectivityMonitor: ConnectivityMonitor, @unchecked Sendable {
    private let broadcast: ConnectivityBroadcast

    init(initial: LinkConnectivity) {
        self.broadcast = ConnectivityBroadcast(initial: initial)
    }

    var events: AsyncStream<LinkConnectivity> { broadcast.subscribe() }

    func current() -> LinkConnectivity { broadcast.current ?? .down }

    func isPresentNow() -> Bool? { current() == .up }

    func set(_ next: LinkConnectivity) {
        broadcast.send(next)
    }
}

struct ReassocChainIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

struct ReassocChainAuthSigner: CarPlayAuthSigner {
    func certificateChain() throws -> Data { Data([0xDE, 0xAD, 0xBE, 0xEF]) }
    func sign(challenge: Data) throws -> Data { Data([0x53, 0x49, 0x47]) + challenge }
}

struct ReassocChainLocalAddresses: LocalAddressProvider {
    let ipBox: ReassocAtomicBox<String?>
    func currentAddresses() -> [LocalAddress] {
        guard let ip = ipBox.get() else { return [] }
        return [LocalAddress(interfaceName: "en0", address: ip, prefixLength: 24)]
    }
}

final class ReassocChainNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DiagnosticNote] = []
    func record(_ note: DiagnosticNote) { lock.withLock { items.append(note) } }
    func snapshot() -> [DiagnosticNote] { lock.withLock { items } }
}

/// 等这一遍投屏接上先起的内容源（`cast.source.attach outcome=joined`：车机那条连接好了、编排器来接了）。
///
/// 这里的假手机只推一次画面、不应关键帧请求，所以它的画面要等接上之后再推。接上之前出的帧是按设计丢掉的，
/// 接上那一刻向手机要一个关键帧（`EarlySource`；`EarlySourceTests` 里
/// `testFramesBeforeTheReceiverConnectsAreDroppedAndDeliveryStartsAtAKeyPicture` 看着）——真手机会应，这个假手机
/// 不会，车机就一帧也收不到。平时车机那条连接比假手机先好，没露；车机那一头慢一点就必红（把业务口每条
/// 消息垫晚 30 毫秒即可复现）。「画面先到、车机后好」那个先后不在这几条用例里看。
private func castJoinedTheSource(_ notes: ReassocChainNotes, within seconds: TimeInterval = 5) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while true {
        let joined = notes.snapshot().contains {
            $0.topic == "cast.source.attach" && $0["outcome"] == "joined"
        }
        if joined || Date() >= deadline { return joined }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

actor ReassocChainIAP2Host: IAP2ByteTransport {
    private var decoder = IAP2LinkDecoder()
    private var continuation: AsyncStream<Data>.Continuation?
    private var hostSeq: UInt8 = 1
    private var sentStartSession = false
    /// 收到的每一条 `0x4301` 带的 Wi‑Fi 名（没带 Wi‑Fi 那一组的是 nil），按到的先后。踢 Wi‑Fi 的那一条带的是
    /// 现造的占位名（`CastLink-…`），请手机来连的带的是真名。
    private var startSessionNetworks: [String?] = []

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
                        startSessionNetworks.append(Self.network(in: msg))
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

    func startSessions() -> [String?] { startSessionNetworks }

    /// `0x4301` 里 Wi‑Fi 那一组（1 号）的名称（0 号子项，结尾带一个 0 的去掉）。
    private static func network(in message: IAP2ControlMessage) -> String? {
        guard let group = message.parameters.first(where: { $0.id == 1 }),
            let items = try? IAP2ControlParam.decodeAll(group.value),
            let raw = items.first(where: { $0.id == 0 })?.value
        else { return nil }
        return String(decoding: raw.last == 0 ? Data(raw.dropLast()) : raw, as: UTF8.self)
    }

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
