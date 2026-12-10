import CastLinkAppCore
import XCTest

/// `CarWiFiStore` 的约定，按内存里的那一份钉住：钥匙串的实现照同一组约定。每台接收端各记各的。
final class CarWiFiStoreTests: XCTestCase {
    private let car = "easyconn.reverse|HU-0001"
    private let bench = "easyconn.reverse|HU-0002"

    func testTheSummaryNamesTheNetworkAndOnlySaysWhetherThereIsAPassword() async throws {
        let store = InMemoryCarWiFiStore()
        let empty = await store.summaries()
        XCTAssertEqual(empty, [:])
        try await store.save(networkName: "车机热点", password: "12345678", for: car)
        let summaries = await store.summaries()
        XCTAssertEqual(summaries, [car: CarWiFiSummary(networkName: "车机热点", hasPassword: true)])
        let credentials = try await store.credentials(for: car)
        XCTAssertEqual(credentials, CarWiFiCredentials(networkName: "车机热点", password: "12345678"))
    }

    /// 这一台没记过就是没有：别的接收端存着的不算它的。
    func testEachReceiverHasItsOwnAndAnotherOnesIsNeverUsed() async throws {
        let store = InMemoryCarWiFiStore()
        try await store.save(networkName: "家里", password: "home-pass-1", for: bench)
        var forCar = try await store.credentials(for: car)
        XCTAssertNil(forCar, "车上那台没记过：不拿测试台的去试")

        try await store.save(networkName: "车机热点", password: "car-pass-12", for: car)
        forCar = try await store.credentials(for: car)
        let forBench = try await store.credentials(for: bench)
        XCTAssertEqual(forCar, CarWiFiCredentials(networkName: "车机热点", password: "car-pass-12"))
        XCTAssertEqual(forBench, CarWiFiCredentials(networkName: "家里", password: "home-pass-1"), "各管各的")

        try await store.clear(for: bench)
        let left = await store.summaries()
        XCTAssertEqual(left, [car: CarWiFiSummary(networkName: "车机热点", hasPassword: true)], "只忘掉那一台的")
    }

    func testANilPasswordKeepsTheSavedOneAndAnEmptyOneRemovesIt() async throws {
        let store = InMemoryCarWiFiStore()
        try await store.save(networkName: "车机热点", password: "12345678", for: car)
        try await store.save(networkName: "车机热点", password: nil, for: car)
        let kept = try await store.credentials(for: car)
        XCTAssertEqual(kept?.password, "12345678")
        try await store.save(networkName: "车机热点", password: "", for: car)
        let open = await store.summaries()
        XCTAssertEqual(open, [car: CarWiFiSummary(networkName: "车机热点", hasPassword: false)])

        // 「密码不动」只看这一台自己的：别的接收端存着密码，这一台没存过，就是开放网络。
        try await store.save(networkName: "车机热点", password: "12345678", for: car)
        try await store.save(networkName: "车机热点", password: nil, for: bench)
        let other = try await store.credentials(for: bench)
        XCTAssertEqual(other?.password, "", "不去拿别的接收端的密码")
    }

    /// 打印、`dump`、镜像都不带名称和密码。
    func testCredentialsNeverPrintTheNameOrThePassword() {
        let credentials = CarWiFiCredentials(networkName: "车机热点", password: "s3cret-pass")
        var dumped = ""
        dump(credentials, to: &dumped)
        for text in [
            String(describing: credentials), String(reflecting: credentials), "\(credentials)", dumped,
        ] {
            XCTAssertFalse(text.contains("s3cret-pass"), text)
            XCTAssertFalse(text.contains("车机热点"), text)
        }
        XCTAssertTrue(Mirror(reflecting: credentials).children.isEmpty)
        XCTAssertEqual("\(credentials)", "CarWiFiCredentials(password: set)")
    }

    func testClearingForgetsBoth() async throws {
        let store = InMemoryCarWiFiStore([car: CarWiFiCredentials(networkName: "车机热点", password: "12345678")])
        try await store.clear(for: car)
        let summaries = await store.summaries()
        let credentials = try await store.credentials(for: car)
        XCTAssertEqual(summaries, [:])
        XCTAssertNil(credentials)
        try await store.clear(for: car)
    }
}
