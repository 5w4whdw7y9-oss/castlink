import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

final class ReceiverMemoryTests: XCTestCase {
    private let easyConn = SinkID("easyconn.reverse")

    private func car(_ identity: String?, address: String = "192.168.43.77") -> DiscoveredPeer {
        DiscoveredPeer(id: "\(address):10930", name: "宽屏车机", sinkID: easyConn, identity: identity)
    }

    func testRemembersByIdentityAcrossRestarts() {
        let store = InMemoryKeyValueStore()
        XCTAssertNil(ReceiverMemory(store: store).lastUsed())
        XCTAssertTrue(ReceiverMemory(store: store).remember(car("HU-0001")))

        let afterRestart = ReceiverMemory(store: store).lastUsed()
        XCTAssertEqual(
            afterRestart, RememberedReceiver(sinkID: "easyconn.reverse", identity: "HU-0001", name: "宽屏车机"))
    }

    /// 认车按身份，不按地址：车机换了地址还是它；同名但身份不同、或协议不同，就不是它。
    func testMatchingIgnoresAddressButNotIdentityOrProtocol() throws {
        let store = InMemoryKeyValueStore()
        ReceiverMemory(store: store).remember(car("HU-0001"))
        let remembered = try XCTUnwrap(ReceiverMemory(store: store).lastUsed())

        XCTAssertTrue(remembered.matches(car("HU-0001", address: "192.168.43.91")))
        XCTAssertFalse(remembered.matches(car("HU-0002")))
        XCTAssertFalse(remembered.matches(car(nil)))
        XCTAssertFalse(
            remembered.matches(
                DiscoveredPeer(
                    id: "192.168.43.77:10930", name: "宽屏车机", sinkID: SinkID("carlife"), identity: "HU-0001")))
    }

    /// 没有稳定身份的接收端记不了；原来记的那台不被冲掉。
    func testReceiverWithoutIdentityIsNotRemembered() {
        let store = InMemoryKeyValueStore()
        let memory = ReceiverMemory(store: store)
        memory.remember(car("HU-0001"))
        XCTAssertFalse(memory.remember(car(nil)))
        XCTAssertEqual(memory.lastUsed()?.identity, "HU-0001")
    }

    func testForgetAndCorruptArchive() {
        let store = InMemoryKeyValueStore()
        let memory = ReceiverMemory(store: store)
        memory.remember(car("HU-0001"))
        memory.forget()
        XCTAssertNil(memory.lastUsed())
        XCTAssertEqual(store.keys, [])

        let corrupt = InMemoryKeyValueStore(["castlink.lastReceiver": Data([0xFF, 0x00])])
        XCTAssertNil(ReceiverMemory(store: corrupt).lastUsed())
    }

    // MARK: 最近连成功过的端点

    func testRecentAddressesAreKeptNewestFirstPerProtocol() {
        let store = InMemoryKeyValueStore()
        let memory = ReceiverMemory(store: store)
        XCTAssertEqual(memory.recentAddresses(for: easyConn), [])

        memory.rememberAddress(of: car("HU-0001", address: "192.168.43.1"))
        memory.rememberAddress(of: car(nil, address: "172.20.10.5"))
        XCTAssertEqual(memory.recentAddresses(for: easyConn), ["172.20.10.5:10930", "192.168.43.1:10930"])
        // 不带身份的也记（探测到的、手填的）；它不动「上次用的接收端」。
        XCTAssertNil(memory.lastUsed())

        // 记着的再连成功一次：挪到最前，不重复。
        memory.rememberAddress(of: car("HU-0001", address: "192.168.43.1"))
        XCTAssertEqual(memory.recentAddresses(for: easyConn), ["192.168.43.1:10930", "172.20.10.5:10930"])

        // 别的协议各记各的。
        let browser = SinkID("browser")
        memory.rememberAddress(of: DiscoveredPeer(id: "0.0.0.0:8080", name: "浏览器", sinkID: browser))
        XCTAssertEqual(memory.recentAddresses(for: browser), ["0.0.0.0:8080"])
        XCTAssertEqual(memory.recentAddresses(for: easyConn).count, 2)

        // 换一个实例（下次启动）读得回来。
        XCTAssertEqual(
            ReceiverMemory(store: store).recentAddresses(for: easyConn),
            ["192.168.43.1:10930", "172.20.10.5:10930"])
    }

