import CarPlayCrypto
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlayLoopback
@testable import Simulation

#if DEBUG

/// 车载界面接收端里有名字的空当（`ReceiverInterleaving`）：每一处都真的接在代码里，一通电话从头到尾走得到。
/// 「撑开了会不会出毛病」不在这里验——那是拿现成的用例按种子连跑（`Tools/ci/stretch-gaps.sh`）。
final class ReceiverInterleavingTests: XCTestCase {
    private typealias Gap = ReceiverInterleaving.Gap

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var gaps: Set<Gap> = []

        func add(_ gap: Gap) { lock.withLock { _ = gaps.insert(gap) } }
        var all: Set<Gap> { lock.withLock { gaps } }
    }

    /// 枚举里的每一处，接收端的代码里都有一句走到它的（没有只起了名字、没接上的）；每帧、每条命令都要过的
    /// 那几处确实在枚举里。
    func testEveryNamedGapIsWiredIntoTheReceiver() throws {
        let module = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MediaSources/CarPlayLoopback")
        let files = try FileManager.default.contentsOfDirectory(atPath: module.path).filter {
            $0.hasSuffix(".swift")
        }
        XCTAssertGreaterThan(files.count, 5)
        var text = ""
        for file in files {
            text += try String(contentsOf: module.appendingPathComponent(file), encoding: .utf8)
        }
        for gap in Gap.allCases {
            XCTAssertTrue(
                text.contains("ReceiverInterleaving.at(.\(gap.rawValue))"), "\(gap.rawValue) 没有接在代码里")
        }
        XCTAssertTrue(Gap.perItem.isSubset(of: Set(Gap.allCases)))
        XCTAssertEqual(Set(Gap.allCases.map(\.rawValue)).count, Gap.allCases.count)

        // 「在 actor 里面、不能拿来停住」的那一列和代码对得上：事件通道和盯关键帧的那一位这两个文件里的空当，
        // 除了写任务里的两处（写任务不在 actor 上跑），都在那一列里；别的文件里的都不在。
        var inActorFiles: Set<Gap> = []
        for file in ["EventBox.swift", "KeyframeChaser.swift"] {
            let source = try String(contentsOf: module.appendingPathComponent(file), encoding: .utf8)
            for gap in Gap.allCases where source.contains("ReceiverInterleaving.at(.\(gap.rawValue))") {
                inActorFiles.insert(gap)
            }
        }
        XCTAssertEqual(
            inActorFiles.subtracting([.commandDequeued, .commandSent]).map(\.rawValue).sorted(),
            Gap.insideAnActor.map(\.rawValue).sorted())
    }

    /// 一通电话从头到尾——启动、一条连接抢在手机前面连到画面口、手机打进来出两帧画面一包声音、点一下屏幕、
    /// 要一次关键帧（画面连着：有人追，追到点一次）、喊停——每一处空当都走得到。
    ///
    /// 新加的空当要让这条用例走得到它：走不到的空当，按种子撑开连跑的时候也撑不到。
    func testOneCallFromStartToStopPassesThroughEveryGap() async throws {
        let seen = Seen()
        let original = ReceiverInterleaving.install { seen.add($0) }
        defer { ReceiverInterleaving.install(original) }

        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric())
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8), accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey, knownControllers: [controllerID: controller.publicKey])
        let frames = TimedStream(try await source.start(prefer: .hd1080p30, env: env))

        // 抢在手机前面连到画面口的一条连接：没有通话，它在门厅里等；通话一成立它被清出去（被叫醒、拿到 nil）。
        let early = try await env.fabric.connect(to: TransportEndpoint("carplay-receiver:7100"))
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 77)
        let startCode = Data([0, 0, 0, 1])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: Data([0x67, 0x42, 0x00, 0x1F, 0xAB]),
            pps: Data([0x68, 0xCE, 0x3C, 0x80]),
            frames: [startCode + Data([0x65, 0x88, 0x01]), startCode + Data([0x41, 0x9A, 0x02])],
            closeMedia: false, audioPackets: [Data(repeating: 0x11, count: 480 * 4)])
        var (pictures, sounds) = (0, 0)
        while pictures < 2 || sounds < 1 {
            switch try await frames.next("两帧画面和一包声音") {
            case .video?: pictures += 1
            case .audio?: sounds += 1
            case nil: return XCTFail("帧流先到了头")
            default: break
            }
        }
        guard await phone.commands.waitForOpenings(1) else { return XCTFail("事件通道的开场") }
        await source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5))))
        // 画面连着的时候要关键帧。关键帧刚到，这一次先不发、满一秒那一刻补发；之后有人追，再过一秒，追的任务
        // 到点再要一次。两只闹钟都是先等它挂上、再正好拨过它（钟没动过：头一只还剩的就是整个间隔）。
        let asked = clock.scheduledCount
        await source.requestKeyFrame()
        let postponed = await clock.newTimer(since: asked, lasting: KeyframeChaser.minimumSpacing)
        XCTAssertTrue(postponed, "先没发的那一次：等满间隔的闹钟挂上了")
        let sent = clock.scheduledCount
        clock.advance(by: KeyframeChaser.minimumSpacing)
        try await waitUntil("先没发的那一次到点了") { seen.all.contains(.keyframePostponedDue) }
        guard await phone.commands.waitForCount(2) else { return XCTFail("手机应收到触控和要关键帧") }
        let chasing = await clock.newTimer(since: sent, lasting: KeyframeChaser.retryInterval)
        XCTAssertTrue(chasing, "发出去之后有人追：下一次再要的闹钟挂上了")
        clock.advance(by: KeyframeChaser.retryInterval)
        try await waitUntil("追关键帧的任务到点了一次") { seen.all.contains(.keyframeRetryDue) }
        await source.stop()
        await early.close()

        let missing = Set(Gap.allCases).subtracting(seen.all)
        XCTAssertEqual(missing.map(\.rawValue).sorted(), [], "这一通电话没走到的空当")
    }
}
#endif
