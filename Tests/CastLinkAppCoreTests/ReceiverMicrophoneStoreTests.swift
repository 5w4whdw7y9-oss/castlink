import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 每台接收端自己说的「有没有麦克风」的存法：按接收端各记各的，只存键和一个真假，和用过的车机一样多（32 台）。
final class ReceiverMicrophoneStoreTests: XCTestCase {
    private static func peer(_ identity: String?, id: String = "10.0.0.8:10930") -> DiscoveredPeer {
        DiscoveredPeer(id: id, name: "车机", sinkID: SinkID("easyconn"), identity: identity)
    }

    func testAReceiverThatNeverSaidIsUnknown() {
        let store = ReceiverMicrophoneStore(store: InMemoryKeyValueStore())
        XCTAssertNil(store.hasMicrophone(Self.peer("HU-1")))
    }

    func testWhatAReceiverSaidIsReadBackAndSurvivesANewStore() {
        let backing = InMemoryKeyValueStore()
        let store = ReceiverMicrophoneStore(store: backing)
        XCTAssertTrue(store.remember(false, of: Self.peer("HU-1")))
        XCTAssertTrue(store.remember(true, of: Self.peer("HU-2")))
        XCTAssertEqual(store.hasMicrophone(Self.peer("HU-1")), false)
        XCTAssertEqual(store.hasMicrophone(Self.peer("HU-2")), true)
        XCTAssertNil(store.hasMicrophone(Self.peer("HU-3")), "各记各的")
        // 地址变了还是它：认的是身份。
        XCTAssertEqual(store.hasMicrophone(Self.peer("HU-1", id: "192.168.43.1:10930")), false)
        XCTAssertEqual(ReceiverMicrophoneStore(store: backing).hasMicrophone(Self.peer("HU-1")), false)
    }

    /// 和记着的一样：不写存储，也不往前挪（「最近动过的」不因为又连了一次就变）。
    func testSayingTheSameAgainChangesNothing() throws {
        let backing = InMemoryKeyValueStore()
        let store = ReceiverMicrophoneStore(store: backing)
        store.remember(false, of: Self.peer("HU-1"))
        store.remember(true, of: Self.peer("HU-2"))
        let before = try XCTUnwrap(backing.data(forKey: ReceiverMicrophoneStore.key))

        XCTAssertFalse(store.remember(false, of: Self.peer("HU-1")))
        XCTAssertEqual(backing.data(forKey: ReceiverMicrophoneStore.key), before)

        // 改口了：记下新的，挪到最前。
        XCTAssertTrue(store.remember(true, of: Self.peer("HU-1")))
        XCTAssertEqual(store.hasMicrophone(Self.peer("HU-1")), true)
        // 存下来的只有键和一个真假：没有名称、地址。（键的先后编码器不保证，所以拆开了比。）
        let rows = try Self.rows(in: backing)
        XCTAssertEqual(
            rows.map { $0.keys.sorted() }, [["hasMicrophone", "receiver"], ["hasMicrophone", "receiver"]])
        XCTAssertEqual(rows.map { $0["receiver"] as? String }, ["easyconn|HU-1", "easyconn|HU-2"])
        XCTAssertEqual(rows.map { $0["hasMicrophone"] as? Bool }, [true, true])
    }

    private static func rows(in backing: InMemoryKeyValueStore) throws -> [[String: Any]] {
        let stored = try XCTUnwrap(backing.data(forKey: ReceiverMicrophoneStore.key))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
    }

    func testOnlyTheMostRecentReceiversAreKept() {
        let limit = ReceiverMicrophoneStore.maxEntries
        XCTAssertEqual(limit, RememberedCars.limit, "和用过的车机一样多")
        let store = ReceiverMicrophoneStore(store: InMemoryKeyValueStore())
        for index in 1...(limit + 1) { store.remember(false, of: Self.peer("HU-\(index)")) }
        XCTAssertNil(store.hasMicrophone(Self.peer("HU-1")), "最早的那一台挤掉了")
        XCTAssertEqual(store.hasMicrophone(Self.peer("HU-2")), false)
        XCTAssertEqual(store.hasMicrophone(Self.peer("HU-\(limit + 1)")), false)
    }

    /// 没有稳定身份的接收端：同一种协议共用一条。
    func testReceiversWithoutAnIdentityShareOneRecordPerProtocol() {
        let store = ReceiverMicrophoneStore(store: InMemoryKeyValueStore())
        store.remember(false, of: Self.peer(nil, id: "10.0.0.8:10930"))
        XCTAssertEqual(store.hasMicrophone(Self.peer(nil, id: "10.0.0.9:10930")), false)
        let other = DiscoveredPeer(id: "10.0.0.8:10930", name: "车机", sinkID: SinkID("carlife"))
        XCTAssertNil(store.hasMicrophone(other), "另一种协议是另一条")
    }

    /// 存档读不出来就当没有；之后照常能记。
    func testACorruptRecordIsTreatedAsEmpty() {
        let backing = InMemoryKeyValueStore([ReceiverMicrophoneStore.key: Data("不是 JSON".utf8)])
        let store = ReceiverMicrophoneStore(store: backing)
        XCTAssertNil(store.hasMicrophone(Self.peer("HU-1")))
        XCTAssertTrue(store.remember(true, of: Self.peer("HU-1")))
        XCTAssertEqual(store.hasMicrophone(Self.peer("HU-1")), true)
    }
}
