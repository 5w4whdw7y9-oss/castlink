import CarPlayLoopback
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation

/// 实验性本机 CarPlay 内容源（纯 Swift 平台无关层）。
///
/// 职责边界：
/// - 对外实现统一的 `ProjectionSource`（`id = SourceID("carplay.same-device")`），与各宿共用 `SessionCoordinator`。
/// - 协议接收面复用既有跨平台 `CarPlayLoopbackSource`；真机同机触发（iAP2 / CoreAccessories）与
/// 配件身份挂载分别由 `SameDeviceActivator` 与 `CarPlayIdentityStore` 端口顶住。
/// - 启动次序：先确认身份已导入与触发器可用（不可用时零监听、零广告），再先开监听与 Bonjour 广告，
/// 最后激活 iAP2（防止手机在监听口就绪前连回吃拒）。
/// - 全部诊断字段只记固定原因代号（零自由文本 `"\(error)"`、零敏感字节）。
/// - 并发 `stop` 时后到者等待正在进行的收尾完成后才返回。
public final class CarPlaySameDeviceSource: ProjectionSource, Sendable {
    /// 启动同机内容源时附带的一次性诊断路由探针（非阻塞；返回的可取消句柄在 `stop` 时调用）。
    public typealias RouteProbeStarter =
        @Sendable (_ notes: (any DiagnosticNotes)?) -> (@Sendable () -> Void)?

    public let id = SourceID("carplay.same-device")
    public let capabilities: SourceCapabilities

    private let identityStore: any CarPlayIdentityStore
    private let activator: any SameDeviceActivator
    private let config: CarPlaySameDeviceConfig
    private let authSetup: (@Sendable (Data) throws -> Data)?
    private let onPairing: (@Sendable (_ controllerID: Data, _ publicKey: Data) -> Void)?
    private let peerAdmission: PeerAdmission?
    private let localIPv4Fallback: String?
    private let audioDecoderFactory: any CarPlayAudioDecoderFactory
    private let audioEncoderFactory: any CarPlayAudioEncoderFactory
    private let dropPhoneAfter: TimeSpan?
    private let routeProbe: RouteProbeStarter?
    private let state = State()
    private let lastEndingBox = LastEndingBox()
    private let lastInterruptionBox = LastInterruptionBox()
    private let activityBox = ActivityBox()
    private let displayBox = DisplayBox()
    private let microphoneBridge = MicrophoneBridge()

    private final class DisplayBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: SourceDisplay?

