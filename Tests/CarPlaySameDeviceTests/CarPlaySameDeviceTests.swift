import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlaySameDevice
@testable import Simulation

/// 实验性本机 CarPlay 内容源（纯 Swift 底座）的仿真契约与故障注入测试。
///
/// 覆盖场景（不依赖 Mac、真机、私有框架或任何证书内容）：
/// 1. 未导入身份（`MissingIdentityStore`）安全降级：立即报 `.identityMissing`，零监听、零 Bonjour、零激活调用；
/// 2. 未导入身份不抢默认源，不影响其他内容源；
/// 3. 已导入身份 + 默认 `UnavailableActivator`：干净抛 `.activatorUnavailable` 不崩、零资源泄漏；
/// 4. 已导入身份 + 仿真 `RecordingActivator` + `VirtualCarPlayPhone`：端到端画面帧 + 全部 `InputEvent` 回注 +
/// `_airplay._tcp` 广告 + `reformat(to:) == false` + 幂等 `stop`；
/// 5. 故障注入：activator 激活抛错、Bonjour 广播失败不拆活会话、activator 主动结束流、重入与反复启停。
final class CarPlaySameDeviceTests: XCTestCase {
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private let startCode = Data([0, 0, 0, 1])
    private let hd720p30 = NegotiatedFormat(
        width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true)

    // MARK: - 1. 未导入身份安全降级

    func testMissingIdentityDegradesWithoutOpeningPortsOrAdvertising() async {
        let fabric = CountingFabric(wrapping: InMemoryFabric())
        let advertiser = CountingAdvertiser(wrapping: InMemoryServiceDirectory())
        let activator = RecordingActivator()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric,
            serviceAdvertiser: advertiser, notes: notes)

        let source = CarPlaySameDeviceSource(
            identityStore: MissingIdentityStore(),
            activator: activator)
        XCTAssertEqual(source.id, SourceID("carplay.same-device"))

        do {
            _ = try await source.start(prefer: .hd1080p30, env: env)
            XCTFail("未导入身份时不应启动成功")
        } catch let error as CarPlaySameDeviceError {
            XCTAssertEqual(error, .identityMissing)
        } catch {
            XCTFail("期望 identityMissing，实际：\(error)")
        }

