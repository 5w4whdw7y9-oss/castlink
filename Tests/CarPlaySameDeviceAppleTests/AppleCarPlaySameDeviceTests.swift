#if canImport(ObjectiveC) && canImport(Security) && canImport(AVFAudio)
import CarPlaySameDevice
import CastLinkPorts
import XCTest

@testable import CarPlaySameDeviceApple

/// 身份存储和「装成什么样」的判断。真的去连系统的配件服务那一步不在开发机上跑，只在真机上验。
final class AppleCarPlaySameDeviceTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("castlink-identity-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func write(_ name: String, bytes: Int) throws {
        try Data(repeating: 0x5A, count: bytes).write(to: scratch.appendingPathComponent(name))
    }

    private func recorded(_ identity: FileCarPlayIdentity) -> [String] {
        let notes = NoteLog()
        identity.note(to: notes)
        return notes.lines
    }

    // MARK: 身份存储

    func testAnEmptyDirectoryIsMissingAndSaysWhichFile() {
        let identity = FileCarPlayIdentity(directory: scratch)
        XCTAssertEqual(identity.status, .missing)
        XCTAssertNil(identity.signer)
        XCTAssertEqual(identity.problem, .missingFile)
        XCTAssertEqual(identity.problemFile, "certificate.p7b")
        XCTAssertEqual(
            recorded(identity), ["carplay.identity status=missing problem=missing_file file=certificate.p7b"])
    }

    func testAPrivateKeyOfTheWrongLengthIsNamedAsSuch() throws {
        try write("certificate.p7b", bytes: 300)
        try write("leaf.cer", bytes: 300)
        try write("private.x963", bytes: 10)
        let identity = FileCarPlayIdentity(directory: scratch)
        XCTAssertEqual(identity.status, .missing)
        XCTAssertEqual(identity.problem, .privateKeyMalformed)
        XCTAssertNil(identity.problemFile)
        XCTAssertEqual(recorded(identity), ["carplay.identity status=missing problem=private_key_malformed"])
    }

    func testAnOversizedFileIsRefusedByName() throws {
        try write("certificate.p7b", bytes: 300)
        try write("leaf.cer", bytes: 70_000)
        try write("private.x963", bytes: 97)
        let identity = FileCarPlayIdentity(directory: scratch)
        XCTAssertEqual(identity.problem, .fileTooLarge)
        XCTAssertEqual(identity.problemFile, "leaf.cer")
    }

    /// 签名器的每一种失败都归到一个类别上；带着系统说明文字的那两种，文字不往外带。
    func testEverySignerFailureMapsToACategoryWithoutItsText() {
        typealias Failure = KeychainCarPlayAuthSigner.Failure
        let table: [(Failure, FileCarPlayIdentity.Problem, String?)] = [
            (.missing(file: "leaf.cer"), .missingFile, "leaf.cer"),
            (.tooLarge(file: "private.x963", bytes: 99_999), .fileTooLarge, "private.x963"),
            (.malformedPrivateKey(bytes: 3), .privateKeyMalformed, nil),
            (.keyCreationFailed("系统说的话"), .privateKeyRejected, nil),
            (.leafUnreadable, .certificateUnreadable, nil),
            (.leafHasNoPublicKey, .certificateUnreadable, nil),
            (.certificateKeyMismatch, .certificateKeyMismatch, nil),
            (.signingFailed("系统说的话"), .selfCheckFailed, nil),
        ]
        for (failure, problem, file) in table {
            let (gotProblem, gotFile) = FileCarPlayIdentity.classify(failure)
            XCTAssertEqual(gotProblem, problem, "\(failure)")
            XCTAssertEqual(gotFile, file, "\(failure)")
        }
        XCTAssertEqual(FileCarPlayIdentity.classify(CocoaError(.fileReadUnknown)).0, .other)
        XCTAssertEqual(
            Set(FileCarPlayIdentity.Problem.allCases.map(\.rawValue)),
            [
                "missing_file", "file_too_large", "private_key_malformed", "private_key_rejected",
                "certificate_unreadable", "certificate_key_mismatch", "self_check_failed", "other",
            ])
    }

    /// 对真的配件身份跑（`~/.mfi-cert` 或 `CASTLINK_MFI_DIR`）；这台机器上没有就跳过。
    func testTheRealIdentityIsImportedAndItsNoteCarriesNoProblem() throws {
        let directory =
            ProcessInfo.processInfo.environment["CASTLINK_MFI_DIR"]
            ?? KeychainCarPlayAuthSigner.defaultDirectory
        guard FileManager.default.fileExists(atPath: directory + "/private.x963") else {
            throw XCTSkip("没有配件身份（\(directory)）——在放了 MFi 证书的 Mac 上才跑")
        }
        let identity = FileCarPlayIdentity(directory: URL(fileURLWithPath: directory, isDirectory: true))
        guard case .imported(let when) = identity.status else { return XCTFail("状态是 \(identity.status)") }
        XCTAssertLessThanOrEqual(when, Date())
        XCTAssertNotNil(identity.signer)
        XCTAssertNil(identity.problem)
        XCTAssertEqual(recorded(identity), ["carplay.identity status=imported"])
        XCTAssertEqual(try identity.signer?.sign(challenge: Data(repeating: 7, count: 32)).count, 64)

        // 有身份、没有可用的本机地址：源照样造得出来，原因另记一笔。
        let withoutAddress = NoteLog()
        _ = AppleCarPlaySameDevice.makeSource(
            identity: identity, localAddresses: [address("en0", "169.254.3.4")], clock: FrozenClock(),
            notes: withoutAddress)
        XCTAssertEqual(withoutAddress.lines, ["carplay.same_device.no_local_address candidates=1"])

        // 都齐了：只是造出来，不启动，不碰系统的配件服务；只记这次用的是哪一类地址。
        let ready = NoteLog()
        let source = AppleCarPlaySameDevice.makeSource(
            identity: identity, localAddresses: [address("en0", "192.168.1.23")], clock: FrozenClock(),
            notes: ready)
        XCTAssertEqual(source.id.raw, "carplay.same-device")
        XCTAssertEqual(ready.lines, ["carplay.same_device.local_address kind=wifi interface=en0"])

        // 同时开热点又连 Wi‑Fi：优先走 Wi‑Fi 路径。
        let both = NoteLog()
        _ = AppleCarPlaySameDevice.makeSource(
            identity: identity,
            localAddresses: [address("en0", "192.168.1.23"), address("bridge100", "172.20.10.1")],
            clock: FrozenClock(), notes: both)
        XCTAssertEqual(both.lines, ["carplay.same_device.local_address kind=wifi interface=en0"])

        // 仅开热点（未连 Wi‑Fi）：用热点的地址，诊断里看得出来。
        let hotspot = NoteLog()
        _ = AppleCarPlaySameDevice.makeSource(
            identity: identity,
            localAddresses: [address("bridge100", "172.20.10.1")],
            clock: FrozenClock(), notes: hotspot)
        XCTAssertEqual(hotspot.lines, ["carplay.same_device.local_address kind=hotspot interface=bridge100"])
    }

    // MARK: 装成什么样

    private func address(_ interface: String, _ address: String) -> LocalAddress {
        LocalAddress(interfaceName: interface, address: address, prefixLength: 24)
    }

    func testThePlanFollowsIdentityFirstThenAddress() {
        typealias Plan = AppleCarPlaySameDevice.Plan
        let wifi = [address("en0", "192.168.1.23")]
        XCTAssertEqual(AppleCarPlaySameDevice.plan(hasIdentity: false, localAddresses: wifi), Plan.noIdentity)
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(hasIdentity: true, localAddresses: []), Plan.noLocalAddress)
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(hasIdentity: true, localAddresses: wifi),
            Plan.live(
                SameDeviceLocalAddress.Choice(address: "192.168.1.23", interfaceName: "en0", kind: .wifi)))
        // 带 Wi-Fi 凭据时产品默认回连 127.0.0.1；手机尚未连 Wi-Fi 时也放行让系统自动加入。
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: true, localAddresses: wifi, hasWiFiCredentials: true),
            Plan.live(
                SameDeviceLocalAddress.Choice(address: "127.0.0.1", interfaceName: "en0", kind: .wifi)))
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: true, localAddresses: [], hasWiFiCredentials: true),
            Plan.live(
                SameDeviceLocalAddress.Choice(
                    address: "127.0.0.1", interfaceName: "loopback", kind: .other)))
        // 同时连着 Wi‑Fi 又开热点：优先走 Wi‑Fi 路径（127.0.0.1 + 带凭据）。
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: true,
                localAddresses: wifi + [address("bridge100", "172.20.10.1")],
                hasWiFiCredentials: true),
            Plan.live(
                SameDeviceLocalAddress.Choice(
                    address: "127.0.0.1", interfaceName: "en0", kind: .wifi)))
        // 仅开热点（无 Wi‑Fi）：保持热点地址 172.20.10.1。
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: true,
                localAddresses: [address("bridge100", "172.20.10.1")],
                hasWiFiCredentials: true),
            Plan.live(
                SameDeviceLocalAddress.Choice(
                    address: "172.20.10.1", interfaceName: "bridge100", kind: .hotspot)))
        // 蓝牙一键开投的那一次（要手机先去连车机刚给的 Wi‑Fi）：只开着热点也不走热点地址——走了就不带 Wi‑Fi，
        // 手机不会去连车机的网。不算热点那一类（算了后面就按热点办）。
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: true,
                localAddresses: [address("bridge100", "172.20.10.1")],
                hasWiFiCredentials: true, joinsWiFiFirst: true),
            Plan.live(
                SameDeviceLocalAddress.Choice(
                    address: "127.0.0.1", interfaceName: "bridge100", kind: .other)))
        // 没带 Wi‑Fi 的话那一条不作数：还是热点地址。
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: true,
                localAddresses: [address("bridge100", "172.20.10.1")],
                hasWiFiCredentials: false, joinsWiFiFirst: true),
            Plan.live(
                SameDeviceLocalAddress.Choice(
                    address: "172.20.10.1", interfaceName: "bridge100", kind: .hotspot)))
        // 什么网都没有、连着别的 Wi‑Fi：和平常带 Wi‑Fi 的一样，回连本机。
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: true, localAddresses: [], hasWiFiCredentials: true, joinsWiFiFirst: true),
            Plan.live(
                SameDeviceLocalAddress.Choice(
                    address: "127.0.0.1", interfaceName: "loopback", kind: .other)))
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: true, localAddresses: wifi, hasWiFiCredentials: true, joinsWiFiFirst: true),
            Plan.live(
                SameDeviceLocalAddress.Choice(address: "127.0.0.1", interfaceName: "en0", kind: .wifi)))
        // 显式覆写本机地址（如调试指定 IP）：优先级最高。
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: true, localAddresses: [], localAddressOverride: "127.0.0.1"),
            Plan.live(
                SameDeviceLocalAddress.Choice(
                    address: "127.0.0.1", interfaceName: "override", kind: .other)))
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(hasIdentity: true, localAddresses: [], localAddressOverride: ""),
            Plan.noLocalAddress)
        XCTAssertEqual(
            AppleCarPlaySameDevice.plan(
                hasIdentity: false, localAddresses: [], hasWiFiCredentials: true,
                localAddressOverride: "127.0.0.1"),
            Plan.noIdentity)
    }

    /// 仿真用的端点名字真网络层绑不上；真机上四个口都不限本机地址（和参考实现一样，所有网卡都听），端口号不变。
    /// 只开在一个地址上的话，系统连到本机别的地址（IPv6、回环）时被内核直接拒掉，我们一条记录都没有。
    func testTheRealConfigurationListensOnEveryInterfaceWithTheSamePorts() {
        let config = AppleCarPlaySameDevice.configuration()
        XCTAssertEqual(config.controlEndpoint.id, "0.0.0.0:7000")
        XCTAssertEqual(config.mediaEndpoint.id, "0.0.0.0:7100")
        XCTAssertEqual(config.eventEndpoint.id, "0.0.0.0:7200")
        XCTAssertEqual(config.audioEndpoint.id, "0.0.0.0:7300")
        XCTAssertEqual(config.controlPort, 7000)

        let base = CarPlaySameDeviceConfig(controlEndpoint: TransportEndpoint("anything:7711"))
        let moved = AppleCarPlaySameDevice.configuration(base: base)
        XCTAssertEqual(moved.controlEndpoint.id, "0.0.0.0:7711")
        XCTAssertEqual(moved.accessoryID, base.accessoryID, "别的设置原样带着")
    }

    /// 身份缺着的时候走不到「没有地址」这一步：造出来的源只会报身份，这里不另记什么。
    func testWithoutAnIdentityNothingIsNotedAboutAddresses() {
        let notes = NoteLog()
        let source = AppleCarPlaySameDevice.makeSource(
            identity: FileCarPlayIdentity(directory: scratch), localAddresses: [], clock: FrozenClock(),
            notes: notes)
        XCTAssertEqual(source.id.raw, "carplay.same-device")
        XCTAssertEqual(notes.lines, [])
    }

    /// 配件通道那一层的记录写到诊断里：字段按名字排好，每次一个样。
    func testBridgeRecordsReachTheNotesWithFieldsInAStableOrder() throws {
        let notes = NoteLog()
        let trace = try XCTUnwrap(AppleCarPlaySameDevice.trace(to: notes))
        trace("carplay.bridge.started", ["requestedType": "2", "connectionType": "1"])
        trace("carplay.bridge.stopped", ["outBytes": "9", "inBytes": "4", "outChunks": "2", "inChunks": "1"])
        XCTAssertEqual(
            notes.lines,
            [
                "carplay.bridge.started connectionType=1 requestedType=2",
                "carplay.bridge.stopped inBytes=4 inChunks=1 outBytes=9 outChunks=2",
            ])
        XCTAssertNil(AppleCarPlaySameDevice.trace(to: nil))
    }

    /// 传输的错误直接给出诊断代号，上层归类时不用去猜字样。
    func testTransportFailuresGiveTheirDiagnosticCodeDirectly() {
        typealias Failure = CoreAccessoriesIAP2Transport.Failure
        XCTAssertEqual(
            CarPlayDiagnosticCode.classify(Failure.start(.connectionRefused, detail: "x")),
            "connection_refused")
        XCTAssertEqual(
            CarPlayDiagnosticCode.classify(Failure.start(.endpointRefused, detail: "x")), "endpoint_refused")
        XCTAssertEqual(
            CarPlayDiagnosticCode.classify(Failure.start(.unavailable, detail: "x")), "unavailable")
        XCTAssertEqual(CarPlayDiagnosticCode.classify(Failure.notStarted), "not_started")
        XCTAssertEqual(CarPlayDiagnosticCode.classify(Failure.sendFailed("x")), "send_failed")
    }

    /// 「不带凭据、只请手机来连」的那一次试投带的 Wi‑Fi 组：
    /// 名称非空的固定词、密码空、安全类型 0、信道照旧 36——实车上系统把这样的一组整个忽略、不碰 Wi‑Fi、
    /// 照样来连。带着它，回连地址是 `127.0.0.1`（带 Wi‑Fi 组的规矩）；时限照「手机已在车机网段上、不自动重关联」
    /// 取：不踢 Wi‑Fi。
    func testTheProbeCarriesAFixedNameNoPasswordAndNeverReassociates() throws {
        XCTAssertEqual(IAP2WiFiParameters.probeNetworkName, "CastLink")
        let probe = try XCTUnwrap(IAP2WiFiParameters.probe())
        XCTAssertEqual(
            probe, try IAP2WiFiParameters(ssid: "CastLink", password: "", channel: 36, securityType: 0))
        XCTAssertEqual(IAP2WiFiParameters.probe(channel: 161)?.channel, 161)
        // 回连地址：手机在车机的 Wi‑Fi 上、带着这一组 → 127.0.0.1。
        let onCarWiFi = [LocalAddress(interfaceName: "en0", address: "192.168.43.65", prefixLength: 24)]
        let plan = AppleCarPlaySameDevice.plan(
            hasIdentity: true, localAddresses: onCarWiFi, hasWiFiCredentials: true)
        XCTAssertEqual(
            plan,
            .live(
                SameDeviceLocalAddress.Choice(
                    address: AppleCarPlaySameDevice.loopbackAddress, interfaceName: "en0", kind: .wifi)))
        // 时限：不自动重关联、手机已在车机网段上 → 两种踢 Wi‑Fi 的闹钟都没有。
        let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: false, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true)
        XCTAssertNil(timings.reassociateAfter)
        XCTAssertNil(timings.reassociateAfterOnNetworkChange)
    }

    /// 蓝牙一键开投与已在车机子网使用的时序契约。
    func testBluetoothJoinWiFiFirstTimingsMatchSameDeviceContract() {
        let normal = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false)
        XCTAssertEqual(normal.startSessionRetryDelays, [.seconds(3), .seconds(6), .seconds(9)])
        XCTAssertEqual(normal.reassociateAfter, .milliseconds(2500))
        XCTAssertEqual(normal.reassociateAfterOnNetworkChange, .milliseconds(1500))
        XCTAssertNotNil(normal.wifiMismatchWindow)
        XCTAssertNotNil(normal.reassociateRejoinTimeout)

        let onCarWiFi = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true)
        XCTAssertEqual(onCarWiFi.startSessionRetryDelays, [.seconds(3), .seconds(6), .seconds(9)])
        XCTAssertEqual(onCarWiFi.controlConnectTimeout, .seconds(65))
        XCTAssertEqual(onCarWiFi.reassociateAfter, .milliseconds(2500))
        XCTAssertNil(onCarWiFi.reassociateAfterOnNetworkChange)
        XCTAssertNotNil(onCarWiFi.wifiMismatchWindow)
        XCTAssertEqual(onCarWiFi.reassociateRejoinTimeout, .seconds(55))
        XCTAssertTrue(onCarWiFi.wasOnReceiversWiFi)

        let ble = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: true)
        XCTAssertEqual(
            ble.startSessionRetryDelays, [.seconds(3), .seconds(6), .seconds(9), .seconds(14), .seconds(20)])
        XCTAssertEqual(ble.reassociateAfter, .seconds(8))
        XCTAssertNil(ble.reassociateAfterOnNetworkChange)
        XCTAssertNil(ble.wifiMismatchWindow)
        XCTAssertNil(ble.reassociateRejoinTimeout)

        let browserSwitch = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: false,
            allowsWiFiSwitch: true)
        XCTAssertTrue(browserSwitch.allowsWiFiSwitch)
        XCTAssertEqual(browserSwitch.wifiSwitchTimeout, .seconds(30))
        XCTAssertEqual(
            browserSwitch.startSessionRetryDelays,
            [.seconds(3), .seconds(6), .seconds(9), .seconds(14), .seconds(20)])
        XCTAssertEqual(browserSwitch.reassociateAfter, .milliseconds(2500))
    }

    func testPlanWithAllowsWiFiSwitchUsesLoopbackEvenWhenHotspotOrNoWiFi() {
        let hotspot = [LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)]
        if case .live(let choice) = AppleCarPlaySameDevice.plan(
            hasIdentity: true, localAddresses: hotspot, hasWiFiCredentials: true,
            allowsWiFiSwitch: true)
        {
            XCTAssertEqual(choice.address, "127.0.0.1")
            XCTAssertNotEqual(choice.kind, .hotspot)
        } else {
            XCTFail("允许换网时即便开着个人热点也应走 127.0.0.1 带 Wi‑Fi 组")
        }

        if case .live(let choice) = AppleCarPlaySameDevice.plan(
            hasIdentity: true, localAddresses: [], hasWiFiCredentials: true,
            allowsWiFiSwitch: true)
        {
            XCTAssertEqual(choice.address, "127.0.0.1")
        } else {
            XCTFail("允许换网且手机无 Wi‑Fi 时应走 127.0.0.1 带 Wi‑Fi 组")
        }
    }
}

private final class NoteLog: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    var lines: [String] { lock.withLock { entries } }

    func record(_ note: DiagnosticNote) {
        let fields = note.fields.map { " \($0.name)=\($0.value)" }.joined()
        lock.withLock { entries.append(note.topic + fields) }
    }
}

/// 不走的钟：这里只造源、不启动，排进来的事永远不会到点。
private struct FrozenClock: TimeSource {
    private struct Never: CancelToken {
        func cancel() {}
    }

    func now() -> Instant { Instant(nanos: 0) }
    func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken { Never() }
}
#endif
