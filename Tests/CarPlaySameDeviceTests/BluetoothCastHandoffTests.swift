import CarPlaySameDevice
import CastLinkPorts
import XCTest

final class BluetoothCastHandoffTests: XCTestCase {
    func testDisabledByDefaultNeverEntersJoiningWiFi() {
        var machine = BluetoothCastHandoffMachine()
        let phase = machine.begin(
            ssid: "Car-AP", password: "carpassword1", initialWiFiIPv4: nil, at: Instant(nanos: 0))
        XCTAssertEqual(phase, .fallback(.disabled))
    }

    func testHappyPathFromCellularThroughGatewayLocateToCompleted() {
        var machine = BluetoothCastHandoffMachine(
            config: BluetoothCastHandoffConfig(enabled: true))
        let t0 = Instant(nanos: 0)
        XCTAssertEqual(
            machine.begin(ssid: "Car-AP", password: "carpassword1", initialWiFiIPv4: nil, at: t0),
            .joiningWiFi(initialIPv4: nil, sawDisconnect: true, startedAt: t0))

        // 4.6 s 拿到车机热点 IP → 推导网关 192.168.43.1 并进入定位阶段。
        let t1 = Instant(nanos: 4_600_000_000)
        XCTAssertEqual(
            machine.observeWiFi(currentIPv4: "192.168.43.230", at: t1),
            .locatingCar(localIPv4: "192.168.43.230", gatewayIPv4: "192.168.43.1", startedAt: t1))

        XCTAssertEqual(
            machine.observeCarLocated(peerID: "192.168.43.1:10930", via: .gateway),
            .attaching(peerID: "192.168.43.1:10930", via: .gateway))
        XCTAssertEqual(machine.markCompleted(), .completed)
    }

    func testSwitchingFromHomeWiFiRequiresDropOrSubnetChangeBeforeLocating() {
        var machine = BluetoothCastHandoffMachine(
            config: BluetoothCastHandoffConfig(enabled: true))
        let t0 = Instant(nanos: 0)
        _ = machine.begin(
            ssid: "Car-AP", password: "carpassword1", initialWiFiIPv4: "192.0.2.132", at: t0)

        // 刚发 0x4301 时仍连在家里 192.0.2.132：不得误当成已经连上车机热点。
        let stillHome = machine.observeWiFi(currentIPv4: "192.0.2.132", at: Instant(nanos: 200_000_000))
        XCTAssertEqual(
            stillHome,
            .joiningWiFi(initialIPv4: "192.0.2.132", sawDisconnect: false, startedAt: t0))

        // 0.3 s 断开家里网，4.0 s 连上车机热点 192.168.43.230 → 进入定位。
        let dropped = machine.observeWiFi(currentIPv4: nil, at: Instant(nanos: 300_000_000))
        XCTAssertEqual(dropped, .joiningWiFi(initialIPv4: "192.0.2.132", sawDisconnect: true, startedAt: t0))

        let joined = machine.observeWiFi(currentIPv4: "192.168.43.230", at: Instant(nanos: 4_000_000_000))
        XCTAssertEqual(
            joined,
            .locatingCar(
                localIPv4: "192.168.43.230", gatewayIPv4: "192.168.43.1",
                startedAt: Instant(nanos: 4_000_000_000)))
    }

    func testSameSubnetHomeAndCarWiFiRequiresDisconnectAndGatewayChangeFallbackWorks() {
        // 家里路由与车机热点同为 192.168.43.0/24 时，不靠「网段不同」当主判据。
        var sameSubnet = BluetoothCastHandoffMachine(
            config: BluetoothCastHandoffConfig(enabled: true))
        let t0 = Instant(nanos: 0)
        _ = sameSubnet.begin(
            ssid: "Car-AP", password: "carpassword1", initialWiFiIPv4: "192.168.43.10", at: t0)

        // 1. 没见过掉空、网关未变（即便同网段 IP 换了）：仍停在 joiningWiFi，绝不把旧 Wi‑Fi 误放行给 resolvePeer。
        XCTAssertEqual(
            sameSubnet.observeWiFi(currentIPv4: "192.168.43.230", at: Instant(nanos: 300_000_000)),
            .joiningWiFi(initialIPv4: "192.168.43.10", sawDisconnect: false, startedAt: t0))

        // 2. 见过 en0 掉空后再回到同一网段（哪怕拿到同一 IP 或新 IP）：明确认定已切上车机网络，进入定位。
        XCTAssertEqual(
            sameSubnet.observeWiFi(currentIPv4: nil, at: Instant(nanos: 500_000_000)),
            .joiningWiFi(initialIPv4: "192.168.43.10", sawDisconnect: true, startedAt: t0))
        let tJoined = Instant(nanos: 4_200_000_000)
        XCTAssertEqual(
            sameSubnet.observeWiFi(currentIPv4: "192.168.43.10", at: tJoined),
            .locatingCar(localIPv4: "192.168.43.10", gatewayIPv4: "192.168.43.1", startedAt: tJoined))

        // 3. 轮询恰巧漏掉瞬态 nil 但推导网关已变（10.0.0.1 → 192.168.43.1）：走网关变化兜底进入定位。
        var gatewayChanged = BluetoothCastHandoffMachine(
            config: BluetoothCastHandoffConfig(enabled: true))
        _ = gatewayChanged.begin(
            ssid: "Car-AP", password: "carpassword1", initialWiFiIPv4: "10.0.0.42", at: t0)
        let tFast = Instant(nanos: 1_500_000_000)
        XCTAssertEqual(
            gatewayChanged.observeWiFi(currentIPv4: "192.168.43.230", at: tFast),
            .locatingCar(localIPv4: "192.168.43.230", gatewayIPv4: "192.168.43.1", startedAt: tFast))
    }

