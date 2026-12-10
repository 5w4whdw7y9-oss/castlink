import CarPlayCrypto
import CarPlayReceiverControl
import CarPlaySameDevice
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 穿过「同机内容源 → 控制器（含 MeteredSource）→ 诊断 cast.end → CastCopy 文案」两半接缝的端到端测试。
///
/// 验证 `CarPlaySameDeviceSource.liveIAP2` 在无首帧结束时，帧流结束与原因记录的先后时序严格可靠，
/// 控制器拿到的 `CastFailure.Reason`、`cast.end` 的 `reason=` 与用户看到的文案全部准确对号，
/// 手机未回连时绝不再误报「请确认配件证书」。
final class SameDeviceControllerEndingIntegrationTests: XCTestCase {
    func testControlConnectTimeoutNoAcceptReachesControllerAndCopyAsPhoneDidNotConnect() async throws {
        let rig = try await startCast(host: IntegrationIAP2Host(mode: .normal))

        rig.clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await rig.host.hasStartSession() }
        XCTAssertTrue(requested)

        rig.clock.advance(by: .seconds(45))
        let ended = await waitUntil { await rig.controller.snapshot.session == nil }
        XCTAssertTrue(ended, "45s 控制连接超时后控制器应收场")

        let snapshot = await rig.controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastEnding?.failure)
        XCTAssertEqual(failure.stage, .media)
        XCTAssertEqual(failure.reason, .phoneDidNotConnect)

        let castEnd = rig.notes.snapshot().last { $0.topic == "cast.end" }
        XCTAssertEqual(castEnd?["reason"], "phoneDidNotConnect")

        let copy = CastCopy.chineseSimplified
        let message = copy.reasonMessage(failure.reason)
        let suggestion = copy.reasonSuggestion(failure.reason)
        XCTAssertTrue(message.contains("手机"), "实际文案：\(message)")
        XCTAssertTrue(suggestion.contains("Wi"), "应提示检查 Wi-Fi：\(suggestion)")
        XCTAssertFalse(suggestion.contains("证书"), "手机未回连绝不能指向证书：\(suggestion)")
    }

    func testSessionStartTimeoutAfterIdentifiedReachesControllerAsCarPlayNotOffered() async throws {
        let rig = try await startCast(host: IntegrationIAP2Host(mode: .stallAfterIdentified))

        rig.clock.advance(by: .milliseconds(100))
        let identified = await waitUntil {
            rig.notes.snapshot().contains { $0.topic == "carplay.iap2.identified" }
        }
        XCTAssertTrue(identified)

        rig.clock.advance(by: .seconds(20))
        let ended = await waitUntil { await rig.controller.snapshot.session == nil }
        XCTAssertTrue(ended)

        let snapshot = await rig.controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastEnding?.failure)
        XCTAssertEqual(failure.reason, .carPlayNotOffered)
        XCTAssertEqual(rig.notes.snapshot().last { $0.topic == "cast.end" }?["reason"], "carPlayNotOffered")

        let suggestion = CastCopy.chineseSimplified.reasonSuggestion(failure.reason)
        XCTAssertTrue(suggestion.contains("Siri"), "应提示检查 Siri：\(suggestion)")
        XCTAssertFalse(suggestion.contains("证书"), "carPlayNotOffered 不能指向证书：\(suggestion)")
    }

    func testControlConnectTimeoutAfterTCPAcceptReachesControllerAsStalledAfterPhoneConnected()
        async throws
    {
        let rig = try await startCast(host: IntegrationIAP2Host(mode: .normal))

        rig.clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await rig.host.hasStartSession() }
        XCTAssertTrue(requested)

        let client = try await rig.fabric.connect(to: rig.config.controlEndpoint)
        defer { Task { await client.close() } }
        let retriesStopped = await waitUntil {
            rig.notes.snapshot().contains { $0.topic == "carplay.iap2.retries_stopped" }
        }
        XCTAssertTrue(retriesStopped)

        rig.clock.advance(by: .seconds(45))
        let ended = await waitUntil { await rig.controller.snapshot.session == nil }
        XCTAssertTrue(ended)

        let snapshot = await rig.controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastEnding?.failure)
        XCTAssertEqual(failure.reason, .stalledAfterPhoneConnected)
        XCTAssertEqual(
            rig.notes.snapshot().last { $0.topic == "cast.end" }?["reason"],
            "stalledAfterPhoneConnected")
        XCTAssertFalse(
            CastCopy.chineseSimplified.reasonSuggestion(failure.reason).contains("证书"))
    }

    func testSessionStartTimeoutWithoutLinkReachesControllerAsAccessoryLinkNotOpened() async throws {
        let rig = try await startCast(host: IntegrationIAP2Host(mode: .silentNoLink))

        rig.clock.advance(by: .seconds(20))
        let ended = await waitUntil { await rig.controller.snapshot.session == nil }
        XCTAssertTrue(ended)

        let snapshot = await rig.controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastEnding?.failure)
        XCTAssertEqual(failure.reason, .accessoryLinkNotOpened)
        XCTAssertEqual(
            rig.notes.snapshot().last { $0.topic == "cast.end" }?["reason"],
            "accessoryLinkNotOpened")
        XCTAssertFalse(
            CastCopy.chineseSimplified.reasonSuggestion(failure.reason).contains("证书"))
    }

    func testAuthRejectionReachesControllerAndCopyAsIdentityRejected() async throws {
        let rig = try await startCast(host: IntegrationIAP2Host(mode: .rejectAuth))

        rig.clock.advance(by: .milliseconds(100))
        let ended = await waitUntil { await rig.controller.snapshot.session == nil }
        XCTAssertTrue(ended)

        let snapshot = await rig.controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastEnding?.failure)
        XCTAssertEqual(failure.reason, .identityRejected)
        XCTAssertEqual(rig.notes.snapshot().last { $0.topic == "cast.end" }?["reason"], "identityRejected")
        XCTAssertTrue(
            CastCopy.chineseSimplified.reasonSuggestion(failure.reason).contains("证书"),
            "只有 identityRejected / identityMissing 才应指向配件证书")
    }

    func testAutoReassociateActivityFlowsThroughControllerSnapshotAndSettlesAfterWindow() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let config = CarPlaySameDeviceConfig(deviceName: "CastLink-Activity")
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let sink = IntegrationStubSink()
        let host = IntegrationIAP2Host(mode: .normal)
        let wifi = try IAP2WiFiParameters(ssid: "Home-5G", password: "realpass123", channel: 36)
        let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
            CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: host,
                signer: IntegrationAuthSigner(),
                localAddress: "127.0.0.1",
                wifi: wifi,
                clock: clock,
                timings: IAP2SameDeviceActivator.Timings(
                    synDelay: .milliseconds(100),
                    reassociateAfter: .milliseconds(1000),
                    reassociateWaitTimeout: .milliseconds(200),
                    reassociatePollInterval: .milliseconds(100),
                    reassociateSettleTimeout: .seconds(5)),
                currentWiFiAddress: { "192.0.2.132" },
                config: config,
                notes: notes)
        }
        let env = CastEnvironment(
            runtime: runtime,
            sinks: [sink],
            sources: [sourceOption],
            store: InMemoryKeyValueStore(),
            localAddresses: IntegrationLocalAddresses())
        let controller = CastController(env)
        await controller.startDiscovery()
        let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
        XCTAssertTrue(foundRow)
        let rowOpt = await controller.snapshot.receivers.rows.first
        let row = try XCTUnwrap(rowOpt)
        await controller.cast(to: row)

        let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
        XCTAssertTrue(started)

        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.hasStartSession() }
        XCTAssertTrue(requested)
        // 请手机来连的那一句发出去了（`hasAskedPhone`），别的还什么都没做。
        let asked = await waitUntil {
            await controller.snapshot.session?.sourceActivity == SourceActivity(hasAskedPhone: true)
        }
        XCTAssertTrue(asked)

        // 1. 满 1 秒先报 isReconnectingWiFi=true（此时尚未发步 A 占位名称，留 200 ms 给编排器正常收场接收端）；
        // 过 200 ms 后发步 A，快照变为 isReconnectingWiFi=true, hasReconnectedWiFi=true。
        // 被测代码每 100 毫秒看一眼（钟上挂一个 100 毫秒的定时器）：等它真挂上再拨这 100 毫秒——
        // 拨早了这一步就白拨了，十步里少一步，步 A 就到不了。
        let beforePre = clock.scheduledCount
        let watched10 = await advanceScheduledSteps(10, of: .milliseconds(100), on: clock)
        XCTAssertTrue(watched10, "10 个 100 毫秒轮询步进应全部挂表并完成")
        let sawPreAnnounce = await waitUntil {
            await controller.snapshot.session?.sourceActivity
                == SourceActivity(isReconnectingWiFi: true, hasReconnectedWiFi: false, hasAskedPhone: true)
        }
        XCTAssertTrue(sawPreAnnounce, "发占位名称前应先向控制器报 isReconnectingWiFi=true")
        let preDelayArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
        XCTAssertTrue(preDelayArmed, "先报之后应挂上发占位名称前的 200 毫秒窗口")
        let disassocAlreadySent = notes.snapshot().contains {
            $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
        }
        XCTAssertFalse(disassocAlreadySent, "200 毫秒窗口结束前不应发步 A 占位名称")
        let beforeDisassocAdvance = clock.scheduledCount
        clock.advance(by: .milliseconds(200))

        let sawReconnecting = await waitUntil {
            await controller.snapshot.session?.sourceActivity
                == SourceActivity(isReconnectingWiFi: true, hasReconnectedWiFi: true, hasAskedPhone: true)
        }
        XCTAssertTrue(sawReconnecting, "200 毫秒窗口满发出步 A 后控制器快照应反映 hasReconnectedWiFi=true")

        // 2. 步 B 发出后满 5 秒仍未收到控制连接 → isReconnectingWiFi 复位为 false（保留 hasReconnectedWiFi=true），
        // 以便 15 秒手动关开 Wi-Fi 兜底提示正常出现。
        let waitedFirstPoll = await waitForNewTimer(
            .milliseconds(100), on: clock, after: beforeDisassocAdvance)
        XCTAssertTrue(waitedFirstPoll)
        let beforeSettle = clock.scheduledCount
        let waitedDisconnect = await advanceScheduledSteps(2, of: .milliseconds(100), on: clock)
        XCTAssertTrue(waitedDisconnect, "等地址消失的两个 100 毫秒步进应全部挂表")
        let sawRejoin = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
            }
        }
        XCTAssertTrue(sawRejoin)

        // 「发了步 B」那一句记在前、收口的 5 秒挂在后：等这 5 秒真挂上再拨。
        let settleArmed = await waitForNewTimer(.seconds(5), on: clock, after: beforeSettle)
        XCTAssertTrue(settleArmed, "步 B 发出后应挂上收口的那 5 秒")
        clock.advance(by: .seconds(5))
        let sawSettled = await waitUntil {
            await controller.snapshot.session?.sourceActivity
                == SourceActivity(isReconnectingWiFi: false, hasReconnectedWiFi: true, hasAskedPhone: true)
        }
        XCTAssertTrue(sawSettled, "重连等待窗口过后应复位 isReconnectingWiFi=false 并保留 hasReconnectedWiFi=true")

        await controller.stopCasting()
    }

    func testPostVideoControlDropRecallsPhoneAndEndsWithPhoneDidNotReturnThroughController() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-recall-controller".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-Recall",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let sink = IntegrationStubSink()
        let host = IntegrationIAP2Host(mode: .normal)
        let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
            CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: host,
                signer: IntegrationAuthSigner(),
                localAddress: "127.0.0.1",
                clock: clock,
                timings: IAP2SameDeviceActivator.Timings(
                    synDelay: .milliseconds(100),
                    controlLostDebounce: .seconds(1),
                    controlReconnectTimeout: .seconds(30)),
                config: config,
                notes: notes)
        }
        let env = CastEnvironment(
            runtime: runtime,
            sinks: [sink],
            sources: [sourceOption],
            store: InMemoryKeyValueStore(),
            localAddresses: IntegrationLocalAddresses())
        let controller = CastController(env)
        await controller.startDiscovery()
        let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
        XCTAssertTrue(foundRow)
        let rowOpt = await controller.snapshot.receivers.rows.first
        let row = try XCTUnwrap(rowOpt)
        await controller.cast(to: row)

        let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
        XCTAssertTrue(started)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.hasStartSession() }
        XCTAssertTrue(requested)

        // 1. 手机接入并出首帧。
        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080)
        let pps = SyntheticH264.pps
        let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])
        try await phone.connect(env: runtime, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone.send(idr)
        let sawFirstPicture = await waitUntil {
            notes.snapshot().contains { $0.topic == "cast.picture.first" }
        }
        XCTAssertTrue(sawFirstPicture)

        // 2. 手机断开：1 秒去抖窗口内 isRecallingPhone 仍为 false；满 1 秒补发 0x4301 后变为 true。
        let beforeDebounce = clock.scheduledCount
        await phone.close()
        let sawEnded = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.receiver.control" && $0["event"] == "ended" }
        }
        XCTAssertTrue(sawEnded)
        let debounceArmed = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce)
        XCTAssertTrue(debounceArmed, "控制连接走了之后应挂上去抖的那一秒")
        let duringDebounce = await controller.snapshot.session?.sourceActivity.isRecallingPhone
        XCTAssertEqual(duringDebounce, false, "1 秒去抖窗口内不应置 isRecallingPhone=true")

        let beforeReconnect = clock.scheduledCount
        clock.advance(by: .seconds(1))
        let sawRecalling = await waitUntil {
            await controller.snapshot.session?.sourceActivity.isRecallingPhone == true
        }
        XCTAssertTrue(sawRecalling, "满 1 秒补发 0x4301 后控制器快照应反映 isRecallingPhone=true")
        let reconnectStepArmed = await clock.newTimer(since: beforeReconnect, lasting: .seconds(1))
        XCTAssertTrue(reconnectStepArmed, "进入重连后应挂上首拍 1 秒步进定时")

        // 3. 30 秒超时手机未回 → 控制器以 phoneDidNotReturn 失败收场（而非 sourceFinished），
        // 且在收场前的过渡窗口里绝不闪回 isRecallingPhone=false 的「正在投屏」。
        let bounceBox = IntegrationFlagBox()
        let sawRecallingInStreamBox = IntegrationFlagBox()
        let observerTask = Task {
            for await snap in controller.snapshots {
                if let session = snap.session {
                    if session.sourceActivity.isRecallingPhone {
                        sawRecallingInStreamBox.set()
                    } else if sawRecallingInStreamBox.isSet {
                        bounceBox.set()
                    }
                } else {
                    break
                }
            }
        }
        let streamSynced = await waitUntil { sawRecallingInStreamBox.isSet }
        XCTAssertTrue(streamSynced, "拨 30 秒前订阅者应先消费到 isRecallingPhone=true，防 bufferingNewest(1) 顶掉")
        for _ in 0..<29 {
            let rearmed = await clock.advance(by: .seconds(1), thenAwaitTimer: .seconds(1))
            XCTAssertTrue(rearmed)
        }
        clock.advance(by: .seconds(1))
        let ended = await waitUntil { await controller.snapshot.session == nil }
        XCTAssertTrue(ended)
        await observerTask.value
        XCTAssertFalse(
            bounceBox.isSet, "重请超时到 cast.end 之间不应先把 isRecallingPhone 复位为 false 闪回「正在投屏」")
        let endedFailure = await controller.snapshot.lastEnding?.failure
        let failure = try XCTUnwrap(endedFailure)
        XCTAssertEqual(failure.stage, .media)
        XCTAssertEqual(failure.reason, .phoneDidNotReturn)
        XCTAssertFalse(failure.reason.meansCastNeverStarted)
        let castEnd = notes.snapshot().last { $0.topic == "cast.end" }
        XCTAssertEqual(castEnd?["cause"], "failed")
        XCTAssertEqual(castEnd?["reason"], "phoneDidNotReturn")
        let copy = CastCopy.chineseSimplified
        XCTAssertTrue(copy.reasonMessage(failure.reason).contains("断开"))
        XCTAssertFalse(copy.reasonSuggestion(failure.reason).contains("证书"))
    }

    /// `SourceActivity.phoneHasConnected` 在手机连入控制口那一下即置 true，
    /// 后续激活器重连/状态更新不把它覆写回 false，晚订阅者立即可见，`stop` 后清回 false。
    func testPhoneHasConnectedLatchesOnControlConnectSurvivesActivatorUpdatesAndResetsOnStop() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-phone-connected".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-PhoneConnected",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let host = IntegrationIAP2Host(mode: .normal)
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: IntegrationIdentityStore(),
            transport: host,
            signer: IntegrationAuthSigner(),
            localAddress: "127.0.0.1",
            clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                controlLostDebounce: .seconds(1),
                controlReconnectTimeout: .seconds(30)),
            config: config,
            notes: notes)

        let recorded = IntegrationActivityRecorder()
        source.observeActivity { recorded.append($0) }

        let frames = try await source.start(prefer: .hd1080p30, env: runtime)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.hasStartSession() }
        XCTAssertTrue(requested)
        XCTAssertFalse(
            recorded.snapshot().contains(where: \.phoneHasConnected),
            "手机连入控制口之前 phoneHasConnected 必须为 false")

        // 1. 手机接入控制口并出首帧：当场锁存 phoneHasConnected = true。
        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080)
        let pps = SyntheticH264.pps
        let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])
        try await phone.connect(env: runtime, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone.send(idr)
        let sawConnected = await waitUntil {
            recorded.snapshot().last?.phoneHasConnected == true
        }
        XCTAssertTrue(sawConnected, "控制口连入后应立即上报 phoneHasConnected = true")
        let sawFirstPicture = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.video" && $0["event"] == "firstPicture"
            }
        }
        XCTAssertTrue(sawFirstPicture)

        // 2. 手机断开后激活器报 isRecallingPhone = true：合并更新不得把 phoneHasConnected 覆写回 false。
        let beforeDebounce = clock.scheduledCount
        await phone.close()
        let sawEnded = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.receiver.control" && $0["event"] == "ended" }
        }
        XCTAssertTrue(sawEnded)
        let debounceArmed = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce)
        XCTAssertTrue(debounceArmed)
        clock.advance(by: .seconds(1))
        let sawRecallingWithLatch = await waitUntil {
            guard let latest = recorded.snapshot().last else { return false }
            return latest.isRecallingPhone && latest.phoneHasConnected
        }
        XCTAssertTrue(sawRecallingWithLatch, "激活器更新 isRecallingPhone 时必须保留 phoneHasConnected = true")

        // 从首次置 true 起直到 stop 前，不应出现任何一次 phoneHasConnected == false 回跳。
        let afterFirstTrue = recorded.snapshot().drop { !$0.phoneHasConnected }
        XCTAssertFalse(afterFirstTrue.isEmpty)
        XCTAssertTrue(
            afterFirstTrue.allSatisfy(\.phoneHasConnected),
            "本次启动之内 phoneHasConnected 不得翻回 false")

        // 3. 晚订阅者立即收到当前锁存的 phoneHasConnected = true。
        let lateRecorder = IntegrationActivityRecorder()
        source.observeActivity { lateRecorder.append($0) }
        XCTAssertEqual(lateRecorder.snapshot().last?.phoneHasConnected, true)

        // 4. stop 清回 .idle（phoneHasConnected = false）；重新启动同样从 false 起步，
        // 且控制口刚建立 TCP 连接（尚未配对出画）即刻触发 phoneHasConnected = true。
        await source.stop()
        for await _ in frames {}
        XCTAssertEqual(lateRecorder.snapshot().last, .idle)
        XCTAssertEqual(lateRecorder.snapshot().last?.phoneHasConnected, false)

        let secondRecorder = IntegrationActivityRecorder()
        source.observeActivity { secondRecorder.append($0) }
        let frames2 = try await source.start(prefer: .hd1080p30, env: runtime)
        XCTAssertFalse(
            secondRecorder.snapshot().contains(where: \.phoneHasConnected),
            "重新启动后 phoneHasConnected 应从 false 起步")
        let rawCtrl = try await fabric.connect(to: config.controlEndpoint)
        let sawRawConnect = await waitUntil { secondRecorder.snapshot().last?.phoneHasConnected == true }
        XCTAssertTrue(sawRawConnect, "控制口一接入 TCP 即应置 phoneHasConnected = true，不等配对和首帧")
        await rawCtrl.close()
        await source.stop()
        for await _ in frames2 {}
    }

    /// 同步直挂 `source.observeActivity`（无 `.bufferingNewest(1)` 合并），严格钉住：
    /// 重请超时收场至帧流结束全过程，绝不发射任何一次 `isRecallingPhone == false` 回跳。
    func testReconnectTimeoutNeverEmitsRecallingFalseBeforeSourceStreamEnds() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-no-bounce-controller".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-NoBounce",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let host = IntegrationIAP2Host(mode: .normal)
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: IntegrationIdentityStore(),
            transport: host,
            signer: IntegrationAuthSigner(),
            localAddress: "127.0.0.1",
            clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                controlLostDebounce: .seconds(1),
                controlReconnectTimeout: .seconds(30)),
            config: config,
            notes: notes)
        let recordedActivities = IntegrationActivityRecorder()
        source.observeActivity { recordedActivities.append($0) }

        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let stream = try await source.start(prefer: .hd1080p30, env: runtime)
        let drainTask = Task {
            for await _ in stream {}
        }

        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.hasStartSession() }
        XCTAssertTrue(requested)
        // 那一句「发出去了」报上来之后手机才连：下面逐条对序列，手机连得比这一下还快的话头两条会换个先后
        // （`hasAskedPhone` 是那一句发出去之后才置的）。
        let asked = await waitUntil { recordedActivities.snapshot().contains { $0.hasAskedPhone } }
        XCTAssertTrue(asked)

        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        try await phone.connect(
            env: runtime, host: "carplay-receiver",
            sps: SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080),
            pps: SyntheticH264.pps
        ) { _ in }
        try await phone.send(Data([0, 0, 0, 1, 0x65, 0x88, 0x01]))
        let sawFirst = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.same_device.first_video_frame" }
        }
        XCTAssertTrue(sawFirst)

        let beforeDebounce = clock.scheduledCount
        await phone.close()
        let debounceArmed = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce)
        XCTAssertTrue(debounceArmed)
        let beforeReconnect = clock.scheduledCount
        clock.advance(by: .seconds(1))
        let sawRecalling = await waitUntil {
            recordedActivities.snapshot().contains { $0.isRecallingPhone }
        }
        XCTAssertTrue(sawRecalling)
        let reconnectStepArmed = await clock.newTimer(since: beforeReconnect, lasting: .seconds(1))
        XCTAssertTrue(reconnectStepArmed)

        // 满 30 秒超时收场：一直等到源帧流结束，检查整个生命周期内所有同步活动回调。
        for _ in 0..<29 {
            let rearmed = await clock.advance(by: .seconds(1), thenAwaitTimer: .seconds(1))
            XCTAssertTrue(rearmed)
        }
        clock.advance(by: .seconds(1))
        await drainTask.value
        let interruption = await source.endingAfterPicture()
        XCTAssertEqual(interruption, .phoneDidNotReturn)
        let activities = recordedActivities.snapshot()
        XCTAssertEqual(
            activities,
            [
                SourceActivity(hasAskedPhone: true),
                SourceActivity(phoneHasConnected: true, hasAskedPhone: true),
                // 这台假手机只要画面、不开声音流：画面那一路起来时报「手机没把声音交来」，这一通断了就收回
                // （`SourceActivity.phoneWithholdsAudio`）。
                SourceActivity(phoneHasConnected: true, hasAskedPhone: true, phoneWithholdsAudio: true),
                SourceActivity(phoneHasConnected: true, hasAskedPhone: true),
                SourceActivity(isRecallingPhone: true, phoneHasConnected: true, hasAskedPhone: true),
            ],
            "重请超时收场全过程绝不得在帧流结束前发射 isRecallingPhone=false，实际序列: \(activities)")
    }

    func testDropPhoneAfterHangsUpOnceRecallsPhoneAndResumesVideoWithoutDroppingAgain() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-drop-after-controller".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-DropAfter",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let sink = IntegrationStubSink()
        let host = IntegrationIAP2Host(mode: .normal)
        let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
            CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: host,
                signer: IntegrationAuthSigner(),
                localAddress: "127.0.0.1",
                clock: clock,
                timings: IAP2SameDeviceActivator.Timings(
                    synDelay: .milliseconds(100),
                    controlLostDebounce: .seconds(1),
                    controlReconnectTimeout: .seconds(30)),
                config: config,
                dropPhoneAfter: .seconds(5),
                notes: notes)
        }
        let env = CastEnvironment(
            runtime: runtime,
            sinks: [sink],
            sources: [sourceOption],
            store: InMemoryKeyValueStore(),
            localAddresses: IntegrationLocalAddresses())
        let controller = CastController(env)
        await controller.startDiscovery()
        let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
        XCTAssertTrue(foundRow)
        let rowOpt = await controller.snapshot.receivers.rows.first
        let row = try XCTUnwrap(rowOpt)
        await controller.cast(to: row)

        let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
        XCTAssertTrue(started)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(requested)

        // 1. 第一通接入并出首帧 → 挂上 dropPhoneAfter (5 秒) 定时挂断。
        let phone1 = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080)
        let pps = SyntheticH264.pps
        let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])
        try await phone1.connect(env: runtime, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        let beforeSend = clock.scheduledCount
        try await phone1.send(idr)
        let sawFirstPicture = await waitUntil {
            notes.snapshot().contains { $0.topic == "cast.picture.first" }
        }
        XCTAssertTrue(sawFirstPicture)
        let dropArmed = await waitForNewTimer(.seconds(5), on: clock, after: beforeSend)
        XCTAssertTrue(dropArmed, "首帧之后应挂上 dropPhoneAfter 定时挂断")

        // 2. 满 5 秒由我们这头主动挂断手机控制连接 → 记 hungUp → 满 1 秒去抖后补发 0x4301。
        let beforeDebounce = clock.scheduledCount
        clock.advance(by: .seconds(5))
        let sawHungUp = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.control" && $0["event"] == "hungUp"
                    && $0["connections"] == "1"
            }
        }
        XCTAssertTrue(sawHungUp, "到点应调用 hangUpOnPhone() 并记 event=hungUp connections=1")
        let debounceArmed = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce)
        XCTAssertTrue(debounceArmed, "挂断后应进入 1 秒去抖窗口")
        clock.advance(by: .seconds(1))
        let sawRecall = await waitUntil {
            let count = await host.startSessionCount()
            let recalling = await controller.snapshot.session?.sourceActivity.isRecallingPhone
            return count == 2 && recalling == true
        }
        XCTAssertTrue(sawRecall, "满 1 秒去抖后应补发 0x4301 并置 isRecallingPhone=true")

        // 3. 手机重新接入并继续送帧 → isRecallingPhone 复位为 false，新帧到达车机，且不再第二次挂断。
        let framesBeforeReturn = sink.videoFrameCount()
        let phone2 = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 2)
        try await phone2.connect(env: runtime, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone2.send(idr)
        let resumed = await waitUntil {
            let recalling = await controller.snapshot.session?.sourceActivity.isRecallingPhone
            return sink.videoFrameCount() > framesBeforeReturn && recalling == false
        }
        XCTAssertTrue(resumed, "手机回来后应恢复出帧并复位 isRecallingPhone=false")

        clock.advance(by: .seconds(10))
        try? await Task.sleep(nanoseconds: 20_000_000)
        let hungUpNotes = notes.snapshot().filter {
            $0.topic == "carplay.receiver.control" && $0["event"] == "hungUp"
        }
        XCTAssertEqual(hungUpNotes.count, 1, "同一会话只应挂断一次，手机回来后不得再次挂断")
        let stillActive = await controller.snapshot.session != nil
        XCTAssertTrue(stillActive)

        await phone2.close()
        await phone1.close()
        await controller.stopCasting()
    }

    func testDropPhoneAfterCancelledWhenStoppedBeforeDeadline() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-drop-cancel-controller".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-DropCancel",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let sink = IntegrationStubSink()
        let host = IntegrationIAP2Host(mode: .normal)
        let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
            CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: host,
                signer: IntegrationAuthSigner(),
                localAddress: "127.0.0.1",
                clock: clock,
                config: config,
                dropPhoneAfter: .seconds(5),
                notes: notes)
        }
        let env = CastEnvironment(
            runtime: runtime,
            sinks: [sink],
            sources: [sourceOption],
            store: InMemoryKeyValueStore(),
            localAddresses: IntegrationLocalAddresses())
        let controller = CastController(env)
        await controller.startDiscovery()
        let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
        XCTAssertTrue(foundRow)
        let rowOpt = await controller.snapshot.receivers.rows.first
        let row = try XCTUnwrap(rowOpt)
        await controller.cast(to: row)
        let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
        XCTAssertTrue(started)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(requested)

        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        try await phone.connect(
            env: runtime, host: "carplay-receiver",
            sps: SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080),
            pps: SyntheticH264.pps
        ) { _ in }
        let beforeSend = clock.scheduledCount
        try await phone.send(Data([0, 0, 0, 1, 0x65, 0x88, 0x01]))
        let dropArmed = await waitForNewTimer(.seconds(5), on: clock, after: beforeSend)
        XCTAssertTrue(dropArmed)

        // 到点前主动停止投屏 → 取消定时器，随后拨钟也不得记 hungUp。
        await controller.stopCasting()
        await phone.close()
        clock.advance(by: .seconds(10))
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.control" && $0["event"] == "hungUp"
            }, "到点前已停投，不应再触发 hangUpOnPhone()")
    }

    func testDisplayDeclarationFlowsFromSameDeviceConfigToReceiverAndSupports4KCapabilities()
        async throws
    {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-display-decl-controller".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-Display",
            widthPhysicalMM: 362,
            declaresSafeArea: false,
            enabledCarPlayFeatures: ["viewAreas", "hevc"],
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: IntegrationIdentityStore(),
            transport: IntegrationIAP2Host(mode: .normal),
            signer: IntegrationAuthSigner(),
            localAddress: "127.0.0.1",
            clock: clock,
            config: config,
            notes: notes)
        XCTAssertEqual(source.capabilities.maxWidth, 3840)
        XCTAssertEqual(source.capabilities.maxHeight, 2160)

        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        _ = try await source.start(
            prefer: NegotiatedFormat(
                width: 2348, height: 816, fps: 60, videoCodec: .h264, hasAudio: true),
            env: runtime)

        let startedNote = notes.snapshot().last { $0.topic == "carplay.same_device.started" }
        XCTAssertEqual(startedNote?["width"], "2348")
        XCTAssertEqual(startedNote?["height"], "816")
        XCTAssertEqual(startedNote?["widthMM"], "362")

        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        try await phone.connect(
            env: runtime, host: "carplay-receiver",
            sps: SyntheticH264.sps(displayWidth: 2348, displayHeight: 816),
            pps: SyntheticH264.pps
        ) { _ in }

        let sawDisplay = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.display" && $0["pixels"] == "2348x816"
                    && $0["widthMM"] == "362" && $0["safeArea"] == "0" && $0["micInput"] == nil
            }
        }
        XCTAssertTrue(sawDisplay, "CarPlaySameDeviceConfig 的物理宽度与安全区声明应直达 CarPlayLoopbackSource")
        let sawFeatures = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.setup" && $0["features"] == "viewAreas,hevc"
            }
        }
        XCTAssertTrue(sawFeatures, "enabledCarPlayFeatures 应透传至 Phase 1 SETUP 应答")

        await phone.close()
        await source.stop()
    }

    /// 「这一遍的声音留给手机自己走」（设置里「投屏时传输声音」关着开的投）的配置真值表、
    /// `capabilities.providesAudio`、`/info` 与 `carplay.same_device.started` 诊断字段联动。
    func testAudioCapabilitySwitchesPropagateToCapabilitiesInfoAndDiagnostics() async throws {
        // 1. 纯配置真值表。
        var untouched = CarPlaySameDeviceConfig()
        XCTAssertFalse(untouched.applyAudioSwitches())
        XCTAssertTrue(untouched.declaresAudio)
        XCTAssertFalse(untouched.forwardsVoiceAudio)

        var switchB = CarPlaySameDeviceConfig(forwardsVoiceAudio: true, enablesMicrophoneUplink: true)
        XCTAssertTrue(switchB.applyAudioSwitches(leavesAudioToThePhone: true))
        XCTAssertFalse(switchB.declaresAudio)
        XCTAssertFalse(switchB.forwardsVoiceAudio)
        XCTAssertFalse(switchB.enablesMicrophoneUplink)

        // 2. 声音留给手机端到端：capabilities.providesAudio == false，carplay.same_device.started 记 audio=0，/info 无 audioFormats。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            let accessory = CarPlayCrypto.generateEd25519()
            let controllerKey = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone-audio-bt-controller".utf8)
            var config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-AudioBT",
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controllerKey.publicKey])
            config.applyAudioSwitches(leavesAudioToThePhone: true)
            let source = CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: IntegrationIAP2Host(mode: .normal),
                signer: IntegrationAuthSigner(),
                localAddress: "127.0.0.1",
                clock: clock,
                config: config,
                notes: notes)
            XCTAssertFalse(source.capabilities.providesAudio, "声音留给手机时内容源必须声明不提供音频")

            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            _ = try await source.start(
                prefer: NegotiatedFormat(
                    width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: false),
                env: runtime)

            let startedNote = try XCTUnwrap(
                notes.snapshot().last { $0.topic == "carplay.same_device.started" })
            XCTAssertEqual(startedNote["audio"], "0")
            XCTAssertNil(startedNote["micInput"])
            XCTAssertNil(startedNote["voiceAudio"])

            let plist = CarPlayReceiverInfo.infoPlist(
                config: CarPlayReceiverInfo.Config(
                    name: config.deviceName, deviceID: config.deviceID,
                    width: 1904, height: 672, maxFPS: 60,
                    audioEnabled: source.capabilities.providesAudio))
            if case .dict(let root) = plist {
                XCTAssertNil(root["audioFormats"], "audioEnabled=false 时 /info 不得声明 audioFormats")
                XCTAssertNil(root["audioLatencies"], "audioEnabled=false 时 /info 不得声明 audioLatencies")
            } else {
                XCTFail("/info 顶层应为字典")
            }
            await source.stop()
        }
    }

    /// `declaresPhysicalSize == false`（`-CastLinkNoPhysicalSize`）时 `/info` 不写物理尺寸，
    /// 即使上游已通过 `useDisplay` 或显式毫米赋值；诊断改记 `physicalSize=0` 且不报 `widthMM`/`heightMM`。
    func testDisablingPhysicalSizePropagatesToCarPlayLoopbackAndOmitsMMFromDiagnostics() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-no-phys-controller".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-NoPhys",
            widthPhysicalMM: 358,
            declaresPhysicalSize: false,
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: IntegrationIdentityStore(),
            transport: IntegrationIAP2Host(mode: .normal),
            signer: IntegrationAuthSigner(),
            localAddress: "127.0.0.1",
            clock: clock,
            config: config,
            notes: notes)
        source.useDisplay(SourceDisplay(physicalWidthMM: 318, physicalHeightMM: 112))

        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        _ = try await source.start(
            prefer: NegotiatedFormat(
                width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true),
            env: runtime)

        let startedNote = notes.snapshot().last { $0.topic == "carplay.same_device.started" }
        XCTAssertEqual(startedNote?["physicalSize"], "0")
        XCTAssertNil(startedNote?["widthMM"])
        XCTAssertNil(startedNote?["heightMM"])

        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        try await phone.connect(
            env: runtime, host: "carplay-receiver",
            sps: SyntheticH264.sps(displayWidth: 1904, displayHeight: 672),
            pps: SyntheticH264.pps
        ) { _ in }

        let sawDisplay = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.display" && $0["pixels"] == "1904x672"
                    && $0["physicalSize"] == "0" && $0["widthMM"] == nil && $0["heightMM"] == nil
            }
        }
        XCTAssertTrue(sawDisplay, "declaresPhysicalSize=false 应直达 CarPlayLoopbackSource 并记 physicalSize=0")

        await phone.close()
        await source.stop()
    }

    /// `SourceDisplay.cornerMasks == true`（由 `CastSettings.cornerMasks` 经控制器 `SizedSource`
    /// 传入 `useDisplay`）与 `CarPlaySameDeviceConfig.cornerMasks` 均应三处联动：
    /// `/info` 写 `cornerMasks=1` 且 `safeArea=0`、第一段 `SETUP` 自动在默认功能列表末尾追加 `cornerMasks`
    /// （保留 `hevc` / `h.264Level5.1` 不覆盖）。
    func testCornerMasksFlowsViaUseDisplayAndAppendsSetupFeatureWhilePreservingCodecFeatures()
        async throws
    {
        struct CaseSpec {
            let width: Int
            let height: Int
            let codec: VideoCodec
            let expectedFeatures: String
        }
        let cases: [CaseSpec] = [
            CaseSpec(width: 1920, height: 1080, codec: .h264, expectedFeatures: "viewAreas,cornerMasks"),
            CaseSpec(
                width: 2560, height: 1440, codec: .h264,
                expectedFeatures: "viewAreas,h.264Level5.1,cornerMasks"),
            CaseSpec(
                width: 2560, height: 1440, codec: .h265, expectedFeatures: "hevc,viewAreas,cornerMasks"),
        ]

        for spec in cases {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            let accessory = CarPlayCrypto.generateEd25519()
            let controllerKey = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone-corner-masks-\(spec.width)".utf8)
            let config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-Corners",
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controllerKey.publicKey])
            let source = CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: IntegrationIAP2Host(mode: .normal),
                signer: IntegrationAuthSigner(),
                localAddress: "127.0.0.1",
                clock: clock,
                config: config,
                notes: notes)
            source.useDisplay(SourceDisplay(physicalWidthMM: 241, physicalHeightMM: 136, cornerMasks: true))

            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            _ = try await source.start(
                prefer: NegotiatedFormat(
                    width: spec.width, height: spec.height, fps: 60, videoCodec: spec.codec, hasAudio: true),
                env: runtime)

            let phone = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
            try await phone.connect(
                env: runtime, host: "carplay-receiver",
                sps: SyntheticH264.sps(displayWidth: spec.width, displayHeight: spec.height),
                pps: SyntheticH264.pps
            ) { _ in }

            let sawDisplay = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.display" && $0["cornerMasks"] == "1"
                        && $0["safeArea"] == "0"
                }
            }
            XCTAssertTrue(
                sawDisplay, "\(spec.width)x\(spec.height) \(spec.codec) 应报 cornerMasks=1 且 safeArea=0")

            let sawSetup = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.setup" && $0["features"] == spec.expectedFeatures
                }
            }
            XCTAssertTrue(
                sawSetup,
                "\(spec.width)x\(spec.height) \(spec.codec) SETUP features 应为 \(spec.expectedFeatures)")

            await phone.close()
            await source.stop()
        }
    }

    /// `CastSettings(cornerMasks: true)` 经 `CastController` → `SizedSource` → `useDisplay`
    /// → `CarPlaySameDeviceSource` → `CarPlayLoopbackSource` 全链路闭环。
    func testControllerCornerMasksSettingFlowsEndToEndToInfoAndSetup() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-ctrl-corner-masks".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-CtrlCorners",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let sink = IntegrationStubSink()
        let host = IntegrationIAP2Host(mode: .normal)
        let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
            CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: host,
                signer: IntegrationAuthSigner(),
                localAddress: "127.0.0.1",
                clock: clock,
                config: config,
                notes: notes)
        }
        let env = CastEnvironment(
            runtime: runtime,
            sinks: [sink],
            sources: [sourceOption],
            store: InMemoryKeyValueStore(),
            localAddresses: IntegrationLocalAddresses())
        let controller = CastController(env)
        await controller.updateSettings(CastSettings(cornerMasks: true))
        await controller.startDiscovery()
        let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
        XCTAssertTrue(foundRow)
        let firstRow = await controller.snapshot.receivers.rows.first
        let row = try XCTUnwrap(firstRow)
        await controller.cast(to: row)

        let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
        XCTAssertTrue(started)

        let sizeNote = notes.snapshot().last { $0.topic == "cast.interface.size" }
        XCTAssertEqual(sizeNote?["cornerMasks"], "1")

        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        try await phone.connect(
            env: runtime, host: "carplay-receiver",
            sps: SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080),
            pps: SyntheticH264.pps
        ) { _ in }
        let sawDisplay = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.display" && $0["cornerMasks"] == "1"
                    && $0["safeArea"] == "0"
            }
        }
        XCTAssertTrue(sawDisplay)
        let sawSetup = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.setup" && $0["features"] == "viewAreas,cornerMasks"
            }
        }
        XCTAssertTrue(sawSetup)
        await phone.close()
        await controller.stopCasting()
    }

    func testControllerInterfaceSizeFlowsViaUseDisplayAndRespectsExplicitOverride() async throws {
        // 1. 控制器通过 setInterfaceSize(.physicalWidth(millimeters: 318)) → SizedSource → useDisplay(_:) → CarPlayLoopbackSource。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            let accessory = CarPlayCrypto.generateEd25519()
            let controllerKey = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone-use-display-controller".utf8)
            let config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-UseDisplay",
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controllerKey.publicKey])
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let sink = IntegrationStubSink()
            let host = IntegrationIAP2Host(mode: .normal)
            let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
                CarPlaySameDeviceSource.liveIAP2(
                    identityStore: IntegrationIdentityStore(),
                    transport: host,
                    signer: IntegrationAuthSigner(),
                    localAddress: "127.0.0.1",
                    clock: clock,
                    config: config,
                    notes: notes)
            }
            let env = CastEnvironment(
                runtime: runtime,
                sinks: [sink],
                sources: [sourceOption],
                store: InMemoryKeyValueStore(),
                localAddresses: IntegrationLocalAddresses())
            let controller = CastController(env)
            await controller.startDiscovery()
            let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
            XCTAssertTrue(foundRow)
            let firstRow = await controller.snapshot.receivers.rows.first
            let row = try XCTUnwrap(firstRow)
            await controller.setInterfaceSize(.physicalWidth(millimeters: 361.6), for: row.peer)
            await controller.cast(to: row)

            let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
            XCTAssertTrue(started)
            let startedNote = notes.snapshot().last { $0.topic == "carplay.same_device.started" }
            // 直接填的 361.6 在算法那一层取成整数 362 再交（手机只认整数毫米，带小数的会被截断）。
            XCTAssertEqual(startedNote?["widthMM"], "362", "控制器经 useDisplay 传入的毫米（361.6 取整成 362）应生效")

            let phone = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
            try await phone.connect(
                env: runtime, host: "carplay-receiver",
                sps: SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080),
                pps: SyntheticH264.pps
            ) { _ in }
            let sawDisplay = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.display" && $0["widthMM"] == "362"
                        && $0["askedMM"] == nil
                }
            }
            XCTAssertTrue(
                sawDisplay,
                "接收端 /info 报的是整数 362（手机只认整数毫米）；取整在算法那一层就做了，到接收端时已经是整数，不另记要的是多少"
            )
            await phone.close()
            await controller.stopCasting()
        }

        // 2. 显式配置（如调试参数 -CastLinkPhysicalWidthMM 241.2 / Height 135.7 / CornerMasks）
        // 优先于控制器的 useDisplay(318, 112)。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            let config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-DebugOverride",
                widthPhysicalMM: 241.2,
                heightPhysicalMM: 135.7,
                cornerMasks: true)
            let source = CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: IntegrationIAP2Host(mode: .normal),
                signer: IntegrationAuthSigner(),
                localAddress: "127.0.0.1",
                clock: clock,
                config: config,
                notes: notes)
            source.useDisplay(SourceDisplay(physicalWidthMM: 318, physicalHeightMM: 112))
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            _ = try await source.start(prefer: .hd1080p30, env: runtime)
            let startedNote = notes.snapshot().last { $0.topic == "carplay.same_device.started" }
            XCTAssertEqual(startedNote?["widthMM"], "241.2", "显式调试覆盖应高于控制器 useDisplay")
            XCTAssertEqual(startedNote?["heightMM"], "135.7")
            await source.stop()
        }
    }

    func testHighResNegotiatesH264Level51While1080pStaysBaselineAndHEVCNegotiatesHevcPair()
        async throws
    {
        struct CaseSpec {
            let width: Int
            let height: Int
            let codec: VideoCodec
            let expectedFeatures: String
        }
        let cases: [CaseSpec] = [
            CaseSpec(width: 1920, height: 1080, codec: .h264, expectedFeatures: "viewAreas"),
            CaseSpec(
                width: 2560, height: 1440, codec: .h264, expectedFeatures: "viewAreas,h.264Level5.1"),
            CaseSpec(
                width: 3840, height: 2160, codec: .h264, expectedFeatures: "viewAreas,h.264Level5.1"),
            CaseSpec(width: 2560, height: 1440, codec: .h265, expectedFeatures: "hevc,viewAreas"),
        ]
        for spec in cases {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            let accessory = CarPlayCrypto.generateEd25519()
            let controllerKey = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone-highres-\(spec.width)x\(spec.height)-\(spec.codec)".utf8)
            let config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-HighRes",
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controllerKey.publicKey])
            let source = CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: IntegrationIAP2Host(mode: .normal),
                signer: IntegrationAuthSigner(),
                localAddress: "127.0.0.1",
                clock: clock,
                config: config,
                notes: notes)
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            _ = try await source.start(
                prefer: NegotiatedFormat(
                    width: spec.width, height: spec.height, fps: 60, videoCodec: spec.codec,
                    hasAudio: true),
                env: runtime)

            let phone = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
            try await phone.connect(
                env: runtime, host: "carplay-receiver",
                sps: SyntheticH264.sps(displayWidth: spec.width, displayHeight: spec.height),
                pps: SyntheticH264.pps
            ) { _ in }

            let sawDisplay = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.display"
                        && $0["pixels"] == "\(spec.width)x\(spec.height)"
                }
            }
            XCTAssertTrue(sawDisplay, "\(spec.width)x\(spec.height) \(spec.codec) 应原样写入 /info")

            let sawFeatures = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.setup" && $0["features"] == spec.expectedFeatures
                }
            }
            XCTAssertTrue(
                sawFeatures,
                "\(spec.width)x\(spec.height) \(spec.codec) 预期 SETUP features=\(spec.expectedFeatures)")

            await phone.close()
            await source.stop()
        }
    }

    // MARK: - start 抛错端到端接缝

    func testStartFailureIdentityMissingReachesControllerAndCopy() async throws {
        let outcome = try await runStartFailure { _ in
            CarPlaySameDeviceSource(identityStore: MissingIdentityStore())
        }
        XCTAssertEqual(outcome.failure.stage, .media)
        XCTAssertEqual(outcome.failure.reason, .identityMissing)
        XCTAssertTrue(outcome.failure.reason.meansCastNeverStarted)
        XCTAssertEqual(outcome.castEnd?["reason"], "identityMissing")
        XCTAssertTrue(
            CastCopy.chineseSimplified.reasonSuggestion(outcome.failure.reason).contains("证书"))
    }

    func testStartFailureNoLocalNetworkReachesControllerAndCopy() async throws {
        let outcome = try await runStartFailure { _ in
            CarPlaySameDeviceSource(
                identityStore: IntegrationIdentityStore(),
                activator: UnavailableActivator(reason: "no_local_ipv4"))
        }
        XCTAssertEqual(outcome.failure.stage, .media)
        XCTAssertEqual(outcome.failure.reason, .phoneHasNoLocalNetwork)
        XCTAssertTrue(outcome.failure.reason.meansCastNeverStarted)
        XCTAssertEqual(outcome.castEnd?["reason"], "phoneHasNoLocalNetwork")
        let copy = CastCopy.chineseSimplified
        XCTAssertTrue(copy.reasonMessage(outcome.failure.reason).contains("Wi"))
        XCTAssertFalse(copy.reasonSuggestion(outcome.failure.reason).contains("证书"))
    }

    func testStartFailureActivationBridgeCodesReachController() async throws {
        let alreadyStarted = try await runStartFailure { env in
            CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: StartFailingIAP2Transport(code: "already_started"),
                signer: IntegrationAuthSigner(),
                localAddress: "192.168.43.2",
                clock: env.clock,
                notes: env.notes)
        }
        XCTAssertEqual(alreadyStarted.failure.stage, .media)
        XCTAssertEqual(alreadyStarted.failure.reason, .accessoryLinkNotOpened)
        XCTAssertEqual(alreadyStarted.castEnd?["reason"], "accessoryLinkNotOpened")

        for code in ["connection_refused", "endpoint_refused", "unavailable", "exception"] {
            let outcome = try await runStartFailure { env in
                CarPlaySameDeviceSource.liveIAP2(
                    identityStore: IntegrationIdentityStore(),
                    transport: StartFailingIAP2Transport(code: code),
                    signer: IntegrationAuthSigner(),
                    localAddress: "192.168.43.2",
                    clock: env.clock,
                    notes: env.notes)
            }
            XCTAssertEqual(outcome.failure.stage, .media, "code=\(code)")
            XCTAssertEqual(outcome.failure.reason, .contentDidNotStart, "code=\(code)")
            XCTAssertEqual(outcome.castEnd?["reason"], "contentDidNotStart", "code=\(code)")
            XCTAssertFalse(
                CastCopy.chineseSimplified.reasonSuggestion(outcome.failure.reason).contains("证书"),
                "code=\(code) 不应指向证书")
        }
    }

    func testStartFailureLoopbackTransportErrorDoesNotMisreportCarUnreachable() async throws {
        for transportError in [TransportError.refused, TransportError.addressInUse] {
            let outcome = try await runStartFailure(
                fabric: IntegrationFailingListenFabric(error: transportError)
            ) { env in
                CarPlaySameDeviceSource.liveIAP2(
                    identityStore: IntegrationIdentityStore(),
                    transport: IntegrationIAP2Host(mode: .normal),
                    signer: IntegrationAuthSigner(),
                    localAddress: "192.168.43.2",
                    clock: env.clock,
                    notes: env.notes)
            }
            XCTAssertEqual(outcome.failure.stage, .media, "error=\(transportError)")
            XCTAssertEqual(outcome.failure.reason, .contentDidNotStart, "error=\(transportError)")
            XCTAssertNotEqual(outcome.failure.reason, .receiverUnreachable)
            XCTAssertNotEqual(outcome.failure.reason, .localPortInUse)
            XCTAssertEqual(outcome.castEnd?["reason"], "contentDidNotStart")
            XCTAssertFalse(
                CastCopy.chineseSimplified.reasonMessage(outcome.failure.reason).contains("车机"),
                "本机监听口开不起来绝不能报成车机连不上")
        }
    }

    // MARK: - Helpers

    private struct StartFailureOutcome {
        let failure: CastFailure
        let castEnd: DiagnosticNote?
    }

    private func runStartFailure(
        fabric: any TransportFabric = InMemoryFabric(),
        makeSource: @escaping @Sendable (RuntimeEnv) -> CarPlaySameDeviceSource
    ) async throws -> StartFailureOutcome {
        let clock = VirtualClock()
        let notes = IntegrationNoteRecorder()
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let sink = IntegrationStubSink()
        let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
            makeSource(runtime)
        }
        let env = CastEnvironment(
            runtime: runtime,
            sinks: [sink],
            sources: [sourceOption],
            store: InMemoryKeyValueStore(),
            localAddresses: IntegrationLocalAddresses())
        let controller = CastController(env)
        await controller.startDiscovery()
        let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
        XCTAssertTrue(foundRow, "控制器应发现集成测试车机")
        let rowOpt = await controller.snapshot.receivers.rows.first
        let row = try XCTUnwrap(rowOpt)
        await controller.cast(to: row)

        let ended = await waitUntil {
            let snap = await controller.snapshot
            return snap.session == nil && snap.lastEnding != nil
        }
        XCTAssertTrue(ended, "start() 抛错后控制器应收场")
        let snapshot = await controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastEnding?.failure)
        let castEnd = notes.snapshot().last { $0.topic == "cast.end" }
        return StartFailureOutcome(failure: failure, castEnd: castEnd)
    }

    private struct Rig {
        let clock: VirtualClock
        let fabric: InMemoryFabric
        let notes: IntegrationNoteRecorder
        let host: IntegrationIAP2Host
        let config: CarPlaySameDeviceConfig
        let controller: CastController
    }

    func testWiFiNameMismatchRejoinTimeoutAndHotspotReachControllerWithoutWaitingForLink()
        async throws
    {
        // 1. 名称错位：发带 Wi‑Fi 的 0x4301 后 300 ms en0 掉空、8 s 仍未回来 → 控制器收到
        // wifiNameMismatch、cast.end reason=wifiNameMismatch，且全程不闪回 isReconnectingWiFi=false。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            let config = CarPlaySameDeviceConfig(deviceName: "CastLink-Mismatch")
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let sink = IntegrationStubSink()
            let host = IntegrationIAP2Host(mode: .normal)
            let wifiIP = IntegrationValueBox<String?>("192.168.43.2")
            let wifi = try IAP2WiFiParameters(ssid: "Home-5G", password: "secret123", channel: 36)
            let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
                CarPlaySameDeviceSource.liveIAP2(
                    identityStore: IntegrationIdentityStore(),
                    transport: host,
                    signer: IntegrationAuthSigner(),
                    localAddress: "127.0.0.1",
                    wifi: wifi,
                    clock: clock,
                    timings: IAP2SameDeviceActivator.Timings(
                        synDelay: .milliseconds(100),
                        reassociateAfter: .milliseconds(2500),
                        reassociatePollInterval: .milliseconds(100),
                        wifiMismatchWindow: .milliseconds(1500),
                        wifiMismatchConfirmDelay: .seconds(8)),
                    currentWiFiAddress: { wifiIP.get() },
                    config: config,
                    notes: notes)
            }
            let env = CastEnvironment(
                runtime: runtime, sinks: [sink], sources: [sourceOption],
                store: InMemoryKeyValueStore(), localAddresses: IntegrationLocalAddresses())
            let controller = CastController(env)
            await controller.startDiscovery()
            let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
            XCTAssertTrue(foundRow)
            let rowOpt = await controller.snapshot.receivers.rows.first
            let row = try XCTUnwrap(rowOpt)
            await controller.cast(to: row)
            let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
            XCTAssertTrue(started)

            clock.advance(by: .milliseconds(100))
            let requested = await waitUntil { await host.hasStartSession() }
            XCTAssertTrue(requested)

            let preDrop = await advanceScheduledSteps(
                2, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(preDrop)
            let beforeMismatch = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))

            let sawBusy = await waitUntil {
                await controller.snapshot.session?.sourceActivity.isReconnectingWiFi == true
            }
            XCTAssertTrue(sawBusy, "en0 掉空后控制器快照应立即看到 isReconnectingWiFi=true")
            let mismatchTimerArmed = await waitForNewTimer(
                .seconds(8), on: clock, after: beforeMismatch)
            XCTAssertTrue(mismatchTimerArmed)

            clock.advance(by: .seconds(8))
            let ended = await waitUntil { await controller.snapshot.session == nil }
            XCTAssertTrue(ended, "满 8 秒宽限窗后控制器应直接收场")
            let mismatchFailure = await controller.snapshot.lastEnding?.failure
            let failure = try XCTUnwrap(mismatchFailure)
            XCTAssertEqual(failure.reason, .wifiNameMismatch)
            let castEnd = notes.snapshot().last { $0.topic == "cast.end" }
            XCTAssertEqual(castEnd?["reason"], "wifiNameMismatch")
        }

        // 2. 名称对、密码空 → 自动重关联步 B 后 en0 持续 15 s 未回 → 控制器收到
        // wifiCredentialsFailed、cast.end reason=wifiCredentialsFailed。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            let config = CarPlaySameDeviceConfig(deviceName: "CastLink-RejoinFail")
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let sink = IntegrationStubSink()
            let host = IntegrationIAP2Host(mode: .normal)
            let wifiIP = IntegrationValueBox<String?>("192.168.43.2")
            let openWiFi = try IAP2WiFiParameters(ssid: "Car-AP", password: "", channel: 36)
            let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
                CarPlaySameDeviceSource.liveIAP2(
                    identityStore: IntegrationIdentityStore(),
                    transport: host,
                    signer: IntegrationAuthSigner(),
                    localAddress: "127.0.0.1",
                    wifi: openWiFi,
                    clock: clock,
                    timings: IAP2SameDeviceActivator.Timings(
                        synDelay: .milliseconds(100),
                        reassociateAfter: .milliseconds(500),
                        reassociatePreDisassociateDelay: .milliseconds(200),
                        reassociateWaitTimeout: .seconds(1),
                        reassociatePollInterval: .milliseconds(100),
                        reassociateSettleTimeout: .seconds(5),
                        reassociateRejoinTimeout: .seconds(15)),
                    currentWiFiAddress: { wifiIP.get() },
                    config: config,
                    notes: notes)
            }
            let env = CastEnvironment(
                runtime: runtime, sinks: [sink], sources: [sourceOption],
                store: InMemoryKeyValueStore(), localAddresses: IntegrationLocalAddresses())
            let controller = CastController(env)
            await controller.startDiscovery()
            let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
            XCTAssertTrue(foundRow)
            let rowOpt = await controller.snapshot.receivers.rows.first
            let row = try XCTUnwrap(rowOpt)
            await controller.cast(to: row)
            let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
            XCTAssertTrue(started)

            clock.advance(by: .milliseconds(100))
            let requested = await waitUntil { await host.hasStartSession() }
            XCTAssertTrue(requested)

            let beforePre = clock.scheduledCount
            let watched5 = await advanceScheduledSteps(5, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched5)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let discPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisc)
            XCTAssertTrue(discPoll)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))

            let sawRejoin = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
                }
            }
            XCTAssertTrue(sawRejoin)
            let rejoinTimerArmed = await waitForNewTimer(
                .seconds(15), on: clock, after: beforeRejoin)
            XCTAssertTrue(rejoinTimerArmed)

            clock.advance(by: .seconds(15))
            let ended = await waitUntil { await controller.snapshot.session == nil }
            XCTAssertTrue(ended, "步 B 后 15 秒 en0 仍未回来控制器应直接收场")
            let rejoinFailure = await controller.snapshot.lastEnding?.failure
            let failure = try XCTUnwrap(rejoinFailure)
            XCTAssertEqual(failure.reason, .wifiCredentialsFailed)
            let castEnd = notes.snapshot().last { $0.topic == "cast.end" }
            XCTAssertEqual(castEnd?["reason"], "wifiCredentialsFailed")
        }

        // 3. 个人热点模式（wifi=0 address=hotspot）超时 → phoneDidNotConnectOnHotspot。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            var mutableConfig = CarPlaySameDeviceConfig(deviceName: "CastLink-Hotspot")
            mutableConfig.usesPersonalHotspot = true
            let config = mutableConfig
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let sink = IntegrationStubSink()
            let host = IntegrationIAP2Host(mode: .normal)
            let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
                CarPlaySameDeviceSource.liveIAP2(
                    identityStore: IntegrationIdentityStore(),
                    transport: host,
                    signer: IntegrationAuthSigner(),
                    localAddress: "172.20.10.1",
                    wifi: nil,
                    clock: clock,
                    config: config,
                    notes: notes)
            }
            let env = CastEnvironment(
                runtime: runtime, sinks: [sink], sources: [sourceOption],
                store: InMemoryKeyValueStore(), localAddresses: IntegrationLocalAddresses())
            let controller = CastController(env)
            await controller.startDiscovery()
            let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
            XCTAssertTrue(foundRow)
            let rowOpt = await controller.snapshot.receivers.rows.first
            let row = try XCTUnwrap(rowOpt)
            await controller.cast(to: row)
            let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
            XCTAssertTrue(started)

            clock.advance(by: .milliseconds(100))
            let requested = await waitUntil { await host.hasStartSession() }
            XCTAssertTrue(requested)

            clock.advance(by: .seconds(45))
            let ended = await waitUntil { await controller.snapshot.session == nil }
            XCTAssertTrue(ended)
            let hotspotFailure = await controller.snapshot.lastEnding?.failure
            let failure = try XCTUnwrap(hotspotFailure)
            XCTAssertEqual(failure.reason, .phoneDidNotConnectOnHotspot)
            let castEnd = notes.snapshot().last { $0.topic == "cast.end" }
            XCTAssertEqual(castEnd?["reason"], "phoneDidNotConnectOnHotspot")
        }
    }

    private func startCast(host: IntegrationIAP2Host) async throws -> Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let config = CarPlaySameDeviceConfig(deviceName: "CastLink-Integration")
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let sink = IntegrationStubSink()
        let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
            CarPlaySameDeviceSource.liveIAP2(
                identityStore: IntegrationIdentityStore(),
                transport: host,
                signer: IntegrationAuthSigner(),
                localAddress: "192.168.43.2",
                wifi: nil,
                clock: clock,
                config: config,
                notes: notes)
        }
        let env = CastEnvironment(
            runtime: runtime,
            sinks: [sink],
            sources: [sourceOption],
            store: InMemoryKeyValueStore(),
            localAddresses: IntegrationLocalAddresses())
        let controller = CastController(env)
        await controller.startDiscovery()
        let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
        XCTAssertTrue(foundRow, "控制器应发现集成测试车机")
        let rowOpt = await controller.snapshot.receivers.rows.first
        let row = try XCTUnwrap(rowOpt)
        await controller.cast(to: row)

        let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
        XCTAssertTrue(started, "控制器应成功启动同机内容源")
        return Rig(
            clock: clock, fabric: fabric, notes: notes, host: host, config: config, controller: controller)
    }

    private static func rigStarted(
        controller: CastController, notes: IntegrationNoteRecorder
    ) async -> Bool {
        if notes.snapshot().contains(where: { $0.topic == "carplay.same_device.started" }) {
            return true
        }
        return await controller.snapshot.session == nil
    }

    /// 熄火下车时本机 Wi‑Fi 断开，内容源 30 秒重连时限在断网期间暂停，
    /// 1) 短停断网 60 秒后网和车机都回来 → 接着投出新画面、无失败；
    /// 2) 断网一直不回 → 不在 38 秒误报 phoneDidNotReturn 红字失败，而是撑到控制器 2 分钟正常收场（.receiverDidNotReturn）。
    func testOffboardingOffline60sRecoversAndOffline120sEndsCleanlyAsReceiverDidNotReturn() async throws {
        // 场景 A：断网 60 秒后网和车机都回来 → 接着投、无失败。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            let link = IntegrationConnectivityMonitor(initial: .up)
            let wifiIP = IntegrationValueBox<String?>("192.168.43.230")
            let accessory = CarPlayCrypto.generateEd25519()
            let controllerKey = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone-offboard-recover".utf8)
            let config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-OffboardA",
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controllerKey.publicKey])
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric,
                connectivity: link, notes: notes)
            let sink = IntegrationStubSink()
            let host = IntegrationIAP2Host(mode: .normal)
            let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
                CarPlaySameDeviceSource.liveIAP2(
                    identityStore: IntegrationIdentityStore(),
                    transport: host,
                    signer: IntegrationAuthSigner(),
                    localAddress: "127.0.0.1",
                    clock: clock,
                    timings: IAP2SameDeviceActivator.Timings(
                        synDelay: .milliseconds(100),
                        reassociateAfter: nil,
                        controlLostDebounce: .seconds(1),
                        controlReconnectTimeout: .seconds(30),
                        reconnectReassociateDelay: nil),
                    currentWiFiAddress: { wifiIP.get() },
                    currentLocalAddress: { wifiIP.get() ?? "127.0.0.1" },
                    config: config,
                    notes: notes)
            }
            let env = CastEnvironment(
                runtime: runtime, sinks: [sink], sources: [sourceOption],
                store: InMemoryKeyValueStore(), localAddresses: IntegrationLocalAddresses())
            let controller = CastController(env)
            await controller.startDiscovery()
            let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
            XCTAssertTrue(foundRow)
            let rowOpt = await controller.snapshot.receivers.rows.first
            let row = try XCTUnwrap(rowOpt)
            await controller.cast(to: row)
            let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
            XCTAssertTrue(started)
            clock.advance(by: .milliseconds(100))
            let requested = await waitUntil { await host.hasStartSession() }
            XCTAssertTrue(requested)

            let phone1 = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
            let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080)
            let pps = SyntheticH264.pps
            let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])
            try await phone1.connect(env: runtime, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
            try await phone1.send(idr)
            let sawFirst = await waitUntil {
                notes.snapshot().contains { $0.topic == "cast.picture.first" }
            }
            XCTAssertTrue(sawFirst)
            let framesBeforeDrop = sink.videoFrameCount()

            // 模拟短停熄火：车机断电 + 本机 Wi‑Fi 消失 + 手机断开 CarPlay。
            let beforeDebounce = clock.scheduledCount
            wifiIP.set(nil)
            link.set(.down)
            sink.dropCurrentSession()
            await phone1.close()

            let sawReconnect = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.receiver.control" && $0["event"] == "ended" }
            }
            XCTAssertTrue(sawReconnect)
            let debounceArmed = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce)
            XCTAssertTrue(debounceArmed)
            clock.advance(by: .seconds(1))
            let sawRecallStarted = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.iap2.reconnect_started" }
            }
            XCTAssertTrue(sawRecallStarted)

            // 推进 60 秒断网等待：会话仍存活（未在 38 秒被 phoneDidNotReturn 终结）。
            let offline60 = await advanceScheduledSteps(
                60, of: .seconds(1), on: clock, waitAfterLast: true)
            XCTAssertTrue(offline60)
            let stillActiveAt60s = await controller.snapshot.session != nil
            XCTAssertTrue(stillActiveAt60s, "熄火断网 60 秒内会话应保持等待，不得被 30 秒时限抢先判失败")
            XCTAssertFalse(
                notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" })

            // 第 60 秒重新点火：网和车机都回来，手机重连并送新画面 → 接着投！
            wifiIP.set("192.168.43.230")
            link.set(.up)
            clock.advance(by: .seconds(1))
            let phone2 = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 2)
            try await phone2.connect(env: runtime, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
            // 先等编排器把第二条宿会话连上并调用 nextSessionIsReady（controller 切回 .streaming），
            // 再送唯一一帧 IDR，避免高负载下在两条会话间隙被 feed.discardUntilNextSession 丢掉。
            let reconnectedSink = await waitUntil {
                guard sink.connectCount() >= 2 else { return false }
                if case .streaming? = await controller.snapshot.session?.phase { return true }
                return false
            }
            XCTAssertTrue(reconnectedSink, "网回后编排器应重连第二条宿会话")
            try await phone2.send(idr)
            let resumedFrames = await waitUntil { sink.videoFrameCount() > framesBeforeDrop }
            XCTAssertTrue(resumedFrames, "断网 60 秒后网和车机回来应自动接着投并收到新视频帧")
            let endingDuringActive = await controller.snapshot.lastEnding
            XCTAssertNil(endingDuringActive)

            await controller.stopCasting()
            await phone2.close()
        }

        // 场景 B：熄火断网一直不回 → 撑到控制器 2 分钟正常收场（.receiverDidNotReturn，非失败）。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = IntegrationNoteRecorder()
            let link = IntegrationConnectivityMonitor(initial: .up)
            let wifiIP = IntegrationValueBox<String?>("192.168.43.230")
            let accessory = CarPlayCrypto.generateEd25519()
            let controllerKey = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone-offboard-timeout".utf8)
            let config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-OffboardB",
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controllerKey.publicKey])
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric,
                connectivity: link, notes: notes)
            let sink = IntegrationStubSink()
            let host = IntegrationIAP2Host(mode: .normal)
            let sourceOption = SourceOption(id: SourceID("carplay.same-device")) {
                CarPlaySameDeviceSource.liveIAP2(
                    identityStore: IntegrationIdentityStore(),
                    transport: host,
                    signer: IntegrationAuthSigner(),
                    localAddress: "127.0.0.1",
                    clock: clock,
                    timings: IAP2SameDeviceActivator.Timings(
                        synDelay: .milliseconds(100),
                        reassociateAfter: nil,
                        controlLostDebounce: .seconds(1),
                        controlReconnectTimeout: .seconds(30),
                        reconnectReassociateDelay: nil),
                    currentWiFiAddress: { wifiIP.get() },
                    currentLocalAddress: { wifiIP.get() ?? "127.0.0.1" },
                    config: config,
                    notes: notes)
            }
            let env = CastEnvironment(
                runtime: runtime, sinks: [sink], sources: [sourceOption],
                store: InMemoryKeyValueStore(), localAddresses: IntegrationLocalAddresses())
            let controller = CastController(env)
            await controller.startDiscovery()
            let foundRow = await waitUntil { await !controller.snapshot.receivers.rows.isEmpty }
            XCTAssertTrue(foundRow)
            let rowOpt = await controller.snapshot.receivers.rows.first
            let row = try XCTUnwrap(rowOpt)
            await controller.cast(to: row)
            let started = await waitUntil { await Self.rigStarted(controller: controller, notes: notes) }
            XCTAssertTrue(started)
            clock.advance(by: .milliseconds(100))
            let requested = await waitUntil { await host.hasStartSession() }
            XCTAssertTrue(requested)

            let phone = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
            let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080)
            let pps = SyntheticH264.pps
            let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])
            try await phone.connect(env: runtime, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
            try await phone.send(idr)
            let sawFirst = await waitUntil {
                notes.snapshot().contains { $0.topic == "cast.picture.first" }
            }
            XCTAssertTrue(sawFirst)

            // 模拟下车熄火且一直不回：车机断电 + 本机 Wi‑Fi 消失 + 手机断开 CarPlay。
            wifiIP.set(nil)
            link.set(.down)
            sink.dropCurrentSession()
            await phone.close()
            let sawClosed = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.receiver.control" && $0["event"] == "ended" }
            }
            XCTAssertTrue(sawClosed)

            // 逐秒推进满 120 秒（期间 38 秒不得早死），到 2 分钟控制器正常收场。
            for second in 1...125 {
                if await controller.snapshot.session == nil { break }
                if second == 45 {
                    let stillAlive = await controller.snapshot.session != nil
                    XCTAssertTrue(stillAlive, "第 45 秒仍应在等车机，不得在 38 秒被内容源 30 秒时限抢杀")
                }
                clock.advance(by: .seconds(1))
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            let ended = await waitUntil { await controller.snapshot.session == nil }
            XCTAssertTrue(ended, "断网满 2 分钟应由控制器正常收场")
            let ending = await controller.snapshot.lastEnding
            XCTAssertEqual(ending?.cause, .receiverDidNotReturn, "下车断网一直不回应归为正常收场 .receiverDidNotReturn")
            XCTAssertNil(ending?.failure, "正常收场不得弹出失败卡片")
        }
    }

    /// `_carplay-ctrl._tcp` 诊断浏览在出首帧画面后立即取消，
    /// 避免稳态投屏期间长驻 mDNS 浏览；断连重请时按需重启，重连恢复后再取消。
    func testControlServiceBrowserStopsAfterFirstPictureAndRestartsOnReconnect() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = IntegrationNoteRecorder()
        let browser = IntegrationTrackingBrowser()
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-browser-stop".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-BrowserStop",
            advertisesAirPlayService: false,
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceBrowser: browser, notes: notes)
        let host = IntegrationIAP2Host(mode: .normal)
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: IntegrationIdentityStore(),
            transport: host,
            signer: IntegrationAuthSigner(),
            localAddress: "127.0.0.1",
            clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                controlLostDebounce: .seconds(1),
                controlReconnectTimeout: .seconds(30)),
            config: config,
            notes: notes)
        let frames = try await source.start(prefer: .hd1080p30, env: runtime)
        let drainTask = Task {
            for await _ in frames {}
        }

        let browseStarted = await waitUntil { browser.activeCount() == 1 && browser.startCount() == 1 }
        XCTAssertTrue(browseStarted, "启动阶段应开启 _carplay-ctrl._tcp 诊断浏览")

        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.hasStartSession() }
        XCTAssertTrue(requested)

        // 1. 手机接入并出首帧 → 浏览必须立即取消。
        let phone1 = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080)
        let pps = SyntheticH264.pps
        let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])
        try await phone1.connect(env: runtime, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone1.send(idr)
        let browseStopped = await waitUntil { browser.activeCount() == 0 }
        XCTAssertTrue(browseStopped, "出画后必须取消 _carplay-ctrl._tcp 浏览")

        // 2. 控制连接断开进入重请（isRecallingPhone=true）→ 按需重启浏览。
        let beforeDebounce = clock.scheduledCount
        await phone1.close()
        let sawEnded = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.receiver.control" && $0["event"] == "ended" }
        }
        XCTAssertTrue(sawEnded)
        let debounceArmed = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce)
        XCTAssertTrue(debounceArmed)
        clock.advance(by: .seconds(1))
        let browseRestarted = await waitUntil { browser.activeCount() == 1 && browser.startCount() == 2 }
        XCTAssertTrue(browseRestarted, "断连重请时应重新开启诊断浏览")

        // 3. 手机重连恢复 → 浏览再次取消。
        let phone2 = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 2)
        try await phone2.connect(env: runtime, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone2.send(idr)
        let browseStoppedAgain = await waitUntil { browser.activeCount() == 0 }
        XCTAssertTrue(browseStoppedAgain, "重连恢复后应再次取消诊断浏览")

        await source.stop()
        await phone2.close()
        drainTask.cancel()
        XCTAssertEqual(browser.activeCount(), 0)
        // stop 后即便同一 source 再次起新会话，旧会话残留的重启浏览任务也不得串台多起浏览。
        let frames2 = try await source.start(prefer: .hd1080p30, env: runtime)
        let drain2 = Task { for await _ in frames2 {} }
        let startedSecond = await waitUntil { browser.activeCount() == 1 && browser.startCount() == 3 }
        XCTAssertTrue(startedSecond)
        await source.stop()
        drain2.cancel()
        XCTAssertEqual(browser.activeCount(), 0)
    }

    /// 改用 `VirtualClock.advance(by:thenAwaitTimer:)` 按同一只定时器的 `ordinal > mark && remaining == step` 判新挂表。
    private func advanceScheduledSteps(
        _ count: Int, of step: TimeSpan, on clock: VirtualClock,
        waitAfterLast: Bool = false
    ) async -> Bool {
        for index in 0..<count {
            if index == 0 {
                guard await clock.newTimer(since: 0, lasting: step) else {
                    return false
                }
            }
            if index + 1 < count || waitAfterLast {
                guard await clock.advance(by: step, thenAwaitTimer: step) else {
                    return false
                }
            } else {
                clock.advance(by: step)
            }
        }
        return true
    }

    private func waitForNewTimer(
        _ delay: TimeSpan, on clock: VirtualClock, after before: Int
    ) async -> Bool {
        await clock.newTimer(since: before, lasting: delay)
    }

    private func waitUntil(
        attempts: Int = 300, condition: @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }
}