    func testOnlyTheLastThreeAddressesAreKept() {
        let memory = ReceiverMemory(store: InMemoryKeyValueStore())
        for last in 1...5 { memory.rememberAddress(of: car(nil, address: "10.0.0.\(last)")) }
        XCTAssertEqual(ReceiverMemory.maxRecentAddresses, 3)
        XCTAssertEqual(
            memory.recentAddresses(for: easyConn), ["10.0.0.5:10930", "10.0.0.4:10930", "10.0.0.3:10930"])
    }

    func testRememberingTheNewestAddressAgainDoesNotRewriteTheStore() {
        let writes = WriteCounter()
        let store = CountingStore(inner: InMemoryKeyValueStore(), writes: writes)
        let memory = ReceiverMemory(store: store)
        memory.rememberAddress(of: car(nil, address: "10.0.0.1"))
        XCTAssertEqual(writes.value, 1)
        // 每次出画面都会来记一次；没变化就不写存储。
        memory.rememberAddress(of: car(nil, address: "10.0.0.1"))
        memory.rememberAddress(of: car(nil, address: "10.0.0.1"))
        XCTAssertEqual(writes.value, 1)
    }

    func testForgettingClearsTheAddressesToo() {
        let store = InMemoryKeyValueStore()
        let memory = ReceiverMemory(store: store)
        memory.remember(car("HU-0001"))
        memory.rememberAddress(of: car("HU-0001"))
        memory.forget()
        XCTAssertNil(memory.lastUsed())
        XCTAssertEqual(memory.recentAddresses(for: easyConn), [])
    }

    func testDamagedAddressStorageCountsAsEmpty() {
        let store = InMemoryKeyValueStore()
        store.set(Data("不是 JSON".utf8), forKey: "castlink.recentAddresses")
        let memory = ReceiverMemory(store: store)
        XCTAssertEqual(memory.recentAddresses(for: easyConn), [])
        memory.rememberAddress(of: car(nil, address: "10.0.0.1"))
        XCTAssertEqual(memory.recentAddresses(for: easyConn), ["10.0.0.1:10930"], "坏存档不妨碍接着记")
    }

    // MARK: 上次谈成的画面格式