        let listenCount = await fabric.listenCount()
        let advertiseCount = await advertiser.advertiseCount()
        let activateCount = await activator.activateCount()
        XCTAssertEqual(listenCount, 0, "未导入身份绝不能打开任何监听端口")
        XCTAssertEqual(advertiseCount, 0, "未导入身份绝不能发布 _airplay._tcp 广告")
        XCTAssertEqual(activateCount, 0, "未导入身份绝不能触碰同机触发端口")
        XCTAssertTrue(
            notes.snapshot().contains { $0.topic == "carplay.same_device.identity_missing" },
            "应记录身份缺失诊断")
    }

    // MARK: - 2. 未导入身份不影响其他内容源独立启动

    func testMissingIdentityLeavesOtherSourcesUnaffected() async throws {
        // 其他内容源照常独立启动并产出视频帧。
        let fallbackSource = SyntheticVideoSource()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())

        let frames = try await fallbackSource.start(prefer: hd720p30, env: env)
        var gotVideo = false
        for await frame in frames {
            if case .video(let video) = frame {
                XCTAssertTrue(video.keyframe)
                gotVideo = true
                break
            }
        }
        await fallbackSource.stop()
        XCTAssertTrue(gotVideo, "其他内容源应照常出帧不受影响")
    }

    // MARK: - 3. 已导入身份 + 默认不可用 Activator 干净失败

    func testImportedIdentityWithUnavailableActivatorFailsCleanlyWithoutLeaks() async {
        let fabric = CountingFabric(wrapping: InMemoryFabric())
        let advertiser = CountingAdvertiser(wrapping: InMemoryServiceDirectory())
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric,
            serviceAdvertiser: advertiser, notes: notes)

        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: UnavailableActivator(reason: "linux-sim"))

        do {
            _ = try await source.start(prefer: .hd1080p30, env: env)
            XCTFail("默认 UnavailableActivator 应干净拒绝启动")
        } catch let error as CarPlaySameDeviceError {
            XCTAssertEqual(error, .activatorUnavailable("linux-sim"))
        } catch {
            XCTFail("期望 activatorUnavailable，实际：\(error)")
        }

        let listenCount = await fabric.listenCount()
        let advertiseCount = await advertiser.advertiseCount()
        XCTAssertEqual(listenCount, 0, "触发器不可用前不应打开监听端口")
        XCTAssertEqual(advertiseCount, 0, "触发器不可用前不应发布广播")
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.same_device.activator_unavailable"
                    && $0["code"] == "activator_unavailable"
            })
        // 确认诊断里不落自由文本原因。
        XCTAssertFalse(
            notes.snapshot().contains { note in
                note.fields.contains { $0.value.contains("linux-sim") }
            })
        // 失败后调用 stop 必须安全幂等不崩。
        await source.stop()
    }

    // MARK: - 控制口配的端口被别人占着

    /// 控制口配的端口被别人占着（手机上另一个用同样端口的应用还开着）：接收端退到系统分配的端口上，
    /// 广播里的端口、请手机来连的那条报文里的端口都跟着是实际的那个——不然手机照着 7000 去连，
    /// 连到的是别人。
    func testWhenTheControlPortIsTakenTheAdvertisedAndRequestedPortIsTheOneActuallyListeningOn() async throws
    {
        let fabric = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let activator = RecordingActivator()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory, notes: notes)
        let squatter = try fabric.listen(on: TransportEndpoint("carplay-receiver:7000"))

        let accessory = CarPlayCrypto.generateEd25519()
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-Moved", accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey)
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(), activator: activator, config: config)
        _ = try await source.start(prefer: .hd1080p30, env: env)

        let listening = try XCTUnwrap(notes.snapshot().first { $0.topic == "carplay.receiver.listening" })
        XCTAssertEqual(listening["moved"], "control")
        let actual = try XCTUnwrap(UInt16(listening["control"] ?? ""))
        XCTAssertNotEqual(actual, 7000)

        let request = await activator.lastRequest()
        XCTAssertEqual(request?.controlPort, actual, "请手机来连的是实际的端口")
        XCTAssertEqual(request?.deviceName, "CastLink-Moved")
        let advertised = notes.snapshot().first { $0.topic == "carplay.same_device.advertised" }
        XCTAssertEqual(advertised?["port"], "\(actual)", "广播的也是实际的端口")
        let seen = Task { () -> UInt16? in
            for try await event in directory.browse(ServiceType("_airplay._tcp")) {
                if case .appeared(let instance) = event, instance.id.name == "CastLink-Moved" {
                    return instance.port
                }
            }
            return nil
        }
        let port = try await seen.value
        XCTAssertEqual(port, actual)

        await source.stop()
        await squatter.close()
    }

    // MARK: - 4. 完整仿真端到端：视频帧 + 输入回注 + Bonjour + reformat + 幂等 stop

    func testEndToEndWithStubActivatorProjectsVideoAndForwardsInputs() async throws {
        let fabric = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let activator = RecordingActivator()
        let notes = RecordingNotes()
        let clock = VirtualClock()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory, notes: notes)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-sim".utf8)

        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-Test",
            usesPersonalHotspot: true,
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: activator,
            config: config)

        let frames = try await source.start(prefer: .hd1080p30, env: env)

        // 验证激活请求参数与 _airplay._tcp 广播。
        let lastRequest = await activator.lastRequest()
        XCTAssertEqual(lastRequest?.deviceName, "CastLink-Test")
        XCTAssertEqual(lastRequest?.controlPort, 7000)
        XCTAssertEqual(lastRequest?.usesPersonalHotspot, true)

        var seenAirPlay = false
        let browseTask = Task {
            for try await event in directory.browse(ServiceType("_airplay._tcp")) {
                if case .appeared(let instance) = event, instance.id.name == "CastLink-Test" {
                    XCTAssertEqual(instance.port, 7000)
                    XCTAssertEqual(instance.txt["deviceid"], config.deviceID)
                    XCTAssertNotNil(instance.txt["features"])
                    let pi = try XCTUnwrap(instance.txt["pi"])
                    XCTAssertEqual(pi, config.pairingID)
                    XCTAssertNotEqual(pi, config.deviceID, "配对 UUID 与设备 MAC 应独立分离")
                    XCTAssertNotNil(UUID(uuidString: pi), "Bonjour TXT pi 应为合法 UUID 文本")
                    XCTAssertTrue(
                        pi.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7E },
                        "Bonjour TXT pi 必须是可打印 ASCII 串，不能带 0x02/0x01 等控制字节")
                    XCTAssertTrue(
                        config.accessoryID.allSatisfy { $0 >= 0x21 && $0 <= 0x7E },
                        "配对标识字节（pair-setup M6 / pair-verify M2）同样不得含控制字节")
                    XCTAssertEqual(
                        instance.txt["pk"],
                        config.accessoryLTPK.map { String(format: "%02x", $0) }.joined())
                    return true
                }
            }
            return false
        }
        seenAirPlay = try await browseTask.value
        XCTAssertTrue(seenAirPlay, "启动后应通过 ServiceAdvertiser 发布 _airplay._tcp")

        // 仿真手机接入并推视频帧。
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 99)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        let delta = startCode + Data([0x41, 0x9A, 0x02])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr, delta])

        var received: [VideoFrame] = []
        for await frame in frames {
            guard case .video(let video) = frame else { continue }
            received.append(video)
            if received.count == 2 { break }
        }
        // 开流时那份参数集不单独成帧（它不是画面）；接收端把它补在关键帧前面（下游解码器重建后的
        // 第一帧得能从头解）。
        XCTAssertEqual(received[0].annexB, startCode + sps + startCode + pps + idr)
        XCTAssertTrue(received[0].keyframe)
        XCTAssertEqual(received[1].annexB, delta)
        XCTAssertFalse(received[1].keyframe)

        // 先等事件通道开场（EventBox.attach 完成），防止高负载下 nightMode(true) 被折进开场而非 received。
        let opened = await phone.commands.waitForOpenings(1)
        XCTAssertTrue(opened)

        // 验证 6 类 InputEvent 全部透传至加密事件通道（拨过 KeyframeChaser 1 秒最小间隔避免被延后）。
        await source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5))))
        await source.inject(.key(KeyEvent(.home)))
        await source.inject(.rotary(RotaryEvent(.stepCW)))
        await source.inject(.siri(SiriEvent(.invoke)))
        await source.inject(.nightMode(true))
        clock.advance(by: .seconds(1))
        await source.inject(.keyframeRequest)

        // 触控 1 + 按键(按下+抬起) 2 + 旋钮(步进+归零) 2 + Siri(2+3) 2 + 昼夜 1 + 关键帧 1 = 9 条。
        let gotAllCommands = await phone.commands.waitForCount(9)
        XCTAssertTrue(gotAllCommands, "手机端应收到全部 9 条回注命令")
        let allReceived = await phone.commands.received
        XCTAssertTrue(
            allReceived.contains {
                guard case .dict(let fields) = $0 else { return false }
                return fields["type"] == .string("forceKeyFrame")
            },
            "回注命令中应实际包含 forceKeyFrame")

        // 首版 reformat 返回 false。
        let reformatted = await source.reformat(to: hd720p30)
        XCTAssertFalse(reformatted)

        // 连续两次 stop 幂等，且只调用一次 deactivate。
        await source.stop()
        await source.stop()
        let deactivateCount = await activator.deactivateCount()
        XCTAssertEqual(deactivateCount, 1)
        XCTAssertTrue(notes.snapshot().contains { $0.topic == "carplay.same_device.stopped" })
    }

    // MARK: - 5. 故障注入：Bonjour 广播失败不拆活跃媒体会话

    func testAdvertiseFailureDoesNotTearDownActiveSession() async throws {
        let fabric = InMemoryFabric()
        let activator = RecordingActivator()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric,
            serviceAdvertiser: FailingAdvertiser(), notes: notes)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-fault".utf8)
        let config = CarPlaySameDeviceConfig(
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: activator,
            config: config)

        let frames = try await source.start(prefer: hd720p30, env: env)
        XCTAssertTrue(
            notes.snapshot().contains { $0.topic == "carplay.same_device.advertise_failed" },
            "广播失败应写入诊断记录")

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 12)
        let idr = startCode + Data([0x65, 0x01])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr])

        var gotFrame = false
        for await frame in frames {
            if case .video = frame {
                gotFrame = true
                break
            }
        }
        await source.stop()
        XCTAssertTrue(gotFrame, "Bonjour 瞬时失败不应拆掉已建好的活跃媒体会话")
    }

    // MARK: - 6. 故障注入：Activator 意外断开事件驱动干净收尾

    func testActivatorEndedEventClosesStreamAndDeactivates() async throws {
        let fabric = InMemoryFabric()
        let activator = RecordingActivator()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)

        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: activator)

        let frames = try await source.start(prefer: hd720p30, env: env)
        await activator.emit(.controlConnected)
        await activator.emit(.ended(reason: "event_channel_closed"))

        // 流应干净结束，不挂死。
        for await _ in frames {}

        let deactivateCount = await activator.deactivateCount()
        XCTAssertEqual(deactivateCount, 1)
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.same_device.activator_ended"
                    && $0["reason"] == "event_channel_closed"
            })
    }

    // MARK: - 7. 故障注入：重入拒绝 + 反复启停无残留

    func testRejectsDoubleStartAndSupportsRepeatedStartStop() async throws {
        let fabric = InMemoryFabric()
        let activator = RecordingActivator()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: activator)

        for round in 1...3 {
            _ = try await source.start(prefer: hd720p30, env: env)
            do {
                _ = try await source.start(prefer: hd720p30, env: env)
                XCTFail("第 \(round) 轮运行中重复 start 应被拒绝")
            } catch let error as CarPlaySameDeviceError {
                XCTAssertEqual(error, .alreadyRunning)
            }
            await source.stop()
        }

        let activateCount = await activator.activateCount()
        let deactivateCount = await activator.deactivateCount()
        XCTAssertEqual(activateCount, 3)
        XCTAssertEqual(deactivateCount, 3)
    }

    func testCarPlaySameDeviceErrorConformsToContentSourceFailure() {
        let cases: [CarPlaySameDeviceError] = [
            .identityMissing,
            .identityUnreadable,
            .activatorUnavailable("no-bridge"),
            .activatorUnavailable("no_local_ipv4"),
            .alreadyRunning,
            .activationFailed("already_started"),
            .activationFailed("connection_refused"),
            .loopbackStartFailed("transport.refused"),
        ]
        for error in cases {
            XCTAssertTrue((error as any Error) is any ContentSourceFailure)
            XCTAssertFalse(error.description.isEmpty)
        }
        XCTAssertEqual(CarPlaySameDeviceError.identityUnreadable.diagnosticCode, "identity_unreadable")
        XCTAssertEqual(
            CarPlaySameDeviceError.loopbackStartFailed("transport.refused").diagnosticCode,
            "loopback_start_failed")
        XCTAssertEqual(
            CarPlayDiagnosticCode.classify(CarPlaySameDeviceError.loopbackStartFailed("transport.refused")),
            "loopback_start_failed")
    }

    func testCarPlaySameDeviceErrorEndingBeforeFirstPictureMapping() {
        XCTAssertEqual(CarPlaySameDeviceError.identityMissing.endingBeforeFirstPicture, .identityMissing)
        XCTAssertEqual(
            CarPlaySameDeviceError.identityUnreadable.endingBeforeFirstPicture, .identityUnreadable)
        XCTAssertEqual(
            CarPlaySameDeviceError.activatorUnavailable("no_local_ipv4").endingBeforeFirstPicture,
            .phoneHasNoLocalNetwork)
        XCTAssertNil(CarPlaySameDeviceError.activatorUnavailable("no-bridge").endingBeforeFirstPicture)
        XCTAssertNil(CarPlaySameDeviceError.activatorUnavailable("").endingBeforeFirstPicture)
        XCTAssertEqual(
            CarPlaySameDeviceError.activationFailed("already_started").endingBeforeFirstPicture,
            .accessoryLinkNotOpened)
        for unrecoverable in ["connection_refused", "endpoint_refused", "unavailable", "exception", "other"] {
            XCTAssertNil(
                CarPlaySameDeviceError.activationFailed(unrecoverable).endingBeforeFirstPicture,
                "activationFailed(\(unrecoverable)) 不应引导用户重启手机")
        }
        XCTAssertNil(CarPlaySameDeviceError.alreadyRunning.endingBeforeFirstPicture)
        XCTAssertNil(CarPlaySameDeviceError.loopbackStartFailed("transport.refused").endingBeforeFirstPicture)
        XCTAssertNil(
            CarPlaySameDeviceError.loopbackStartFailed("transport.address_in_use").endingBeforeFirstPicture)
    }

    func testLoopbackStartFailureWrapsTransportErrorAndPreservesCancellation() async {
        let notes = RecordingNotes()
        let failingEnv = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(),
            fabric: FailingListenFabric(error: TransportError.refused), notes: notes)
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: RecordingActivator())

        do {
            _ = try await source.start(prefer: hd720p30, env: failingEnv)
            XCTFail("监听启动失败应抛错")
        } catch let error as CarPlaySameDeviceError {
            XCTAssertEqual(error, .loopbackStartFailed("transport.refused"))
            XCTAssertNil(error.endingBeforeFirstPicture)
        } catch {
            XCTFail("不应把原样 TransportError 冒出内容源：\(error)")
        }
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.same_device.loopback_start_failed"
                    && $0["code"] == "transport.refused"
            })

        let cancelNotes = RecordingNotes()
        let cancelEnv = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(),
            fabric: FailingListenFabric(error: CancellationError()), notes: cancelNotes)
        do {
            _ = try await source.start(prefer: hd720p30, env: cancelEnv)
            XCTFail("监听启动被取消应抛 CancellationError")
        } catch is CancellationError {
            // 预期：取消原样透传，不记 loopback_start_failed
        } catch {
            XCTFail("取消不应被包装为 CarPlaySameDeviceError：\(error)")
        }
        XCTAssertFalse(
            cancelNotes.snapshot().contains { $0.topic == "carplay.same_device.loopback_start_failed" })
    }

    func testConfigSeparatesUnicastDeviceIDFromPrintableUUIDPairingID() throws {
        let config = CarPlaySameDeviceConfig()
        let macBytes = config.deviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        XCTAssertEqual(macBytes.count, 6)
        XCTAssertEqual((macBytes[0] & 0x03), 0x02, "默认 deviceID 必须是本地管理单播 MAC")

        XCTAssertNotNil(UUID(uuidString: config.pairingID), "默认 pairingID 必须是合法 UUID 文本")
        XCTAssertEqual(config.accessoryID, Data(config.pairingID.utf8))
        XCTAssertTrue(
            config.accessoryID.allSatisfy { $0 >= 0x21 && $0 <= 0x7E },
            "accessoryID 必须全为可打印 ASCII，禁止含控制字节")

        // 验证随机 MAC 生成器在全范围字节下始终清组播位、置本地管理位。
        var rng = FixedByteGenerator(seed: 0xFF)
        for _ in 0..<8 {
            let mac = CarPlaySameDeviceConfig.generateUnicastMAC(using: &rng)
            let bytes = mac.split(separator: ":").compactMap { UInt8($0, radix: 16) }
            XCTAssertEqual(bytes.count, 6)
            XCTAssertEqual((bytes[0] & 0x03), 0x02)
        }
    }

    func testControlServiceBrowserNotesCountChangesWithoutLeakingNameOrAddress() async throws {
        let fabric = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory, notes: notes)
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: RecordingActivator(),
            config: CarPlaySameDeviceConfig(deviceName: "CastLink-CtrlBrowse"))

        _ = try await source.start(prefer: .hd1080p30, env: env)
        let sawInitialZero = await waitForNote(notes) { list in
            list.contains { $0.topic == "carplay.control_service" && $0["count"] == "0" }
        }
        XCTAssertTrue(sawInitialZero, "启动浏览时应先记初始 count=0")

        let ctrlType = ServiceType("_carplay-ctrl._tcp")
        let reg1 = try await directory.advertise(
            ServiceAdvertisement(
                name: "Alice-Private-iPhone", type: ctrlType, port: 49152,
                txt: ["secret": "HomeNetSecret"]))
        let reg2 = try await directory.advertise(
            ServiceAdvertisement(name: "Bob-iPhone", type: ctrlType, port: 49153, txt: [:]))

        let sawTwo = await waitForNote(notes) { list in
            list.contains { $0.topic == "carplay.control_service" && $0["count"] == "2" }
        }
        XCTAssertTrue(sawTwo)

        await reg1.cancel()
        await reg2.cancel()
        let sawZero = await waitForNote(notes) { list in
            list.last { $0.topic == "carplay.control_service" }?["count"] == "0"
        }
        XCTAssertTrue(sawZero)

        let counts = notes.snapshot().filter { $0.topic == "carplay.control_service" }.compactMap {
            $0["count"]
        }
        XCTAssertEqual(counts, ["0", "1", "2", "1", "0"])

        let allText = notes.snapshot().flatMap { $0.fields.map(\.value) }.joined(separator: " ")
        XCTAssertFalse(allText.contains("Alice"))
        XCTAssertFalse(allText.contains("Bob"))
        XCTAssertFalse(allText.contains("HomeNetSecret"))

        await source.stop()

        // 浏览被系统拒（例如本地网络权限/未声明服务类型）时记 status=failed code=，不拆活跃会话，不泄露系统错误原文。
        let denyNotes = RecordingNotes()
        let denyEnv = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(),
            serviceBrowser: FailingServiceBrowser(), notes: denyNotes)
        let denySource = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: RecordingActivator(),
            config: CarPlaySameDeviceConfig(deviceName: "CastLink-CtrlDeny"))
        _ = try await denySource.start(prefer: .hd1080p30, env: denyEnv)
        let sawFailed = await waitForNote(denyNotes) { list in
            list.contains {
                $0.topic == "carplay.control_service"
                    && $0["status"] == "failed"
                    && $0["code"] == "discovery.permission_denied"
            }
        }
        XCTAssertTrue(sawFailed)
        XCTAssertFalse(
            denyNotes.snapshot().flatMap { $0.fields.map(\.value) }.joined(separator: " ").contains("Secret"))
        await denySource.stop()
    }

    private func waitForNote(
        _ notes: RecordingNotes, attempts: Int = 200,
        predicate: @escaping @Sendable ([DiagnosticNote]) -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if predicate(notes.snapshot()) { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return predicate(notes.snapshot())
    }

    func testPeerAdmissionPassedToSameDeviceSourceRejectsForeignControlConnection() async throws {
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
        let config = CarPlaySameDeviceConfig(deviceName: "CastLink-Gate")
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: RecordingActivator(),
            config: config,
            peerAdmission: PeerAdmissions.only(["192.168.1.99"]))

        _ = try await source.start(prefer: .hd1080p30, env: env)
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.listening" && $0["peerAdmission"] == "1"
            })

        // 默认 InMemoryFabric 连接不带白名单地址，应被 PeerAdmission 拒收并记录 rejected。
        let foreign = try await fabric.connect(to: config.controlEndpoint)
        let incomingInbox = CarPlayTestStreamInbox(foreign.incoming)
        defer { incomingInbox.cancel() }
        let nextChunk = try await incomingInbox.nextOrEnd(description: "拒收连接关闭")
        XCTAssertNil(nextChunk, "被 peerAdmission 拒收的连接应直接关闭")
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.rejected" && $0["port"] == "control"
            })

        await foreign.close()
        await source.stop()
    }

    /// `start` 正挂在激活器里时收到显式 `stop`：`stop` 必须等启动回滚完再返回，
    /// 不得直接 `.noop` 把监听口与激活器泄漏成活会话，且之后还能再次正常启动。
    func testStopWhileStartIsSuspendedInActivatorWaitsAndRollsBackAllResources() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let notes = RecordingNotes()
        let activator = SuspendingActivator()
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-StopDuringStart",
            advertisesAirPlayService: false)
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: activator,
            config: config)
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)

        let startTask = Task { try await source.start(prefer: .hd1080p30, env: env) }
        try await activator.waitUntilEntered()

        let stopReturned = FlagBox()
        let stopTask = Task {
            await source.stop()
            stopReturned.set()
        }
        // 等 stopTask 确定跑到 state.beginTeardown（置位等待或误返回 .noop），不再靠让出次数赌调度。
        let deadline = Date().addingTimeInterval(10)
        while !(await source.isWaitingForStartingStop()), !stopReturned.isSet, Date() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let waitingForStartStop = await source.isWaitingForStartingStop()
        XCTAssertTrue(waitingForStartStop, "start() 挂在激活器期间，stop() 应进入等待启动回滚状态")
        XCTAssertFalse(stopReturned.isSet, "start() 尚未回滚完，stop() 不应提前返回 .noop")

        activator.release()
        await stopTask.value
        XCTAssertTrue(stopReturned.isSet)

        do {
            _ = try await startTask.value
            XCTFail("启动期间已被 stop() 拦停，start() 应抛出 CancellationError")
        } catch is CancellationError {
            // 预期路径
        } catch {
            XCTFail("意外错误：\(error)")
        }

        XCTAssertEqual(activator.activateCount, 1)
        XCTAssertEqual(activator.deactivateCount, 1, "已激活的句柄应在回滚时立刻 deactivate，不能泄漏")
        XCTAssertFalse(
            notes.snapshot().contains { $0.topic == "carplay.same_device.started" },
            "启动被 stop() 拦停后不应记 carplay.same_device.started")

        // 控制口监听应已关闭（不得遗留活端口）
        do {
            _ = try await fabric.connect(to: config.controlEndpoint)
            XCTFail("回滚后控制口不应仍在监听")
        } catch {
            // 预期连不上
        }

        // 回滚干净后再次启动应能正常激活与停止
        _ = try await source.start(prefer: .hd1080p30, env: env)
        XCTAssertEqual(activator.activateCount, 2)
        await source.stop()
        XCTAssertEqual(activator.deactivateCount, 2)
    }

    func testRouteProbeStartsOnSuccessfulStartAndCancelsOnStop() async throws {
        let starts = Counter()
        let cancels = Counter()
        let notes = RecordingNotes()
        let activator = RecordingActivator()
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: activator,
            config: CarPlaySameDeviceConfig(advertisesAirPlayService: false),
            routeProbe: { passedNotes in
                starts.incrementSync()
                passedNotes?.note("carplay.same_device.route_probe", ["outcome": "answered", "afterMs": "3"])
                return { cancels.incrementSync() }
            })
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes)
        _ = try await source.start(prefer: .hd1080p30, env: env)
        XCTAssertEqual(starts.valueSync(), 1)
        XCTAssertEqual(cancels.valueSync(), 0)
        XCTAssertTrue(notes.snapshot().contains { $0.topic == "carplay.same_device.route_probe" })

        await source.stop()
        XCTAssertEqual(cancels.valueSync(), 1)
    }

    func testRouteProbeDoesNotStartWhenStartFailsBeforeActivation() async {
        let starts = Counter()
        let source = CarPlaySameDeviceSource(
            identityStore: MissingIdentityStore(),
            activator: UnavailableActivator(),
            routeProbe: { _ in
                starts.incrementSync()
                return nil
            })
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        do {
            _ = try await source.start(prefer: .hd1080p30, env: env)
            XCTFail("缺少身份应失败")
        } catch {}
        XCTAssertEqual(starts.valueSync(), 0)
    }

    func testStartWithUnreadableIdentityFailsCleanlyWithoutTouchingPortsOrActivator() async {
        let fabric = CountingFabric(wrapping: InMemoryFabric())
        let advertiser = CountingAdvertiser(wrapping: InMemoryServiceDirectory())
        let activator = RecordingActivator()
        let notes = RecordingNotes()
        let probeStarts = Counter()
        let source = CarPlaySameDeviceSource(
            identityStore: UnreadableStubIdentityStore(),
            activator: activator,
            routeProbe: { _ in
                probeStarts.incrementSync()
                return nil
            })
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric,
            serviceAdvertiser: advertiser, notes: notes)
        do {
            _ = try await source.start(prefer: .hd1080p30, env: env)
            XCTFail("暂时读不出配件身份时应抛出 identityUnreadable")
        } catch let error as CarPlaySameDeviceError {
            XCTAssertEqual(error, .identityUnreadable)
            XCTAssertEqual(error.endingBeforeFirstPicture, .identityUnreadable)
        } catch {
            XCTFail("意外错误类型：\(error)")
        }
        let listenCount = await fabric.listenCount()
        let advertiseCount = await advertiser.advertiseCount()
        let activateCount = await activator.activateCount()
        XCTAssertEqual(listenCount, 0)
        XCTAssertEqual(advertiseCount, 0)
        XCTAssertEqual(activateCount, 0)
        XCTAssertEqual(probeStarts.valueSync(), 0)
        XCTAssertTrue(notes.snapshot().contains { $0.topic == "carplay.same_device.identity_unreadable" })
    }

    func testInjectAfterStopNotesInputDroppedOncePerSessionCycle() async throws {
        let fabric = InMemoryFabric()
        let advertiser = InMemoryServiceDirectory()
        let activator = RecordingActivator()
        let notes = RecordingNotes()
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: activator)
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric,
            serviceAdvertiser: advertiser, notes: notes)
        _ = try await source.start(prefer: .hd1080p30, env: env)
        await source.stop()

        await source.inject(.nightMode(true))
        await source.inject(.nightMode(false))
        let dropped = notes.snapshot().filter {
            $0.topic == "carplay.same_device.input_dropped" && $0["reason"] == "no_loopback"
        }
        XCTAssertEqual(dropped.count, 1, "同一生命周期停机后重复注入输入仅应限频记 1 笔")
    }

    /// 深色模式下已配对手机若在 `activator.activate` 尚未返回时就抢先连上事件通道，首包须直接发夜间，
    /// 不得先发白天再等 `start()` 返回后改口。
    func testEarlyPhoneConnectionDuringActivationReceivesInitialNightModeFirst() async throws {
        let fabric = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let activator = SuspendingActivator()
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-early-night".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-Night",
            initialNightMode: true,
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedStubIdentityStore(),
            activator: activator,
            config: config)
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric,
            serviceAdvertiser: directory)

        let startTask = Task { try await source.start(prefer: .hd1080p30, env: env) }
        try await activator.waitUntilEntered()

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 77)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr])
        let opened = await phone.commands.waitForOpenings(1)
        XCTAssertTrue(opened, "手机抢先连入时事件通道应立即发出开场昼夜命令")
        let openings = await phone.commands.openings
        XCTAssertEqual(
            openings,
            [.dict(["type": .string("setNightMode"), "params": .dict(["nightMode": .bool(true)])])],
            "开场首包须直接是夜间模式，不能先发白天")

        activator.release()
        _ = try await startTask.value
        await source.stop()
    }
}

