import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 画面多大由上层指定、「观众那块屏多少像素」由用例来报的接收端（车机浏览器跟着看的那块屏出流时的样子）。
/// 每条会话从这一份的起步像素谈起；`adoptingPictureSize` 给出一份从别的像素起步的拷贝，账是同一本。
private final class ViewerSink: ProjectionSink, PictureSizeAdoptable, @unchecked Sendable {
    static let sinkID = SinkID("viewer")
    static let ceiling = (width: 1920, height: 1080)

    /// 各份拷贝共用的账。
    final class Ledger: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [Session] = []
        private var adoptions: [String] = []

        /// 建起过的会话，按先后。
        var sessions: [Session] { lock.withLock { made } }
        /// 被指定过的起步像素，按先后（`1704x960` 这样）。
        var adopted: [String] { lock.withLock { adoptions } }

        fileprivate func add(_ session: Session) { lock.withLock { made.append(session) } }
        fileprivate func adopt(_ size: String) { lock.withLock { adoptions.append(size) } }
    }

    final class Session: SinkSession, @unchecked Sendable {
        let inputEvents = AsyncStream<InputEvent> { _ in }
        /// 照接收端的约定：订阅时先给当前值；新值报出来的时候 `negotiated` 已经是它。
        var formatChanges: AsyncStream<NegotiatedFormat> { formats.subscribe() }
        private let formats: StateBroadcast<NegotiatedFormat>
        private let lock = NSLock()
        private var frames = 0
        private var ended = false
        /// 这条会话起步时谈成的格式。
        let started: NegotiatedFormat

        init(width: Int, height: Int) {
            started = NegotiatedFormat(
                width: width, height: height, fps: 30, videoCodec: .h264, hasAudio: false)
            formats = StateBroadcast(initial: started)
        }

        var negotiated: NegotiatedFormat { formats.current ?? started }
        var sentCount: Int { lock.withLock { frames } }
        var isTornDown: Bool { lock.withLock { ended } }

        /// 观众报了自己那块屏的像素（宿取过偶数、封过顶之后报上来的样子）。
        func viewerScreen(_ width: Int, _ height: Int) {
            formats.send(
                NegotiatedFormat(width: width, height: height, fps: 30, videoCodec: .h264, hasAudio: false))
        }

        func send(_ frame: MediaFrame) async throws { lock.withLock { frames += 1 } }

        func teardown() async {
            lock.withLock { ended = true }
            formats.finish()
        }
    }

    let id = ViewerSink.sinkID
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: ViewerSink.ceiling.width, maxHeight: ViewerSink.ceiling.height,
        maxFPS: 30, wantsAudio: false, sendsInput: false)
    let ledger: Ledger
    private let start: (width: Int, height: Int)

    init(ledger: Ledger = Ledger(), start: (width: Int, height: Int) = ViewerSink.ceiling) {
        self.ledger = ledger
        self.start = start
    }

    func adoptingPictureSize(width: Int, height: Int) -> any ProjectionSink {
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0, width <= Self.ceiling.width,
            height <= Self.ceiling.height
        else { return self }
        ledger.adopt("\(width)x\(height)")
        return ViewerSink(ledger: ledger, start: (width, height))
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = Session(width: start.width, height: start.height)
        ledger.add(session)
        return session
    }
}

/// 车机浏览器跟着看的那块屏出流，控制器这一半：接收端说「观众那块屏是这么多像素」，
/// 控制器先认成内容源画得了的像素；认完和现在一样就不动，不一样的——车载界面那一类内容源中途换不了——对同一台
/// 接收端重新开始一次，新的那一次直接从认下的像素起步；这个像素记在这台接收端名下，下一次投屏一步到位。
final class CastControllerPictureSizeTests: XCTestCase {
    private struct Rig: Sendable {
        let world: World
        let sink = ViewerSink()
        let controller: CastController