    private let half = NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true)
    private let full = NegotiatedFormat(width: 2336, height: 816, fps: 60, videoCodec: .h264, hasAudio: true)

    /// 按接收端的身份记：重启之后还在；车机换了地址还是它的；别的车机、别的协议各是各的。
    func testTheLastFormatIsRememberedPerReceiverAcrossRestarts() {
        let store = InMemoryKeyValueStore()
        XCTAssertNil(ReceiverMemory(store: store).lastFormat(of: car("HU-0001")))
        ReceiverMemory(store: store).rememberFormat(half, of: car("HU-0001"))
        ReceiverMemory(store: store).rememberFormat(full, of: car("HU-0002"))

        let afterRestart = ReceiverMemory(store: store)
        XCTAssertEqual(afterRestart.lastFormat(of: car("HU-0001", address: "172.20.10.2")), half)
        XCTAssertEqual(afterRestart.lastFormat(of: car("HU-0002")), full)
        XCTAssertNil(afterRestart.lastFormat(of: car("HU-0003")))
        let browser = DiscoveredPeer(
            id: "browser", name: "Browser", sinkID: SinkID("browser.receiver"), identity: "HU-0001")
        XCTAssertNil(afterRestart.lastFormat(of: browser), "协议不同就不是它")
        XCTAssertEqual(
            afterRestart.lastFormat(
                of: RememberedReceiver(sinkID: "easyconn.reverse", identity: "HU-0001", name: "宽屏车机")), half,
            "拿「上次用的接收端」也查得到")
    }

    /// 车机换了布局：记的是最新的那一个。没有稳定身份的记不了。
    func testANewFormatReplacesTheOldOneAndReceiversWithoutIdentityAreNotRemembered() {
        let store = InMemoryKeyValueStore()
        let memory = ReceiverMemory(store: store)
        memory.rememberFormat(half, of: car("HU-0001"))
        memory.rememberFormat(full, of: car("HU-0001"))
        XCTAssertEqual(memory.lastFormat(of: car("HU-0001")), full)

        memory.rememberFormat(half, of: car(nil))
        XCTAssertNil(memory.lastFormat(of: car(nil)))
    }

    /// 只留最近用过的几台；一样的格式再记一遍不重写存储。
    func testOnlyTheMostRecentReceiversAreKeptAndAnUnchangedFormatDoesNotRewriteTheStore() {
        let counter = WriteCounter()
        let memory = ReceiverMemory(store: CountingStore(inner: InMemoryKeyValueStore(), writes: counter))
        for index in 0...ReceiverMemory.maxRememberedFormats {
            memory.rememberFormat(half, of: car("HU-\(index)"))
        }
        XCTAssertNil(memory.lastFormat(of: car("HU-0")), "最久没用的那一台忘掉了")
        XCTAssertEqual(memory.lastFormat(of: car("HU-1")), half)
        XCTAssertEqual(memory.lastFormat(of: car("HU-\(ReceiverMemory.maxRememberedFormats)")), half)

        let writes = counter.value
        memory.rememberFormat(half, of: car("HU-\(ReceiverMemory.maxRememberedFormats)"))
        XCTAssertEqual(counter.value, writes, "最前面那一台、格式没变：不重写")
        memory.rememberFormat(half, of: car("HU-1"))
        XCTAssertEqual(counter.value, writes + 1, "不在最前面的挪到最前面：要写")
    }

    /// 忘掉接收端时格式一起忘；存档坏了、里面有认不得的编码，都当没记过。
    func testForgettingClearsTheFormatsAndDamagedStorageCountsAsEmpty() {
        let store = InMemoryKeyValueStore()
        let memory = ReceiverMemory(store: store)
        memory.remember(car("HU-0001"))
        memory.rememberFormat(half, of: car("HU-0001"))
        memory.forget()
        XCTAssertNil(memory.lastFormat(of: car("HU-0001")))

        store.set(Data("not json".utf8), forKey: "castlink.receiverFormats")
        XCTAssertNil(memory.lastFormat(of: car("HU-0001")))
        memory.rememberFormat(full, of: car("HU-0001"))
        XCTAssertEqual(memory.lastFormat(of: car("HU-0001")), full, "坏的存档不挡着重新记")

        let future = """
            [{"sinkID":"easyconn.reverse","identity":"HU-0009","width":1904,"height":672,"fps":60,\
            "codec":"av1","hasAudio":true}]
            """
        store.set(Data(future.utf8), forKey: "castlink.receiverFormats")
        XCTAssertNil(memory.lastFormat(of: car("HU-0009")), "认不得的编码不硬猜")
    }
}

private final class WriteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private struct CountingStore: KeyValueStore {
    let inner: any KeyValueStore
    let writes: WriteCounter

    func data(forKey key: String) -> Data? { inner.data(forKey: key) }

    func set(_ data: Data?, forKey key: String) {
        writes.add()
        inner.set(data, forKey: key)
    }

    func removeKeys(withPrefix prefix: String) { inner.removeKeys(withPrefix: prefix) }

    func removeKeys(withPrefixes prefixes: [String], keeping keptKeys: Set<String>) {
        inner.removeKeys(withPrefixes: prefixes, keeping: keptKeys)
    }

    func removeAll(keeping keptKeys: Set<String>) { inner.removeAll(keeping: keptKeys) }
}
