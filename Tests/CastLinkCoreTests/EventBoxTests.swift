import BinaryPlist
import CarPlayCrypto
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import XCTest

@testable import CarPlayLoopback

/// `EventBox`（加密事件通道的发送端）的单元测试：保序、连接损坏后的行为、关闭语义。
final class EventBoxTests: XCTestCase {

    /// 可编排的传输：记录每次 `send`；可在发送中途随机让出执行权（放大任何次序问题），
    /// 可从第 N 次起报错（模拟连接断开），也可卡住发送直到 `release()`（模拟链路卡顿）。
    ///
    /// **开场那一帧单算。** 每条通道挂上来，事件通道先发一条此刻的昼夜（`testEveryChannelHearsTheNightModeFirst…`
    /// 钉着）。它不是这些用例要看的东西，所以这里把头一次发送单独收着（`opening`）：不卡、不报错、不算进
    /// `sent` 和 `attempts`——用例里的「第 N 次发送」「发了几帧」说的都是开场之后的。
    private final class ScriptedTransport: Transport, @unchecked Sendable {
        let incoming: AsyncStream<Data>
        private let lock = NSLock()
        private var openingFrame: Data?
        private var frames: [Data] = []
        private var attemptCount = 0
        private var closedFlag = false
        private var stalled: Bool
        private var parked: [CheckedContinuation<Void, Never>] = []
        private let jitter: Bool
        private let failFromAttempt: Int?

        init(jitter: Bool = false, failFromAttempt: Int? = nil, stalled: Bool = false) {
            self.jitter = jitter
            self.failFromAttempt = failFromAttempt
            self.stalled = stalled
            self.incoming = AsyncStream { _ in }
        }

        func send(_ data: Data) async throws {
            let attempt = lock.withLock { () -> Int? in
                guard openingFrame != nil else {
                    openingFrame = data
                    return nil
                }
                attemptCount += 1
                return attemptCount
            }
            guard let attempt else { return }
            if let failFromAttempt, attempt >= failFromAttempt { throw TransportError.closed }
            if jitter {
                for _ in 0..<Int.random(in: 0...3) { await Task.yield() }
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let park = lock.withLock { () -> Bool in
                    if stalled { parked.append(continuation) }
                    return stalled
                }
                if !park { continuation.resume() }
            }
            lock.withLock { frames.append(data) }
        }