private final class IntegrationNoteRecorder: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DiagnosticNote] = []
    func record(_ note: DiagnosticNote) { lock.withLock { items.append(note) } }
    func snapshot() -> [DiagnosticNote] { lock.withLock { items } }
}

private final class IntegrationFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

private final class IntegrationValueBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ initial: T) { self.value = initial }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
}

private final class IntegrationActivityRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SourceActivity] = []
    func append(_ activity: SourceActivity) { lock.withLock { items.append(activity) } }
    func snapshot() -> [SourceActivity] { lock.withLock { items } }
}

private struct IntegrationIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private struct IntegrationAuthSigner: CarPlayAuthSigner {
    func certificateChain() throws -> Data { Data([0xDE, 0xAD, 0xBE, 0xEF]) }
    func sign(challenge: Data) throws -> Data { Data([0x53, 0x49, 0x47]) + challenge }
}

private struct IntegrationLocalAddresses: LocalAddressProvider {
    func currentAddresses() -> [LocalAddress] {
        [LocalAddress(interfaceName: "en0", address: "192.168.43.2", prefixLength: 24)]
    }
}

private struct StartFailingIAP2Transport: IAP2ByteTransport {
    struct CodedError: IAP2TransportErrorCoded {
        let diagnosticCode: String
    }