        var value: SourceDisplay? { lock.withLock { stored } }
        func set(_ newValue: SourceDisplay?) { lock.withLock { stored = newValue } }
    }

    private final class LastEndingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: ContentSourceEnding?

        var value: ContentSourceEnding? { lock.withLock { stored } }
        func set(_ newValue: ContentSourceEnding?) { lock.withLock { stored = newValue } }
    }

    private final class LastInterruptionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: ContentSourceInterruption?

        var value: ContentSourceInterruption? { lock.withLock { stored } }
        func set(_ newValue: ContentSourceInterruption?) { lock.withLock { stored = newValue } }
    }

    private final class ActivityBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: SourceActivity = .idle
        private var observer: (@Sendable (SourceActivity) -> Void)?

        func observe(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
            let existing = lock.withLock { () -> SourceActivity in
                observer = onChange
                return current
            }
            if existing != .idle { onChange(existing) }
        }

        func update(_ next: SourceActivity) {
            let callback = lock.withLock { () -> (@Sendable (SourceActivity) -> Void)? in
                guard next != current else { return nil }
                current = next
                return observer
            }
            callback?(next)
        }

        /// 合并激活器上报的活动状态，保留本次启动里已锁存的 `phoneHasConnected`、`hasAskedPhone`，和接收端那一头
        /// 才知道的 `phoneWithholdsAudio`（激活器不管声音流）。
        func updateFromActivator(_ next: SourceActivity) {
            let result = lock.withLock { () -> ((@Sendable (SourceActivity) -> Void)?, SourceActivity)? in
                var merged = next
                merged.phoneHasConnected = current.phoneHasConnected || next.phoneHasConnected
                merged.hasAskedPhone = current.hasAskedPhone || next.hasAskedPhone
                merged.phoneWithholdsAudio = current.phoneWithholdsAudio
                guard merged != current else { return nil }
                current = merged
                return (observer, merged)
            }
            if let (callback, merged) = result { callback?(merged) }
        }

        /// 手机控制口连入时当场锁存 `phoneHasConnected = true`，直到本次启动结束才清回 false。
        func markPhoneConnected() {
            let result = lock.withLock { () -> ((@Sendable (SourceActivity) -> Void)?, SourceActivity)? in
                guard !current.phoneHasConnected else { return nil }
                var merged = current
                merged.phoneHasConnected = true
                current = merged
                return (observer, merged)
            }
            if let (callback, merged) = result { callback?(merged) }
        }

        /// 手机这一通里画面起来了、声音一路都没开（或者不再是这样了）：见 `SourceActivity.phoneWithholdsAudio`。
        func setPhoneWithholdsAudio(_ withholds: Bool) {
            let result = lock.withLock { () -> ((@Sendable (SourceActivity) -> Void)?, SourceActivity)? in
                guard current.phoneWithholdsAudio != withholds else { return nil }
                var merged = current
                merged.phoneWithholdsAudio = withholds
                current = merged
                return (observer, merged)
            }
            if let (callback, merged) = result { callback?(merged) }
        }

        func resetSilently() {
            lock.withLock { current = .idle }
        }
    }

    /// 看手机这一通里开没开过声音流：画面那一路起来的时候一路声音都没要过，就是手机没把声音交给投屏
    /// （`SourceActivity.phoneWithholdsAudio`）。同一通里要过一次就算数（锁屏停了画面再起不重算）；换一通重算。
    ///
    /// 只认现在这一通的事：通话的代次只增不减，旧的一通（已经被顶掉、已经结束）晚到的事不算——不然上一通
    /// 要过的声音流会被记到新的一通名下。比现在新的一通，它的「开始」没听到也照新的一通算。
    final class AudioOfferWatch: @unchecked Sendable {
        private let lock = NSLock()
        /// 听到过的最新一通；一通都没有时是 0。
        private var call = 0
        /// 那一通已经结束了（或者还一通都没有）。
        private var over = true
        private var audioSetUp = false

        /// 接收端上出了这件事之后，「画面起来了、声音一路都没开」成不成立；和这件事无关的、不是现在这一通的为 nil。
        func withholdsAudio(after event: CarPlayLoopbackSource.ReceiverEvent) -> Bool? {
            lock.withLock {
                switch event {
                case .callStarted(let started):
                    guard started >= call else { return nil }
                    begin(started)
                    return false
                case .callEnded(let ended):
                    guard ended == call, !over else { return nil }
                    over = true
                    audioSetUp = false
                    return false
                case .audioSetUp(let asking, _):
                    guard isCurrent(asking) else { return nil }
                    audioSetUp = true
                    return false
                case .videoStarted(let showing):
                    guard isCurrent(showing) else { return nil }
                    return !audioSetUp
                case .videoStopped, .eventChannelOpened, .eventChannelClosed, .listenerLost:
                    return nil
                }
            }
        }

        private func isCurrent(_ id: Int) -> Bool {
            if id > call { begin(id) }
            return id == call && !over
        }

        private func begin(_ id: Int) {
            call = id
            over = false
            audioSetUp = false
        }
    }

    private final class MicrophoneBridge: @unchecked Sendable {
        private let lock = NSLock()
        private let order = NSLock()
        private let broadcast = StateBroadcast<MicrophoneRequest?>(initial: .some(nil))
        private var loopback: CarPlayLoopbackSource?
        private var latest: MicrophoneRequest?
        private var relayTask: Task<Void, Never>?

        func subscribe() -> AsyncStream<MicrophoneRequest?> {
            broadcast.subscribe()
        }

        func deliver(_ audio: MicrophoneAudio) {
            let current = lock.withLock { loopback }
            current?.deliverMicrophoneAudio(audio)
        }

        func attach(_ source: CarPlayLoopbackSource) {
            let requests = source.microphoneRequests()
            let oldTask = lock.withLock { () -> Task<Void, Never>? in
                let previous = relayTask
                relayTask = nil
                loopback = source
                return previous
            }
            oldTask?.cancel()
            let task = Task { [weak self] in
                for await request in requests {
                    if Task.isCancelled { break }
                    self?.publish(request, from: source)
                }
                if !Task.isCancelled {
                    self?.publish(nil, from: source)
                }
            }
            let accepted = lock.withLock { () -> Bool in
                guard loopback === source else { return false }
                relayTask = task
                return true
            }
            if !accepted {
                task.cancel()
            }
        }

        func detach() {
            let oldTask = lock.withLock { () -> Task<Void, Never>? in
                let task = relayTask
                relayTask = nil
                loopback = nil
                return task
            }
            oldTask?.cancel()
            order.withLock {
                guard latest != nil else { return }
                latest = nil
                broadcast.send(nil)
            }
        }

        private func publish(_ next: MicrophoneRequest?, from source: CarPlayLoopbackSource) {
            order.withLock {
                guard lock.withLock({ loopback === source }), next != latest else { return }
                latest = next
                broadcast.send(next)
            }
        }
    }

    public init(
        identityStore: any CarPlayIdentityStore = MissingIdentityStore(),
        activator: any SameDeviceActivator = UnavailableActivator(),
        config: CarPlaySameDeviceConfig = CarPlaySameDeviceConfig(),
        capabilities: SourceCapabilities = SourceCapabilities(
            codecs: [.h264, .h265], maxWidth: CarPlayReceiverInfo.maxDisplaySide, maxHeight: 2160,
            maxFPS: 60, providesAudio: true),
        authSetup: (@Sendable (Data) throws -> Data)? = nil,
        onPairing: (@Sendable (_ controllerID: Data, _ publicKey: Data) -> Void)? = nil,
        peerAdmission: PeerAdmission? = nil,
        localIPv4Fallback: String? = nil,
        audioDecoderFactory: any CarPlayAudioDecoderFactory = PassthroughPCMAudioDecoderFactory(),
        audioEncoderFactory: any CarPlayAudioEncoderFactory = PassthroughPCMAudioEncoderFactory(),
        dropPhoneAfter: TimeSpan? = nil,
        routeProbe: RouteProbeStarter? = nil
    ) {
        self.identityStore = identityStore
        self.activator = activator
        self.config = config
        // 启动调用返回时手机的系统还没连过来：第一帧画面要等它（`SourceCapabilities.firstPictureComesLater`）。
        // `declaresAudio == false`（「投屏时传输声音」关着开的投：声音留给手机自己走）时对外声明不提供音频，/info 与 Bonjour TXT 均关闭音频能力。
        let effectiveCapabilities = SourceCapabilities(
            codecs: capabilities.codecs,
            maxWidth: capabilities.maxWidth,
            maxHeight: capabilities.maxHeight,
            maxFPS: capabilities.maxFPS,
            providesAudio: capabilities.providesAudio && config.declaresAudio)
        self.capabilities = effectiveCapabilities.whoseFirstPictureComesLater()
        self.authSetup = authSetup
        self.onPairing = onPairing
        self.peerAdmission = peerAdmission
        self.localIPv4Fallback = localIPv4Fallback
        self.audioDecoderFactory = audioDecoderFactory
        self.audioEncoderFactory = audioEncoderFactory
        self.dropPhoneAfter = dropPhoneAfter
        self.routeProbe = routeProbe
    }

    /// 便捷装配：将平台边界端口（`IAP2ByteTransport` + `CarPlayAuthSigner`）组装为完整的同机源。
    ///
    /// 真机侧只需传入 `CoreAccessoriesIAP2Transport` 与 `KeychainCarPlayAuthSigner` 即可替换仿真桩。
    public static func liveIAP2(
        identityStore: any CarPlayIdentityStore,
        transport: any IAP2ByteTransport,
        transportType: UInt8 = IAP2SameDeviceActivator.wifiTransportType,
        signer: any CarPlayAuthSigner,
        localAddress: String,
        localAddressKind: IAP2SameDeviceActivator.LocalAddressKind? = nil,
        wifi: IAP2WiFiParameters? = nil,
        clock: any TimeSource,
        timings: IAP2SameDeviceActivator.Timings = IAP2SameDeviceActivator.Timings(),
        currentWiFiAddress: (@Sendable () -> String?)? = nil,
        currentLocalAddress: (@Sendable () -> String?)? = nil,
        lastReportedWiFi: CarPlayLastReportedWiFiStore? = nil,
        config: CarPlaySameDeviceConfig = CarPlaySameDeviceConfig(),
        capabilities: SourceCapabilities = SourceCapabilities(
            codecs: [.h264, .h265], maxWidth: CarPlayReceiverInfo.maxDisplaySide, maxHeight: 2160,
            maxFPS: 60, providesAudio: true),
        authSetup: (@Sendable (Data) throws -> Data)? = nil,
        onPairing: (@Sendable (_ controllerID: Data, _ publicKey: Data) -> Void)? = nil,
        peerAdmission: PeerAdmission? = nil,
        audioDecoderFactory: any CarPlayAudioDecoderFactory = PassthroughPCMAudioDecoderFactory(),
        audioEncoderFactory: any CarPlayAudioEncoderFactory = PassthroughPCMAudioEncoderFactory(),
        dropPhoneAfter: TimeSpan? = nil,
        routeProbe: RouteProbeStarter? = nil,
        notes: (any DiagnosticNotes)? = nil
    ) -> CarPlaySameDeviceSource {
        let activator = IAP2SameDeviceActivator(
            transport: transport,
            transportType: transportType,
            signer: signer,
            localAddress: localAddress,
            localAddressKind: localAddressKind,
            wifi: wifi,
            clock: clock,
            timings: timings,
            currentWiFiAddress: currentWiFiAddress,
            currentLocalAddress: currentLocalAddress,
            lastReportedWiFi: lastReportedWiFi,
            notes: notes)
        return CarPlaySameDeviceSource(
            identityStore: identityStore,
            activator: activator,
            config: config,
            capabilities: capabilities,
            authSetup: authSetup,
            onPairing: onPairing,
            peerAdmission: peerAdmission,
            localIPv4Fallback: localAddress,
            audioDecoderFactory: audioDecoderFactory,
            audioEncoderFactory: audioEncoderFactory,
            dropPhoneAfter: dropPhoneAfter,
            routeProbe: routeProbe)
    }

    public func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<
        MediaFrame
    > {
        // 第一闸门：未导入或暂时读不出配件身份立即降级，绝不打开监听、不发布 Bonjour、不触碰触发端口。
        switch identityStore.status {
        case .imported:
            break
        case .unreadable:
            env.notes?.note("carplay.same_device.identity_unreadable", [:])
            throw CarPlaySameDeviceError.identityUnreadable
        case .missing:
            env.notes?.note("carplay.same_device.identity_missing", [:])
            throw CarPlaySameDeviceError.identityMissing
        }

        // 等上一轮仍在收尾的 stop 走完再启动，避免抢同一批端口。
        await state.waitIfStopping()

        guard await state.beginStarting(notes: env.notes) else {
            throw CarPlaySameDeviceError.alreadyRunning
        }
        lastEndingBox.set(nil)
        lastInterruptionBox.set(nil)
        let preHoldWiFi = holdsSinkUntilWiFiReady
        activityBox.update(preHoldWiFi ? SourceActivity(isReconnectingWiFi: true) : .idle)
        var startedSuccessfully = false
        defer {
            if !startedSuccessfully {
                activityBox.update(.idle)
            }
        }

        // 按参考范围规整报给手机的屏幕尺寸（320–3840 偶数、面积 ≤ 3840×2160），
        // 确保 /info 声明的像素尺寸与触控 HID 逻辑坐标系完全一致；发生规整时记诊断供判读。
        let (sanitizedW, sanitizedH) = CarPlayReceiverInfo.sanitizedDisplaySize(
            width: prefer.width, height: prefer.height)
        let effectivePrefer: NegotiatedFormat
        if sanitizedW != prefer.width || sanitizedH != prefer.height {
            env.notes?.note(
                "carplay.same_device.display_clamped",
                [
                    "requested": "\(prefer.width)x\(prefer.height)",
                    "used": "\(sanitizedW)x\(sanitizedH)",
                ])
            effectivePrefer = NegotiatedFormat(
                width: sanitizedW, height: sanitizedH, fps: prefer.fps,
                videoCodec: prefer.videoCodec, hasAudio: prefer.hasAudio)
        } else {
            effectivePrefer = prefer
        }

        let request = SameDeviceActivationRequest(
            deviceName: config.deviceName,
            deviceID: config.deviceID,
            controlPort: config.controlPort,
            prefer: effectivePrefer,
            usesPersonalHotspot: config.usesPersonalHotspot,
            sendsWiFiInHotspot: config.sendsWiFiInHotspot)

        // 第二闸门：若触发器本身不可用（如默认 UnavailableActivator），在开监听前直接干净失败。
        if !activator.isAvailable {
            do {
                _ = try await activator.activate(request: request)
            } catch let error as CarPlaySameDeviceError {
                await state.abortStarting()
                env.notes?.note(
                    "carplay.same_device.activator_unavailable",
                    ["code": error.diagnosticCode])
                throw error
            } catch {
                await state.abortStarting()
                let code = CarPlayDiagnosticCode.classify(error)
                env.notes?.note("carplay.same_device.activate_failed", ["code": code])
                throw CarPlaySameDeviceError.activationFailed(code)
            }
        }

        let mediaHooks: CarPlayMediaHooks
        if let datagrams = env.datagrams {
            mediaHooks = CarPlaySameDeviceMediaHooks.make(
                datagrams: datagrams,
                clock: env.clock,
                decoderFactory: audioDecoderFactory,
                encoderFactory: audioEncoderFactory,
                forwardsVoiceAudio: config.declaresAudio && config.forwardsVoiceAudio,
                forwardsSiriAudio: config.declaresAudio && config.forwardsSiriAudio,
                enablesMicrophoneUplink: config.declaresAudio && config.enablesMicrophoneUplink,
                enablesSiriMicrophoneUplink: config.declaresAudio && config.enablesSiriMicrophoneUplink,
                usesStandardAudioFeedback: config.usesStandardAudioFeedback,
                localIPv4Fallback: localIPv4Fallback,
                peerAdmission: peerAdmission,
                notes: env.notes)
        } else {
            mediaHooks = CarPlayMediaHooks()
        }

        let effectiveWidthMM: Double
        let effectiveHeightMM: Double?
        if let explicitWidth = config.widthPhysicalMM {
            effectiveWidthMM = explicitWidth
            // 调试参数显式覆盖宽度时，仅当同时显式给了高度才传高度，否则按显式宽度等比折算。
            effectiveHeightMM = config.heightPhysicalMM
        } else if let productDisplay = displayBox.value,
            CarPlayReceiverInfo.acceptsPhysicalWidthMM(productDisplay.physicalWidthMM)
        {
            effectiveWidthMM = productDisplay.physicalWidthMM
            effectiveHeightMM = config.heightPhysicalMM ?? productDisplay.physicalHeightMM
        } else {
            effectiveWidthMM = CarPlayReceiverInfo.defaultPhysicalWidthMM
            effectiveHeightMM = config.heightPhysicalMM
        }
        let effectiveCornerMasks = config.cornerMasks || (displayBox.value?.cornerMasks ?? false)
        let effectiveDeclaresSafeArea = config.declaresSafeArea && !effectiveCornerMasks
        let display = CarPlayDisplayDeclaration(
            widthPhysicalMM: effectiveWidthMM,
            declaresSafeArea: effectiveDeclaresSafeArea,
            enabledFeatures: config.enabledCarPlayFeatures,
            heightPhysicalMM: effectiveHeightMM,
            cornerMasks: effectiveCornerMasks,
            declaresPhysicalSize: config.declaresPhysicalSize)
        let loopback = CarPlayLoopbackSource(
            controlEndpoint: config.controlEndpoint,
            mediaEndpoint: config.mediaEndpoint,
            eventEndpoint: config.eventEndpoint,
            audioEndpoint: config.audioEndpoint,
            accessoryID: config.accessoryID,
            accessoryLTSK: config.accessoryLTSK,
            accessoryLTPK: config.accessoryLTPK,
            knownControllers: config.knownControllers,
            setupPIN: config.setupPIN,
            deviceName: config.deviceName,
            deviceID: config.deviceID,
            capabilities: capabilities,
            authSetup: authSetup,
            media: mediaHooks,
            peerAdmission: peerAdmission,
            display: display,
            videoBackpressureEnabled: config.enablesVideoBackpressure,
            yieldsMainAudio: config.yieldsMainAudio && config.declaresAudio,
            initialNightMode: config.initialNightMode)
        if let onPairing {
            loopback.observePairing(onPairing)
        }
        // 在开监听前先装上控制口接入/离开观察者，避免手机在 activator.activate 返回前就已连入或早断而漏处理。
        let controlAcceptedLatch = ControlAcceptedLatch()
        loopback.observeControlConnections { [weak self, weak loopback] in
            self?.activityBox.markPhoneConnected()
            Task {
                await controlAcceptedLatch.recordAccepted()
                // 若接入任务晚于离开任务运行、此刻控制口已空，按离开再过一遍收口。
                if let loopback, !loopback.hasControlConnection {
                    await controlAcceptedLatch.recordLost(stillGone: { !loopback.hasControlConnection })
                }
            }
        }
        loopback.observeControlDepartures { [weak loopback] in
            guard let loopback, !loopback.hasControlConnection else { return }
            Task {
                await controlAcceptedLatch.recordLost(stillGone: { !loopback.hasControlConnection })
            }
        }
        // 向手机报了投屏音频的才看「手机开没开声音流」：没报的（「投屏时传输声音」关着开的投）本来就不该有。
        // 也在开监听之前装上：认得这台配件的手机不等请就自己连进来，下面广播、激活的那两段等待里它已经能把
        // 声音流要完。等到后面才开始听的话那一声就漏了，画面随后起来时会被当成「一路声音都没开」。后面装的
        // 那个观察者接着喂同一只表，换手的时候一件事只进其中一个。
        let audioOffer = config.declaresAudio ? AudioOfferWatch() : nil
        if let audioOffer {
            loopback.observeReceiver { [weak self] event in
                if let withholds = audioOffer.withholdsAudio(after: event) {
                    self?.activityBox.setPhoneWithholdsAudio(withholds)
                }
            }
        }

        // 1. 先开好全部监听口（避免手机收到 0x4301 回连时端口还没听上）。
        let loopbackStream: AsyncStream<MediaFrame>
        do {
            loopbackStream = try await loopback.start(prefer: effectivePrefer, env: env)
        } catch is CancellationError {
            await state.abortStarting()
            throw CancellationError()
        } catch {
            await state.abortStarting()
            let code = CarPlayDiagnosticCode.classify(error)
            env.notes?.note(
                "carplay.same_device.loopback_start_failed",
                ["code": code])
            throw CarPlaySameDeviceError.loopbackStartFailed(code)
        }

        // 控制口实际开在哪个端口：配的端口被别人占着时（手机上另一个用同样端口的应用还开着），接收端和参考实现
        // 一样退到系统分配的端口上。广播和请手机来连的那条报文都得用实际的这个数，不能用配置里写的。
        let controlPort = loopback.listeningPorts?.control ?? config.controlPort

        // 2. 发布 Bonjour _airplay._tcp（完整 8 键 TXT；瞬时失败只记代号，不拆活跃会话）。
        var registration: (any ServiceRegistration)?
        if config.advertisesAirPlayService, let advertiser = env.serviceAdvertiser {
            let infoConfig = CarPlayReceiverInfo.Config(
                name: config.deviceName,
                deviceID: config.deviceID,
                width: effectivePrefer.width,
                height: effectivePrefer.height,
                maxFPS: effectivePrefer.fps,
                audioEnabled: capabilities.providesAudio,
                hevc: effectivePrefer.videoCodec == .h265,
                widthPhysicalMM: effectiveWidthMM,
                safeArea: effectiveDeclaresSafeArea,
                heightPhysicalMM: effectiveHeightMM,
                cornerMasks: effectiveCornerMasks)
            // Bonjour TXT 的 pi 使用独立可打印 UUID（与 pair-setup M6 / pair-verify M2 一致），
            // deviceid 使用本地管理单播 MAC，两者彻底分离。
            let txt = CarPlayReceiverInfo.bonjourTXT(
                config: infoConfig,
                pairingID: config.pairingID,
                publicKey: config.accessoryLTPK)
            let advertisement = ServiceAdvertisement(
                name: config.deviceName,
                type: ServiceType("_airplay._tcp"),
                port: controlPort,
                txt: txt)
            do {
                registration = try await Self.advertiseWithTimeout(
                    advertisement, advertiser: advertiser, clock: env.clock,
                    timeout: config.advertiseTimeout)
                env.notes?.note(
                    "carplay.same_device.advertised",
                    ["port": "\(controlPort)"])
            } catch is CancellationError where Task.isCancelled {
                await loopback.stop()
                await state.abortStarting()
                throw CancellationError()
            } catch {
                env.notes?.note(
                    "carplay.same_device.advertise_failed",
                    ["code": CarPlayDiagnosticCode.classify(error)])
            }
        }

        // 2b. 被动浏览 `_carplay-ctrl._tcp`（只记个数，不记实例名/地址）。
        let controlServiceBrowseTask: Task<Void, Never>? = env.serviceBrowser.map { browser in
            Self.startControlServiceBrowser(browser, notes: env.notes)
        }

        // 3. 监听和广播都已就绪，现在激活本机 iAP2 端点；失败则立即回滚已开资源。
        let activationHandle: any SameDeviceActivationHandle
        do {
            if await state.isStopRequestedWhileStarting() {
                throw CancellationError()
            }
            var actual = request
            actual.controlPort = controlPort
            activationHandle = try await activator.activate(request: actual)
        } catch let error as CarPlaySameDeviceError {
            controlServiceBrowseTask?.cancel()
            await registration?.cancel()
            await loopback.stop()
            await state.abortStarting()
            if case .activatorUnavailable = error {
                env.notes?.note(
                    "carplay.same_device.activator_unavailable",
                    ["code": error.diagnosticCode])
            } else {
                env.notes?.note(
                    "carplay.same_device.activate_failed",
                    ["code": error.diagnosticCode])
            }
            throw error
        } catch is CancellationError {
            controlServiceBrowseTask?.cancel()
            await registration?.cancel()
            await loopback.stop()
            await state.abortStarting()
            throw CancellationError()
        } catch {
            controlServiceBrowseTask?.cancel()
            await registration?.cancel()
            await loopback.stop()
            await state.abortStarting()
            let code = CarPlayDiagnosticCode.classify(error)
            env.notes?.note("carplay.same_device.activate_failed", ["code": code])
            throw CarPlaySameDeviceError.activationFailed(code)
        }

        // 订阅接收端生命周期事件：
        // - 控制口 TCP 一 accepted 立即停 0x4301 3/6/9 s 重发；
        // - 配置了 authSetup 时以更严格的 videoStarted 取消 45 s 控制超时；
        // - 未配置 authSetup 时 callStarted / videoStarted 均可取消 45 s 控制超时；
        // - 收到 eventChannelClosed 时记结构化诊断。
        let iap2Handle = activationHandle as? IAP2ActivationHandle
        let notes = env.notes
        let serviceBrowser = env.serviceBrowser
        let requiresAuthSetup = authSetup != nil
        if let iap2Handle {
            await iap2Handle.observeActivity(deliverIdle: true) { [weak self, weak loopback] activity in
                self?.activityBox.updateFromActivator(activity)
                if activity.isRecallingPhone, let self, let loopback, let serviceBrowser {
                    Task { [weak self, weak loopback] in
                        guard !Task.isCancelled, let self, let loopback else { return }
                        await self.state.restartControlServiceBrowserIfNeeded(
                            for: loopback, browser: serviceBrowser, notes: notes)
                    }
                }
            }
            await controlAcceptedLatch.attach(iap2Handle)
        }
        loopback.observeReceiver { [weak self, weak loopback] event in
            if let withholds = audioOffer?.withholdsAudio(after: event) {
                self?.activityBox.setPhoneWithholdsAudio(withholds)
            }
            switch event {
            case .callStarted(let call):
                notes?.note("carplay.same_device.call_started", ["call": "\(call)"])
                if !requiresAuthSetup, let iap2Handle {
                    Task { await iap2Handle.notifyControlConnected() }
                }
            case .videoStarted(let call):
                notes?.note("carplay.same_device.video_started", ["call": "\(call)"])
                if let iap2Handle {
                    Task { await iap2Handle.notifyControlConnected() }
                }
            case .videoStopped(let call):
                notes?.note("carplay.same_device.video_stopped", ["call": "\(call)"])
            case .audioSetUp:
                break
            case .callEnded(let call):
                notes?.note("carplay.same_device.call_ended", ["call": "\(call)"])
            case .eventChannelOpened(let call):
                notes?.note("carplay.same_device.event_channel_opened", ["call": "\(call)"])
            case .eventChannelClosed(let call, let videoStillUp):
                notes?.note(
                    "carplay.same_device.event_channel_closed",
                    ["call": "\(call)", "videoStillUp": videoStillUp ? "1" : "0"])
            case .listenerLost(let name, let loss):
                notes?.note(
                    "carplay.same_device.listener_lost",
                    ["name": name, "loss": loss.rawValue])
                self?.lastInterruptionBox.set(.phoneDidNotReturn)
                Task { [weak self, weak loopback] in
                    guard let self, let loopback else { return }
                    await self.stopIfCurrent(loopback: loopback, reason: "listener_lost_\(name)")
                }
            }
        }

        let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
        guard
            let generation = await state.activate(
                loopback: loopback, handle: activationHandle, registration: registration,
                continuation: continuation, controlServiceBrowseTask: controlServiceBrowseTask,
                notes: env.notes)
        else {
            // 启动期间收到显式 stop：先回滚本次已打开的资源，再通知等待中的 stop 放行。
            controlServiceBrowseTask?.cancel()
            microphoneBridge.detach()
            loopback.observePairing(nil)
            loopback.observeControlConnections(nil)
            loopback.observeControlDepartures(nil)
            loopback.observeReceiver(nil)
            await registration?.cancel()
            await loopback.stop()
            await activationHandle.deactivate()
            activityBox.update(.idle)
            continuation.finish()
            await state.abortStarting()
            throw CancellationError()
        }
        startedSuccessfully = true
        if config.declaresAudio && (config.enablesMicrophoneUplink || config.enablesSiriMicrophoneUplink) {
            microphoneBridge.attach(loopback)
        }
        if let cancelProbe = routeProbe?(env.notes) {
            await state.attachRouteProbeCancel(generation: generation, cancel: cancelProbe)
        }

        var startedFields: [DiagnosticNote.Field] = [
            DiagnosticNote.Field("width", "\(effectivePrefer.width)"),
            DiagnosticNote.Field("height", "\(effectivePrefer.height)"),
            DiagnosticNote.Field("fps", "\(effectivePrefer.fps)"),
        ]
        if config.declaresPhysicalSize {
            startedFields.append(
                DiagnosticNote.Field(
                    "widthMM",
                    CarPlayReceiverInfo.physicalMMText(
                        CarPlayReceiverInfo.effectivePhysicalWidthMM(effectiveWidthMM))))
            if let effectiveHeightMM, CarPlayReceiverInfo.acceptsPhysicalWidthMM(effectiveHeightMM) {
                startedFields.append(
                    DiagnosticNote.Field(
                        "heightMM", CarPlayReceiverInfo.physicalMMText(effectiveHeightMM)))
            }
        } else {
            startedFields.append(DiagnosticNote.Field("physicalSize", "0"))
        }
        startedFields.append(
            DiagnosticNote.Field("hotspot", config.usesPersonalHotspot ? "1" : "0"))
        // 声音那几项每一遍都直接记，不靠「没有这一项 = 默认」去反推：`audio` 向手机报没报投屏
        // 音频；报了的再记 `voiceAudio`（语音那几路转不转给接收端）。
        startedFields.append(DiagnosticNote.Field("audio", config.declaresAudio ? "1" : "0"))
        if config.declaresAudio {
            startedFields.append(DiagnosticNote.Field("voiceAudio", config.forwardsVoiceAudio ? "1" : "0"))
        }
        if config.declaresAudio, config.enablesSiriMicrophoneUplink || config.forwardsSiriAudio {
            startedFields.append(DiagnosticNote.Field("siriCarMic", "1"))
        }
        env.notes?.record(DiagnosticNote(topic: "carplay.same_device.started", fields: startedFields))

        let dropDelay = dropPhoneAfter
        let clock = env.clock
        let mediaTask = Task { [weak self] in
            var loggedFirstVideo = false
            for await frame in loopbackStream {
                if Task.isCancelled { break }
                if !loggedFirstVideo, case .video(let video) = frame {
                    loggedFirstVideo = true
                    if let self {
                        await self.state.stopControlServiceBrowser(generation: generation)
                    }
                    notes?.note(
                        "carplay.same_device.first_video_frame",
                        [
                            "codec": "\(video.codec)",
                            "keyframe": video.keyframe ? "1" : "0",
                            "bytes": "\(video.annexB.count)",
                        ])
                    if let dropDelay, dropDelay.nanos > 0, let self {
                        let token = clock.schedule(after: dropDelay) { [weak self] in
                            guard let self else { return }
                            Task { await self.dropPhoneIfCurrent(generation: generation) }
                        }
                        await self.state.attachDropPhoneTimer(generation: generation, token: token)
                    }
                }
                continuation.yield(frame)
            }
            if !Task.isCancelled {
                continuation.finish()
            }
        }

        let activatorTask = Task { [weak self] in
            for await event in activationHandle.events {
                switch event {
                case .controlConnected:
                    if let self {
                        await self.state.stopControlServiceBrowser(generation: generation)
                    }
                    env.notes?.note("carplay.same_device.control_connected", [:])
                case .ended(let reason):
                    let safeReason = Self.sanitizeReasonCode(reason)
                    let ending =
                        iap2Handle?.endingBeforeFirstPicture ?? Self.classifyEnding(reason: safeReason)
                    self?.lastEndingBox.set(ending)
                    self?.lastInterruptionBox.set(
                        safeReason == "control_reconnect_timeout" ? .phoneDidNotReturn : nil)
                    env.notes?.note("carplay.same_device.activator_ended", ["reason": safeReason])
                    await self?.stopIfCurrent(generation: generation, reason: "activator_ended")
                    return
                }
            }
            if !Task.isCancelled {
                env.notes?.note("carplay.same_device.activator_ended", ["reason": "stream_closed"])
                await self?.stopIfCurrent(generation: generation, reason: "activator_stream_closed")
            }
        }

        await state.attachTasks(
            generation: generation, mediaTask: mediaTask, activatorTask: activatorTask)

        return stream
    }

    public func inject(_ event: InputEvent) async {
        switch await state.resolveInputTarget() {
        case .loopback(let loopback):
            await loopback.inject(event)
        case .dropped(let notes):
            notes?.note("carplay.same_device.input_dropped", ["reason": "no_loopback"])
        }
    }

    public func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        guard config.enablesMicrophoneUplink || config.enablesSiriMicrophoneUplink else {
            return AsyncStream { continuation in
                continuation.yield(nil)
                continuation.finish()
            }
        }
        return microphoneBridge.subscribe()
    }

    public func deliverMicrophoneAudio(_ audio: MicrophoneAudio) {
        guard config.enablesMicrophoneUplink || config.enablesSiriMicrophoneUplink else { return }
        microphoneBridge.deliver(audio)
    }

    public func setSinkSuspended(_ suspended: Bool) async {
        if let loopback = await state.currentLoopback() {
            await loopback.setSinkSuspended(suspended)
        }
    }

    public var holdsSinkUntilWiFiReady: Bool {
        guard !config.usesPersonalHotspot || config.sendsWiFiInHotspot else { return false }
        return activator.expectsWiFiReassociateAtStart
    }

    public func setVideoBackpressure(_ active: Bool) async {
        if let loopback = await state.currentLoopback() {
            await loopback.setVideoBackpressure(active)
        }
    }

    /// 接收端的声音归不归它自己别的音源：告诉里面那台接收端，它在车载协议这一头把主声音从手机拿走 / 还回去
    /// （`CarPlayLoopbackSource.setReceiverHoldsAudio`；`config.yieldsMainAudio` 没开时它什么都不做）。
    /// 没启动时不理会——编排器在 `start` 返回之后才会来说。
    public func setReceiverHoldsAudio(_ held: Bool) async {
        if let loopback = await state.currentLoopback() {
            await loopback.setReceiverHoldsAudio(held)
        }
    }

    /// 手机把主声音要回去了没有：听里面那台接收端的。没启动时一个值都不出。
    public func audioReclaims() async -> AsyncStream<Void> {
        guard let loopback = await state.currentLoopback() else { return AsyncStream { $0.finish() } }
        return await loopback.audioReclaims()
    }

    /// 当前不支持会话中途动态改分辨率，返回 false 交由编排器按既有契约处理。
    public func reformat(to format: NegotiatedFormat) async -> Bool {
        await state.recordNote(
            DiagnosticNote(
                "carplay.same_device.reformat_unsupported",
                ["width": "\(format.width)", "height": "\(format.height)", "fps": "\(format.fps)"]))
        return false
    }

    /// 订阅同机源当前活动状态（如自动重关联 Wi‑Fi，供控制器转入 `SessionSnapshot.sourceActivity`）。
    public func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        activityBox.observe(onChange)
    }

    /// 接收控制器按目标屏幕像素算好的显示设定；未设显式覆写（如调试参数）时于紧接着的 `start` 生效。
    public func useDisplay(_ display: SourceDisplay) {
        displayBox.set(display)
    }

    /// 最近一次投屏一帧画面都没出就结束时的归因。
    /// 只读锁内已记下的结果立刻返回，不等网络、不等任何任务收尾；`stop` 前后与取消态均可安全调用。
    public func endingBeforeFirstPicture() async -> ContentSourceEnding? {
        lastEndingBox.value
    }

    /// 出过画面之后内容源自己结束时的中断归因：手机断开后重请超时答 `.phoneDidNotReturn`。
    public func endingAfterPicture() async -> ContentSourceInterruption? {
        lastInterruptionBox.value
    }

    /// 将激活器结束代号与阶段位翻成统一的 `ContentSourceEnding`。
    public static func classifyEnding(
        reason: String,
        linked: Bool = false,
        authenticated: Bool = false,
        identified: Bool = false,
        controlAccepted: Bool = false,
        hasWiFiCredentials: Bool = false,
        usesPersonalHotspot: Bool = false
    ) -> ContentSourceEnding? {
        switch reason {
        case "wifi_name_mismatch", "wifi_subnet_mismatch":
            return .wifiNameMismatch
        case "wifi_rejoin_timeout", "wifi_switch_timeout":
            return .wifiCredentialsFailed
        case "wifi_rejoin_timeout_on_car_wifi":
            return .wifiRejoinTimedOut
        case "wifi_rejoin_timeout_on_same_car_wifi":
            return .wifiRejoinedWithoutConnection
        case "control_connect_timeout":
            if controlAccepted { return .stalledAfterPhoneConnected }
            if usesPersonalHotspot && !hasWiFiCredentials { return .phoneDidNotConnectOnHotspot }
            if hasWiFiCredentials { return .wifiCredentialsFailed }
            return .phoneDidNotConnect
        case "session_start_timeout":
            if !linked { return .accessoryLinkNotOpened }
            if !authenticated { return .identityRejected }
            if identified { return .carPlayNotOffered }
            return nil
        case "auth_rejected":
            return .identityRejected
        default:
            if reason.hasPrefix("signer.") { return .identityRejected }
            return nil
        }
    }

    public func stop() async {
        await teardown(expectedGeneration: nil, reason: "explicit_stop")
    }

    private func stopIfCurrent(generation: UInt64, reason: String) async {
        await teardown(expectedGeneration: generation, reason: reason)
    }

    private func stopIfCurrent(loopback: CarPlayLoopbackSource, reason: String) async {
        guard let generation = await state.generation(for: loopback) else { return }
        await teardown(expectedGeneration: generation, reason: reason)
    }

    private func dropPhoneIfCurrent(generation: UInt64) async {
        guard let loopback = await state.currentLoopback(generation: generation) else { return }
        await loopback.hangUpOnPhone()
    }

    private func teardown(expectedGeneration: UInt64?, reason: String) async {
        while true {
            switch await state.beginTeardown(expectedGeneration: expectedGeneration) {
            case .noop:
                return
            case .waitForStarting(let signal):
                // 启动尚未进入 active：等其回滚或激活，再复查一次，确保返回时资源已彻底释放。
                _ = await Task { await signal.wait() }.value
                continue
            case .waitForInFlight(let waiter):
                await waiter.value
                return
            case .proceed(let resources, let completion):
                defer { completion.finish() }
                resources.routeProbeCancel?()
                resources.dropPhoneTimer?.cancel()
                resources.mediaTask?.cancel()
                resources.activatorTask?.cancel()
                resources.controlServiceBrowseTask?.cancel()
                microphoneBridge.detach()
                resources.loopback.observePairing(nil)
                resources.loopback.observeControlConnections(nil)
                resources.loopback.observeControlDepartures(nil)
                resources.loopback.observeReceiver(nil)
                await resources.registration?.cancel()
                await resources.loopback.stop()
                await resources.handle.deactivate()
                let preserveActivityOnEnding =
                    reason == "activator_ended"
                    && (lastInterruptionBox.value == .phoneDidNotReturn
                        || lastEndingBox.value == .wifiCredentialsFailed
                        || lastEndingBox.value == .wifiRejoinTimedOut
                        || lastEndingBox.value == .wifiRejoinedWithoutConnection
                        || lastEndingBox.value == .wifiNameMismatch)
                if preserveActivityOnEnding {
                    // 会话正因重请超时或 Wi‑Fi 重连超时收场：先结束帧流再静默复位，不在收场前闪回不带 activity 的状态。
                    resources.continuation.finish()
                    activityBox.resetSilently()
                } else {
                    activityBox.update(.idle)
                    resources.continuation.finish()
                }
                resources.notes?.note("carplay.same_device.stopped", ["reason": reason])
                return
            }
        }
    }

    /// 被动浏览 `_carplay-ctrl._tcp`（参考同机实现观察量）：
    /// - 启动时先记 `carplay.control_service count=0`（区分「真没发现」与「浏览未启动」）；
    /// - 仅在去重集合个数变化时记 `carplay.control_service count=<N>`，绝不记实例名、地址或 TXT；
    /// - 浏览抛错时记 `carplay.control_service status=failed code=<分类码>`，不拆活跃会话。
    private static func startControlServiceBrowser(
        _ browser: any ServiceBrowser, notes: (any DiagnosticNotes)?
    ) -> Task<Void, Never> {
        Task {
            var seen: Set<ServiceInstanceID> = []
            var lastCount = 0
            notes?.note("carplay.control_service", ["count": "0"])
            do {
                for try await event in browser.browse(ServiceType("_carplay-ctrl._tcp")) {
                    if Task.isCancelled { break }
                    switch event {
                    case .appeared(let instance):
                        seen.insert(instance.id)
                    case .updated:
                        break
                    case .disappeared(let id):
                        seen.remove(id)
                    }
                    if seen.count != lastCount {
                        lastCount = seen.count
                        notes?.note("carplay.control_service", ["count": "\(seen.count)"])
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                notes?.note(
                    "carplay.control_service",
                    ["status": "failed", "code": CarPlayDiagnosticCode.classify(error)])
            }
        }
    }

    /// 给广播注册加时限并支持取消：系统迟迟不回调（如首次弹本地网络权限框未点）时及时撤掉注册并记超时，不阻塞后续 iAP2 启动。
    private static func advertiseWithTimeout(
        _ advertisement: ServiceAdvertisement,
        advertiser: any ServiceAdvertiser,
        clock: any TimeSource,
        timeout: TimeSpan
    ) async throws -> any ServiceRegistration {
        try await withThrowingTaskGroup(of: (any ServiceRegistration)?.self) { group in
            group.addTask {
                let registration = try await advertiser.advertise(advertisement)
                if Task.isCancelled {
                    await registration.cancel()
                    throw CancellationError()
                }
                return registration
            }
            group.addTask {
                await clock.sleep(for: timeout)
                if Task.isCancelled { throw CancellationError() }
                return nil
            }
            defer { group.cancelAll() }
            while let outcome = try await group.next() {
                if let registration = outcome {
                    return registration
                }
                group.cancelAll()
                while let late = try? await group.next() {
                    await late?.cancel()
                }
                throw ProtocolError.timedOut("Bonjour 广播注册")
            }
            throw CancellationError()
        }
    }

    /// 只允许小写字母、数字、下划线与点组成的短代号写入诊断（最长 48 字符，防止外部实现塞入自由文本）。
    private static func sanitizeReasonCode(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(min(raw.count, 48))
        for scalar in raw.unicodeScalars {
            guard out.count < 48 else { break }
            let v = scalar.value
            let ok =
                (v >= 0x61 && v <= 0x7A) || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x30 && v <= 0x39) || v == 0x5F || v == 0x2E || v == 0x2D
            if ok { out.unicodeScalars.append(scalar) }
        }
        return out.isEmpty ? "ended" : out
    }

    func isWaitingForStartingStop() async -> Bool {
        await state.isStopRequestedWhileStarting()
    }
}

