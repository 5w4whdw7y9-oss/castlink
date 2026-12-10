import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// CarPlay 回环路径端到端：虚拟 iPhone 经 RTSP 配对验证 + SETUP + 加密投屏数据流，
/// `CarPlayLoopbackSource` 作为内容源解出 Annex-B 帧。
final class CarPlayLoopbackEndToEndTests: XCTestCase {
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private let startCode = Data([0, 0, 0, 1])

    // MARK: 限时取帧
    //
    // 帧流要是少来一帧（被测代码解不开、交错了地方），不带时限的 `for await` 会让用例一直挂着，直到整个测试
    // 进程被外面的总时限杀掉——故意把解密改坏的时候撞到过：这一组不是红，是挂了三分多钟。所以取帧都限时：
    // 到点没取够就记失败、抛错，写明等的是什么。

    /// 取到的一段帧，按种类分好。
    private struct Collected: Sendable {
        let frames: [MediaFrame]
        var pictures: [VideoFrame] { CarPlayLoopbackEndToEndTests.pictures(in: frames) }
        var sounds: [AudioFrame] { CarPlayLoopbackEndToEndTests.sounds(in: frames) }
        var nowPlaying: NowPlayingInfo? { CarPlayLoopbackEndToEndTests.nowPlaying(in: frames) }
    }

    private static func pictures(in frames: [MediaFrame]) -> [VideoFrame] {
        frames.compactMap { frame in
            if case .video(let video) = frame { return video }
            return nil
        }
    }

    private static func sounds(in frames: [MediaFrame]) -> [AudioFrame] {
        frames.compactMap { frame in
            if case .audio(let audio) = frame { return audio }
            return nil
        }
    }

    private static func nowPlaying(in frames: [MediaFrame]) -> NowPlayingInfo? {
        for frame in frames {
            if case .meta(let meta) = frame, case .nowPlaying(let value) = meta.kind { return value }
        }
        return nil
    }

    /// 从帧流里一帧一帧取，直到 `enough` 看着取到的这些说够了。`seconds` 之内没等到够、或者帧流先到了头：
    /// 记失败、抛错。
    private func collect(
        from frames: AsyncStream<MediaFrame>, _ what: String, seconds: Double = 10,
        file: StaticString = #filePath, line: UInt = #line,
        until enough: @escaping @Sendable ([MediaFrame]) -> Bool
    ) async throws -> Collected {
        let taken = try await withTimeout(what, seconds: seconds, file: file, line: line) {
            () -> (frames: [MediaFrame], enough: Bool) in
            var taken: [MediaFrame] = []
            for await frame in frames {
                taken.append(frame)
                if enough(taken) { return (taken, true) }
            }
            return (taken, false)
        }
        guard taken.enough else {
            XCTFail("\(what)：帧流先到了头，只取到 \(taken.frames.count) 帧", file: file, line: line)
            throw WaitTimeout(description: "帧流先到了头：\(what)")
        }
        return Collected(frames: taken.frames)
    }