        /// 链路恢复：放行卡住的发送，之后的发送不再阻塞。
        func release() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                stalled = false
                defer { parked = [] }
                return parked
            }
            waiting.forEach { $0.resume() }
        }

        func close() async {
            lock.withLock { closedFlag = true }
            release()
        }

        /// 开场之后发出去的帧。
        var sent: [Data] { lock.withLock { frames } }
        /// 开场之后试着发了几次。
        var attempts: Int { lock.withLock { attemptCount } }
        /// 开场那一帧（挂上来时的昼夜）；还没发就是 nil。
        var opening: Data? { lock.withLock { openingFrame } }
        var isClosed: Bool { lock.withLock { closedFlag } }
    }

    private let key = Data((0..<32).map { UInt8($0) })

    private func send(_ index: Int, via box: EventBox) async {
        await box.sendCommand(.dict(["type": .string("probe"), "index": .integer(Int64(index))]))
    }

    /// 限时轮询；超时返回 false，由调用方断言失败（不跳过）。
    private func eventually(
        timeoutSeconds: Double = 10, _ condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }

    /// 即使每次发送耗时不一，线上帧也必须严格按加密次序排列：对端用递增 nonce 逐帧解密全部成功，
    /// 且 CSeq 连续递增。
    func testFramesStayInEncryptionOrderOverJitteryTransport() async throws {
        let transport = ScriptedTransport(jitter: true)
        let box = EventBox()
        await box.attach(
            transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))

        let total = 500
        for index in 0..<total { await send(index, via: box) }
        let allSent = await eventually { transport.sent.count == total }
        XCTAssertTrue(allSent, "只发出了 \(transport.sent.count)/\(total) 帧")

        // 开场那一条占了 1 号，之后的从 2 号起。
        let receiver = HAPSecureSession(sendKey: key, recvKey: key)
        _ = try receiver.pushInbound(try XCTUnwrap(transport.opening))
        for (index, frame) in transport.sent.enumerated() {
            let messages = try receiver.pushInbound(frame)
            XCTAssertEqual(messages.count, 1, "第 \(index) 帧应解出恰好一条消息")
            let text = String(decoding: messages.first ?? Data(), as: UTF8.self)
            XCTAssertTrue(text.contains("CSeq: \(index + 2)\r\n"), "第 \(index) 帧的 CSeq 应为 \(index + 2)")
        }
        await box.close()
    }

    /// 发出去的每条命令是哪一类，按 CSeq 记着：读应答的那一头凭号来对（手机拒了哪一类命令，记进诊断用）。
    /// 对一次就没了；只留最近发的 64 条。
    func testEachSentCommandsKindIsKeptByItsNumberUntilTheAnswerTakesIt() async {
        let transport = ScriptedTransport()
        let box = EventBox()
        await box.attach(transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))

        await box.sendTouch(
            TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5)), uuid: CarPlayHID.touchUUID,
            width: 1280, height: 720)
        func report(_ device: String) -> BinaryPlist.Value {
            .dict(["type": .string("hidSendReport"), "uuid": .string(device), "hidReport": .data(Data([0]))])
        }
        await box.sendCommand(report(CarPlayHID.knobUUID))
        await box.sendCommand(report(CarPlayHID.mediaUUID))
        await box.sendCommand(report("some-other-device"))
        await box.sendCommand(.dict(["type": .string("forceKeyFrame")]))
        await box.setNightMode(true)
        await box.sendCommand(.dict(["type": .string("requestSiri"), "params": .dict([:])]))
        await send(0, via: box)
        let allSent = await eventually { transport.sent.count == 8 }
        XCTAssertTrue(allSent, "只发出了 \(transport.sent.count)/8 帧")

        let ledger = box.sentCommands
        // 1 号是开场的那一条昼夜。
        let kinds = (1...9).map { ledger.take(cseq: $0) }
        XCTAssertEqual(
            kinds,
            [
                "nightMode", "hid.touch", "hid.knob", "hid.media", "hid.other", "keyframe", "nightMode",
                "siri", "other",
            ])
        XCTAssertNil(ledger.take(cseq: 2), "对过一次就没了")
        XCTAssertNil(ledger.take(cseq: 10), "没发过的号")
        XCTAssertNil(ledger.take(cseq: 0))

        // 再发 70 条（10…79 号）：手机一条都不答的话，只留最近的 64 条（16…79 号）。
        for index in 0..<70 { await send(index, via: box) }
        let more = await eventually { transport.sent.count == 78 }
        XCTAssertTrue(more, "只发出了 \(transport.sent.count)/78 帧")
        XCTAssertNil(ledger.take(cseq: 15), "挤掉了")
        XCTAssertEqual(ledger.take(cseq: 16), "other")
        XCTAssertEqual(ledger.take(cseq: 79), "other")
        await box.close()
    }

    /// 每条通道上发了几条命令分开数（收场那一笔的 `sent=`）：开场的昼夜算一条；对手机请求的应答不算；
    /// 换了通道从头数；取一次就没了。
    func testSentCommandsAreCountedForEachChannelOnItsOwn() async throws {
        let box = EventBox()
        let first = ScriptedTransport()
        let attachedFirst = await box.attach(
            transport: first, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let one = try XCTUnwrap(attachedFirst)
        await send(0, via: box)
        await send(1, via: box)
        await box.reply(Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\n\r\n".utf8), generation: one)
        let firstOut = await eventually { first.sent.count == 3 }
        XCTAssertTrue(firstOut, "只发出了 \(first.sent.count)/3 帧")

        let second = ScriptedTransport()
        let attachedSecond = await box.attach(
            transport: second, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let two = try XCTUnwrap(attachedSecond)
        await send(2, via: box)
        let secondOut = await eventually { second.sent.count == 1 }
        XCTAssertTrue(secondOut, "只发出了 \(second.sent.count)/1 帧")

        let ledger = box.sentCommands
        XCTAssertEqual(ledger.takeCount(channel: one), 3, "开场的昼夜 + 两条命令；那条应答不算")
        XCTAssertEqual(ledger.takeCount(channel: two), 2, "新通道从头数：它的开场 + 一条命令")
        XCTAssertEqual(ledger.takeCount(channel: one), 0, "取一次就没了")
        XCTAssertEqual(ledger.takeCount(channel: two + 1), 0, "没挂过的通道")
        await box.close()
    }

    /// 没人来取的通道（用例里直接挂通道、不经读循环的）只留最近 64 条通道的数，不越攒越多。
    func testCountsNobodyTakesAreKeptForTheLatestChannelsOnly() {
        let ledger = SentCommandLedger()
        for channel in 1...70 { ledger.sent(cseq: channel, kind: "other", channel: channel) }
        XCTAssertEqual(ledger.takeCount(channel: 6), 0, "挤掉了")
        XCTAssertEqual(ledger.takeCount(channel: 7), 1)
        XCTAssertEqual(ledger.takeCount(channel: 70), 1)
    }

    /// 记进诊断的类别词只有固定的那几个：命令里别的内容（坐标、报告的字节）带不出去。
    func testTheKindWordsAreAFixedSet() {
        XCTAssertEqual(SentCommandLedger.kind(of: .string("not a command")), "other")
        XCTAssertEqual(SentCommandLedger.kind(of: .dict(["type": .integer(7)])), "other")
        XCTAssertEqual(SentCommandLedger.kind(of: .dict(["type": .string("SECRET-TYPE-NAME")])), "other")
        XCTAssertEqual(
            SentCommandLedger.kind(of: .dict(["type": .string("hidSendReport"), "uuid": .string("SECRET")])),
            "hid.other")
        XCTAssertEqual(SentCommandLedger.kind(of: .dict(["type": .string("hidSendReport")])), "hid.other")
        XCTAssertEqual(SentCommandLedger.kind(of: EventBox.nightModeCommand(false)), "nightMode")
        XCTAssertEqual(SentCommandLedger.kind(of: CarPlayModes.takeMainAudio()), "modes")
        XCTAssertEqual(SentCommandLedger.kind(of: CarPlayModes.untakeMainAudio()), "modes")
    }

    /// 连接坏掉后写任务停止，之后的命令被丢弃：既不再尝试发送，也不会在内存里无限堆积。
    func testBrokenTransportStopsSending() async {
        let transport = ScriptedTransport(failFromAttempt: 3)
        let box = EventBox()
        await box.attach(
            transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))

        for index in 0..<10 { await send(index, via: box) }
        let failed = await eventually { transport.attempts == 3 }
        XCTAssertTrue(failed, "第 3 次发送应失败并终止写任务")
        XCTAssertEqual(transport.sent.count, 2)

        for index in 10..<20 { await send(index, via: box) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.attempts, 3, "连接已坏，不应再尝试发送")
        await box.close()
    }

    /// 通道建立前的命令先排队，建立后按序补发（画面流与事件通道互不等待，这段窗口里的命令不丢）。
    func testCommandsBeforeAttachAreQueuedAndDelivered() async {
        let transport = ScriptedTransport()
        let box = EventBox()
        await send(0, via: box)  // 通道尚未建立：先排队
        await box.attach(
            transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        await send(1, via: box)

        let sentBoth = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(sentBoth, "建立前排队的一条 + 建立后的一条，共两条都应发出")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.sent.count, 2)
        await box.close()
    }

    /// `close` 关闭连接并丢弃其后的命令；重新 `attach` 时旧连接被关闭、新连接接管。
    func testCloseAndReattach() async {
        let first = ScriptedTransport()
        let box = EventBox()
        await box.attach(transport: first, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        await send(0, via: box)
        let firstSent = await eventually { first.sent.count == 1 }
        XCTAssertTrue(firstSent)

        let second = ScriptedTransport()
        await box.attach(transport: second, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        XCTAssertTrue(first.isClosed, "换新连接时旧连接应被关闭")
        await send(1, via: box)
        let secondSent = await eventually { second.sent.count == 1 }
        XCTAssertTrue(secondSent)
        XCTAssertEqual(first.sent.count, 1, "旧连接不应再收到命令")

        await box.close()
        XCTAssertTrue(second.isClosed)
        await send(2, via: box)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(second.sent.count, 1, "关闭后命令应被丢弃")
    }

    /// 喊停（`close()`）之后才到的连接当场关掉，不挂上去——喊停那一头已经关完走了，挂上去就没人再来关它
    /// （喊停与「事件连接刚接进来」撞在一起时就是这个次序）。这期间来的命令也不留。下一次启动（`open()`）之后照常接，
    /// 而且不回放喊停期间的命令。
    func testAConnectionArrivingAfterCloseIsClosedOnTheSpotUntilReopened() async {
        let box = EventBox()
        await box.close()
        let late = ScriptedTransport()
        await box.attach(transport: late, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        XCTAssertTrue(late.isClosed, "喊停之后才到的连接应当被当场关掉")
        await send(0, via: box)
        await box.sendTouch(
            TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5)),
            uuid: CarPlayHID.touchUUID, width: 100, height: 100)
        let queued = await box.pendingCount
        XCTAssertEqual(queued, 0, "喊停期间来的命令不留")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(late.attempts, 0, "关掉的连接上不该发东西")

        await box.open()
        let next = ScriptedTransport()
        await box.attach(transport: next, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        XCTAssertFalse(next.isClosed, "重新启动之后照常接")
        await send(1, via: box)
        let delivered = await eventually { next.sent.count == 1 }
        XCTAssertTrue(delivered, "重新启动之后的命令应当发出")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(next.sent.count, 1, "喊停期间的命令不该被回放")
        await box.close()
        XCTAssertTrue(next.isClosed)
    }

    /// 两条事件连接先后到，早到的那条走得慢、晚到的先挂上了：早到的再来挂时不挂、当场关掉——它已经被顶掉了，
    /// 挂上去会把新的那条顶下来，而它自己马上就断，之后的命令就没处发了。到达序号每次启动从头算。
    func testAnEarlierArrivalThatAttachesLateDoesNotDisplaceTheNewerOne() async {
        let box = EventBox()
        let newer = ScriptedTransport()
        let attached = await box.attach(
            transport: newer, cipher: HAPSecureSession(sendKey: key, recvKey: key), arrival: 7)
        XCTAssertNotNil(attached)

        let older = ScriptedTransport()
        let refused = await box.attach(
            transport: older, cipher: HAPSecureSession(sendKey: key, recvKey: key), arrival: 5)
        XCTAssertNil(refused, "比已经挂上的还早到的连接不该挂上")
        XCTAssertTrue(older.isClosed, "不挂的连接当场关掉")
        XCTAssertFalse(newer.isClosed, "晚到的那条不该被顶下来")
        await send(0, via: box)
        let delivered = await eventually { newer.sent.count == 1 }
        XCTAssertTrue(delivered, "命令照旧发到晚到的那条上")
        XCTAssertEqual(older.attempts, 0)

        // 同一个序号再来一次也不挂（一条连接只挂一次）；更晚到的照常顶上。
        let same = ScriptedTransport()
        let again = await box.attach(
            transport: same, cipher: HAPSecureSession(sendKey: key, recvKey: key), arrival: 7)
        XCTAssertNil(again)
        XCTAssertTrue(same.isClosed)
        let newest = ScriptedTransport()
        let replaced = await box.attach(
            transport: newest, cipher: HAPSecureSession(sendKey: key, recvKey: key), arrival: 8)
        XCTAssertNotNil(replaced)
        XCTAssertTrue(newer.isClosed, "更晚到的顶掉原来挂着的")

        // 喊停再启动：序号从头算，小号照常挂。
        await box.close()
        await box.open()
        let afterRestart = ScriptedTransport()
        let restarted = await box.attach(
            transport: afterRestart, cipher: HAPSecureSession(sendKey: key, recvKey: key), arrival: 1)
        XCTAssertNotNil(restarted, "重新启动之后到达序号从头算")
        XCTAssertFalse(afterRestart.isClosed)
        await box.close()
    }

    /// 两通电话的控制连接并排往前走：旧的那一通「来摘事件通道」这一步走得慢，到的时候新的一通已经把它的
    /// 事件连接挂上了。旧的一通摘不走新一通的通道——摘走的话，触控、按键、要关键帧从此都发不出去，没有
    /// 任何报错，直到下一次重连。新的一通自己结束时照常摘。
    func testALateHangUpForAnOlderCallLeavesTheNewerCallsChannelAlone() async {
        let box = EventBox()
        let third = ScriptedTransport()
        let attached = await box.attach(
            transport: third, cipher: HAPSecureSession(sendKey: key, recvKey: key), arrival: 13, call: 3)
        XCTAssertNotNil(attached)

        // 第 2 通被第 3 通顶掉之后才走到「我顶上来了，摘上一通的通道」；接着它的控制连接走到头，
        // 又来摘它自己这一通的。第 3 通自己那一声「我顶上来了」也可能比它的事件连接挂上得晚。
        await box.callTookOver(2)
        await box.callEnded(2)
        await box.callTookOver(3)
        XCTAssertFalse(third.isClosed, "挂着的是第 3 通的通道：第 2 通和它之前的摘不走，第 3 通顶上来摘的也只是它之前的")
        await send(0, via: box)
        let delivered = await eventually { third.sent.count == 1 }
        XCTAssertTrue(delivered, "命令照旧发到第 3 通的通道上")

        // 第 3 通自己结束：摘。之后的命令排着队等下一通的通道。
        await box.callEnded(3)
        XCTAssertTrue(third.isClosed)
        await send(1, via: box)
        let queued = await box.pendingCount
        XCTAssertEqual(queued, 1, "通道摘了：命令先排着")

        // 第 4 通的通道挂上来：排着的那一条补发。第 5 通顶上来：第 4 通的通道摘掉。
        let fourth = ScriptedTransport()
        await box.attach(
            transport: fourth, cipher: HAPSecureSession(sendKey: key, recvKey: key), arrival: 17, call: 4)
        let replayed = await eventually { fourth.sent.count == 1 }
        XCTAssertTrue(replayed)
        await box.callTookOver(5)
        XCTAssertTrue(fourth.isClosed, "新的一通顶上来：上一通的通道摘掉")
        await box.close()
    }

    /// 挂的时候没说归哪一通的通道（直接用事件通道的地方），来摘的一律摘得走；没挂着通道时来摘，排着队的
    /// 命令留着。
    func testHangUpTakesDownAChannelAttachedWithoutACallAndKeepsQueuedCommandsWhenNothingIsAttached() async {
        let box = EventBox()
        await send(0, via: box)
        await box.callEnded(9)
        let kept = await box.pendingCount
        XCTAssertEqual(kept, 1, "本来就没挂着通道：排着队等第一条通道的命令留着")

        let anonymous = ScriptedTransport()
        await box.attach(transport: anonymous, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let delivered = await eventually { anonymous.sent.count == 1 }
        XCTAssertTrue(delivered)
        await box.callEnded(0)
        XCTAssertTrue(anonymous.isClosed, "没说归哪一通的：照旧一律摘")
        await box.close()
    }

    /// 对手机请求的应答只回在请求来的那条连接上：那条连接已经被换掉的话，应答丢掉——发到新连接上，
    /// 手机会在新通道里收到一条它没问过的应答。
    func testAReplyForAReplacedConnectionIsDropped() async throws {
        let box = EventBox()
        let old = ScriptedTransport()
        let oldGeneration = await box.attach(
            transport: old, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let new = ScriptedTransport()
        let newGeneration = await box.attach(
            transport: new, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        XCTAssertNotEqual(oldGeneration, newGeneration)

        await box.reply(
            Data("RTSP/1.0 200 OK\r\nCSeq: 7\r\n\r\n".utf8), generation: try XCTUnwrap(oldGeneration))
        await send(0, via: box)
        let delivered = await eventually { new.sent.count == 1 }
        XCTAssertTrue(delivered, "之后的命令照常发到新连接上")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(new.sent.count, 1, "给旧连接的应答没有发到新连接上")
        XCTAssertEqual(old.sent.count, 0)

        // 给现在这条连接的应答照发，原样（不套成命令）。
        let reply = Data("RTSP/1.0 200 OK\r\nCSeq: 8\r\n\r\n".utf8)
        await box.reply(reply, generation: try XCTUnwrap(newGeneration))
        let replied = await eventually { new.sent.count == 2 }
        XCTAssertTrue(replied)
        let messages = try decrypt(new)
        XCTAssertEqual(messages.last, reply)
        await box.close()
    }

    // MARK: - 昼夜

    /// 把一条 `POST /command` 的正文解出来。
    private func command(in message: Data) throws -> BinaryPlist.Value {
        let (request, _) = try XCTUnwrap(try RTSPMessage.parseRequest(message))
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.uri, "/command")
        return try BinaryPlist.parse(request.body)
    }

    private func nightMode(_ night: Bool) -> BinaryPlist.Value {
        .dict(["type": .string("setNightMode"), "params": .dict(["nightMode": .bool(night)])])
    }

    /// 每条事件通道挂上来，第一条命令是此刻的昼夜（没人报过就是白天），排在通道建好之前排着队的命令前面。
    /// 参考实现每次会话都在事件口一连上就发这一条，真手机的日志里每一份都有。
    func testEveryChannelHearsTheNightModeFirstAheadOfWhatWasQueued() async throws {
        let box = EventBox()
        await send(0, via: box)  // 通道还没建好：排着
        let transport = ScriptedTransport()
        await box.attach(transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let delivered = await eventually { transport.sent.count == 1 }
        XCTAssertTrue(delivered, "排着的那一条照旧补发")

        let receiver = HAPSecureSession(sendKey: key, recvKey: key)
        let opening = try XCTUnwrap(try receiver.pushInbound(try XCTUnwrap(transport.opening)).first)
        XCTAssertEqual(try command(in: opening), nightMode(false), "开场：没人报过昼夜，说的是白天")
        XCTAssertTrue(String(decoding: opening, as: UTF8.self).contains("CSeq: 1\r\n"), "它是这条通道上的第 1 条")
        let queued = try XCTUnwrap(try receiver.pushInbound(transport.sent[0]).first)
        XCTAssertEqual(
            try command(in: queued), .dict(["type": .string("probe"), "index": .integer(0)]),
            "排着的命令在开场之后")
        await box.close()
    }

    /// 昼夜是「现在是什么样」，不是一条要补发的操作：挂着通道时每次切换发一条；没挂着时只记下、不排队，
    /// 下一条通道的开场说的就是最新的；喊停期间报来的也记着，重新启动之后的开场照它说。
    func testTheNightModeIsRememberedAcrossChannelsAndRestartsAndNeverQueued() async throws {
        let box = EventBox()
        let first = ScriptedTransport()
        await box.attach(transport: first, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        // 先等开场发完、写任务闲下来：之后的切换要自己把它叫醒才发得出去。
        let idle = await eventually { first.opening != nil }
        XCTAssertTrue(idle)
        try await Task.sleep(nanoseconds: 20_000_000)
        await box.setNightMode(true)
        let woken = await eventually { first.sent.count == 1 }
        XCTAssertTrue(woken, "挂着通道、写任务闲着：一次切换自己就发得出去")
        await box.setNightMode(false)
        await box.setNightMode(true)
        let switched = await eventually { first.sent.count == 3 }
        XCTAssertTrue(switched, "挂着通道：三次切换三条，一条不并")
        XCTAssertEqual(
            try decrypt(first).map { try command(in: $0) },
            [nightMode(true), nightMode(false), nightMode(true)])

        // 换一条通道：开场说的是最新的（夜里），不重放那三次切换。
        let second = ScriptedTransport()
        await box.attach(transport: second, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let opened = await eventually { second.opening != nil }
        XCTAssertTrue(opened)
        let receiver = HAPSecureSession(sendKey: key, recvKey: key)
        XCTAssertEqual(
            try command(in: try XCTUnwrap(try receiver.pushInbound(try XCTUnwrap(second.opening)).first)),
            nightMode(true))

        // 通道换得急：刚报来的两次切换还没发完（链路卡着，一条在半路、一条排着），新的一条就挂上来了。
        // 没发完的昼夜不带到新通道上——新通道的开场已经是最新的，带过去就是连着两条。
        let stuck = ScriptedTransport(stalled: true)
        await box.attach(transport: stuck, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        await box.setNightMode(false)
        await box.setNightMode(true)
        await send(7, via: box)
        let hurried = ScriptedTransport()
        await box.attach(transport: hurried, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let carried = await eventually { hurried.sent.count == 1 }
        XCTAssertTrue(carried, "别的没发完的命令照旧带过来")
        try await Task.sleep(nanoseconds: 20_000_000)
        let hurriedReceiver = HAPSecureSession(sendKey: key, recvKey: key)
        XCTAssertEqual(
            try command(
                in: try XCTUnwrap(try hurriedReceiver.pushInbound(try XCTUnwrap(hurried.opening)).first)),
            nightMode(true), "开场说的是最新的")
        XCTAssertEqual(
            try hurried.sent.flatMap { try hurriedReceiver.pushInbound($0) }.map { try command(in: $0) },
            [.dict(["type": .string("probe"), "index": .integer(7)])], "带过来的只有那条不是昼夜的")

        // 通道摘了：报来的昼夜只记、不排队。
        await box.callEnded(0)
        XCTAssertTrue(hurried.isClosed)
        await box.setNightMode(false)
        await box.setNightMode(true)
        await box.setNightMode(false)
        let queued = await box.pendingCount
        XCTAssertEqual(queued, 0, "没挂着通道：昼夜不排队（排了的话下一条通道会连着收到两条）")
        let third = ScriptedTransport()
        await box.attach(transport: third, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let reopened = await eventually { third.opening != nil }
        XCTAssertTrue(reopened)
        let thirdReceiver = HAPSecureSession(sendKey: key, recvKey: key)
        XCTAssertEqual(
            try command(in: try XCTUnwrap(try thirdReceiver.pushInbound(try XCTUnwrap(third.opening)).first)),
            nightMode(false), "开场说的是最后报来的那个")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(third.sent.count, 0, "开场之外没有多的")

        // 喊停期间报来的也记着；重新启动之后照它说。
        await box.close()
        await box.setNightMode(true)
        await box.open()
        let afterRestart = ScriptedTransport()
        await box.attach(transport: afterRestart, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let restarted = await eventually { afterRestart.opening != nil }
        XCTAssertTrue(restarted)
        let lastReceiver = HAPSecureSession(sendKey: key, recvKey: key)
        XCTAssertEqual(
            try command(
                in: try XCTUnwrap(try lastReceiver.pushInbound(try XCTUnwrap(afterRestart.opening)).first)),
            nightMode(true))
        await box.close()
    }

    /// 构造时传入 `initialNightMode: true`：还没收到任何 `setNightMode` 调用时，第一条事件通道开场即发夜间。
    func testInitialNightModeOpensFirstChannelInNightMode() async throws {
        let box = EventBox(initialNightMode: true)
        let transport = ScriptedTransport()
        await box.attach(transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let opened = await eventually { transport.opening != nil }
        XCTAssertTrue(opened)
        let receiver = HAPSecureSession(sendKey: key, recvKey: key)
        let opening = try XCTUnwrap(try receiver.pushInbound(try XCTUnwrap(transport.opening)).first)
        XCTAssertEqual(try command(in: opening), nightMode(true))
        await box.close()
    }

    // MARK: - 主声音归谁

    /// 车机那头把主声音拿走了（它自己别的音源要出声）：挂着通道就发一条「拿走」，之后每条新通道的开场后面
    /// 再说一遍——新的一通里手机那头的模式是从初始值起的，不说它就照放。不拿着了发一条「放回去」；手机自己
    /// 已经要回去的不发。和上一次一样的不重复说；没挂通道时不排队；重新启动从「没拿着」起。
    func testTheMainAudioTakenIsSaidOnEveryChannelAndGivenBackOnce() async throws {
        let (take, untake) = (CarPlayModes.takeMainAudio(), CarPlayModes.untakeMainAudio())
        func said(_ transport: ScriptedTransport) throws -> [BinaryPlist.Value] {
            try decrypt(transport).map { try command(in: $0) }
        }
        /// 挂上一条新通道，等它的开场发完、写任务闲下来。
        func attach(to box: EventBox) async throws -> ScriptedTransport {
            let transport = ScriptedTransport()
            await box.attach(transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))
            let opened = await eventually { transport.opening != nil }
            XCTAssertTrue(opened)
            try await Task.sleep(nanoseconds: 20_000_000)
            return transport
        }
        let box = EventBox()
        let first = try await attach(to: box)
        XCTAssertEqual(first.sent.count, 0, "没拿着：开场之外什么都不说")
        await box.setMainAudioTaken(true)
        await box.setMainAudioTaken(true)
        let taken = await eventually { first.sent.count == 1 }
        XCTAssertTrue(taken)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try said(first), [take], "说了两遍一样的，只发一条")

        // 换一条通道（手机重新打进来）：开场的昼夜后面跟一条「拿走」。
        let second = try await attach(to: box)
        let retold = await eventually { second.sent.count == 1 }
        XCTAssertTrue(retold)
        XCTAssertEqual(try said(second), [take])
        await box.setMainAudioTaken(false)
        let givenBack = await eventually { second.sent.count == 2 }
        XCTAssertTrue(givenBack)
        XCTAssertEqual(try said(second), [take, untake])

        // 再拿走，这一回手机自己要回去了：不发「放回去」。
        await box.setMainAudioTaken(true)
        let takenAgain = await eventually { second.sent.count == 3 }
        XCTAssertTrue(takenAgain)
        await box.setMainAudioTaken(false, givingBack: false)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try said(second), [take, untake, take])
        let third = try await attach(to: box)
        XCTAssertEqual(third.sent.count, 0, "没拿着：新通道上不说")

        // 没挂通道的时候拿走：不排队，下一条通道挂上来说。
        await box.callEnded(0)
        await box.setMainAudioTaken(true)
        let queued = await box.pendingCount
        XCTAssertEqual(queued, 0)
        let fourth = try await attach(to: box)
        let toldLater = await eventually { fourth.sent.count == 1 }
        XCTAssertTrue(toldLater)
        XCTAssertEqual(try said(fourth), [take])

        // 喊停再启动：从「没拿着」起。
        await box.close()
        await box.open()
        let afterRestart = try await attach(to: box)
        XCTAssertEqual(afterRestart.sent.count, 0)
        await box.close()
    }

    // MARK: - 触点状态表

    /// 双指捏合：每份报告都必须带全两根手指的状态；一根抬起不影响另一根。
    func testTouchTableKeepsBothContacts() {
        var table = TouchContactTable()
        let first = table.apply(finger: 0, x: 100, y: 200, phase: .began)
        XCTAssertEqual(first?.report, Data([0, 1, 100, 0, 200, 0, 1, 0, 0, 0, 0, 0]))
        XCTAssertEqual(first?.downMask, 0b01)
        XCTAssertEqual(first?.pureMove, false, "按下是跳变")

        let second = table.apply(finger: 1, x: 300, y: 400, phase: .began)
        XCTAssertEqual(
            second?.report, Data([0, 1, 100, 0, 200, 0, 1, 1, 0x2C, 0x01, 0x90, 0x01]),
            "第二指按下时第一指仍在按")
        XCTAssertEqual(second?.downMask, 0b11)

        let moved = table.apply(finger: 0, x: 110, y: 210, phase: .moved)
        XCTAssertEqual(
            moved?.report, Data([0, 1, 110, 0, 210, 0, 1, 1, 0x2C, 0x01, 0x90, 0x01]))
        XCTAssertEqual(moved?.pureMove, true)
        XCTAssertEqual(moved?.downMask, 0b11)

        let lifted = table.apply(finger: 1, x: 300, y: 400, phase: .ended)
        XCTAssertEqual(
            lifted?.report, Data([0, 1, 110, 0, 210, 0, 1, 0, 0x2C, 0x01, 0x90, 0x01]),
            "第二指抬起，第一指保持按下")
        XCTAssertEqual(lifted?.downMask, 0b01)
        XCTAssertEqual(lifted?.pureMove, false, "抬起是跳变")

        let cancelled = table.apply(finger: 0, x: 110, y: 210, phase: .cancelled)
        XCTAssertEqual(cancelled?.downMask, 0, "cancelled 视同抬起")
    }

    func testTouchTableEdgeCases() {
        var table = TouchContactTable()
        XCTAssertNil(table.apply(finger: -1, x: 1, y: 1, phase: .began), "负的编号不认")
        // 没见过按下就抬起（按下发生在换通道之前）：照样报一份「都没按着」，手机那头万一还当它按着，让它松开。
        let orphanLift = table.apply(finger: 0, x: 1, y: 1, phase: .ended)
        XCTAssertEqual(orphanLift?.report, Data([0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0]))
        XCTAssertEqual(orphanLift?.downMask, 0)
        XCTAssertEqual(orphanLift?.pureMove, false)
        XCTAssertEqual(table.apply(finger: 6, x: 1, y: 1, phase: .cancelled)?.downMask, 0, "编号再大也一样")

        // 没见过按下就来移动（按下发生在通道建立前）：按「刚按下」处理，属于跳变、不可合并。
        let orphanMove = table.apply(finger: 0, x: 5, y: 6, phase: .moved)
        XCTAssertEqual(orphanMove?.downMask, 0b01)
        XCTAssertEqual(orphanMove?.pureMove, false)

        table.reset()
        let fresh = table.apply(finger: 1, x: 7, y: 8, phase: .began)
        XCTAssertEqual(fresh?.report, Data([0, 0, 0, 0, 0, 0, 1, 1, 7, 0, 8, 0]), "reset 后槽 0 回到未触")
    }

    /// 手指的编号不等于槽位：车机触控屏给唯一按着的那根手指编的号可以是 2 以上
    /// （多指按下的先后乱了、硬件自己的跟踪号）。原来编号超出槽数的整根手指被丢掉——屏幕点不动。现在按「此刻
    /// 按着的是哪几根」派槽。
    func testAFingerNumberedBeyondTheSlotsStillGetsASlot() {
        var table = TouchContactTable()
        let down = table.apply(finger: 5, x: 100, y: 200, phase: .began)
        XCTAssertEqual(down?.report, Data([0, 1, 100, 0, 200, 0, 1, 0, 0, 0, 0, 0]), "5 号手指落在 0 号槽")
        XCTAssertEqual(down?.downMask, 0b01)
        XCTAssertEqual(down?.pureMove, false)

        let moved = table.apply(finger: 5, x: 110, y: 210, phase: .moved)
        XCTAssertEqual(moved?.report, Data([0, 1, 110, 0, 210, 0, 1, 0, 0, 0, 0, 0]), "它接着动，还在那个槽")
        XCTAssertEqual(moved?.pureMove, true)

        let second = table.apply(finger: 9, x: 300, y: 400, phase: .began)
        XCTAssertEqual(
            second?.report, Data([0, 1, 110, 0, 210, 0, 1, 1, 0x2C, 0x01, 0x90, 0x01]), "9 号手指落在剩下的 1 号槽")
        XCTAssertEqual(second?.downMask, 0b11)

        let lifted = table.apply(finger: 5, x: 110, y: 210, phase: .ended)
        XCTAssertEqual(lifted?.downMask, 0b10, "5 号抬起，9 号还按着")
        let last = table.apply(finger: 9, x: 300, y: 400, phase: .cancelled)
        XCTAssertEqual(last?.downMask, 0)
        XCTAssertEqual(
            table.tally,
            .init(
                fingers: 2, reseated: 2, turnedAway: 0, together: 1, lastSpan: .init(from: 269, to: 269)),
            "两指同时按着的那一回：(110, 210) 到 (300, 400) 是 269 个像素，没动过")
    }

    /// 0、1 号手指照旧落在 0、1 号槽——哪怕 1 号先按下；它们的槽被别的手指占了才挪。
    func testFingersZeroAndOneKeepTheirOwnSlotsWhenFree() {
        var table = TouchContactTable()
        XCTAssertEqual(table.apply(finger: 1, x: 7, y: 8, phase: .began)?.downMask, 0b10, "1 号先按下，还是 1 号槽")
        XCTAssertEqual(table.apply(finger: 0, x: 1, y: 2, phase: .began)?.downMask, 0b11)
        XCTAssertEqual(table.tally, .init(fingers: 2, reseated: 0, turnedAway: 0, together: 1))

        var other = TouchContactTable()
        XCTAssertEqual(other.apply(finger: 3, x: 1, y: 1, phase: .began)?.downMask, 0b01, "3 号占了 0 号槽")
        XCTAssertEqual(other.apply(finger: 0, x: 2, y: 2, phase: .began)?.downMask, 0b11, "0 号只好去 1 号槽")
        XCTAssertEqual(other.tally, .init(fingers: 2, reseated: 2, turnedAway: 0, together: 1))
    }

    /// 同时按着的超过槽数：后来的那一根没处放，到它抬起为止都不理——半路有了空槽也不接它进来（那样手机
    /// 看到的是凭空按下的一指）；它抬起之后再按下，照常派槽。
    func testAThirdFingerIsLeftOutUntilItLiftsEvenIfASlotFreesUp() {
        var table = TouchContactTable()
        _ = table.apply(finger: 0, x: 10, y: 10, phase: .began)
        _ = table.apply(finger: 1, x: 20, y: 20, phase: .began)
        XCTAssertNil(table.apply(finger: 2, x: 30, y: 30, phase: .began), "两个槽都占着：第三根没处放")
        XCTAssertNil(table.apply(finger: 2, x: 31, y: 31, phase: .moved))
        XCTAssertNil(table.apply(finger: 2, x: 31, y: 31, phase: .began), "还是没处放；同一根被晾着的不重复记")
        XCTAssertEqual(table.tally.turnedAway, 1)

        XCTAssertEqual(table.apply(finger: 0, x: 10, y: 10, phase: .ended)?.downMask, 0b10)
        XCTAssertNil(table.apply(finger: 2, x: 32, y: 32, phase: .moved), "有空槽了也不半路接进来")
        XCTAssertNil(table.apply(finger: 2, x: 32, y: 32, phase: .ended), "它抬起：没东西可报")

        let again = table.apply(finger: 2, x: 40, y: 40, phase: .began)
        XCTAssertEqual(again?.report, Data([0, 1, 40, 0, 40, 0, 1, 1, 20, 0, 20, 0]), "抬起之后再按下，落在空出来的 0 号槽")
        XCTAssertEqual(
            table.tally,
            .init(fingers: 3, reseated: 1, turnedAway: 1, together: 2, lastSpan: .init(from: 14, to: 14)),
            "头一回两指相距 14 个像素、已经完了；第二回还按着，没记进来")
    }

    /// 被晾着的那根的抬起没传到、它又按下了一次：这一次照常排（有空槽就给）。
    func testAFingerLeftOutThatPressesAgainIsSeatedIfThereIsRoom() {
        var table = TouchContactTable()
        _ = table.apply(finger: 0, x: 10, y: 10, phase: .began)
        _ = table.apply(finger: 1, x: 20, y: 20, phase: .began)
        XCTAssertNil(table.apply(finger: 7, x: 30, y: 30, phase: .began))
        _ = table.apply(finger: 1, x: 20, y: 20, phase: .ended)
        XCTAssertEqual(table.apply(finger: 7, x: 33, y: 33, phase: .began)?.downMask, 0b11, "再按下：给它空着的 1 号槽")
        XCTAssertEqual(
            table.tally,
            .init(fingers: 3, reseated: 1, turnedAway: 1, together: 2, lastSpan: .init(from: 14, to: 14)),
            "晾过一回只算一回")
    }

    /// 通道换了（`reset`）：手指都当没按着，派过的槽、晾着的名单都清掉；账留着，取走才清。
    func testResetForgetsSeatsButNotTheTally() {
        var table = TouchContactTable()
        _ = table.apply(finger: 4, x: 10, y: 10, phase: .began)
        _ = table.apply(finger: 6, x: 20, y: 20, phase: .began)
        XCTAssertNil(table.apply(finger: 8, x: 30, y: 30, phase: .began))
        table.reset()
        XCTAssertEqual(table.apply(finger: 8, x: 30, y: 30, phase: .moved)?.downMask, 0b01, "清过之后 8 号不再被晾着")
        XCTAssertEqual(
            table.takeTally(),
            .init(fingers: 3, reseated: 3, turnedAway: 1, together: 1, lastSpan: .init(from: 14, to: 14)),
            "两指正同时按着时换了通道：那一回到此为止，照样记进账里")
        XCTAssertEqual(table.tally, .init(), "取走之后从头再记")
    }

    /// 两根手指**同时按着**的账：先后点两下是 0 回；捏合一次是 1 回，两根都按着时来的每一下移动都数上，只剩
    /// 一根之后的不数。没处放的第三根不掺进来。记录里拿这两个数分「捏合过」和「先后点了几下」。
    func testTheTallyTellsTwoFingersDownTogetherFromOneAfterAnother() {
        var table = TouchContactTable()
        _ = table.apply(finger: 0, x: 10, y: 10, phase: .began)
        _ = table.apply(finger: 0, x: 10, y: 10, phase: .ended)
        _ = table.apply(finger: 1, x: 20, y: 20, phase: .began)
        _ = table.apply(finger: 1, x: 20, y: 20, phase: .ended)
        XCTAssertEqual(table.tally, .init(fingers: 2, reseated: 0, turnedAway: 0), "先后点两下：没有同时按着过")

        _ = table.apply(finger: 0, x: 10, y: 10, phase: .began)
        _ = table.apply(finger: 0, x: 11, y: 10, phase: .moved)
        XCTAssertEqual(table.tally.togetherMoves, 0, "只按着一根时的移动不数")
        _ = table.apply(finger: 1, x: 90, y: 10, phase: .began)
        XCTAssertEqual(table.tally.together, 1, "第二根按下的这一下起，两根都按着")
        for step in 1...3 {
            _ = table.apply(finger: 0, x: UInt16(11 + step), y: 10, phase: .moved)
            _ = table.apply(finger: 1, x: UInt16(90 - step), y: 10, phase: .moved)
        }
        XCTAssertNil(table.apply(finger: 2, x: 50, y: 50, phase: .began), "第三根没处放")
        XCTAssertNil(table.apply(finger: 2, x: 51, y: 50, phase: .moved))
        XCTAssertEqual(table.tally.togetherMoves, 6, "两根各动三下；没处放的那一根的移动不掺进来")
        XCTAssertEqual(table.tally.together, 1, "一直按着两根：还是那一回")

        _ = table.apply(finger: 0, x: 14, y: 10, phase: .ended)
        _ = table.apply(finger: 1, x: 80, y: 10, phase: .moved)
        _ = table.apply(finger: 1, x: 80, y: 10, phase: .ended)
        XCTAssertNil(table.apply(finger: 2, x: 51, y: 50, phase: .ended))
        XCTAssertEqual(
            table.tally,
            .init(
                fingers: 4, reseated: 0, turnedAway: 1, together: 1, togetherMoves: 6,
                lastSpan: .init(from: 79, to: 73)),
            "头一根抬起之后第二根再动的不数；两指从相距 79 个像素到 73 个，差得太少不算远近变了")

        // 再捏一回是第 2 回；中途换了通道（手指都当没按着），接着动的那一根被当成重新按下，另一根再按下才又算一回。
        _ = table.apply(finger: 0, x: 10, y: 10, phase: .began)
        _ = table.apply(finger: 1, x: 90, y: 10, phase: .began)
        XCTAssertEqual(table.tally.together, 2)
        table.reset()
        _ = table.apply(finger: 0, x: 12, y: 10, phase: .moved)
        XCTAssertEqual(table.tally.together, 2, "换了通道之后只接上一根")
        XCTAssertEqual(table.tally.togetherMoves, 6)
        _ = table.apply(finger: 1, x: 88, y: 10, phase: .moved)
        XCTAssertEqual(table.tally.together, 3, "另一根也接上了：又是两根同时按着")
        _ = table.apply(finger: 0, x: 13, y: 10, phase: .moved)
        XCTAssertEqual(table.tally.togetherMoves, 7)
    }

    /// 两指**相距多远**的账：两根同时按着的每一回，量刚都按着时和最后都还按着时的距离。捏合、张开（差出两成
    /// 以上、至少 8 个像素）算「远近变了」；双指一起拖、按着不动时的几个像素抖动不算。抬起的那一下带来的坐标
    /// 不算进去（那时已经不是两根都按着）。一根手指的不记。
    func testTheTallyTellsAPinchFromTwoFingersDraggedTogether() {
        var table = TouchContactTable()
        _ = table.apply(finger: 0, x: 100, y: 100, phase: .began)
        _ = table.apply(finger: 0, x: 300, y: 300, phase: .moved)
        _ = table.apply(finger: 0, x: 300, y: 300, phase: .ended)
        XCTAssertNil(table.tally.lastSpan, "一根手指划过去：没有两指的距离可记")
        XCTAssertEqual(table.tally.spanChanged, 0)

        // 张开：从相距 100 个像素到 400 个。
        _ = table.apply(finger: 0, x: 500, y: 300, phase: .began)
        _ = table.apply(finger: 1, x: 600, y: 300, phase: .began)
        XCTAssertNil(table.tally.lastSpan, "还按着：这一回没完，不记")
        for step in 1...5 {
            _ = table.apply(finger: 0, x: UInt16(500 - 30 * step), y: 300, phase: .moved)
            _ = table.apply(finger: 1, x: UInt16(600 + 30 * step), y: 300, phase: .moved)
        }
        // 抬起的那一下带着一个离得很远的坐标：不算进这一回的距离。
        _ = table.apply(finger: 1, x: 1900, y: 0, phase: .ended)
        XCTAssertEqual(table.tally.lastSpan, .init(from: 100, to: 400))
        XCTAssertEqual(table.tally.spanChanged, 1, "张开过一回")
        _ = table.apply(finger: 0, x: 350, y: 300, phase: .ended)

        // 捏合：斜着从相距 500 个像素（300、400 的斜边）到 50 个。
        _ = table.apply(finger: 0, x: 100, y: 100, phase: .began)
        _ = table.apply(finger: 1, x: 400, y: 500, phase: .began)
        _ = table.apply(finger: 1, x: 130, y: 140, phase: .moved)
        _ = table.apply(finger: 0, x: 100, y: 100, phase: .cancelled)
        XCTAssertEqual(table.tally.lastSpan, .init(from: 500, to: 50))
        XCTAssertEqual(table.tally.spanChanged, 2, "捏合也算")
        _ = table.apply(finger: 1, x: 130, y: 140, phase: .ended)

        // 双指一起拖：两指各走了 600 个像素，相距一直是 200。
        _ = table.apply(finger: 0, x: 100, y: 100, phase: .began)
        _ = table.apply(finger: 1, x: 300, y: 100, phase: .began)
        for step in 1...6 {
            _ = table.apply(finger: 0, x: UInt16(100 + 100 * step), y: 100, phase: .moved)
            _ = table.apply(finger: 1, x: UInt16(300 + 100 * step), y: 100, phase: .moved)
        }
        _ = table.apply(finger: 0, x: 700, y: 100, phase: .ended)
        XCTAssertEqual(table.tally.lastSpan, .init(from: 200, to: 200))
        XCTAssertEqual(table.tally.spanChanged, 2, "一起拖：远近没变，不算")
        _ = table.apply(finger: 1, x: 900, y: 100, phase: .ended)
        XCTAssertEqual(table.tally.together, 3)
    }

    /// 「远近变了」的那条线：差出起头距离的两成、且至少 8 个像素才算。正好在线上算，差一个像素不算；起头
    /// 两指叠在一处（距离 0）时只看那 8 个像素。
    func testASpanCountsAsChangedOnlyBeyondAFifthAndAFewPixels() {
        typealias Span = TouchContactTable.Span
        XCTAssertEqual(TouchContactTable.spanSlack, 8)
        XCTAssertTrue(Span(from: 100, to: 120).changed, "两成整")
        XCTAssertFalse(Span(from: 100, to: 119).changed)
        XCTAssertTrue(Span(from: 100, to: 80).changed, "往小里也一样")
        XCTAssertFalse(Span(from: 100, to: 81).changed)
        XCTAssertFalse(Span(from: 20, to: 27).changed, "两成是 4 个像素，可不到 8 个：当作抖动")
        XCTAssertTrue(Span(from: 20, to: 28).changed)
        XCTAssertTrue(Span(from: 20, to: 12).changed)
        XCTAssertFalse(Span(from: 0, to: 7).changed, "起头叠在一处")
        XCTAssertTrue(Span(from: 0, to: 8).changed)
        XCTAssertFalse(Span(from: 0, to: 0).changed)
        XCTAssertFalse(Span(from: 1000, to: 1199).changed)
        XCTAssertTrue(Span(from: 1000, to: 1200).changed)

        // 表里走一遍线上的那一格：两指从叠在一处张开到相距 8 个像素。
        var table = TouchContactTable()
        _ = table.apply(finger: 0, x: 50, y: 50, phase: .began)
        _ = table.apply(finger: 1, x: 50, y: 50, phase: .began)
        _ = table.apply(finger: 1, x: 58, y: 50, phase: .moved)
        table.reset()
        XCTAssertEqual(table.tally.lastSpan, .init(from: 0, to: 8))
        XCTAssertEqual(table.tally.spanChanged, 1)
        table.reset()
        XCTAssertEqual(table.tally.spanChanged, 1, "已经完了的那一回不重复记")
        XCTAssertEqual(table.takeTally().lastSpan, .init(from: 0, to: 8))
        XCTAssertNil(table.tally.lastSpan, "取走之后从头再记")
    }

    /// 报告里每根手指「第几个触点」后面那个字节只有「按没按」一位：按着是 1，抬起的、没按过的槽是 0。
    func testTheTableEncodesWhetherEachFingerIsDownInItsFlagByte() {
        var table = TouchContactTable()
        func apply(_ finger: Int, _ phase: TouchEvent.Phase) -> [UInt8] {
            let update = table.apply(finger: finger, x: 9, y: 9, phase: phase)
            return update.map { [$0.report[1], $0.report[7]] } ?? []
        }
        XCTAssertEqual(
            [apply(0, .began), apply(1, .began), apply(0, .ended), apply(1, .ended)],
            [[1, 0], [1, 1], [0, 1], [0, 0]])
    }

    /// 事件通道发出去的每一份报告都带着两根手指此刻的状态。两指同时按着时喊停，那一回两指的远近也进了
    /// 喊停那条路读的那本账（`touchTallies`）。
    func testTheEventChannelSendsBothFingersInEveryReportAndTalliesTheSpanWhenClosed() async throws {
        let transport = ScriptedTransport()
        let box = EventBox()
        await box.attach(transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))

        func touch(_ phase: TouchEvent.Phase, _ finger: Int, x: Double) async {
            await box.sendTouch(
                TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: 0.5), pointerID: finger),
                uuid: CarPlayHID.touchUUID, width: 200, height: 100)
        }
        await touch(.began, 0, x: 0.5)
        await touch(.began, 1, x: 0.75)
        await touch(.moved, 1, x: 1)
        let allSent = await eventually { transport.sent.count == 3 }
        XCTAssertTrue(allSent, "只发出了 \(transport.sent.count)/3 帧")
        let reports = try decrypt(transport).map { message -> [UInt8] in
            guard case .dict(let fields) = try command(in: message),
                case .data(let report)? = fields["hidReport"]
            else { return [] }
            return [UInt8](report)
        }
        XCTAssertEqual(
            reports,
            [
                [0, 1, 100, 0, 50, 0, 1, 0, 0, 0, 0, 0],
                [0, 1, 100, 0, 50, 0, 1, 1, 150, 0, 50, 0],
                [0, 1, 100, 0, 50, 0, 1, 1, 200, 0, 50, 0],
            ], "按着的那一根是 1，还没按下的那一根是 0")

        XCTAssertNil(box.touchTallies.current.lastSpan, "两指还按着：这一回没完")
        await box.close()
        XCTAssertEqual(box.touchTallies.current.lastSpan, .init(from: 50, to: 100))
        XCTAssertEqual(box.touchTallies.current.spanChanged, 1)
        XCTAssertEqual(box.touchTallies.current.together, 1)
    }

    // MARK: - 坐标换算

    /// 像素 → 归一化 → HID 坐标，每一个像素都要原样回来：
    /// 宿做除法、这里做乘法，浮点误差不能让落点偏一个像素。
    func testEveryPixelSurvivesNormalizationRoundTrip() {
        for extent in [1904, 672, 1908, 1920, 1080, 1440, 800, 720, 480] {
            var wrong: [Int] = []
            for pixel in 0...extent
            where Int(CarPlayHID.coordinate(Double(pixel) / Double(extent), extent: extent)) != pixel {
                wrong.append(pixel)
            }
            XCTAssertEqual(wrong, [], "画面边长 \(extent)：这些像素换算回来不是原值")
        }
    }

    func testCoordinateRoundsToNearestAndStaysOnScreen() {
        XCTAssertEqual(CarPlayHID.coordinate(0.2504, extent: 1000), 250)
        XCTAssertEqual(CarPlayHID.coordinate(0.2506, extent: 1000), 251, "取最近的整数，不截尾")
        XCTAssertEqual(CarPlayHID.coordinate(0, extent: 1904), 0)
        XCTAssertEqual(CarPlayHID.coordinate(1, extent: 1904), 1904)
        XCTAssertEqual(CarPlayHID.coordinate(-0.5, extent: 1904), 0, "画面外贴到边缘")
        XCTAssertEqual(CarPlayHID.coordinate(7, extent: 1904), 1904)
        XCTAssertEqual(CarPlayHID.coordinate(.nan, extent: 1904), 1904, "非数不能让进程崩溃")
        XCTAssertEqual(CarPlayHID.coordinate(.infinity, extent: 1904), 1904)
        XCTAssertEqual(CarPlayHID.coordinate(-.infinity, extent: 1904), 0)
    }

    // MARK: - 链路卡顿时的合并

    private func touch(
        _ phase: TouchEvent.Phase, x: Double, slot: Int = 0, via box: EventBox
    ) async {
        await box.sendTouch(
            TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: 0.5), pointerID: slot),
            uuid: "touch", width: 1000, height: 1000)
    }

    /// 解密这条连接上开场之后的帧，返回每条消息的明文。（开场那一帧也得先过一遍解密：密钥流是连着的。）
    private func decrypt(_ transport: ScriptedTransport) throws -> [Data] {
        let receiver = HAPSecureSession(sendKey: key, recvKey: key)
        _ = try receiver.pushInbound(try XCTUnwrap(transport.opening))
        return try transport.sent.flatMap { try receiver.pushInbound($0) }
    }

    /// 触控报告在 bplist 里原样存放，可直接按字节查找。
    private func slotZeroReport(x: UInt16, down: Bool) -> Data {
        Data([0, down ? 1 : 0, UInt8(x & 0xFF), UInt8(x >> 8), 0xF4, 0x01, 1, 0, 0, 0, 0, 0])
    }

    /// 链路卡住期间的 50 次滑动只留最新一次；按下与抬起一条不丢；线上 CSeq 连续。
    func testStalledLinkKeepsOnlyLatestMove() async throws {
        let transport = ScriptedTransport(stalled: true)
        let box = EventBox()
        await box.attach(
            transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))

        await touch(.began, x: 0.100, via: box)
        let inFlight = await eventually { transport.attempts == 1 }
        XCTAssertTrue(inFlight, "按下应已交给传输（卡在发送中）")

        for step in 1...50 { await touch(.moved, x: 0.100 + Double(step) * 0.010, via: box) }
        await touch(.ended, x: 0.600, via: box)
        let pending = await box.pendingCount
        XCTAssertEqual(pending, 2, "积压的 50 次滑动应合并成 1 条，外加抬起")

        transport.release()
        let drained = await eventually { transport.sent.count == 3 }
        XCTAssertTrue(drained, "应恰好发出 3 帧，实际 \(transport.sent.count)")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.sent.count, 3)

        let messages = try decrypt(transport)
        XCTAssertNotNil(messages[0].range(of: slotZeroReport(x: 100, down: true)), "第 1 帧 = 按下")
        XCTAssertNotNil(messages[1].range(of: slotZeroReport(x: 600, down: true)), "第 2 帧 = 最新位置")
        XCTAssertNotNil(messages[2].range(of: slotZeroReport(x: 600, down: false)), "第 3 帧 = 抬起")
        for (index, message) in messages.enumerated() {
            let text = String(decoding: message, as: UTF8.self)
            XCTAssertTrue(text.contains("CSeq: \(index + 2)\r\n"), "合并不应让 CSeq 跳号（开场那一条是 1 号）")
        }
        await box.close()
    }

    /// 喊停期间按下的手指不算数：下一次启动之后、通道还没建好时按下的另一根手指，报告里只有它自己按着。
    func testATouchWhileClosedIsNotCarriedIntoTheNextStart() async throws {
        let box = EventBox()
        await box.close()
        await touch(.began, x: 0.3, slot: 0, via: box)
        await box.open()
        await touch(.began, x: 0.5, slot: 1, via: box)
        let transport = ScriptedTransport()
        await box.attach(transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        let delivered = await eventually { transport.sent.count == 1 }
        XCTAssertTrue(delivered, "通道建好前排队的那一份应当发出")
        let message = try XCTUnwrap(try decrypt(transport).first)
        // 每个槽位 6 字节：[槽位, 按下, x 低, x 高, y 低, y 高]；坐标 500 = 0x01F4。
        let onlySecondFinger = Data([0, 0, 0, 0, 0, 0, 1, 1, 0xF4, 0x01, 0xF4, 0x01])
        XCTAssertNotNil(message.range(of: onlySecondFinger), "第一指是喊停期间按的，不该算按着")
        await box.close()
    }

    /// 合并绝不跨越按下/抬起：第二根手指落下前后的滑动是两段，各留各的最新。
    func testCoalescingNeverCrossesTransitions() async {
        let transport = ScriptedTransport(stalled: true)
        let box = EventBox()
        await box.attach(
            transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        await touch(.began, x: 0.1, via: box)
        let inFlight = await eventually { transport.attempts == 1 }
        XCTAssertTrue(inFlight)

        await touch(.moved, x: 0.2, via: box)  // 单指滑动段
        await touch(.moved, x: 0.3, via: box)
        await touch(.began, x: 0.8, slot: 1, via: box)  // 跳变
        await touch(.moved, x: 0.4, via: box)  // 双指滑动段
        await touch(.moved, x: 0.7, slot: 1, via: box)
        await touch(.moved, x: 0.5, via: box)
        await touch(.ended, x: 0.7, slot: 1, via: box)  // 跳变
        await touch(.moved, x: 0.6, via: box)  // 又回到单指滑动段
        let pending = await box.pendingCount
        XCTAssertEqual(pending, 5, "单指段 1 + 第二指按下 + 双指段 1 + 第二指抬起 + 单指段 1")

        transport.release()
        let drained = await eventually { transport.sent.count == 6 }
        XCTAssertTrue(drained, "应发出 6 帧，实际 \(transport.sent.count)")
        await box.close()
    }

    /// 幂等请求（要关键帧）排队期间不重复；状态类命令（昼夜）只留最新。
    func testIdempotentAndStateCommandsCoalesce() async throws {
        let transport = ScriptedTransport(stalled: true)
        let box = EventBox()
        await box.attach(
            transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        await send(0, via: box)
        let inFlight = await eventually { transport.attempts == 1 }
        XCTAssertTrue(inFlight)

        for _ in 0..<10 {
            await box.sendCommand(
                .dict(["type": .string("forceKeyFrame")]), coalescing: .unique("forceKeyFrame"))
        }
        for night in [true, false, true] {
            await box.sendCommand(
                .dict(["type": .string("setNightMode"), "nightMode": .bool(night)]),
                coalescing: .replaceLast("setNightMode"))
        }
        let pending = await box.pendingCount
        XCTAssertEqual(pending, 2, "10 次关键帧请求合成 1 条，3 次昼夜切换只留最后 1 条")

        transport.release()
        let drained = await eventually { transport.sent.count == 3 }
        XCTAssertTrue(drained)
        await box.close()
    }

    /// 链路畅通时不合并：每次滑动都如实送达（合并只发生在发送被阻塞、命令排队的时候）。
    func testHealthyLinkDeliversEveryMove() async {
        let transport = ScriptedTransport()
        let box = EventBox()
        await box.attach(
            transport: transport, cipher: HAPSecureSession(sendKey: key, recvKey: key))
        await touch(.began, x: 0.1, via: box)
        for step in 1...20 {
            await touch(.moved, x: 0.1 + Double(step) * 0.01, via: box)
            let sent = await eventually { transport.sent.count == step + 1 }
            XCTAssertTrue(sent, "第 \(step) 次滑动应立即送出")
        }
        await box.close()
    }
}