extension CarPlaySameDeviceSource {
    private actor ControlAcceptedLatch {
        private var accepted = false
        private var handle: IAP2ActivationHandle?

        func recordAccepted() async {
            accepted = true
            if let handle {
                await handle.notifyControlAccepted()
            }
        }

        func recordLost(stillGone: @escaping @Sendable () -> Bool) async {
            guard stillGone() else { return }
            accepted = false
            if let handle {
                await handle.notifyControlLost(stillGone: stillGone)
            }
        }

        func attach(_ handle: IAP2ActivationHandle) async {
            self.handle = handle
            if accepted {
                await handle.notifyControlAccepted()
            }
        }
    }

    private struct ActiveResources {
        let loopback: CarPlayLoopbackSource
        let handle: any SameDeviceActivationHandle
        let registration: (any ServiceRegistration)?
        let continuation: AsyncStream<MediaFrame>.Continuation
        let notes: (any DiagnosticNotes)?
        var mediaTask: Task<Void, Never>?
        var activatorTask: Task<Void, Never>?
        var controlServiceBrowseTask: Task<Void, Never>?
        var dropPhoneTimer: (any CancelToken)?
        var routeProbeCancel: (@Sendable () -> Void)?
    }

    private final class TeardownCompletion: Sendable {
        let task: Task<Void, Never>
        private let signal: OneShotSignal