    /// 取到 `count` 个画面单元为止（声音、元数据跳过）。
    private func videos(
        _ count: Int, from frames: AsyncStream<MediaFrame>, _ what: String, seconds: Double = 10,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> [VideoFrame] {
        try await collect(from: frames, what, seconds: seconds, file: file, line: line) {
            Self.pictures(in: $0).count == count
        }.pictures
    }

    func testPhoneProjectsThroughLoopbackSource() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)

        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 77)

        let idr = startCode + Data([0x65, 0x88, 0x01])
        let delta = startCode + Data([0x41, 0x9A, 0x02])
        let dataPort = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr, delta])
        XCTAssertEqual(dataPort, 7100)

        let received = try await videos(2, from: frames, "两帧画面")
        // 开流时那条 avcC 配置记录（参数集）不单独交出来：它不是画面，下游拿「关键帧」当「可以从这里起解」。
        // 加密记录解出的 IDR / 非 IDR 各是一帧。手机发来的 IDR 不带参数集，接收端把开流时那份补在前面——
        // 下游的解码器随时可能重建，重建之后拿到的第一帧得能从头解。
        XCTAssertEqual(received[0].annexB, startCode + sps + startCode + pps + idr)
        XCTAssertTrue(received[0].keyframe)
        XCTAssertEqual(received[0].codec, .h264)
        XCTAssertEqual(received[1].annexB, delta)
        XCTAssertFalse(received[1].keyframe)

        // 事件通道一连上，接收端先说一遍此刻的昼夜（没人报过：白天）。之后数的命令都不算这一条。
        guard await phone.commands.waitForOpenings(1) else { return XCTFail("事件通道的开场应是一条昼夜") }
        let openings = await phone.commands.openings
        XCTAssertEqual(
            openings,
            [.dict(["type": .string("setNightMode"), "params": .dict(["nightMode": .bool(false)])])])

        // 输入回注：触控 → 加密事件通道 POST /command hidSendReport。
        await source.inject(
            .touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5))))
        guard await phone.commands.waitForCount(1) else { return XCTFail("手机应收到 HID 上报") }
        guard case .dict(let command) = await phone.commands.received[0] else {
            return XCTFail("命令应为字典")
        }
        XCTAssertEqual(command["type"], .string("hidSendReport"))
        XCTAssertEqual(command["uuid"], .string(CarPlayHID.touchUUID))
        // hd1080p30 下 (0.5, 0.5) → (960, 540)；槽 0 按下，槽 1 抬起。
        let expected = Data([0, 1, 0xC0, 0x03, 0x1C, 0x02, 1, 0, 0, 0, 0, 0])
        XCTAssertEqual(command["hidReport"], .data(expected))

        // 昼夜切换透传。
        await source.inject(.nightMode(true))
        guard await phone.commands.waitForCount(2) else { return XCTFail("手机应收到 setNightMode") }
        guard case .dict(let night) = await phone.commands.received[1] else {
            return XCTFail("命令应为字典")
        }
        XCTAssertEqual(night["type"], .string("setNightMode"))
        XCTAssertEqual(night["params"], .dict(["nightMode": .bool(true)]))

        await source.stop()
    }

    /// 手机中途换了参数集（一个关键帧自带着新的那一份）：之后不带参数集的关键帧，补的是新的那一份——只是参数集，
    /// 不连带那个关键帧的画面；自带参数集的关键帧原样交出去，不重复补。
    func testABareKeyframeAfterOneCarryingItsOwnParameterSetsGetsThoseAndOnlyThose() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 9)

        let newSPS = Data([0x67, 0x42, 0x00, 0x28, 0xCD])
        let newPPS = Data([0x68, 0xCE, 0x3C, 0x81])
        let newSets = startCode + newSPS + startCode + newPPS
        let carrying = newSets + startCode + Data([0x65, 0x88, 0x01])
        let delta = startCode + Data([0x41, 0x9A, 0x02])
        let bare = startCode + Data([0x65, 0x88, 0x03])
        try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps,
            frames: [bare, carrying, delta, bare, carrying])

        let received = try await videos(5, from: frames, "五帧画面").map(\.annexB)
        let openingSets = startCode + sps + startCode + pps
        XCTAssertEqual(received[0], openingSets + bare, "头一个关键帧补的是开流时那一份")
        XCTAssertEqual(received[1], carrying, "自带参数集的关键帧原样，不重复补")
        XCTAssertEqual(received[2], delta)
        XCTAssertEqual(received[3], newSets + bare, "之后补的是新的那一份：只有参数集，不带上一个关键帧的画面")
        XCTAssertEqual(received[4], carrying)
        await source.stop()
    }

    /// 参数集中途单独再来：重发的是同一份（真手机被要关键帧时就这么做），什么都不补、不往下交、也不向手机要
    /// 关键帧。换了一份、后面跟的却不是关键帧（规矩的码流里不会有，防的是不守规矩的手机）：新的那一份补在紧
    /// 接着的那一帧前面——增量帧也要按新的解——那一帧不标成关键帧，并向手机要一个关键帧。换了一份、后面跟的
    /// 就是关键帧：照常补在关键帧前面，不多要。「关键帧」只标在真带关键帧画面的单元上，自带参数集的增量帧也不算。
    func testParameterSetsArrivingAloneAreNeverFramesAndAChangeWithoutAKeyframeAsksForOne() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 21)
        let ticket = try await phone.call(env: env, host: "carplay-receiver")
        let media = try await fabric.connect(to: ticket.endpoint)
        guard await phone.commands.waitForOpenings(1) else { return XCTFail("事件通道的开场应是一条昼夜") }

        let first = startCode + sps + startCode + pps
        let secondSPS = Data([0x67, 0x42, 0x00, 0x28, 0xCD])
        let thirdSPS = Data([0x67, 0x42, 0x00, 0x29, 0xCE])
        let fourthSPS = Data([0x67, 0x42, 0x00, 0x2A, 0xCF])
        let otherPPS = Data([0x68, 0xCE, 0x3C, 0x81])
        let second = startCode + secondSPS + startCode + otherPPS
        let third = startCode + thirdSPS + startCode + otherPPS
        let fourth = startCode + fourthSPS + startCode + otherPPS
        func key(_ number: UInt8) -> Data { startCode + Data([0x65, 0x88, number]) }
        func delta(_ number: UInt8) -> Data { startCode + Data([0x41, 0x9A, number]) }
        var counter: UInt64 = 0
        func picture(_ annexB: Data) async throws {
            let record = try VirtualCarPlayPhone.sealedRecord(annexB, counter: counter, key: ticket.key)
            try await media.send(record)
            counter += 1
        }
        try await media.send(VirtualCarPlayPhone.configRecord(sps: sps, pps: pps))
        try await picture(key(0))
        try await picture(delta(1))
        // 同一份参数集再来一遍，后面是增量帧。
        try await media.send(VirtualCarPlayPhone.configRecord(sps: sps, pps: pps))
        try await picture(delta(2))
        // 开头那个关键帧刚到的一秒里要关键帧是先不发的（要一次手机就重建一次编码器，`KeyframeChaser`）：等头
        // 三帧都到了接收端，把这一秒拨过去，下面「换了又没有关键帧」要的那一次才是当场发的。
        var received = try await videos(3, from: frames, "头三帧")
        clock.advance(by: .seconds(1))
        // 换了一份，后面还是增量帧；然后才是关键帧。
        try await media.send(VirtualCarPlayPhone.configRecord(sps: secondSPS, pps: otherPPS))
        try await picture(delta(3))
        try await picture(key(4))
        // 自带参数集的增量帧。
        try await picture(second + delta(5))
        // 又换了一份，后面紧跟着关键帧；再是增量帧。
        try await media.send(VirtualCarPlayPhone.configRecord(sps: thirdSPS, pps: otherPPS))
        try await picture(key(6))
        try await picture(delta(7))
        // 再换一份，后面的增量帧自己带着这一份；再是不带的增量帧。
        try await media.send(VirtualCarPlayPhone.configRecord(sps: fourthSPS, pps: otherPPS))
        try await picture(fourth + delta(8))
        try await picture(delta(9))

        received += try await videos(7, from: frames, "后七帧")
        XCTAssertEqual(
            received.map(\.annexB),
            [
                first + key(0), delta(1), delta(2), second + delta(3), second + key(4), second + delta(5),
                third + key(6), delta(7), fourth + delta(8), delta(9),
            ])
        XCTAssertEqual(
            received.map(\.keyframe), [true, false, false, false, true, false, true, false, false, false],
            "「关键帧」只标在真带关键帧画面的单元上；带着参数集的增量帧不算")
        guard await phone.commands.waitForCount(1) else { return XCTFail("换了参数集而没有关键帧：应向手机要一个") }
        // 给多出来的请求一点工夫露面（不该有）。
        try await Task.sleep(nanoseconds: 50_000_000)
        let asked = await phone.commands.received
        XCTAssertEqual(asked, [.dict(["type": .string("forceKeyFrame")])], "只为「换了又没有关键帧」的那一次要过")
        await media.close()
        await phone.hangUp()
        await source.stop()
    }

    /// 画面的时刻是它到接收端的那一刻（本机的钟），只增不减：钟没走的时候一帧挪一格。早先每帧只加 1（单位是
    /// 纳秒），等于所有帧的时刻都是 0——浏览器那头拿它当每一帧的时间戳。
    func testPictureStampsAreArrivalTimesAndNeverGoBackwards() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = TimedStream(try await source.start(prefer: .hd1080p30, env: env))
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 22)
        let ticket = try await phone.call(env: env, host: "carplay-receiver")
        let media = try await fabric.connect(to: ticket.endpoint)
        var counter: UInt64 = 0
        /// 发一帧，等它从接收端出来。
        func picture(_ annexB: Data, _ what: String) async throws -> VideoFrame {
            let record = try VirtualCarPlayPhone.sealedRecord(annexB, counter: counter, key: ticket.key)
            counter += 1
            try await media.send(record)
            while let frame = try await frames.next(what) {
                if case .video(let video) = frame { return video }
            }
            XCTFail("\(what)：帧流先到了头")
            throw CancellationError()
        }
        try await media.send(VirtualCarPlayPhone.configRecord(sps: sps, pps: pps))
        clock.advance(by: .seconds(5))
        let first = try await picture(startCode + Data([0x65, 0x88, 0x01]), "第一帧")
        clock.advance(by: .milliseconds(33))
        let second = try await picture(startCode + Data([0x41, 0x9A, 0x02]), "第二帧")
        // 钟没走：后面两帧各往后挪一格。
        let third = try await picture(startCode + Data([0x41, 0x9A, 0x03]), "第三帧")
        let fourth = try await picture(startCode + Data([0x41, 0x9A, 0x04]), "第四帧")
        XCTAssertEqual(
            [first, second, third, fourth].map(\.ptsNanos),
            [5_000_000_000, 5_033_000_000, 5_033_000_001, 5_033_000_002])
        await media.close()
        await phone.hangUp()
        await source.stop()
    }

    /// 声音包上的 RTP 时刻只有 32 位，绕回去的那一下交出去的时刻不倒退（照旧一包接一包往后走）。
    func testAudioStampsKeepGoingForwardWhenTheRTPTimestampWraps() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 23)
        let packets = (0..<3).map { Data(repeating: UInt8($0 + 1), count: 16) }
        // 三包的时刻：2³² − 480、0（绕回去了）、480。
        try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps,
            frames: [startCode + Data([0x65, 0x01])], closeMedia: false, audioPackets: packets,
            audioFirstTimestamp: UInt32.max - 479)
        let audio = try await collect(from: frames, "三包声音") { Self.sounds(in: $0).count == 3 }.sounds
        XCTAssertEqual(audio.map(\.payload), packets)
        // 头一包的时刻照包上写的算（2³² − 480 个采样）。
        let first = Int64(UInt32.max - 479)
        XCTAssertEqual(
            audio[0].ptsNanos, first / 48000 * 1_000_000_000 + first % 48000 * 1_000_000_000 / 48000)
        // 每包 480 个采样、48 kHz：一包 10 毫秒（整数除法各有 1 纳秒以内的出入）。
        XCTAssertEqual(Double(audio[1].ptsNanos - audio[0].ptsNanos), 10_000_000, accuracy: 2, "绕回去的那一包")
        XCTAssertEqual(Double(audio[2].ptsNanos - audio[1].ptsNanos), 10_000_000, accuracy: 2)
        await source.stop()
    }

    /// 触控坐标的满刻度是报给手机的那个尺寸（规整过的；`/info` 里触控设备的描述符写的就是它），不是谈成的
    /// 尺寸：谈成奇数的时候两个不一样，按没规整的算，点到边上会超出描述符说的范围。
    func testTouchCoordinatesUseTheSizeAnnouncedToThePhone() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let odd = NegotiatedFormat(width: 1281, height: 721, fps: 30, videoCodec: .h264, hasAudio: false)
        let announced = CarPlayReceiverInfo.sanitizedDisplaySize(width: odd.width, height: odd.height)
        XCTAssertNotEqual(
            CarPlayHID.coordinate(1, extent: odd.width), CarPlayHID.coordinate(1, extent: announced.width),
            "两种算法得出的数要不一样，这条用例才分得出来（规整之后是 \(announced)）")
        let frames = try await source.start(prefer: odd, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 24)
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [startCode + Data([0x65, 0x01])])
        _ = try await videos(1, from: frames, "首帧")  // 确保事件通道已建立
        guard await phone.commands.waitForOpenings(1) else { return XCTFail("事件通道的开场应是一条昼夜") }
        await source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 1, y: 1))))
        guard await phone.commands.waitForCount(1) else { return XCTFail("手机应收到 HID 上报") }
        guard case .dict(let command) = await phone.commands.received[0],
            case .data(let report)? = command["hidReport"]
        else { return XCTFail("命令里应有 HID 报告") }
        let bytes = [UInt8](report)
        let (x, y) = (UInt16(bytes[2]) | UInt16(bytes[3]) << 8, UInt16(bytes[4]) | UInt16(bytes[5]) << 8)
        XCTAssertEqual(x, CarPlayHID.coordinate(1, extent: announced.width))
        XCTAssertEqual(y, CarPlayHID.coordinate(1, extent: announced.height))
        await source.stop()
    }

    /// 车机触控屏给手指编的号不一定从 0 起：唯一按着的那根手指带着 5 号来，手机照样收到一份「0 号槽按下」的
    /// 报告。原来编号 2 以上的整根手指被丢掉，屏幕点不动。喊停时记一笔触控的账。
    func testAFingerNumberedBeyondTheTwoSlotsStillReachesThePhoneAndIsTallied() async throws {
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 25)
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [startCode + Data([0x65, 0x01])])
        _ = try await videos(1, from: frames, "首帧")  // 确保事件通道已建立
        guard await phone.commands.waitForOpenings(1) else { return XCTFail("事件通道的开场应是一条昼夜") }

        let point = NormalizedPoint(x: 0.5, y: 0.5)
        await source.inject(.touch(TouchEvent(phase: .began, point: point, pointerID: 5)))
        await source.inject(.touch(TouchEvent(phase: .ended, point: point, pointerID: 5)))
        guard await phone.commands.waitForCount(2) else { return XCTFail("手机应收到按下、抬起两份 HID 上报") }
        let reports = await phone.commands.received.compactMap { command -> [UInt8]? in
            guard case .dict(let fields) = command, case .data(let report)? = fields["hidReport"] else {
                return nil
            }
            return [UInt8](report)
        }
        XCTAssertEqual(reports.map { Array($0[0...1]) }, [[0, 1], [0, 0]], "5 号手指落在 0 号槽：先按下、再抬起")
        XCTAssertEqual(reports.map { Array($0[6...7]) }, [[1, 0], [1, 0]], "1 号槽一直没按着")

        await source.stop()
        let totals = notes.notes(about: "carplay.receiver.touch.totals").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }
        }
        XCTAssertEqual(
            totals, [["fingers=1", "reseated=1", "turnedAway=0", "together=0", "togetherMoves=0"]])

        // 同一个内容源再投一次、这一次没人碰：不记。触控的账一次投屏一本，上一次按过的不带到这一次的账上。
        _ = try await source.start(prefer: .hd1080p30, env: env)
        await source.stop()
        XCTAssertEqual(
            notes.notes(about: "carplay.receiver.touch.totals").count, 1, "第二次投屏没人碰：不该再记一笔")
    }

    /// 两指张开一次从头走到尾：手机问 `/info` 拿到的触控描述符、之后收到的每份触控报告（两根手指的状态都
    /// 带着）、记录里的两笔。账里记着两指从相距多少个像素到多少个。
    func testATwoFingerSpreadReachesThePhoneInTheDescriptorTheReportsAndTheNotes() async throws {
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let format = NegotiatedFormat(width: 1000, height: 500, fps: 30, videoCodec: .h264, hasAudio: false)
        let frames = try await source.start(prefer: format, env: env)

        // 明文问一遍 `/info`：触控屏那一项的描述符是照这一次的画面尺寸出的那一份。
        let control = try await fabric.connect(to: TransportEndpoint("carplay-receiver:7000"))
        try await control.send(VirtualCarPlayPhone.request("GET", "/info", cseq: 1))
        let response = try await withTimeout("/info 的应答", seconds: 10) {
            var reader = ResponseReader(transport: control)
            return try await reader.next()
        }
        await control.close()
        guard case .dict(let info) = try BinaryPlist.parse(response.body),
            case .array(let devices)? = info["hidDevices"], case .dict(let touchDevice)? = devices.first
        else { return XCTFail("/info 里应有触控屏") }
        XCTAssertEqual(touchDevice["uuid"], .string(CarPlayHID.touchUUID))
        let descriptor = CarPlayReceiverInfo.touchDescriptor(width: 1000, height: 500)
        XCTAssertEqual(touchDevice["hidDescriptor"], .data(descriptor))

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 26)
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [startCode + Data([0x65, 0x01])])
        _ = try await videos(1, from: frames, "首帧")  // 确保事件通道已建立
        guard await phone.commands.waitForOpenings(1) else { return XCTFail("事件通道的开场应是一条昼夜") }

        // 张开：两指从相距 100 个像素到 600 个，再抬起。
        func touch(_ phase: TouchEvent.Phase, _ finger: Int, x: Double) async {
            await source.inject(
                .touch(TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: 0.5), pointerID: finger)))
        }
        await touch(.began, 0, x: 0.45)
        await touch(.began, 1, x: 0.55)
        await touch(.moved, 0, x: 0.2)
        guard await phone.commands.waitForCount(3) else { return XCTFail("手机应收到头三份触控报告") }
        await touch(.moved, 1, x: 0.8)
        guard await phone.commands.waitForCount(4) else { return XCTFail("手机应收到第四份触控报告") }
        await touch(.ended, 0, x: 0.2)
        await touch(.ended, 1, x: 0.8)
        guard await phone.commands.waitForCount(6) else { return XCTFail("手机应收到 6 份触控报告") }
        let reports = await phone.commands.received.compactMap { command -> [UInt8]? in
            guard case .dict(let fields) = command, case .data(let report)? = fields["hidReport"] else {
                return nil
            }
            return [UInt8](report)
        }
        XCTAssertEqual(
            reports.map { [$0[1], $0[7]] }, [[1, 0], [1, 1], [1, 1], [1, 1], [0, 1], [0, 0]],
            "每根手指按没按：按着是 1，没按着是 0")
        XCTAssertEqual(
            reports.map { [Int($0[2]) | Int($0[3]) << 8, Int($0[8]) | Int($0[9]) << 8] },
            [[450, 0], [450, 550], [200, 550], [200, 800], [200, 800], [200, 800]], "两指的横坐标")

        await source.stop()
        func fields(_ topic: String) -> [[String]] {
            notes.notes(about: topic).map { note in note.fields.map { "\($0.name)=\($0.value)" } }
        }
        XCTAssertEqual(
            fields("carplay.receiver.touch.totals"),
            [
                [
                    "fingers=2", "reseated=0", "turnedAway=0", "together=1", "togetherMoves=2",
                    "spanChanged=1", "spanFrom=100", "spanTo=600",
                ]
            ])
        let displays = fields("carplay.receiver.display")
        XCTAssertEqual(displays.count, 2, "明文问的一遍、手机问的一遍")
        for display in displays {
            XCTAssertFalse(display.contains { $0.hasPrefix("touch=") }, "报法只有一种，不再记：\(display)")
        }
    }

    /// 一根手指点一下：触控的账没有两指远近那三项，也没有报法那一项；`carplay.receiver.display` 没有 `touch=`。
    func testAOneFingerTapNotesNoSpanAndNoReporting() async throws {
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 27)
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [startCode + Data([0x65, 0x01])])
        _ = try await videos(1, from: frames, "首帧")
        guard await phone.commands.waitForOpenings(1) else { return XCTFail("事件通道的开场应是一条昼夜") }
        let point = NormalizedPoint(x: 0.5, y: 0.5)
        await source.inject(.touch(TouchEvent(phase: .began, point: point)))
        await source.inject(.touch(TouchEvent(phase: .ended, point: point)))
        guard await phone.commands.waitForCount(2) else { return XCTFail("手机应收到按下、抬起两份 HID 上报") }
        await source.stop()

        let totals = notes.notes(about: "carplay.receiver.touch.totals").map { $0.fields.map(\.name) }
        XCTAssertEqual(totals, [["fingers", "reseated", "turnedAway", "together", "togetherMoves"]])
        let displays = notes.notes(about: "carplay.receiver.display")
        XCTAssertFalse(displays.isEmpty)
        for display in displays {
            XCTAssertFalse(display.fields.contains { $0.name == "touch" }, "\(display.fields.map(\.name))")
        }
    }

    /// 一根手指都没来过的一次投屏，喊停时不记触控的账。
    func testACastWithoutTouchesNotesNoTouchTotals() async throws {
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes)
        let accessory = CarPlayCrypto.generateEd25519()
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey, knownControllers: [:])
        _ = try await source.start(prefer: .hd1080p30, env: env)
        await source.stop()
        XCTAssertEqual(notes.notes(about: "carplay.receiver.touch.totals").count, 0)
        XCTAssertGreaterThan(notes.notes(about: "carplay.receiver.listening").count, 0, "别的记录照常有")
    }

    func testAudioStreamThroughLoopbackSource() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 11)
        let pcm0 = Data((0..<32).map { UInt8($0) })
        let pcm1 = Data(repeating: 0x7F, count: 16)
        // 媒体通道保持打开：媒体流结束会终结整个源流，可能跑在音频解码前面。
        try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps,
            frames: [startCode + Data([0x65, 0x01])],
            closeMedia: false, audioPackets: [pcm0, pcm1])

        let audio = try await collect(from: frames, "两包声音") { Self.sounds(in: $0).count == 2 }.sounds
        XCTAssertEqual(audio[0].payload, pcm0)
        XCTAssertEqual(audio[0].encoding, .pcm)
        XCTAssertEqual(audio[0].sampleRate, 48000)
        XCTAssertEqual(audio[0].channels, 2)
        XCTAssertEqual(audio[0].ptsNanos, 0)
        XCTAssertEqual(audio[1].payload, pcm1)
        XCTAssertEqual(audio[1].ptsNanos, Int64(480) * 1_000_000_000 / 48000, "RTP 时间戳换算为纳秒")
        XCTAssertEqual(audio.map(\.lane), [.main, .main], "类型号 100 的那一路是主声音")
        await source.stop()
    }

    /// 假手机的两种先后接收端都认。照真手机的先后（默认：第一段 SETUP → 问 `/info` → RECORD → 三条命令 →
    /// 要画面 → 另一段要声音 → 出画后一条空正文的 `/feedback`）和早先的先后（两段 SETUP 之后才 RECORD，声音和
    /// 画面捆在一段里要）各打一通：画面、声音都到，控制口上记下来的请求正是那一种先后。
    func testThePhonesStepsInEitherOrderGetThroughAndArriveInThatOrder() async throws {
        let expected: [VirtualCarPlayPhone.Order: [String]] = [
            .observed: [
                "POST /pair-verify", "POST /pair-verify", "SETUP rtsp:", "GET /info", "RECORD rtsp:",
                "POST /command", "POST /command", "POST /command", "SETUP rtsp:", "SETUP rtsp:",
                "POST /feedback",
            ],
            .streamsBeforeRecord: [
                "POST /pair-verify", "POST /pair-verify", "SETUP rtsp:", "SETUP rtsp:", "RECORD rtsp:",
            ],
        ]
        for order in VirtualCarPlayPhone.Order.allCases {
            let fabric = InMemoryFabric()
            let notes = RecordingNotes()
            let env = RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
            let accessory = CarPlayCrypto.generateEd25519()
            let controller = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone".utf8)
            let source = CarPlayLoopbackSource(
                accessoryID: Data("castlink".utf8),
                accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controller.publicKey])
            let frames = TimedStream(try await source.start(prefer: .hd1080p30, env: env))
            let phone = VirtualCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controller.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 90, order: order)
            let pcm = Data(repeating: 0x11, count: 16)
            try await phone.project(
                env: env, host: "carplay-receiver", sps: sps, pps: pps,
                frames: [startCode + Data([0x65, 0x88, 0x01])], closeMedia: false, audioPackets: [pcm])

            var (pictures, sounds) = (0, 0)
            while pictures < 1 || sounds < 1 {
                guard let frame = try await frames.next("\(order)：画面一帧、声音一包", seconds: 10) else {
                    return XCTFail("\(order)：帧流提前结束（画面 \(pictures)，声音 \(sounds)）")
                }
                if case .video = frame { pictures += 1 }
                if case .audio(let sound) = frame {
                    sounds += 1
                    XCTAssertEqual(sound.payload, pcm, "\(order)")
                }
            }
            let opened = await phone.commands.waitForOpenings(1, timeoutNanos: 10_000_000_000)
            XCTAssertTrue(opened, "\(order)：事件口的开场到了")

            let asked = notes.notes(about: "carplay.receiver.request").map { note -> String in
                func field(_ name: String) -> String { note.fields.first { $0.name == name }?.value ?? "?" }
                XCTAssertEqual(field("status"), "200", "\(order)：\(field("method")) \(field("path"))")
                return "\(field("method")) \(field("path"))"
            }
            XCTAssertEqual(asked, expected[order], "\(order)")
            await source.stop()
        }
    }

    /// 声音的每一帧标着它是哪一路，按 SETUP 里那一路的类型号：100 主声音、101 另一路、102 高质量的那一路。
    func testSoundFramesCarryTheLaneOfTheirStreamType() async throws {
        for (type, lane) in [(Int64(100), AudioFrame.Lane.main), (101, .alternate), (102, .mainHigh)] {
            let fabric = InMemoryFabric()
            let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
            let accessory = CarPlayCrypto.generateEd25519()
            let controller = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone".utf8)
            let source = CarPlayLoopbackSource(
                accessoryID: Data("castlink".utf8),
                accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controller.publicKey])
            let frames = try await source.start(prefer: .hd1080p30, env: env)
            let phone = VirtualCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controller.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 11)
            try await phone.project(
                env: env, host: "carplay-receiver", sps: sps, pps: pps,
                frames: [startCode + Data([0x65, 0x01])],
                closeMedia: false, audioPackets: [Data(repeating: 1, count: 16)], audioStreamType: type)
            let heard = try await withTimeout("类型号 \(type) 的声音到了", seconds: 10) { () -> AudioFrame? in
                for await frame in frames {
                    if case .audio(let value) = frame { return value }
                }
                return nil
            }
            XCTAssertEqual(heard?.lane, lane, "类型号 \(type)")
            await source.stop()
        }
    }

    /// 流号是随机的 64 位数，一半不小于 2^63；真手机把那一半写成 16 字节整数。画面和声音的密钥都从流号派生，
    /// 所以按这种写法发来的流号要是读错一位，画面、声音就都解不开。这里画面的流号最高位是 1，声音的是它加一。
    func testAStreamNumberWithItsTopBitSetStillDecryptsPictureAndSound() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 0xF123_4567_89AB_CDEE)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        let pcm = Data((0..<32).map { UInt8($0) })
        try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr], closeMedia: false,
            audioPackets: [pcm])

        let arrived = try await collect(from: frames, "一帧画面和一包声音") {
            Self.pictures(in: $0).count == 1 && Self.sounds(in: $0).count == 1
        }
        let (pictures, sound) = (arrived.pictures, arrived.sounds)
        XCTAssertEqual(pictures.map(\.annexB), [startCode + sps + startCode + pps + idr])
        XCTAssertEqual(sound.map(\.payload), [pcm])
        await source.stop()
    }

    /// 长稳 soak：200 条加密记录连续投屏，验证 ChaChaPoly 计数器与增量缓冲在长会话下不漂移。
    func testLoopbackSoak() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 3)

        let total = 200
        var sent: [Data] = []
        for i in 0..<total {
            sent.append(startCode + Data([0x41, UInt8(i & 0xFF), UInt8(i >> 8), 0xAA]))
        }
        try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: sent,
            closeMedia: false)

        let received = try await videos(total, from: frames, "\(total) 帧画面", seconds: 30)
        // avcC 配置解出的参数集不单独成帧；画面逐帧对账。
        for (index, expected) in sent.enumerated() {
            XCTAssertEqual(received[index].annexB, expected, "第 \(index) 帧应按序解密一致")
        }
        await source.stop()
    }

    func testKnobReportMapping() {
        XCTAssertEqual(CarPlayHID.knobReport(for: .home), Data([2, 0, 0, 0]))
        XCTAssertEqual(CarPlayHID.knobReport(for: .back), Data([4, 0, 0, 0]))
        XCTAssertNil(CarPlayHID.knobReport(for: .volumeUp), "未映射键返回 nil")
    }

    /// 语音助手键端到端：车机语音键 → 统一 .siri(.invoke) → 回环源发 requestSiri
    /// 按下(2) + 松开(3) 到虚拟 iPhone。经典触发无需 enhancedSiri。
    func testVoiceButtonTriggersSiriRequest() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 63)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr])
        _ = try await videos(1, from: frames, "首帧")

        await source.inject(.siri(SiriEvent(.invoke)))
        guard await phone.commands.waitForCount(2) else {
            return XCTFail("手机应收到 requestSiri 按下+松开")
        }
        guard case .dict(let down) = await phone.commands.received[0] else {
            return XCTFail("down 应为字典")
        }
        XCTAssertEqual(down["type"], .string("requestSiri"))
        XCTAssertEqual(down["params"], .dict(["siriAction": .integer(2)]), "按下 = siriAction 2，放在 params 里")
        XCTAssertNil(down["siriAction"], "不放在最外层")
        guard case .dict(let up) = await phone.commands.received[1] else {
            return XCTFail("up 应为字典")
        }
        XCTAssertEqual(
            up, ["type": .string("requestSiri"), "params": .dict(["siriAction": .integer(3)])], "松开 = 3")
        await source.stop()
    }

    /// 连续快速下发的命令必须按序到达 iPhone。事件通道的密文用递增计数器做 nonce，线上只要有两条
    /// 乱序，对端解密就失败、此后整条通道作废（触控/按键/关键帧请求全丢）。
    /// 早先每条命令各起一个 Task 去发，机器一忙就会乱序——语音键用例「偶发等 60 秒超时」就是这个原因。
    func testRapidCommandsReachPhoneInOrder() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 64)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr])
        _ = try await videos(1, from: frames, "首帧")

        // 先确认事件通道已经通了（它与画面流互不等待；通道建好前的命令走的是另一条「排队补发」的路，
        // 有条数上限，不是这里要测的）。首帧（关键帧）刚到的一秒里要关键帧是先不发的：把这一秒拨过去。
        clock.advance(by: .seconds(1))
        await source.inject(.keyframeRequest)
        let ready = await phone.commands.waitForCount(1, timeoutNanos: 15_000_000_000)
        XCTAssertTrue(ready, "事件通道应已建好")

        // 300 条可区分的命令（夜间模式开/关交替），一口气发完。
        let total = 300
        for index in 0..<total { await source.inject(.nightMode(index % 2 == 0)) }
        let arrived = await phone.commands.waitForCount(total + 1, timeoutNanos: 15_000_000_000)
        let received = await phone.commands.received
        XCTAssertTrue(arrived, "\(total) 条命令应全部到达并解密成功，实际只到 \(received.count - 1) 条")
        let modes = received.compactMap { value -> Bool? in
            guard case .dict(let dict) = value, dict["type"] == .string("setNightMode"),
                case .dict(let params)? = dict["params"], case .bool(let night)? = params["nightMode"]
            else { return nil }
            return night
        }
        XCTAssertEqual(modes, (0..<min(total, modes.count)).map { $0 % 2 == 0 }, "到达顺序应与发出顺序一致")
        XCTAssertEqual(modes.count, total)
        await source.stop()
    }

    private func commandSummary(_ value: BinaryPlist.Value) -> String {
        guard case .dict(let dict) = value, case .string(let type)? = dict["type"] else { return "?" }
        if case .dict(let params)? = dict["params"], case .bool(let night)? = params["nightMode"] {
            return "\(type)(\(night))"
        }
        if case .dict(let params)? = dict["params"], case .integer(let action)? = params["siriAction"] {
            return "\(type)(\(action))"
        }
        return type
    }

    /// 事件通道是手机连进来之后才建好的，与画面流互不等待。通道建好之前下发的命令不能悄悄丢掉：
    /// 先排队、建好后按序补发。（语音键用例在机器忙时偶发「等满 60 秒」就是这个窗口：画面帧已经到了、
    /// 通道却还没建好，那两条命令被直接丢弃。）
    func testCommandsIssuedBeforeEventChannelIsReadyAreDeliveredInOrder() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        _ = try await source.start(prefer: .hd1080p30, env: env)

        // 手机还没连上：事件通道必然还不存在。
        await source.inject(.siri(SiriEvent(.pushToTalkStart)))
        await source.inject(.keyframeRequest)
        await source.inject(.siri(SiriEvent(.pushToTalkEnd)))

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 65)
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps,
            frames: [startCode + Data([0x65, 0x88, 0x01])])
        let arrived = await phone.commands.waitForCount(3, timeoutNanos: 15_000_000_000)
        let received = await phone.commands.received
        XCTAssertTrue(arrived, "通道建好后应补发之前排队的 3 条命令，实际到了 \(received.count) 条")
        XCTAssertEqual(
            received.map(commandSummary), ["requestSiri(2)", "forceKeyFrame", "requestSiri(3)"],
            "补发顺序与下发顺序一致")
        let openings = await phone.commands.openings
        XCTAssertEqual(openings.map(commandSummary), ["setNightMode(false)"], "补发的排在开场那一条昼夜之后")
        await source.stop()
    }

    /// 昼夜不是一条要补发的操作，是「现在是什么样」：手机连上之前车机报过几次，事件通道的开场只说最新的那个，
    /// 之前那几次不排队、不重放（排了的话手机一连上会连着收到好几条昼夜）。连上之后每次切换发一条。
    func testTheNightModeReportedBeforeThePhoneConnectsIsWhatTheChannelOpensWith() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        _ = try await source.start(prefer: .hd1080p30, env: env)

        // 手机还没连上：车机先报了白天，又报了夜里。
        await source.inject(.nightMode(false))
        await source.inject(.nightMode(true))

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 67)
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps,
            frames: [startCode + Data([0x65, 0x88, 0x01])])
        let opened = await phone.commands.waitForOpenings(1, timeoutNanos: 15_000_000_000)
        XCTAssertTrue(opened)
        var openings = await phone.commands.openings
        XCTAssertEqual(openings.map(commandSummary), ["setNightMode(true)"], "开场说的是最后报来的：夜里")

        // 连上之后切回白天：发一条。它前面没有别的——连上之前报的那两次没有排队。
        await source.inject(.nightMode(false))
        let switched = await phone.commands.waitForCount(1, timeoutNanos: 15_000_000_000)
        XCTAssertTrue(switched)
        let received = await phone.commands.received
        XCTAssertEqual(received.map(commandSummary), ["setNightMode(false)"])
        openings = await phone.commands.openings
        XCTAssertEqual(openings.count, 1)
        await source.stop()
    }

    /// 排队只为跨过「通道差一点没建好」的短窗口。很久以前的操作（连上之前按过的语音键）不能在连上的
    /// 那一刻被回放出来。
    func testStaleCommandsAreNotReplayedWhenEventChannelComesUp() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        _ = try await source.start(prefer: .hd1080p30, env: env)

        await source.inject(.siri(SiriEvent(.invoke)))  // 手机连上之前按过语音键
        clock.advance(by: .seconds(5))  // ……过了 5 秒
        await source.inject(.rotary(RotaryEvent(.stepCW)))  // 刚刚发生的：旋钮转了一格（转动 + 回中性，两条）

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 66)
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps,
            frames: [startCode + Data([0x65, 0x88, 0x01])])
        let arrived = await phone.commands.waitForCount(2, timeoutNanos: 15_000_000_000)
        XCTAssertTrue(arrived)
        // 补发是按序的：过期的语音键若被补发，会排在旋钮之前到达。
        let received = await phone.commands.received
        XCTAssertEqual(
            received.map(commandSummary), ["hidSendReport", "hidSendReport"], "5 秒前的语音键不应被回放")
        await source.stop()
    }

    func testConsumerReportMapping() {
        // 索引对齐 mediaDescriptor 的 usage 顺序（播放=1、暂停=2、播放/暂停=3、下一曲=4、上一曲=5）。
        XCTAssertEqual(CarPlayHID.consumerReport(for: .next), Data([0x04]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .previous), Data([0x05]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .play), Data([0x01]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .pause), Data([0x02]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .stop), Data([0x02]))
        XCTAssertEqual(CarPlayHID.consumerReport(for: .playPause), Data([0x03]))
        XCTAssertNil(CarPlayHID.consumerReport(for: .volumeUp), "音量不在多媒体消费描述符内")
        XCTAssertNil(CarPlayHID.consumerReport(for: .home), "home 走旋钮而非消费键")
    }

    /// 回环源的 now-playing 注入口：updateNowPlaying 把元数据发进 MediaFrame 流，
    /// 经协调器转给宿（EasyConn 推车机屏）。真机上由 iAP2 now-playing 处理器调用。
    func testUpdateNowPlayingEmitsMetaFrame() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let info = NowPlayingInfo(
            status: 1, title: "T", artist: "A", album: "B", lengthMillis: 1000)
        source.updateNowPlaying(info)
        let seen = try await collect(from: frames, "正在播放的信息") { Self.nowPlaying(in: $0) != nil }.nowPlaying
        XCTAssertEqual(seen, info)
        await source.stop()
    }

    func testKnobRotaryReportMapping() {
        XCTAssertEqual(CarPlayHID.knobRotaryReport(.stepCW), Data([0, 0, 0, 0x01]))
        XCTAssertEqual(CarPlayHID.knobRotaryReport(.stepCCW), Data([0, 0, 0, 0xFF]), "CCW = int8 -1")
        XCTAssertEqual(CarPlayHID.knobRotaryReport(.press), Data([0x01, 0, 0, 0]), "按下 = select 位")
    }

    /// 焦点旋钮端到端：车机旋钮右转 → 统一 .rotary(.stepCW) → 回环源发 knob HID
    /// 滚轮 +1，随即回中性。之前 inject 直接把 .rotary 丢了。
    func testFocusKnobReachesPhoneAsKnobHID() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 51)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr])
        _ = try await videos(1, from: frames, "首帧")

        await source.inject(.rotary(RotaryEvent(.stepCW)))
        guard await phone.commands.waitForCount(2) else {
            return XCTFail("手机应收到滚轮 + 回中性两条 HID")
        }
        guard case .dict(let turn) = await phone.commands.received[0] else {
            return XCTFail("turn 应为字典")
        }
        XCTAssertEqual(turn["uuid"], .string(CarPlayHID.knobUUID))
        XCTAssertEqual(turn["hidReport"], .data(Data([0, 0, 0, 0x01])), "右转 = 滚轮 +1")
        guard case .dict(let neutral) = await phone.commands.received[1] else {
            return XCTFail("neutral 应为字典")
        }
        XCTAssertEqual(neutral["hidReport"], .data(Data([0, 0, 0, 0])), "随即回中性")
        await source.stop()
    }

    /// 方向盘「下一首」端到端：车机按键 → 统一 .key(.next) → 回环源经加密事件通道
    /// 发消费控制 HID（按下 index 4 + 释放 0）到虚拟 iPhone。这正是之前缺失的那一环。
    func testSteeringWheelNextTrackReachesPhoneAsConsumerHID() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 42)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr])

        _ = try await videos(1, from: frames, "首帧")  // 确保事件通道已建立

        await source.inject(.key(KeyEvent(.next)))
        guard await phone.commands.waitForCount(2) else {
            return XCTFail("手机应收到按下+释放两条消费 HID")
        }
        guard case .dict(let press) = await phone.commands.received[0] else {
            return XCTFail("press 应为字典")
        }
        XCTAssertEqual(press["type"], .string("hidSendReport"))
        XCTAssertEqual(press["uuid"], .string(CarPlayHID.mediaUUID))
        XCTAssertEqual(press["hidReport"], .data(Data([0x04])), "下一曲 = 消费索引 4")
        guard case .dict(let release) = await phone.commands.received[1] else {
            return XCTFail("release 应为字典")
        }
        XCTAssertEqual(release["uuid"], .string(CarPlayHID.mediaUUID))
        XCTAssertEqual(release["hidReport"], .data(Data([0x00])), "随即释放")
        await source.stop()
    }

    /// `GET /info` 按下游（车机）协商出的分辨率声明屏参：iPhone 据此逐像素出图（清晰度），
    /// 且 hidDevices 的 uuid 与 hidSendReport 所用 uuid 一致（输入才路由得到）。
    func testInfoAdvertisesNegotiatedResolutionAndMatchingHIDUUIDs() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        // 宽屏车机 2016x756@30——这应原样出现在 /info 的 display 里。
        let carFormat = NegotiatedFormat(
            width: 2016, height: 756, fps: 30, videoCodec: .h264, hasAudio: false)
        _ = try await source.start(prefer: carFormat, env: env)

        // /info 不需加密即可取（AirPlay 语义）：明文连控制端点、发 GET /info、解析 bplist。
        let control = try await env.fabric.connect(
            to: TransportEndpoint("carplay-receiver:7000"))
        try await control.send(VirtualCarPlayPhone.request("GET", "/info", cseq: 1))
        let response = try await withTimeout("/info 的应答", seconds: 10) {
            var reader = ResponseReader(transport: control)
            return try await reader.next()
        }
        guard case .dict(let info) = try BinaryPlist.parse(response.body) else {
            return XCTFail("/info 应为 plist 字典")
        }

        // 屏参 = 协商分辨率。
        guard case .array(let displays)? = info["displays"],
            case .dict(let display)? = displays.first
        else { return XCTFail("/info 缺 displays") }
        XCTAssertEqual(display["widthPixels"], .integer(2016), "应按车机屏宽声明")
        XCTAssertEqual(display["heightPixels"], .integer(756), "应按车机屏高声明")
        XCTAssertEqual(display["maxFPS"], .integer(30))

        // hidDevices 的 uuid 必须覆盖 hidSendReport 用到的 touch/knob/media uuid。
        guard case .array(let hidDevices)? = info["hidDevices"] else {
            return XCTFail("/info 缺 hidDevices")
        }
        var uuids: Set<String> = []
        for device in hidDevices {
            if case .dict(let fields) = device, case .string(let uuid)? = fields["uuid"] {
                uuids.insert(uuid)
            }
        }
        XCTAssertTrue(uuids.contains(CarPlayHID.touchUUID), "触控 uuid 应在 /info 中声明")
        XCTAssertTrue(uuids.contains(CarPlayHID.knobUUID), "旋钮 uuid 应在 /info 中声明")
        XCTAssertTrue(uuids.contains(CarPlayHID.mediaUUID), "多媒体键 uuid 应在 /info 中声明")
        await control.close()
        await source.stop()
    }

    func testInfoAdvertisesExplicitDeviceIDWhenProvided() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let explicitMAC = "02:43:4C:53:44:01"
        let source = CarPlayLoopbackSource(
            accessoryID: Data("02434C53-4401-4C4C-8000-02434C534401".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [:],
            deviceID: explicitMAC)
        _ = try await source.start(prefer: .hd1080p30, env: env)

        let control = try await env.fabric.connect(
            to: TransportEndpoint("carplay-receiver:7000"))
        try await control.send(VirtualCarPlayPhone.request("GET", "/info", cseq: 1))
        let response = try await withTimeout("/info 的应答", seconds: 10) {
            var reader = ResponseReader(transport: control)
            return try await reader.next()
        }
        guard case .dict(let info) = try BinaryPlist.parse(response.body) else {
            return XCTFail("/info 应为 plist 字典")
        }
        XCTAssertEqual(info["deviceID"], .string(explicitMAC))
        XCTAssertEqual(info["bluetoothIDs"], .array([.string(explicitMAC)]))
        await control.close()
        await source.stop()
    }

    func testContainsRandomAccess() {
        let idr = Data([0, 0, 0, 1, 0x65, 0x00])
        let delta = Data([0, 0, 0, 1, 0x41, 0x00])
        XCTAssertTrue(CarPlayLoopbackSource.containsRandomAccess(idr, codec: .h264))
        XCTAssertFalse(CarPlayLoopbackSource.containsRandomAccess(delta, codec: .h264))
        XCTAssertFalse(
            CarPlayLoopbackSource.containsRandomAccess(startCode + sps + startCode + pps, codec: .h264),
            "光有参数集不是起解的地方：它不是画面，后面跟的可能还是增量帧")
        // HEVC：IDR_W_RADL = 19（type 字段在首字节高 6 位）。
        let hevcIDR = Data([0, 0, 0, 1, UInt8(19 << 1), 0x01])
        let hevcDelta = Data([0, 0, 0, 1, UInt8(1 << 1), 0x01])
        XCTAssertTrue(CarPlayLoopbackSource.containsRandomAccess(hevcIDR, codec: .h265))
        XCTAssertFalse(CarPlayLoopbackSource.containsRandomAccess(hevcDelta, codec: .h265))
    }
}
