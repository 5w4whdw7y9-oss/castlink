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

/// 投屏途中车机热点短时掉网重演：投着的时候手机的 Wi‑Fi 掉了 3.2 秒，
/// 验证重连恢复或超时收场，避免画面长期卡死。
///
/// 实测中可能同时遇到的三件事各有各的用例，这里把它们接在一条时间线上、在控制器一层走：
/// - 手机是没等我们请就自己连进来的（口一开 0.03 秒就到）：断了以后照样要请它回来；
/// - 车机占着旧会话的时候邀请口拒连：被拒的那一下就关留着的业务口和控制口；
/// - 出画面之后再请手机，手机回来之前不该又去踢一次 Wi‑Fi。
///
/// **只在假车机、假手机上走过，真车 0 遍。**假车机按已测一版慢车机的重连参数配置（认业务口的关闭、占着会话时邀请口拒连、
/// 视频口静默 10.08 秒自己放手）。假手机照记录里看到过的摆，下面几条是假定，不是量出来的：
/// - 手机收到带真名的 `0x4301` 时要是在车机热点上，约 0.2 秒来连；不在网上时收到的不作数
/// （那一刻它「没有可去的地址」），要等回到网上之后再来一条。
/// - 哪几条亿连的连接能挺过 3.2 秒短断，两种都摆（业务口第一条和控制口挺过来 / 一条都没挺过来）。
/// - 车机收到业务口的关闭多久放手，实车没量过，用的是测试台上另一版接收端量到的数（1.3 秒）。
final class HotspotDropReplayTests: XCTestCase {
    private static let carAddress = "192.168.43.1"
    private static let phoneAddress = "192.168.43.65"
    private static let step = TimeSpan.milliseconds(50)

    // MARK: - 用例

    /// 手机被请回来了、亿连挺过来两条：断网起几秒出新画面，中间不踢 Wi‑Fi，这一遍投屏不结束。
    func testAfterThe3Point2SecondDropThePictureIsBackInSecondsWithoutKickingWiFi() async throws {
        let rig = try await Rig.streamingWithAPhoneThatCameOnItsOwn()
        let result = try await rig.dropWiFi(seconds: 3.2, lostOnReturn: [.p2c], phoneComesBackWhenAsked: true)
        print("REPLAY hotspot-drop（业务口第一条和控制口挺过来，手机请得回来）：\(result.summary)")

        XCTAssertEqual(result.kicks, 0, "手机回来之前不该又去踢一次 Wi‑Fi")
        XCTAssertGreaterThanOrEqual(result.invitedPhoneAgain, 1, "断了要请手机回来")
        let back = try XCTUnwrap(result.pictureBackAfter, "30 秒里应当重新出画面")
        // Wi‑Fi 3.2 秒回来 → 手机约 1 秒被请到、亿连被拒就关、车机 1.3 秒放手 → 下一次重连接上。上限给到 9 秒；
        // 要拦的是「等车机自己的 10 秒」和「停着不动」。
        XCTAssertLessThan(back, 9, "新画面回来得太晚")
        XCTAssertNil(result.failure, "这一遍投屏不该因此结束")
        XCTAssertEqual(result.heldClosedBy, ["refused", "connected"])
        // 首页那一行：断着的时候说在重新连接，手机那一头断着的时候说车载界面断开了，最后回到正在投屏。
        XCTAssertEqual(result.said.first, "连接中断，正在重新连接（第 1 次）", "\(result.said)")
        XCTAssertTrue(result.said.contains("车载界面已断开，正在重新连接"), "\(result.said)")
        XCTAssertEqual(result.lastSaid?.hasPrefix("正在投屏"), true, "\(result.said)")
        await rig.finish()
    }

    /// 同样的断法，亿连的连接一条都没挺过来：关了车机也收不到，要等它自己的 10 秒；手机那一头照样早就请回来了。
    /// 画面在车机放手之后回来——比上一条慢，但不是停着不动。
    func testWhenNoEasyConnConnectionSurvivesThePictureWaitsForTheCarsOwnTenSeconds() async throws {
        let rig = try await Rig.streamingWithAPhoneThatCameOnItsOwn()
        let result = try await rig.dropWiFi(
            seconds: 3.2, lostOnReturn: [.p2c, .c2p, .control], phoneComesBackWhenAsked: true)
        print("REPLAY hotspot-drop（亿连的连接一条都没挺过来，手机请得回来）：\(result.summary)")

        XCTAssertEqual(result.kicks, 0, "手机回来之前不该又去踢一次 Wi‑Fi")
        let back = try XCTUnwrap(result.pictureBackAfter, "30 秒里应当重新出画面")
        XCTAssertGreaterThan(back, 10, "前提：车机要等到它自己的 10 秒才放手")
        XCTAssertLessThan(back, 14, "车机放手之后随后的邀请就连上")
        XCTAssertNil(result.failure)
        await rig.finish()
    }