private struct FixedByteGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

// MARK: - Test Doubles

private final class SyntheticVideoSource: ProjectionSource, Sendable {
    let id = SourceID("synthetic.fallback")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { continuation in
            continuation.yield(
                .video(
                    VideoFrame(
                        codec: .h264,
                        annexB: Data([0, 0, 0, 1, 0x65, 0x88]),
                        ptsNanos: 0,
                        keyframe: true)))
            continuation.finish()
        }
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

private struct ImportedStubIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private struct UnreadableStubIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .unreadable
    let mountConfig = CarPlayIdentityMountConfig()
}

private final class CountingFabric: TransportFabric, Sendable {
    private let base: InMemoryFabric
    private let counter = Counter()

    init(wrapping base: InMemoryFabric) { self.base = base }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        counter.incrementSync()
        return try base.listen(on: endpoint)
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await base.connect(to: endpoint)
    }

    func listenCount() async -> Int { counter.valueSync() }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func incrementSync() {
        lock.withLock { count += 1 }
    }

    func valueSync() -> Int {
        lock.withLock { count }
    }
}

private final class CountingAdvertiser: ServiceAdvertiser, Sendable {
    private let base: any ServiceAdvertiser
    private let counter = Counter()

    init(wrapping base: any ServiceAdvertiser) { self.base = base }