    let code: String

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        throw CodedError(diagnosticCode: code)
    }

    func send(_ data: Data) async throws {}
    func stop() async {}
}

private struct IntegrationFailingListenFabric: TransportFabric {
    let error: any Error

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        throw TransportError.refused
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        throw error
    }
}

private final class IntegrationConnectivityMonitor: ConnectivityMonitor, @unchecked Sendable {
    private let hub: ConnectivityBroadcast

    init(initial: LinkConnectivity) {
        self.hub = ConnectivityBroadcast(initial: initial)
    }

    var events: AsyncStream<LinkConnectivity> { hub.subscribe() }
    func current() -> LinkConnectivity { hub.current ?? .down }
    func set(_ next: LinkConnectivity) { hub.send(next) }
}

private final class IntegrationTrackingBrowser: ServiceBrowser, @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0
    private var active = 0

    func startCount() -> Int { lock.withLock { starts } }
    func activeCount() -> Int { lock.withLock { active } }

    func browse(_ type: ServiceType) -> AsyncThrowingStream<ServiceEvent, any Error> {
        lock.withLock {
            starts += 1
            active += 1
        }
        return AsyncThrowingStream { cont in
            cont.onTermination = { [weak self] _ in
                self?.lock.withLock { self?.active -= 1 }
            }
        }
    }
}