    /// 请了手机它不回来：不停着不动——到时限这一遍以「手机没有连回来」收场，首页给得出话。这一种过一会儿可能就好，
    /// 收场之后 App 隔几秒自己再试：首页那一行说的是「未能连接，N 秒后自动重试」、按钮「停止投屏」，不是原因 +
    /// 「重试」（原因在详情里；试完了还不成才回到原因 +「重试」）。
    ///
    /// 这中间会踢 Wi‑Fi（Wi‑Fi 稳了 4 秒手机还不来，按设计踢一次）。假手机模拟长断网边界
    /// 0.4 秒后掉网、37.8 秒才回来。踢了几次、从断到收场一共多久，量出来写在说明里，不设门槛——这是现在的
    /// 样子，改不改另说。
    func testWhenThePhoneNeverComesBackTheCastEndsWithAReasonInsteadOfAFrozenPicture() async throws {
        let rig = try await Rig.streamingWithAPhoneThatCameOnItsOwn()
        let result = try await rig.dropWiFi(
            seconds: 3.2, lostOnReturn: [.p2c], phoneComesBackWhenAsked: false, watchFor: 150)
        print("REPLAY hotspot-drop（手机请不回来）：\(result.summary)")

        XCTAssertGreaterThanOrEqual(result.invitedPhoneAgain, 1, "断了要请手机回来")
        XCTAssertEqual(result.failure, .phoneDidNotReturn, "请不回来要收场、说出原因，不停在最后一幅上")
        XCTAssertNotNil(result.endedAfter)
        XCTAssertTrue(result.said.contains("车载界面已断开，正在重新连接"), "等着的时候首页要说在请手机回来：\(result.said)")
        XCTAssertEqual(result.lastSaid?.hasPrefix("未能连接，"), true, "\(result.said)")
        XCTAssertEqual(result.lastSaid?.hasSuffix("秒后自动重试"), true, "\(result.said)")
        XCTAssertFalse(result.offersRetry, "App 自己在再试：这时首页给的是「停止投屏」，不是「重试」")
        await rig.finish()
    }

    // MARK: - 台子

    enum Lane { case c2p, p2c, control }

    struct Outcome {
        /// 断网之后多久车机收到断网之后才出的新画面；没等到是 nil。
        var pictureBackAfter: Double?
        /// 断网之后多久手机的车载界面又连上来。
        var phoneBackAfter: Double?
        /// 断网之后我们发了几条带真名的 `0x4301`、踢了几次 Wi‑Fi（带占位名的 `0x4301`）。
        var invitedPhoneAgain = 0
        var kicks = 0
        var heldClosedBy: [String] = []
        var failure: CastFailure.Reason?
        var endedAfter: Double?
        /// 首页那一行先后说过的话（去掉连着重复的）。
        var said: [String] = []
        var offersRetry = false
        var lastSaid: String? { said.last }

        var summary: String {
            func seconds(_ value: Double?) -> String { value.map { String(format: "%.2f 秒", $0) } ?? "没有" }
            return "断网起 \(seconds(pictureBackAfter))出新画面；手机 \(seconds(phoneBackAfter))连回来；"
                + "又请了手机 \(invitedPhoneAgain) 次、踢 Wi‑Fi \(kicks) 次；留着的连接是 \(heldClosedBy) 关的；"
                + "收场 \(failure.map { "\($0)" } ?? "没有")\(endedAfter.map { String(format: "（断网起 %.2f 秒）", $0) } ?? "")；"
                + "首页先后说：\(said.joined(separator: " → "))"
        }
    }

    final class Rig: @unchecked Sendable {
        let clock = VirtualClock()
        let faults: FaultInjectingFabric
        let notes = ReassocChainNotes()
        let wifiIP = ReassocAtomicBox<String?>(HotspotDropReplayTests.phoneAddress)
        let connectivity = ReassocConnectivityMonitor(initial: .up)
        let car: VirtualEasyConnCar
        let host = ReassocChainIAP2Host()
        let runtime: RuntimeEnv
        let controller: CastController
        let config: CarPlaySameDeviceConfig
        let controllerID = Data("iphone-084040".utf8)
        let controllerKey = CarPlayCrypto.generateEd25519()
        let accessory = CarPlayCrypto.generateEd25519()
        let phone = Phone()

