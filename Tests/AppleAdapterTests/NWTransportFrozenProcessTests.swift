#if canImport(Network) && os(macOS)
import CastLinkPorts
import Foundation
import PortContracts
import XCTest

@testable import AppleNetworking

/// 进程被冻住再放开，一条正发着数据的好连接不该被发送看门狗收掉（规矩见 `SendStallWatch`）。
///
/// 冻住是真冻（`ProcessFreezing`）。只在 Mac 上跑。
final class NWTransportFrozenProcessTests: XCTestCase {
    private final class Notes: DiagnosticNotes, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [DiagnosticNote] = []
        func record(_ note: DiagnosticNote) { lock.withLock { kept.append(note) } }
        func all(_ topic: String) -> [DiagnosticNote] { lock.withLock { kept.filter { $0.topic == topic } } }
    }

    /// 发的一头：一直发，记下发了几条、头一次失败是什么。
    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var sent = 0
        private var received = 0
        private var failure: String?
        private var stopped = false
        var messagesSent: Int { lock.withLock { sent } }
        var bytesReceived: Int { lock.withLock { received } }
        var firstFailure: String? { lock.withLock { failure } }
        var shouldStop: Bool { lock.withLock { stopped } }
        func sentOne() { lock.withLock { sent += 1 } }
        func got(_ count: Int) { lock.withLock { received += count } }
        func failed(_ what: String) { lock.withLock { if failure == nil { failure = what } } }
        func stop() { lock.withLock { stopped = true } }
    }

    private struct ListenerGaveNoConnection: Error {}

    /// 一遍的结果。
    private struct Outcome {
        var frozen: TimeInterval
        var sentBeforeFreeze: Int
        var sentAfterWake: Int
        var receivedAfterWake: Int
        var firstFailure: String?
        var stalledMillis: Int?
        var overslept: [[String: String]]
    }

    /// 起一条回环连接一直发着，冻 3 秒，醒来再发两秒半，看它还在不在。
    private func freezeWhileSending() async throws -> Outcome {
        let notes = Notes()
        // 时限 1 秒、冻 3 秒：醒来时看门狗的闹钟晚了两秒多，按钟算三秒多没有一块处理完。
        let fabric = NWTransportFabric(connectTimeoutSeconds: 10, sendStallSeconds: 1, notes: notes)
        let (listener, _, client) = try await TransportContract.listenAndConnect(on: fabric)
        var accepted: (any Transport)?
        for await connection in listener.connections {
            accepted = connection
            break
        }
        guard let server = accepted else { throw ListenerGaveNoConnection() }

        let tally = Tally()
        let reading = Task {
            for await chunk in server.incoming { tally.got(chunk.count) }
        }
        // 一条 1 MB，分 16 块交给系统：发着的时候任何一刻都有块在途。
        let message = Data(repeating: 0x5A, count: 1024 * 1024)
        let sending = Task {
            while !tally.shouldStop {
                do {
                    try await client.send(message)
                    tally.sentOne()
                } catch {
                    tally.failed("\(error)")
                    return
                }
            }
        }

        try await Task.sleep(nanoseconds: 300_000_000)
        let sentBeforeFreeze = tally.messagesSent
        let frozen = try await ProcessFreezing.freeze(seconds: 3)
        let sentAtWake = tally.messagesSent
        let receivedAtWake = tally.bytesReceived

        // 醒来之后再发两秒半：多给的那一秒过了、又过了一个时限。
        try await Task.sleep(nanoseconds: 2_500_000_000)
        tally.stop()
        await sending.value
        let outcome = Outcome(
            frozen: frozen, sentBeforeFreeze: sentBeforeFreeze,
            sentAfterWake: tally.messagesSent - sentAtWake,
            receivedAfterWake: tally.bytesReceived - receivedAtWake, firstFailure: tally.firstFailure,
            stalledMillis: client.sendStalledMillis,
            overslept: notes.all("net.send.overslept").map { note in
                Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
            })
        await client.close()
        await server.close()
        reading.cancel()
        await listener.close()
        return outcome
    }

    /// 连冻三遍。醒来时看门狗的闹钟和「处理完了」的回调谁先到是碰的，只有闹钟先到的那一遍才考得到规矩：
    /// 在 Mac 上实测，旧规矩 6 遍里 5 遍闹钟先到、连接被看门狗收掉（`sendStalledMillis` 三千零几十，
    /// 就是冻住的那 3 秒）；新规矩 3 遍里 1 遍闹钟先到（放过了，记了 `net.send.overslept`）。所以只跑一遍的话，
    /// 改回旧规矩照样绿的机会不小；三遍也不是一定抓得住——规矩本身由 `SendStallWatchTests` 按次序钉死，
    /// 这一条看的是真的系统网络栈上有没有这回事。
    func testAConnectionThatIsSendingSurvivesTheProcessBeingFrozen() async throws {
        for round in 1...3 {
            let outcome = try await freezeWhileSending()
            print("NWTransportFrozenProcessTests round=\(round) \(outcome)")
            XCTAssertGreaterThan(outcome.sentBeforeFreeze, 0, "第 \(round) 遍：冻之前应该已经发着了")
            XCTAssertGreaterThan(
                outcome.frozen, 2.5, "第 \(round) 遍：进程应该真的停过（量到最长停了 \(outcome.frozen) 秒）")
            XCTAssertNil(outcome.firstFailure, "第 \(round) 遍：发着的好连接被冻一下就断了")
            XCTAssertNil(outcome.stalledMillis, "第 \(round) 遍：看门狗把它判死了")
            XCTAssertGreaterThan(outcome.sentAfterWake, 0, "第 \(round) 遍：醒来之后应该接着发得出去")
            XCTAssertGreaterThan(outcome.receivedAfterWake, 0, "第 \(round) 遍：对端醒来之后应该接着收得到")
            // 放过的那一下记了没有，要看醒来时闹钟和回调谁先到（回调先到就没有「本来要判死」这回事），所以只核
            // 记了的那些写得对不对。
            for fields in outcome.overslept {
                XCTAssertGreaterThanOrEqual(Int(fields["lateMs"] ?? "") ?? -1, 1000, "\(fields)")
                XCTAssertGreaterThanOrEqual(Int(fields["quietMs"] ?? "") ?? -1, 1000, "\(fields)")
                XCTAssertNotEqual(fields["local"], "-", "\(fields)")
                XCTAssertNotEqual(fields["remote"], "-", "\(fields)")
            }
        }
    }
}
#endif