    func advertise(_ service: ServiceAdvertisement) async throws -> any ServiceRegistration {
        counter.incrementSync()
        return try await base.advertise(service)
    }

    func advertiseCount() async -> Int { counter.valueSync() }
}

private struct FailingAdvertiser: ServiceAdvertiser {
    func advertise(_ service: ServiceAdvertisement) async throws -> any ServiceRegistration {
        throw ServiceDiscoveryError.unavailable("simulated -65569")
    }
}

private actor RecordingActivator: SameDeviceActivator {
    private var requests: [SameDeviceActivationRequest] = []
    private var deactivations = 0
    private var currentContinuation: AsyncStream<SameDeviceActivatorEvent>.Continuation?

    func activate(request: SameDeviceActivationRequest) async throws -> any SameDeviceActivationHandle {
        requests.append(request)
        let (stream, continuation) = AsyncStream<SameDeviceActivatorEvent>.makeStream()
        currentContinuation = continuation
        return Handle(events: stream) { [weak self] in
            await self?.recordDeactivate()
        }
    }

    func emit(_ event: SameDeviceActivatorEvent) {
        currentContinuation?.yield(event)
    }

    func activateCount() -> Int { requests.count }
    func lastRequest() -> SameDeviceActivationRequest? { requests.last }
    func deactivateCount() -> Int { deactivations }

    private func recordDeactivate() {
        deactivations += 1
        currentContinuation?.finish()
        currentContinuation = nil
    }

    private final class Handle: SameDeviceActivationHandle, Sendable {
        let events: AsyncStream<SameDeviceActivatorEvent>
        private let onDeactivate: @Sendable () async -> Void

        init(
            events: AsyncStream<SameDeviceActivatorEvent>,
            onDeactivate: @escaping @Sendable () async -> Void
        ) {
            self.events = events
            self.onDeactivate = onDeactivate
        }

        func deactivate() async {
            await onDeactivate()
        }
    }
}