        init() throws {
            let wire = InMemoryFabric(clock: clock)
            let faults = FaultInjectingFabric(wire, clock: clock, seed: 1)
            faults.reportsWhyNotConnected = true
            self.faults = faults
            // 按已测一版慢车机重连参数配置；车机自己的定时器不混进手机这头的读数里。
            car = VirtualEasyConnCar(
                inviteEndpoint: TransportEndpoint(host: HotspotDropReplayTests.carAddress, port: 10930),
                width: 1904, height: 672, pullCount: 1_000_000,
                videoSilenceTimeout: VirtualEasyConnCar.measuredVideoSilenceTimeout,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                partialDropTimes: .measured, refusesInvitesWhileInSession: true,
                heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval,
                controlHeartbeatInterval: VirtualEasyConnCar.measuredControlHeartbeatInterval)
            car.start(
                env: RuntimeEnv(
                    clock: FixtureClock(clock), random: DeterministicRandom(seed: 2),
                    fabric: wire.host(HotspotDropReplayTests.carAddress)))

            let kv = InMemoryKeyValueStore()
            let lastWiFi = CarPlayLastReportedWiFiStore(store: kv)
            lastWiFi.remember(ssid: "Car-AP")
            let carWiFi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword", channel: 36)
            let config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-084040",
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controllerKey.publicKey])
            self.config = config
            let wifiIP = self.wifiIP
            let source = CarPlaySameDeviceSource.liveIAP2(
                identityStore: ReassocChainIdentityStore(),
                transport: host,
                signer: ReassocChainAuthSigner(),
                localAddress: "127.0.0.1",
                wifi: carWiFi,
                clock: clock,
                timings: IAP2SameDeviceActivator.Timings.forSameDevice(
                    autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true),
                currentWiFiAddress: { wifiIP.get() },
                lastReportedWiFi: lastWiFi,
                config: config,
                notes: notes)
            let directory = InMemoryServiceDirectory()
            runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 1),
                fabric: faults, connectivity: connectivity,
                serviceBrowser: directory, serviceAdvertiser: directory,
                notes: notes)
            controller = CastController(
                CastEnvironment(
                    runtime: runtime,
                    sinks: [EasyConnReverseSink(audioCushion: nil)],
                    sources: [SourceOption(id: source.id) { source }],
                    store: kv,
                    localAddresses: ReassocChainLocalAddresses(ipBox: wifiIP)))
            self.directory = directory
            self.store = kv
        }

        private let directory: InMemoryServiceDirectory
        private let store: InMemoryKeyValueStore

        var nowSeconds: Double { Double(clock.now().nanos) / 1e9 }

        /// 开投；口一开手机就自己连进来（配件连接这时还没握手，整遍不发 `0x4301`）；一步步走到车机有画面。
        static func streamingWithAPhoneThatCameOnItsOwn(
            file: StaticString = #filePath, line: UInt = #line
        ) async throws -> Rig {
            let rig = try Rig()
            await rig.controller.startDiscovery()
            rig.directory.publish(
                ServiceInstance(
                    id: ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp")),
                    addresses: [HotspotDropReplayTests.carAddress], port: 49850,
                    txt: ["ec_name": "测试车机", "port": "10930", "huid": "HU-0002"]))
            let found = await rig.until { await rig.controller.snapshot.receivers.rows.count == 1 }
            XCTAssertTrue(found, "前提：发现了车机", file: file, line: line)
            let firstRow = await rig.controller.snapshot.receivers.rows.first
            let carRow = try XCTUnwrap(firstRow, file: file, line: line)
            ReceiverMemory(store: rig.store).rememberFormat(
                NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true),
                of: carRow.peer)

            await rig.controller.cast(to: carRow)
            let listening = await rig.until {
                rig.notes.snapshot().contains { $0.topic == "carplay.receiver.listening" }
            }
            XCTAssertTrue(listening, "前提：内容源的口开了", file: file, line: line)
            try await rig.phone.connect(to: rig, streamConnectionID: 401)
            for _ in 0..<200 {
                await rig.step()
                if await rig.isStreaming(), await rig.car.recorder.videoCount() >= 3 { break }
            }
            let streaming = await rig.isStreaming()
            XCTAssertTrue(streaming, "前提：出画面了", file: file, line: line)
            let invited = await rig.host.startSessions()
            XCTAssertEqual(invited.count, 0, "前提：手机是自己连进来的，这一遍到这里没请过它", file: file, line: line)
            // 稳稳地投一秒。
            for _ in 0..<20 { await rig.step() }
            return rig
        }

        func isStreaming() async -> Bool {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }

        /// 虚拟时间走一步（50 毫秒）：拨钟；手机连着车载界面的话出一幅；等各方把这一步的事做完。
        func step() async {
            clock.advance(by: HotspotDropReplayTests.step)
            await phone.showOnePicture()
            await settle()
        }

        /// 各方此刻的进度摘成几个数（含控制器当前快照与首页行文案），连着几次读到的都一样就当这一步的事做完了。
        private func fingerprint() async -> [Int] {
            let links = faults.summary()
            let row = await homeRow()
            let streaming = await isStreaming() ? 1 : 0
            return [
                notes.snapshot().count, clock.scheduledCount, clock.pendingCount, links.count,
                links.reduce(0) { $0 + $1.sends }, links.reduce(0) { $0 + $1.receives },
                await car.recorder.videoCount(), await car.mirror.invitesAnswered,
                streaming, row.retry ? 1 : 0, row.said?.hashValue ?? 0,
            ]
        }

        private func settle() async {
            var last = await fingerprint()
            var unchanged = 0
            for _ in 0..<600 {
                try? await Task.sleep(nanoseconds: 500_000)
                let current = await fingerprint()
                if current == last {
                    unchanged += 1
                    if unchanged >= 4 { return }
                } else {
                    unchanged = 0
                    last = current
                }
            }
        }

        func until(_ condition: @Sendable () async -> Bool) async -> Bool {
            for _ in 0..<1_000 {
                if await condition() { return true }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return false
        }

        /// 手机这头亿连的连接里，这个端口上最新的那一条（业务口上车机先后连两条）。
        private func carLink(port: Int, _ index: Int = 0) -> FaultyLink? {
            let onPort = faults.links().filter {
                $0.id.role == .accepted && $0.id.endpoint.hasSuffix(":\(port)")
            }
            let perSession = port == 10922 ? 2 : 1
            let latest = onPort.suffix(perSession)
            return latest.count == perSession ? latest[latest.startIndex + index] : nil
        }

        private func homeRow() async -> (said: String?, retry: Bool) {
            let snapshot = await controller.snapshot
            let row = CastPresentation(copy: .chineseSimplified)
                .castHome(snapshot, receiverProtocol: SinkID("easyconn.reverse")).rows.first
            var retry = false
            if case .retry? = row?.action { retry = true }
            return (row?.subtitle, retry)
        }

        private func kicksSoFar() -> Int {
            notes.snapshot().filter { $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate" }
                .count
        }

        /// 手机的 Wi‑Fi 掉 `seconds` 秒再回来，之后一步步走，看画面回不回来。
        ///
        /// 掉的那一刻：手机的车载界面连接断了；亿连的视频口和手机问车机答的那条业务口被本机系统当场废掉（会话
        /// 自己判失败），别的两条断着、车机不知情。回来的那一刻又废掉 `lostOnReturn` 里的几条。
        ///
        /// - Parameters:
        /// - phoneComesBackWhenAsked: 手机在网上收到带真名的 `0x4301`，0.2 秒后来连；false 是怎么请都不来。
        /// - watchFor: 回来之后最多看多少秒。
        func dropWiFi(
            seconds: Double, lostOnReturn: [Lane], phoneComesBackWhenAsked: Bool, watchFor: Double = 30,
            file: StaticString = #filePath, line: UInt = #line
        ) async throws -> Outcome {
            var outcome = Outcome()
            let invitesBefore = await host.startSessions().count
            let kicksBefore = kicksSoFar()
            let notesBefore = notes.snapshot().count

            // 掉网：先让假手机控制口断开并确认接收端已感知，再把剩余网络切入断网黑洞，
            // 避免 beginOutage(closes: .neverReachPeer) 抢先把控制口关闭通知吞掉。
            await phone.drop()
            let controlDropped = await until {
                self.notes.snapshot().dropFirst(notesBefore).contains {
                    $0.topic == "carplay.receiver.control" && $0["event"] == "ended"
                }
            }
            XCTAssertTrue(controlDropped, "前提：接收端收到控制口断开", file: file, line: line)
            wifiIP.set(nil)
            faults.beginOutage(closes: .neverReachPeer)
            let video = try XCTUnwrap(carLink(port: 10710), "前提：视频口在", file: file, line: line)
            let p2c = try XCTUnwrap(carLink(port: 10922, 1), "前提：业务口第二条在", file: file, line: line)
            await video.cut(.lostLocally)
            await p2c.cut(.lostLocally)
            // 等控制器消化掉本次亿连断连（离开 .streaming），避免首拍采到断网前残留的「正在投屏」。
            let leftStreaming = await until { !(await self.isStreaming()) }
            XCTAssertTrue(leftStreaming, "前提：控制器已感知断连离开投屏态", file: file, line: line)
            await settle()
            let cutAt = nowSeconds
            // 网是几时断的（连着是 nil）、几时回来、监听报过断没有。
            var wifiDownSince: Double? = cutAt
            var returnAt = cutAt + seconds
            var reportedDown = false
            var lossOnReturn = lostOnReturn
            var seenInvites = invitesBefore
            var phoneDueAt: Double?
            var nextConnection: UInt64 = 402

            // `CASTLINK_REPLAY_DUMP=1`：把断网之后记下的每一笔连同断网起的秒数打出来（核「光凭记录答不答得出」用）。
            let dumps = ProcessInfo.processInfo.environment["CASTLINK_REPLAY_DUMP"] == "1"
            var dumped = notesBefore
            func dump() {
                guard dumps else { return }
                let all = notes.snapshot()
                for note in all.dropFirst(dumped) {
                    let fields = note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
                    print(String(format: "NOTE +%6.2f %@ %@", nowSeconds - cutAt, note.topic, fields))
                }
                dumped = all.count
            }

            func observe() async {
                dump()
                let row = await homeRow()
                if let said = row.said, outcome.said.last != said { outcome.said.append(said) }
                outcome.offersRetry = row.retry
                let snapshot = await controller.snapshot
                if let failure = snapshot.lastFailure, outcome.failure == nil {
                    outcome.failure = failure.reason
                    outcome.endedAfter = nowSeconds - cutAt
                }
            }

            let deadline = cutAt + seconds + watchFor
            while nowSeconds < deadline - 1e-6 {
                await step()
                if let downSince = wifiDownSince {
                    // 连通性监听去抖 2.6 秒才报断。
                    if !reportedDown, nowSeconds - downSince >= 2.6 - 1e-6 {
                        reportedDown = true
                        connectivity.set(.down)
                    }
                    if nowSeconds >= returnAt - 1e-6 {
                        // 回来的那一刻又废掉几条；地址再过 0.1 秒才配好。
                        for lane in lossOnReturn {
                            switch lane {
                            case .c2p: await carLink(port: 10922, 0)?.cut(.lostLocally)
                            case .p2c: await carLink(port: 10922, 1)?.cut(.lostLocally)
                            case .control: await carLink(port: 10711)?.cut(.lostLocally)
                            }
                        }
                        lossOnReturn = []
                        await step(2)
                        wifiIP.set(HotspotDropReplayTests.phoneAddress)
                        if reportedDown { connectivity.set(.up) }
                        await faults.endOutage()
                        wifiDownSince = nil
                        reportedDown = false
                    }
                }
                // 假手机看配件连接上来了什么。
                let invites = await host.startSessions()
                for network in invites.dropFirst(seenInvites) {
                    if network == "Car-AP" {
                        outcome.invitedPhoneAgain += 1
                        // 在网上收到的才作数；0.2 秒后来连。
                        let connected = await phone.isConnected
                        if wifiDownSince == nil, phoneComesBackWhenAsked, !connected, phoneDueAt == nil {
                            phoneDueAt = nowSeconds + 0.2
                        }
                    } else if wifiDownSince == nil {
                        // 带占位名的：踢 Wi‑Fi。按实测长断网时序，0.4 秒后掉网、37.8 秒才回来。
                        await step(8)
                        wifiIP.set(nil)
                        faults.beginOutage(closes: .neverReachPeer)
                        wifiDownSince = nowSeconds
                        returnAt = nowSeconds + 37.8
                        reportedDown = false
                    }
                }
                seenInvites = invites.count
                if let due = phoneDueAt, nowSeconds >= due - 1e-6, wifiDownSince == nil {
                    phoneDueAt = nil
                    try await phone.connect(to: self, streamConnectionID: nextConnection)
                    nextConnection += 1
                    outcome.phoneBackAfter = nowSeconds - cutAt
                }
                await observe()
                if outcome.pictureBackAfter == nil, outcome.phoneBackAfter != nil {
                    let streaming = await isStreaming()
                    let fromTheNewCall = await carGotAPictureFromTheNewCall()
                    if streaming, fromTheNewCall { outcome.pictureBackAfter = nowSeconds - cutAt }
                }
                if outcome.pictureBackAfter != nil || outcome.failure != nil {
                    // 再走一秒，看它稳不稳。
                    await step(20)
                    await observe()
                    break
                }
            }
            outcome.kicks = kicksSoFar() - kicksBefore
            outcome.heldClosedBy = notes.snapshot().dropFirst(notesBefore)
                .filter { $0.topic == "easyconn.held.closed" }.compactMap { $0["by"] }
            return outcome
        }

        private func step(_ count: Int) async {
            for _ in 0..<count { await step() }
        }

        /// 车机收到过手机这一通（断了之后重新连上来的那一通）出的画面：这一通的每一幅里都带着它的号。
        private func carGotAPictureFromTheNewCall() async -> Bool {
            guard let mark = await phone.callMark else { return false }
            return await car.recorder.frames.contains { frame in
                guard case .video(let video) = frame else { return false }
                return video.annexB.suffix(1) == Data([mark])
            }
        }

        func finish() async {
            await phone.drop()
            await controller.stopCasting()
            for link in faults.links() { await link.releasePeer() }
        }
    }

    /// 假手机的车载界面那一头：连进控制口、出画面、断开。每一通出的画面末尾带着这一通的号，车机那头认得出
    /// 是哪一通的。
    actor Phone {
        private var opened: VirtualCarPlayPhone.Opened?
        private var media: (any Transport)?
        private var key: Data?
        private var counter: UInt64 = 0
        private(set) var callMark: UInt8?
        /// 接收端要了关键帧（或者别的命令来了）：下一幅出关键帧。
        private let wantsKeyframe = ReassocAtomicBox<Bool>(false)

        var isConnected: Bool { opened != nil }

        func connect(to rig: Rig, streamConnectionID: UInt64) async throws {
            let wantsKeyframe = self.wantsKeyframe
            let opened = try await VirtualCarPlayPhone.open(
                env: rig.runtime, controlEndpoint: rig.config.controlEndpoint, host: "carplay-receiver",
                controllerID: rig.controllerID, controllerLTSK: rig.controllerKey.privateKey,
                accessoryLTPK: rig.accessory.publicKey, streamConnectionID: streamConnectionID,
                wantsAudio: false, order: .observed, answersCommands: true
            ) { _ in wantsKeyframe.set(true) }
            let media = try await rig.runtime.fabric.connect(
                to: TransportEndpoint("carplay-receiver:\(opened.dataPort)"))
            self.opened = opened
            self.media = media
            key = VirtualCarPlayPhone.streamKey(secret: opened.secret, connectionID: streamConnectionID)
            counter = 0
            callMark = UInt8(truncatingIfNeeded: streamConnectionID)
            try await media.send(
                VirtualCarPlayPhone.configRecord(
                    sps: Data([0x67, 0x42, 0x00, 0x1F, 0xAB]), pps: Data([0x68, 0xCE, 0x3C, 0x80])))
            wantsKeyframe.set(true)
            await showOnePicture()
        }

        /// 出一幅：被要了关键帧就出关键帧，不然出增量帧。没连着什么都不做。
        func showOnePicture() async {
            guard let media, let key, let callMark else { return }
            let keyframe = wantsKeyframe.get()
            wantsKeyframe.set(false)
            let picture =
                Data([0x00, 0x00, 0x00, 0x01, keyframe ? 0x65 : 0x41, 0x88])
                + Data([UInt8(truncatingIfNeeded: counter), callMark])
            if let record = try? VirtualCarPlayPhone.sealedRecord(picture, counter: counter, key: key) {
                try? await media.send(record)
                counter += 1
            }
        }

        func drop() async {
            await media?.close()
            opened?.eventTask?.cancel()
            await opened?.event?.close()
            await opened?.control.close()
            opened = nil
            media = nil
            key = nil
        }
    }
}