    func testTimeoutsInvalidCredentialsAndCancellationFallbackCleanly() {
        // 1. 非法凭据立刻退回。
        var bad = BluetoothCastHandoffMachine(config: BluetoothCastHandoffConfig(enabled: true))
        XCTAssertEqual(
            bad.begin(ssid: "", password: "carpassword1", initialWiFiIPv4: nil, at: Instant(nanos: 0)),
            .fallback(.invalidCredentials))

        // 2. 15 s 入网超时退回。
        var joinTimeout = BluetoothCastHandoffMachine(config: BluetoothCastHandoffConfig(enabled: true))
        _ = joinTimeout.begin(
            ssid: "Car-AP", password: "carpassword1", initialWiFiIPv4: nil, at: Instant(nanos: 0))
        XCTAssertEqual(
            joinTimeout.observeWiFi(currentIPv4: nil, at: Instant(nanos: 15_000_000_000)),
            .fallback(.wifiJoinTimeout))

        // 3. 10 s 找不到车机退回。
        var locateTimeout = BluetoothCastHandoffMachine(config: BluetoothCastHandoffConfig(enabled: true))
        _ = locateTimeout.begin(
            ssid: "Car-AP", password: "carpassword1", initialWiFiIPv4: nil, at: Instant(nanos: 0))
        _ = locateTimeout.observeWiFi(currentIPv4: "192.168.43.230", at: Instant(nanos: 2_000_000_000))
        XCTAssertEqual(
            locateTimeout.checkCarLocateTimeout(at: Instant(nanos: 12_000_000_000)),
            .fallback(.carNotFound))

        // 4. 凭据报错立刻退回，与取消退回。
        var creds = BluetoothCastHandoffMachine(config: BluetoothCastHandoffConfig(enabled: true))
        _ = creds.begin(ssid: "Car-AP", password: "carpassword1", initialWiFiIPv4: nil, at: Instant(nanos: 0))
        XCTAssertEqual(creds.failWiFiCredentials(), .fallback(.wifiCredentialsRejected))

        var cancelled = BluetoothCastHandoffMachine(config: BluetoothCastHandoffConfig(enabled: true))
        _ = cancelled.begin(
            ssid: "Car-AP", password: "carpassword1", initialWiFiIPv4: nil, at: Instant(nanos: 0))
        XCTAssertEqual(cancelled.cancel(), .fallback(.cancelled))
    }

    func testDerivedGatewayIPv4AcceptsPrivateSubnetsAndRejectsLoopbackOrGatewaySelf() {
        XCTAssertEqual(BluetoothCastHandoffMachine.derivedGatewayIPv4(for: "192.168.43.230"), "192.168.43.1")
        XCTAssertEqual(BluetoothCastHandoffMachine.derivedGatewayIPv4(for: "10.0.0.42"), "10.0.0.1")
        XCTAssertEqual(BluetoothCastHandoffMachine.derivedGatewayIPv4(for: "172.20.10.2"), "172.20.10.1")
        XCTAssertNil(BluetoothCastHandoffMachine.derivedGatewayIPv4(for: "192.168.43.1"))
        XCTAssertNil(BluetoothCastHandoffMachine.derivedGatewayIPv4(for: "127.0.0.1"))
        XCTAssertNil(BluetoothCastHandoffMachine.derivedGatewayIPv4(for: "8.8.8.8"))
        XCTAssertNil(BluetoothCastHandoffMachine.derivedGatewayIPv4(for: "fe80::1"))
    }
}