        /// - Parameter phoneDrawn: 内容源是不是车载界面那一类（画面是手机画的：启动之后画面才来、中途换不了
        ///   格式）。不是的话就是屏幕镜像那一类：中途换得了。
        init(phoneDrawn: Bool = true) {
            world = World(reformats: !phoneDrawn, picturesLater: phoneDrawn)
            controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store))
        }

        var sessions: [ViewerSink.Session] { sink.ledger.sessions }

        /// 投过去，等第 `count` 条会话建好、第 `sources` 个内容源起来并出了一帧画面。
        func castUntilPicture() async throws {
            try await controller.cast(toHost: "car", port: 8080, via: ViewerSink.sinkID)
            try await picture(onSession: 1, source: 1)
        }

        func picture(onSession count: Int, source sources: Int) async throws {
            let (world, sink, controller) = (self.world, self.sink, self.controller)
            try await waitUntil("第 \(count) 条会话建好、第 \(sources) 个内容源起来") {
                sink.ledger.sessions.count == count && world.captures.count == sources
                    && world.captures.latestSource?.isStarted == true
            }
            try await world.emitFirstPicture(sources)
            try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        }

        /// 记录里「认像素」的每一笔，写成 `1707x960→1704x960` / `1280x400→kept`。
        var fits: [String] {
            world.notes.notes(about: "cast.picture.fit").map { note in
                "\(note["asked"] ?? "?")→\(note["to"] ?? note["outcome"] ?? "?")"
            }
        }

        /// 为换画面格式重新开始过几次。
        var formatRestarts: Int {
            world.notes.notes(about: "cast.end").filter { $0["cause"] == "formatChanged" }.count
        }
    }

    private func size(_ format: NegotiatedFormat?) -> String {
        format.map { "\($0.width)x\($0.height)" } ?? "-"
    }

    /// 观众的窗口是 1707×960：认成手机正好按它直接画的 1704×960，重新开始一次，新的那一次就从 1704×960 起步；
    /// 观众连回来报的还是 1707×960——认完和现在一样，不再重来。
    func testAViewersScreenRestartsTheCastOnceAtTheSizeThePhoneDrawsExactly() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        XCTAssertEqual(size(rig.sessions[0].started), "1920x1080", "头一次没有记着的像素：照默认起步")
        XCTAssertEqual(size(rig.world.captures.source(1)?.startedFormat), "1920x1080")

        rig.sessions[0].viewerScreen(1706, 960)
        try await rig.picture(onSession: 2, source: 2)
        XCTAssertEqual(rig.fits, ["1706x960→1704x960"])
        XCTAssertEqual(rig.sink.ledger.adopted, ["1704x960"], "重新开始的那一次按认下的像素配接收端")
        XCTAssertEqual(size(rig.sessions[1].started), "1704x960")
        XCTAssertEqual(size(rig.world.captures.latestSource?.startedFormat), "1704x960", "内容源按新像素起")
        XCTAssertTrue(rig.sessions[0].isTornDown)
        XCTAssertEqual(rig.formatRestarts, 1)
        let key = ReceiverInterfaceSize.key(sinkID: ViewerSink.sinkID.raw, identity: nil)
        let remembered = await rig.controller.snapshot.interfaceSizes[key]
        XCTAssertEqual([remembered?.pixelWidth, remembered?.pixelHeight], [1704, 960], "记在这台接收端名下")

        // 观众连回来，报的还是那个窗口：认完和这条会话谈成的一样，不动。再出一帧，还在第二条会话上。
        rig.sessions[1].viewerScreen(1706, 960)
        try await waitUntil("这一次报的也认过了") { rig.fits.count == 2 }
        try await rig.world.emitFrame(3)
        let second = rig.sessions[1]
        try await waitUntil("画面还在第二条会话上") { second.sentCount >= 2 }
        XCTAssertEqual(rig.sessions.count, 2, "没有再重来")
        XCTAssertEqual(rig.formatRestarts, 1)
        XCTAssertFalse(second.isTornDown)
        let failure = await rig.controller.snapshot.lastFailure
        XCTAssertNil(failure)
        await rig.controller.stopCasting()
    }

    /// 同一块屏第二次投：记着的像素直接用上，一条会话、一个内容源，不用重来。
    func testTheNextCastToTheSameScreenStartsAtTheRememberedSize() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        rig.sessions[0].viewerScreen(1706, 960)
        try await rig.picture(onSession: 2, source: 2)
        await rig.controller.stopCasting()

        try await rig.controller.cast(toHost: "car", port: 8080, via: ViewerSink.sinkID)
        try await rig.picture(onSession: 3, source: 3)
        XCTAssertEqual(size(rig.sessions[2].started), "1704x960")
        XCTAssertEqual(size(rig.world.captures.latestSource?.startedFormat), "1704x960")
        // 观众连上来报同一个窗口：不动。
        rig.sessions[2].viewerScreen(1706, 960)
        try await waitUntil("认过了") { rig.fits.count == 2 }
        XCTAssertEqual(rig.formatRestarts, 1, "只有头一次投的那一回重来")
        XCTAssertEqual(rig.sessions.count, 3)
        await rig.controller.stopCasting()
    }

    /// 手机画不了的窗口（太矮的、竖着的）：不动，记一笔（页面自己在缩）。之后来了画得了的照常换。
    func testAScreenThePhoneCannotDrawExactlyIsLeftAlone() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        rig.sessions[0].viewerScreen(1280, 400)
        try await waitUntil("太矮的认过了") { rig.fits.count == 1 }
        rig.sessions[0].viewerScreen(1080, 1920)
        try await waitUntil("竖着的也认过了") { rig.fits.count == 2 }
        XCTAssertEqual(rig.fits, ["1280x400→kept", "1080x1920→kept"])
        try await rig.world.emitFrame(2)
        let first = rig.sessions[0]
        try await waitUntil("画面还在第一条会话上") { first.sentCount >= 2 }
        XCTAssertEqual(rig.sessions.count, 1)
        XCTAssertEqual(rig.formatRestarts, 0)

        // 不到 720 高、够 480 高的：手机用 2 倍图直接画（真机只跑过 1904×672 这一组）。
        rig.sessions[0].viewerScreen(1904, 672)
        try await rig.picture(onSession: 2, source: 2)
        XCTAssertEqual(size(rig.sessions[1].started), "1904x672")
        await rig.controller.stopCasting()
    }

    /// 这台接收端配了「屏幕 DPI」：屏幕多少像素就要多少，不往「正好直接画」的像素上挪（手机怎么画不归我们管）。
    func testWithADensityConfiguredTheViewersPixelsAreUsedAsTheyAre() async throws {
        let rig = Rig()
        let peer = DiscoveredPeer(id: "car:8080", name: "car", sinkID: ViewerSink.sinkID)
        await rig.controller.setInterfaceSize(.dotsPerInch(160), for: peer)
        try await rig.castUntilPicture()
        rig.sessions[0].viewerScreen(1706, 960)
        try await rig.picture(onSession: 2, source: 2)
        XCTAssertEqual(rig.fits, ["1706x960→1706x960"])
        XCTAssertEqual(size(rig.sessions[1].started), "1706x960")
        // 1706 × 25.4 ÷ 160 = 270.8 → 271 毫米；960 × 25.4 ÷ 160 = 152.4 → 152 毫米。
        XCTAssertEqual(
            rig.world.captures.latestSource?.displaysBeforeStart,
            [SourceDisplay(physicalWidthMM: 271, physicalHeightMM: 152)])
        await rig.controller.stopCasting()
    }

    /// 中途换得了尺寸的内容源（屏幕镜像那一类）：接收端说多大就多大，不认像素、不重来。
    func testASourceThatCanChangeSizeMidCastFollowsWithoutARestart() async throws {
        let rig = Rig(phoneDrawn: false)
        try await rig.castUntilPicture()
        rig.sessions[0].viewerScreen(1706, 960)
        let controller = rig.controller
        try await waitUntil("快照里换成新尺寸") {
            if case .streaming(let format)? = await controller.snapshot.session?.phase {
                return format.width == 1706 && format.height == 960
            }
            return false
        }
        XCTAssertEqual(rig.sessions.count, 1)
        XCTAssertEqual(rig.formatRestarts, 0)
        await rig.controller.stopCasting()
    }
}
