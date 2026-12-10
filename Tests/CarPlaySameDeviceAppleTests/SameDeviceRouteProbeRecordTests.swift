import CarPlaySameDeviceApple
import CastLinkPorts
import XCTest

final class SameDeviceRouteProbeRecordTests: XCTestCase {
    private final class CapturingNotes: DiagnosticNotes, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [DiagnosticNote] = []

        func record(_ note: DiagnosticNote) { lock.withLock { stored.append(note) } }
        var all: [DiagnosticNote] { lock.withLock { stored } }
    }

    private func lan(_ interface: String, _ address: String) -> LocalAddress {
        LocalAddress(interfaceName: interface, address: address, prefixLength: 24)
    }

    func testParseEndpointAcceptsStrictIPv4AndNonZeroPortOnly() {
        let valid = SameDeviceRouteProbeRecord.parseEndpoint("192.168.43.1:10930")
        XCTAssertEqual(valid?.host, "192.168.43.1")
        XCTAssertEqual(valid?.port, 10930)

        for rejected in [
            nil, "", "browser-receiver", "bluetooth", "held-1", "192.168.43.1", "192.168.43.1:0",
            "192.168.43.1:70000", "192.168.43:10930", "192.168.043.1:10930", "[::1]:10930",
            "example.com:10930", "192.168.43.256:10930",
        ] {
            XCTAssertNil(
                SameDeviceRouteProbeRecord.parseEndpoint(rejected), "\(String(describing: rejected))")
        }
    }

    func testAnsweredMatchesSameOtherLanDifferentAndNoIfaddrsWithoutLeakingIP() {
        let addresses = [lan("en0", "192.168.43.2"), lan("en2", "10.0.0.8")]

        let same = SameDeviceRouteProbeRecord.fields(
            outcome: .answered(localAddress: "192.168.43.2", interface: "en0"),
            milliseconds: 7, localAddresses: addresses)
        XCTAssertEqual(
            same,
            [
                .init("outcome", "answered"), .init("match", "same"), .init("interface", "en0"),
                .init("pickedKind", "wifi"), .init("pickedInterface", "en0"), .init("afterMs", "7"),
            ])

        let otherLan = SameDeviceRouteProbeRecord.fields(
            outcome: .answered(localAddress: "10.0.0.8", interface: "en2"),
            milliseconds: 12, localAddresses: addresses)
        XCTAssertEqual(
            otherLan,
            [
                .init("outcome", "answered"), .init("match", "other_lan"), .init("interface", "en2"),
                .init("pickedKind", "wifi"), .init("pickedInterface", "en0"), .init("afterMs", "12"),
            ])

        let different = SameDeviceRouteProbeRecord.fields(
            outcome: .answered(localAddress: "172.16.9.9", interface: nil),
            milliseconds: 19, localAddresses: addresses)
        XCTAssertEqual(
            different,
            [
                .init("outcome", "answered"), .init("match", "different"), .init("interface", "unknown"),
                .init("pickedKind", "wifi"), .init("pickedInterface", "en0"), .init("afterMs", "19"),
            ])

        let noIfaddrs = SameDeviceRouteProbeRecord.fields(
            outcome: .answered(localAddress: "192.168.43.2", interface: "en0"),
            milliseconds: 5, localAddresses: [])
        XCTAssertEqual(
            noIfaddrs,
            [
                .init("outcome", "answered"), .init("match", "no_ifaddrs"), .init("interface", "en0"),
                .init("pickedKind", "none"), .init("afterMs", "5"),
            ])

        // 隐私红线：任何 IPv4 原文不得出现在任何字段中。
        for field in same + otherLan + different + noIfaddrs {
            XCTAssertFalse(field.value.contains("192.168"), field.value)
            XCTAssertFalse(field.value.contains("10.0.0"), field.value)
            XCTAssertFalse(field.value.contains("172.16"), field.value)
        }
    }

    func testNonAnsweredOutcomesUseFixedVocabularyAndRecordUnderTopic() {
        let notes = CapturingNotes()
        let cases: [(SameDeviceRouteProbeRecord.Outcome, String)] = [
            (.unsatisfied, "unsatisfied"),
            (.timedOut, "timed_out"),
            (.failed, "failed"),
            (.notAsked, "not_asked"),
            (.cancelled, "cancelled"),
        ]
        for (outcome, expected) in cases {
            SameDeviceRouteProbeRecord.record(
                outcome: outcome, milliseconds: 2001,
                localAddresses: [lan("bridge100", "172.20.10.1")], to: notes)
            let last = notes.all.last
            XCTAssertEqual(last?.topic, "carplay.same_device.route_probe")
            XCTAssertEqual(
                last?.fields,
                [
                    .init("outcome", expected),
                    .init("pickedKind", "hotspot"),
                    .init("pickedInterface", "bridge100"),
                    .init("afterMs", "2001"),
                ])
        }
    }
}