        init(onDone: @escaping @Sendable () async -> Void) {
            let signal = OneShotSignal()
            self.signal = signal
            self.task = Task {
                _ = await signal.wait()
                await onDone()
            }
        }

        func finish() {
            signal.fire()
        }
    }

    private enum TeardownDecision {
        case noop
        case waitForStarting(OneShotSignal)
        case waitForInFlight(Task<Void, Never>)
        case proceed(ActiveResources, TeardownCompletion)
    }

    private actor State {
        private var starting = false
        private var stopRequestedWhileStarting = false
        private var startingSignal: OneShotSignal?
        private var generation: UInt64 = 0
        private var active: ActiveResources?
        private var inFlightStop: Task<Void, Never>?
        private var lastNotes: (any DiagnosticNotes)?
        private var inputDroppedNoted = false

        func waitIfStopping() async {
            while let task = inFlightStop {
                await task.value
            }
        }

        func beginStarting(notes: (any DiagnosticNotes)?) -> Bool {
            guard !starting, active == nil, inFlightStop == nil else { return false }
            starting = true
            stopRequestedWhileStarting = false
            startingSignal = OneShotSignal()
            lastNotes = notes
            inputDroppedNoted = false
            return true
        }

        enum InputTarget {
            case loopback(CarPlayLoopbackSource)
            case dropped((any DiagnosticNotes)?)
        }

        func resolveInputTarget() -> InputTarget {
            if let loopback = active?.loopback {
                return .loopback(loopback)
            }
            guard !inputDroppedNoted, let lastNotes else { return .dropped(nil) }
            inputDroppedNoted = true
            return .dropped(lastNotes)
        }

        func abortStarting() {
            starting = false
            stopRequestedWhileStarting = false
            let signal = startingSignal
            startingSignal = nil
            signal?.fire()
        }

        func isStopRequestedWhileStarting() -> Bool {
            stopRequestedWhileStarting
        }

        func activate(
            loopback: CarPlayLoopbackSource,
            handle: any SameDeviceActivationHandle,
            registration: (any ServiceRegistration)?,
            continuation: AsyncStream<MediaFrame>.Continuation,
            controlServiceBrowseTask: Task<Void, Never>?,
            notes: (any DiagnosticNotes)?
        ) -> UInt64? {
            if stopRequestedWhileStarting {
                // 保持 starting == true，等调用方把资源全部回滚后再由 abortStarting 唤醒等待的 stop。
                return nil
            }
            starting = false
            generation &+= 1
            active = ActiveResources(
                loopback: loopback, handle: handle, registration: registration,
                continuation: continuation, notes: notes,
                controlServiceBrowseTask: controlServiceBrowseTask)
            let signal = startingSignal
            startingSignal = nil
            signal?.fire()
            return generation
        }

        func attachTasks(
            generation: UInt64, mediaTask: Task<Void, Never>, activatorTask: Task<Void, Never>
        ) {
            guard self.generation == generation, active != nil else {
                mediaTask.cancel()
                activatorTask.cancel()
                return
            }
            active?.mediaTask = mediaTask
            active?.activatorTask = activatorTask
        }

        func attachDropPhoneTimer(generation: UInt64, token: any CancelToken) {
            guard self.generation == generation, active != nil else {
                token.cancel()
                return
            }
            active?.dropPhoneTimer?.cancel()
            active?.dropPhoneTimer = token
        }

        func attachRouteProbeCancel(generation: UInt64, cancel: @escaping @Sendable () -> Void) {
            guard self.generation == generation, active != nil else {
                cancel()
                return
            }
            active?.routeProbeCancel?()
            active?.routeProbeCancel = cancel
        }

        /// 出画或重连恢复后停掉 `_carplay-ctrl._tcp` 诊断浏览，零后台 mDNS 功耗。
        func stopControlServiceBrowser(generation: UInt64) {
            guard self.generation == generation else { return }
            active?.controlServiceBrowseTask?.cancel()
            active?.controlServiceBrowseTask = nil
        }

        /// 出画后控制口全断重请时按需重新开启 `_carplay-ctrl._tcp` 诊断浏览（校验 `loopback` 身份防旧会话晚到任务串台）。
        func restartControlServiceBrowserIfNeeded(
            for loopback: CarPlayLoopbackSource,
            browser: any ServiceBrowser,
            notes: (any DiagnosticNotes)?
        ) {
            guard let active, active.loopback === loopback, active.controlServiceBrowseTask == nil else {
                return
            }
            self.active?.controlServiceBrowseTask = CarPlaySameDeviceSource.startControlServiceBrowser(
                browser, notes: notes)
        }

        func currentLoopback() -> CarPlayLoopbackSource? {
            active?.loopback
        }

        func currentLoopback(generation: UInt64) -> CarPlayLoopbackSource? {
            guard self.generation == generation else { return nil }
            return active?.loopback
        }

        func generation(for loopback: CarPlayLoopbackSource) -> UInt64? {
            guard let active, active.loopback === loopback else { return nil }
            return generation
        }

        func recordNote(_ note: DiagnosticNote) {
            active?.notes?.record(note)
        }

        func beginTeardown(expectedGeneration: UInt64?) -> TeardownDecision {
            if let expectedGeneration, expectedGeneration != generation {
                return .noop
            }
            if let resources = active {
                active = nil
                let completion = TeardownCompletion { [weak self] in
                    await self?.clearInFlightStop()
                }
                inFlightStop = completion.task
                return .proceed(resources, completion)
            }
            if let existing = inFlightStop {
                return .waitForInFlight(existing)
            }
            if starting, expectedGeneration == nil, let signal = startingSignal {
                stopRequestedWhileStarting = true
                return .waitForStarting(signal)
            }
            return .noop
        }

        private func clearInFlightStop() {
            inFlightStop = nil
        }
    }
}