private final class IntegrationStubSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("integration.stub")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, wantsAudio: false,
        sendsInput: false)
    let peer = DiscoveredPeer(id: "stub-1", name: "集成测试车机", sinkID: SinkID("integration.stub"))
    private let lock = NSLock()
    private var videoFrames = 0
    private var connects = 0
    private var activeSession: IntegrationStubSession?

    func videoFrameCount() -> Int { lock.withLock { videoFrames } }
    func connectCount() -> Int { lock.withLock { connects } }

    func dropCurrentSession() {
        let current = lock.withLock { activeSession }
        current?.drop()
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let p = peer
        return AsyncStream { cont in
            cont.yield(p)
            cont.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = IntegrationStubSession { [weak self] frame in
            if case .video = frame {
                self?.lock.withLock { self?.videoFrames += 1 }
            }
        }
        lock.withLock {
            connects += 1
            activeSession = session
        }
        return session
    }
}

private final class IntegrationStubSession: SinkSession, @unchecked Sendable {
    let negotiated = NegotiatedFormat.hd1080p30
    let inputEvents: AsyncStream<InputEvent>
    private let cont: AsyncStream<InputEvent>.Continuation
    private let onFrame: @Sendable (MediaFrame) -> Void
    private let dropped = OneShotSignal()
    private let lock = NSLock()
    private var isDropped = false

