import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 和车机真读的东西对齐的几处：
///
/// - 握手里手机报自己情况的那段 JSON（`0x10011`），键是车机真读的那一组；
/// - 车机每 2 秒发的 45 字节「对时」数据，应答把请求体原样带回；
/// - 车机设定传文件带宽（`0x10690`）、别的版本车机上报日志（`0x10780`），回「命令号 + 1」空体，
///   内容不解析、不留存。
///
/// 车机是手写的：握到业务口两条、控制口、视频口都连上，之后由用例在业务口上一问一答。
final class EasyConnHandshakeAlignmentTests: XCTestCase {
    private struct Channel: Sendable {
        let transport: any Transport
        let reader: ChannelReader
    }

    private final class HandCar: @unchecked Sendable {
        struct Channels: Sendable {
            let c2p: Channel
            let p2c: Channel
            /// 手机在握手里报的自己的情况（`0x10011` 的体）。
            let phoneInfo: Data
        }

        private let lock = NSLock()
        private var ready: Channels?

        init(_ fabric: InMemoryFabric) {
            fabric.serve(TransportEndpoint("car:10930")) { invite in
                Task { await self.answer(invite, fabric) }
            }
        }

        var channels: Channels? { lock.withLock { ready } }

        private func answer(_ invite: any Transport, _ fabric: InMemoryFabric) async {
            func connect(_ port: Int) async -> Channel? {
                guard let transport = try? await fabric.connect(to: TransportEndpoint("phone:\(port)")) else {
                    return nil
                }
                return Channel(transport: transport, reader: ChannelReader(transport))
            }
            _ = try? await ChannelReader(invite).nextBusiness()
            try? await invite.send(EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
            await invite.close()
            guard let c2p = await connect(10922) else { return }
            try? await c2p.transport.send(EasyConnFraming.business(0x10000))
            _ = try? await c2p.reader.nextBusiness()  // 0x10001
            try? await c2p.transport.send(EasyConnFraming.business(0x10010, Data("{}".utf8)))
            let info = try? await c2p.reader.nextBusiness()  // 0x10011
            guard let p2c = await connect(10922) else { return }
            try? await p2c.transport.send(EasyConnFraming.business(0x20000))
            _ = try? await p2c.reader.nextBusiness()  // 0x20001
            guard let ctrl = await connect(10711) else { return }
            let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 1908, height: 672))
            try? await ctrl.transport.send(EasyConnFraming.control(0x10, config))
            guard await connect(10710) != nil else { return }
            lock.withLock { ready = Channels(c2p: c2p, p2c: p2c, phoneInfo: info?.body ?? Data()) }
        }
    }

    private struct Rig {
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let car: HandCar
        let env: RuntimeEnv
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            car = HandCar(fabric)
            env = RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
        }

        /// 不在业务口第二条上发心跳、不回保活的空帧：这里没有按真实时间来的东西。
        func connect(
            phoneInfo: EasyConnPhoneInfo = EasyConnPhoneInfo(),
            liveness: EasyConnLiveness = EasyConnLiveness(p2cHeartbeatInterval: nil)
        ) async throws -> (session: any SinkSession, car: HandCar.Channels) {
            let sink = EasyConnReverseSink(
                pullHoldNanos: 0, liveness: liveness, inviteCooldown: nil, phoneInfo: phoneInfo)
            let (peer, env, car) = (self.peer, self.env, self.car)
            let session = try await withTimeout("连上手写车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            try await waitUntil("车机那头四条连接都就位", timeoutSeconds: 10) { car.channels != nil }
            return (session, try XCTUnwrap(car.channels))
        }
    }

    /// 在业务口第一条上发一条命令，读手机的应答。
    private func ask(
        _ car: HandCar.Channels, _ command: UInt32, _ body: Data = Data(), sequence: UInt32 = 0,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> EasyConnFraming.Packet {
        try await car.c2p.transport.send(EasyConnFraming.business(command, body, extra: sequence))
        let reader = car.c2p.reader
        let reply = try await withTimeout(
            "手机应答 0x\(String(command, radix: 16))", seconds: 10, file: file, line: line
        ) {
            try await reader.nextBusiness()
        }
        return try XCTUnwrap(reply, file: file, line: line)
    }

    private func object(_ body: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    // MARK: - 握手里报的自己的情况

    /// 组合根给的应用包名、构建号、系统版本、安装时生成的标识，按车机读的键名报出去；早先那三个车机
    /// 不读的键（`phoneType` / `phoneName` / `packageName`）不再发。
    func testTheHandshakeReportsThePhoneUnderTheKeysTheCarReads() async throws {
        let rig = Rig()
        let given = EasyConnPhoneInfo(
            identifier: "5F0C7C0E-6B1D-4F5A-9C55-0D6A3B1E2F40", systemVersion: "26.0",
            package: "org.castlink.app", versionCode: 42)
        let (session, car) = try await rig.connect(phoneInfo: given)
        let info = try object(car.phoneInfo)
        XCTAssertEqual(
            Set(info.keys),
            [
                "pxcVersion", "phoneUUID", "phoneBrand", "phoneModel", "phoneOsVersion", "phoneOs", "package",
                "versionCode", "supportH264IFrame", "supportFunction", "supportSyncCorrectTime", "token",
                "mirrorRequestReconnect",
            ])
        XCTAssertEqual(info["phoneUUID"] as? String, "5F0C7C0E-6B1D-4F5A-9C55-0D6A3B1E2F40")
        XCTAssertEqual(info["phoneOsVersion"] as? String, "26.0")
        XCTAssertEqual(info["package"] as? String, "org.castlink.app")
        XCTAssertEqual(info["versionCode"] as? Int, 42)
        XCTAssertEqual(info["phoneBrand"] as? String, "Apple")
        XCTAssertEqual(info["phoneModel"] as? String, "iPhone")
        XCTAssertEqual(info["phoneOs"] as? String, "iOS")
        XCTAssertEqual(car.phoneInfo, given.handshakeBody(requestsMirrorRebuild: true))
        await session.teardown()
    }

    /// 什么都没给（预览工具、用例）：只报固定的那几项。不做「只重建画面」时不声明那个键。
    func testWithNothingGivenOnlyTheFixedKeysAreReported() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect(
            liveness: EasyConnLiveness(p2cHeartbeatInterval: nil, mirrorRebuildLimit: nil))
        XCTAssertEqual(
            String(decoding: car.phoneInfo, as: UTF8.self),
            #"{"phoneBrand":"Apple","phoneModel":"iPhone","phoneOs":"iOS","pxcVersion":"1.0.2","#
                + #""supportFunction":0,"supportH264IFrame":true,"supportSyncCorrectTime":false,"#
                + #""token":0,"versionCode":0}"#)
        await session.teardown()
    }

    // MARK: - 车机的「对时」数据

    /// 16 字节头 + 29 字节时间文本的那一包，应答把请求体原样带回；别的自定义数据照旧回空体。
    func testTheTimeSyncPacketComesBackWithItsBodyAndOtherCustomDataWithNone() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        let header = EasyConnExtended.encode(
            EasyConnExtended.Envelope(subcommand: 0xFFFF_FFFE, channel: 10001, request: 7, response: 0))
        let timeSync = header + Data("2027-01-15 08:00:00.123456789".utf8)
        XCTAssertEqual(timeSync.count, 45)

        let echoed = try await ask(car, EasyConnExtended.command, timeSync, sequence: 31)
        XCTAssertEqual(echoed.command, EasyConnExtended.replyCommand)
        XCTAssertEqual(echoed.extra, 31)
        XCTAssertEqual(echoed.body, timeSync, "对时：请求体原样带回")

        // 同样 45 字节，头后面不是时间；长度不是 45 的；空的。
        let notTime = header + Data(repeating: 0x41, count: 29)
        for (index, body) in [notTime, timeSync + Data([0]), Data(timeSync.dropLast()), Data()].enumerated() {
            let reply = try await ask(car, EasyConnExtended.command, body, sequence: UInt32(40 + index))
            XCTAssertEqual(reply.command, EasyConnExtended.replyCommand, "第 \(index) 种")
            XCTAssertEqual(reply.extra, UInt32(40 + index), "第 \(index) 种")
            XCTAssertEqual(reply.body, Data(), "第 \(index) 种：不是对时，回空体")
        }
        await session.teardown()
    }

    // MARK: - 只回「命令号 + 1」的几条

    /// 车机收到 AudioStop、把那一种声音放完之后发的「播完了」（`0x10480`）：回「命令号 + 1」空体，带回序号，
    /// 内容不解析，避免车机把「不支持」记成播放结束发送失败。
    func testTheCarsPlayEndNoticeIsAcknowledged() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        let reply = try await ask(
            car, EasyConnCommand.C2P.audioPlayEnd, Data(#"{"type":4}"#.utf8), sequence: 71)
        XCTAssertEqual(EasyConnCommand.C2P.audioPlayEnd, 0x10480)
        XCTAssertEqual(reply.command, 0x10481)
        XCTAssertEqual(reply.extra, 71)
        XCTAssertEqual(reply.body, Data())
        await session.teardown()
    }

    /// 设定传文件带宽（`0x10690`）、上报日志（`0x10780`）：回「命令号 + 1」空体，带回序号。日志的内容
    /// 不解析、不留存——哪一笔记录里都没有它。它们不算「没有专门处理的命令」。
    /// 业务口第二条上相反：那条上车机只该发应答，同样的号一个字节都不回。
    func testBandwidthAndRemoteLogAreAcknowledgedWithAnEmptyBodyAndTheLogIsNotKept() async throws {
        let rig = Rig()
        let (session, car) = try await rig.connect()
        let log = Data(#"{"log":"SECRET-PAIRING-CODE 1234"}"#.utf8)
        let requests: [(UInt32, Data)] = [
            (EasyConnCommand.C2P.setPhoneFtpBandwidth, Data(#"{"bandwidth":1024}"#.utf8)),
            (EasyConnCommand.C2P.remoteLogReport, log), (EasyConnCommand.C2P.remoteLogReport, Data()),
        ]
        for (index, (command, body)) in requests.enumerated() {
            let reply = try await ask(car, command, body, sequence: UInt32(60 + index))
            XCTAssertEqual(reply.command, command + 1, "0x\(String(command, radix: 16))")
            XCTAssertEqual(reply.extra, UInt32(60 + index))
            XCTAssertEqual(reply.body, Data())
        }
        XCTAssertEqual(EasyConnCommand.C2P.remoteLogReport, 0x10780)

        // 业务口第二条：同样两个号各发一个，后面跟一个手机一定会答的心跳——读到的第一个包就是心跳的应答。
        for (command, body) in requests.prefix(2) {
            try await car.p2c.transport.send(EasyConnFraming.business(command, body, extra: 80))
        }
        try await car.p2c.transport.send(EasyConnFraming.business(0x7000_0000, extra: 99))
        let reader = car.p2c.reader
        let first = try await withTimeout("业务口第二条上的心跳被应答", seconds: 10) {
            try await reader.nextBusiness()
        }
        XCTAssertEqual(first?.command, 0x7000_0001)
        XCTAssertEqual(first?.extra, 99)

        let unhandled = rig.notes.notes(about: "easyconn.command.unhandled")
        XCTAssertEqual(
            Set(unhandled.map { "\($0["channel"] ?? "") \($0["command"] ?? "")" }),
            ["p2c 0x10690", "p2c 0x10780"], "第一条上的那三次有人管了，不记；第二条上的照记")
        for note in rig.notes.notes {
            for field in note.fields {
                XCTAssertFalse(field.value.contains("SECRET"), "\(note.topic).\(field.name) 里有日志的内容")
            }
        }
        await session.teardown()
    }
}