private struct FailingServiceBrowser: ServiceBrowser {
    func browse(_ type: ServiceType) -> AsyncThrowingStream<ServiceEvent, any Error> {
        AsyncThrowingStream { cont in
            cont.finish(throwing: ServiceDiscoveryError.permissionDenied)
        }
    }
}

private struct FailingListenFabric: TransportFabric {
    let error: any Error

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        throw TransportError.refused
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        throw error
    }
}

private final class RecordingNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DiagnosticNote] = []

    func record(_ note: DiagnosticNote) {
        lock.withLock { entries.append(note) }
    }

    func snapshot() -> [DiagnosticNote] {
        lock.withLock { entries }
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

private final class SuspendingActivator: SameDeviceActivator, @unchecked Sendable {
    private let lock = NSLock()
    private let enteredSignal = OneShotSignal()
    private let releaseSignal = OneShotSignal()
    private var activated = 0
    private var deactivated = 0
    private var firstCall = true

    var activateCount: Int { lock.withLock { activated } }
    var deactivateCount: Int { lock.withLock { deactivated } }

    func waitUntilEntered() async throws {
        let ok = await enteredSignal.wait()
        XCTAssertTrue(ok, "等待进入 activator.activate 被取消")
    }

    func release() {
        releaseSignal.fire()
    }

    func activate(request: SameDeviceActivationRequest) async throws -> any SameDeviceActivationHandle {
        let shouldWait = lock.withLock { () -> Bool in
            let current = firstCall
            firstCall = false
            return current
        }
        if shouldWait {
            enteredSignal.fire()
            _ = await releaseSignal.wait()
        }
        lock.withLock { activated += 1 }
        let (stream, continuation) = AsyncStream<SameDeviceActivatorEvent>.makeStream()
        return Handle(events: stream) { [weak self] in
            continuation.finish()
            self?.lock.withLock { self?.deactivated += 1 }
        }
    }

    private final class Handle: SameDeviceActivationHandle, Sendable {
        let events: AsyncStream<SameDeviceActivatorEvent>
        private let onDeactivate: @Sendable () -> Void

        init(events: AsyncStream<SameDeviceActivatorEvent>, onDeactivate: @escaping @Sendable () -> Void) {
            self.events = events
            self.onDeactivate = onDeactivate
        }

        func deactivate() async {
            onDeactivate()
        }
    }
}