    init(onFrame: @escaping @Sendable (MediaFrame) -> Void = { _ in }) {
        var c: AsyncStream<InputEvent>.Continuation!
        inputEvents = AsyncStream { c = $0 }
        cont = c
        self.onFrame = onFrame
    }

    func drop() {
        lock.withLock { isDropped = true }
        dropped.fire()
    }

    func send(_ frame: MediaFrame) async throws {
        if lock.withLock({ isDropped }) { throw TransportError.closed }
        onFrame(frame)
    }

    func closed() async {
        _ = await dropped.wait()
    }

    func teardown() async {
        dropped.fire()
        cont.finish()
    }
}

private actor IntegrationIAP2Host: IAP2ByteTransport {
    enum Mode: Sendable {
        case normal
        case stallAfterIdentified
        case silentNoLink
        case rejectAuth
    }

    private let mode: Mode
    private var decoder = IAP2LinkDecoder()
    private var continuation: AsyncStream<Data>.Continuation?
    private var hostSeq: UInt8 = 1
    private var startSessionSeen = false
    private var startSessionCountValue = 0

    init(mode: Mode) {
        self.mode = mode
    }

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        let (stream, cont) = AsyncStream<Data>.makeStream()
        continuation = cont
        return stream
    }

    func send(_ data: Data) async throws {
        if mode == .silentNoLink { return }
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
                        if mode == .rejectAuth {
                            try sendHostMessage(
                                IAP2ControlMessage(id: IAP2AccessoryMessages.authenticationFailed))
                        } else {
                            try sendHostMessage(
                                IAP2ControlMessage(id: IAP2AccessoryMessages.authenticationSucceeded))
                            try sendHostMessage(
                                IAP2ControlMessage(id: IAP2AccessoryMessages.startIdentification))
                        }
                    case IAP2AccessoryMessages.identificationInformation:
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.identificationAccepted))
                        if mode == .normal {
                            let stateParam = try IAP2ControlParam(id: 0, value: Data([1])).encoded()
                            try sendHostMessage(
                                IAP2ControlMessage(
                                    id: IAP2AccessoryMessages.carPlayAvailable,
                                    parameters: [
                                        IAP2ControlParam(id: 0, value: stateParam),
                                        IAP2ControlParam(id: 1, value: stateParam),
                                    ]))
                        }
                    case IAP2AccessoryMessages.startCarPlaySession:
                        startSessionSeen = true
                        startSessionCountValue += 1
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

    func hasStartSession() -> Bool { startSessionSeen }
    func startSessionCount() -> Int { startSessionCountValue }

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
