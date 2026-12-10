import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation

/// 受用例驱动的亿连车机（仿真里的对端，直连内存网络）。
///
/// 行为照真接收端的实测：
/// - 严格按阶段反连：10922 先后两条（各自握完手）→ 控制 10711 → 视频 10710；
/// - 只对首帧做尺寸检查，不合格的帧丢掉、继续等；从不主动要关键帧；
/// - 控制通道周期性发心跳（真车每秒一个 0x40，这里间隔可调），与拉帧各走各的；
/// - 任何一条通道断了，就把整条会话拆掉。
///
/// 可以反复被邀请，也可以同时处理多次邀请（旧会话还没拆完、新邀请已到）。
///
/// **和真车不一样的一处**：真车一次只做一条会话，手上的会话还连着时来的邀请只应答、不执行
/// （`VirtualEasyConnCar` 开了 `disconnectSettleTime` 是照这个摆的）；这里每个邀请各起一条。平时不碍事——
/// 旧会话的连接一断它当场就拆。邀请要是晚到（晚 30 毫秒就够：那时手机已经停了上一次、开始了下一次），
/// 两个旧邀请各连来一条业务口，会被手机凑成一对、握手等到时限。那是这台假车机造出来的场面，真车上没有。
final class ScriptedEasyConnCar: ScriptedReceiver, @unchecked Sendable {
    struct Session: Sendable {
        /// 走到了第几步：0 收到邀请，1 已应答，2 第一条业务连接握完，3 第二条握完，4 控制握完，5 在拉帧。
        var stage = 0
        var frames = ReceivedFrames()
        /// 被首帧尺寸检查丢掉的帧数。
        var rejectedFirstFrames = 0
        var audioStarts = 0
        var audioPackets: [Data] = []
        /// 会话已经拆掉（任何原因）。
        var ended = false
        /// 这条会话向手机要的屏区尺寸，和手机应答的码流尺寸（协商完才有）。
        var requestedWidth = 0
        var requestedHeight = 0
        var repliedWidth = 0
        var repliedHeight = 0
    }

    private let fabric: InMemoryFabric
    private let invite: TransportEndpoint
    private let phoneHost: String
    private var width: Int
    private var height: Int
    private let lock = NSLock()
    private var listener: (any TransportListener)?
    private var records: [Session] = []
    private var channels: [Int: [any Transport]] = [:]
    private var controls: [Int: any Transport] = [:]
    private var businessLinks: [Int: any Transport] = [:]
    private var pullsHeld = false
    private var beatsHeld = false
    private var holdAfterFrames: Int?
    private var rejectInvites = false
    private var frozen = false
    /// 车机发出去、要等手机应答的那几种包各发了几个、各等到了几个应答（见 `isSettled`）。
    private struct Tally: Equatable {
        var beats = 0
        var pulls = 0
        var business = 0
    }
    private var asked = Tally()
    private var answered = Tally()
    /// 最近一个控制口心跳定下要发的那一刻（见 `lastBeatDecidedAt`）。
    private var lastBeatDecided: UInt64?
    private let heartbeatNanos: UInt64

    /// - Parameter heartbeatNanos: 控制通道心跳的间隔（真车 1 秒；用例里压短）。
    init(
        fabric: InMemoryFabric, invite: String = "car:10930", phoneHost: String = "phone",
        width: Int = 1908, height: Int = 672, heartbeatNanos: UInt64 = 20_000_000
    ) {
        self.fabric = fabric
        self.invite = TransportEndpoint(invite)
        self.phoneHost = phoneHost
        self.width = width
        self.height = height
        self.heartbeatNanos = heartbeatNanos
    }

    func start() throws {
        let listener = try fabric.listen(on: invite)
        lock.withLock { self.listener = listener }
        Task {
            for await transport in listener.connections {
                let index = lock.withLock { () -> Int in
                    records.append(Session())
                    return records.count - 1
                }
                Task { await self.run(index, invite: transport) }
            }
        }
    }

    /// 车机下线：不再接受邀请，现有会话全部拆掉。
    func shutdown() async {
        let (listener, count) = lock.withLock { (self.listener, records.count) }
        await listener?.close()
        for index in 0..<count { await end(index) }
    }

    // MARK: 观测

    var sessions: [Session] { lock.withLock { records } }
    var latest: Session? { lock.withLock { records.last } }
    var sessionCount: Int { lock.withLock { records.count } }
    var latestFrames: ReceivedFrames? { lock.withLock { records.last?.frames } }
    /// 还没拆掉的会话数。
    var liveSessions: Int { lock.withLock { records.filter { !$0.ended }.count } }

    // MARK: 操作

    /// 最新那条会话：车机断电（它那头的连接全部关掉）。
    func powerOff() async {
        let index = lock.withLock { records.count - 1 }
        if index >= 0 { await end(index) }
    }

    /// 卡住不再拉帧（车机界面卡死、解码线程挂住）；`false` 恢复。
    func holdPulls(_ hold: Bool) {
        lock.withLock {
            pullsHeld = hold
            if !hold { holdAfterFrames = nil }
        }
    }

    /// 会话收满 `count` 帧之后不再拉帧；`holdPulls(false)` 恢复。
    ///
    /// 用例要车机「正好拉到第几帧为止」时用这个。`holdPulls(true)` 什么时候生效看调用落在哪：车机收下一帧之后
    /// 马上发下一个拉帧请求，调用要是落在这两步之间（机器忙的时候撞得上），车机就少拉一帧。
    func holdPulls(afterFrames count: Int) {
        lock.withLock { holdAfterFrames = count }
    }

    /// 控制口的心跳停发，拉帧照常（只有控制口没了动静）；`false` 恢复。
    func holdBeats(_ hold: Bool) {
        lock.withLock { beatsHeld = hold }
    }

    /// 整台车机僵住：连接都留着，但不再拉帧、不再发心跳——从手机这头看，和链路变成黑洞一样。
    /// `false` 恢复。
    func freeze(_ frozen: Bool) {
        lock.withLock { self.frozen = frozen }
    }

    /// 发出去的控制口心跳是不是都等到了应答；发出去的拉帧请求是不是都等到了应答。只停了其中一样
    /// （`holdBeats` / `holdPulls`）之后等对应的这一个为 true，那一样在途的就都落地了——另一样还在照常
    /// 往来，`isSettled` 这时只是偶尔为 true，不拿来等。数是整台车机累计的，规矩同 `isSettled`。
    var beatsAreSettled: Bool { lock.withLock { asked.beats == answered.beats } }
    var pullsAreSettled: Bool { lock.withLock { asked.pulls == answered.pulls } }
    /// 手机应答了的控制口心跳个数（握手里的那一个不算）。
    var beatsAnswered: Int { lock.withLock { answered.beats } }
    /// 最近一个控制口心跳是哪一刻定下要发的（开机以来的纳秒数，`DispatchTime`）；一个都没发过是 nil。
    /// 定下之后才真去发，所以手机收到它不会早于这一刻。
    var lastBeatDecidedAt: UInt64? { lock.withLock { lastBeatDecided } }

    /// 车机发出去的控制口心跳、拉帧请求、`sendBusinessHeartbeat` 的业务心跳，是不是每一个都等到了手机的应答。
    ///
    /// 手机对每个包都是先记下「收到了」再应答，所以僵住（`freeze(true)`）之后等到这里为 true，在途的包就都
    /// 落地了——用例拨钟之前等它，不靠真睡一会儿。要不要发是在锁里定的、定了当场记数，僵住之后不会再多出
    /// 没记上的。数是整台车机累计的：只给从头到尾一条会话、会话没被拆过的用例用。
    var isSettled: Bool { lock.withLock { asked == answered } }

    /// 换一套屏参：之后新建的会话按这个尺寸向手机要画面（已经建好的会话不受影响）。
    /// 真车在两套布局之间切换、或者换了一台车机，重连时要的尺寸就和上一次不一样。
    func setScreen(width: Int, height: Int) {
        lock.withLock {
            self.width = width
            self.height = height
        }
    }

    /// 之后的邀请一律拒绝。
    func rejectInvites(_ reject: Bool) {
        lock.withLock { rejectInvites = reject }
    }

    /// 在最新会话的第一条业务连接上发一个业务心跳（0x70000000）。
    func sendBusinessHeartbeat() async {
        let link = lock.withLock { () -> (any Transport)? in
            guard let c2p = businessLinks[records.count - 1] else { return nil }
            asked.business += 1
            return c2p
        }
        guard let c2p = link else { return }
        try? await c2p.send(EasyConnFraming.business(0x7000_0000))
    }

    /// 在最新会话的控制通道上发一条触控（0x20，18 字节）。`type`：1 抬起、2 按下、3 移动。
    func sendTouch(type: Int, x: Int, y: Int, slot: Int = 0) async {
        guard let control = lock.withLock({ controls[records.count - 1] }) else { return }
        var body = Data()
        body += EasyConnFraming.le(UInt32(type), 2)
        body += EasyConnFraming.le(UInt32(truncatingIfNeeded: x), 2)
        body += EasyConnFraming.le(UInt32(truncatingIfNeeded: y), 2)
        body += EasyConnFraming.le(UInt32(slot), 2)
        body += EasyConnFraming.le(0xFFFF, 2)
        body += EasyConnFraming.le(0) + EasyConnFraming.le(0)
        try? await control.send(EasyConnFraming.control(EasyConnTouch.controlCommand, body))
    }

    /// 手指落在画面上的某个位置（`fractionX`、`fractionY` 是画面内 0…1 的比例），按下再抬起。
    ///
    /// 线上的坐标照车机应用的布局算（和真车一样）：应答的码流等比放进屏区、居中得到镜像视图；手指在视图里的
    /// 像素位置再减掉留边偏移，就是车机发出来的数（所以贴着左、上边的那几列是负数）。
    /// 返回视图的像素尺寸（调用方据此定「差一个像素以内」是多少）；会话还没协商完返回 nil。
    @discardableResult
    func tap(fractionX: Double, fractionY: Double, slot: Int = 0) async -> (width: Int, height: Int)? {
        guard let session = latest, session.repliedWidth > 0 else { return nil }
        let view = EasyConnCapture.viewSize(
            requestedWidth: session.requestedWidth, requestedHeight: session.requestedHeight,
            streamWidth: session.repliedWidth, streamHeight: session.repliedHeight)
        let offset = EasyConnCapture.viewOffset(
            requestedWidth: session.requestedWidth, requestedHeight: session.requestedHeight,
            streamWidth: session.repliedWidth, streamHeight: session.repliedHeight)
        let x = min(view.width - 1, Int(fractionX * Double(view.width))) - offset.x
        let y = min(view.height - 1, Int(fractionY * Double(view.height))) - offset.y
        await sendTouch(type: 2, x: x, y: y, slot: slot)
        await sendTouch(type: 1, x: x, y: y, slot: slot)
        return view
    }

    // MARK: 会话

    private func update(_ index: Int, _ change: (inout Session) -> Void) {
        lock.withLock { change(&records[index]) }
    }

    private func adopt(_ index: Int, _ transport: any Transport) {
        lock.withLock { channels[index, default: []].append(transport) }
    }

    /// 拆掉一条会话：它的连接全部关掉。
    private func end(_ index: Int) async {
        let open = lock.withLock { () -> [any Transport] in
            records[index].ended = true
            controls[index] = nil
            businessLinks[index] = nil
            defer { channels[index] = nil }
            return channels[index] ?? []
        }
        for transport in open { await transport.close() }
    }

    private func isEnded(_ index: Int) -> Bool { lock.withLock { records[index].ended } }

    private func connect(_ index: Int, _ port: Int) async -> (any Transport)? {
        guard !isEnded(index),
            let transport = try? await fabric.connect(to: TransportEndpoint("\(phoneHost):\(port)"))
        else { return nil }
        adopt(index, transport)
        return transport
    }

    private func run(_ index: Int, invite: any Transport) async {
        await handshakeAndPull(index, invite: invite)
        await end(index)
    }

    private func handshakeAndPull(_ index: Int, invite: any Transport) async {
        adopt(index, invite)
        let inviteReader = ChannelReader(invite)
        guard let request = try? await inviteReader.nextBusiness(), request.command == 0x7000_0010 else {
            return
        }
        if lock.withLock({ rejectInvites }) {
            try? await invite.send(EasyConnFraming.business(0x7000_0012))
            return
        }
        try? await invite.send(EasyConnFraming.business(0x7000_0011, Data("{}".utf8)))
        await invite.close()
        update(index) { $0.stage = 1 }

        // 第一条业务连接（车 → 手机的请求与事件）。
        guard let c2p = await connect(index, 10922) else { return }
        let c2pReader = ChannelReader(c2p)
        try? await c2p.send(EasyConnFraming.business(0x10000))
        guard let hello = try? await c2pReader.nextBusiness(), hello.command == 0x10001 else { return }
        let info =
            (try? JSONSerialization.data(withJSONObject: ["HUID": "HU-FAULT-1", "HUName": "scripted"]))
            ?? Data()
        try? await c2p.send(EasyConnFraming.business(0x10010, info))
        guard let infoReply = try? await c2pReader.nextBusiness(), infoReply.command == 0x10011 else {
            return
        }
        update(index) { $0.stage = 2 }

        // 第二条业务连接（手机 → 车的下行：声音等）。
        guard let p2c = await connect(index, 10922) else { return }
        let p2cReader = ChannelReader(p2c)
        try? await p2c.send(EasyConnFraming.business(0x20000))
        guard let downlink = try? await p2cReader.nextBusiness(), downlink.command == 0x20001 else { return }
        update(index) { $0.stage = 3 }

        // 控制通道：视频配置协商、心跳、启动。
        guard let ctrl = await connect(index, 10711) else { return }
        let ctrlReader = ChannelReader(ctrl)
        let (width, height) = lock.withLock { (self.width, self.height) }
        try? await ctrl.send(
            EasyConnFraming.control(
                0x10, EasyConnCapture.encode(EasyConnCapture.Config(width: width, height: height))))
        guard let reply = try? await ctrlReader.nextControl(), reply.command == 0x11, reply.body.count >= 8
        else {
            return
        }
        let replied = (
            width: Int(EasyConnFraming.readLE(reply.body, 4, 2)),
            height: Int(EasyConnFraming.readLE(reply.body, 6, 2))
        )
        update(index) {
            ($0.requestedWidth, $0.requestedHeight) = (width, height)
            ($0.repliedWidth, $0.repliedHeight) = (replied.width, replied.height)
        }
        try? await ctrl.send(EasyConnFraming.control(0x40))
        guard let beat = try? await ctrlReader.nextControl(), beat.command == 0x41 else { return }
        try? await ctrl.send(EasyConnFraming.control(0x70))
        guard let started = try? await ctrlReader.nextControl(), started.command == 0x71 else { return }
        lock.withLock {
            controls[index] = ctrl
            businessLinks[index] = c2p
        }
        update(index) { $0.stage = 4 }

        // 视频通道。
        guard let media = await connect(index, 10710) else { return }
        update(index) { $0.stage = 5 }

        // 其余通道在后台读着；哪一条先断，整条会话就拆。
        Task {
            while let packet = try? await p2cReader.nextBusiness() {
                if packet.command == EasyConnAudio.startCommand {
                    self.update(index) { $0.audioStarts += 1 }
                } else if EasyConnAudio.audioType(forDataCommand: packet.command) != nil {
                    self.update(index) { $0.audioPackets.append(packet.body) }
                }
            }
            await self.end(index)
        }
        Task {
            while let packet = try? await c2pReader.nextBusiness() {
                if packet.command == 0x7000_0001 { self.lock.withLock { self.answered.business += 1 } }
            }
            await self.end(index)
        }
        Task {
            while let packet = try? await ctrlReader.nextControl() {
                if packet.command == 0x41 { self.lock.withLock { self.answered.beats += 1 } }
            }
            await self.end(index)
        }
        // 控制通道心跳：与拉帧无关，车机界面卡住时它照样在发。
        let beatInterval = heartbeatNanos
        Task {
            while !self.isEnded(index) {
                try? await Task.sleep(nanoseconds: beatInterval)
                let sends = self.lock.withLock { () -> Bool in
                    if self.frozen || self.beatsHeld { return false }
                    self.asked.beats += 1
                    self.lastBeatDecided = DispatchTime.now().uptimeNanoseconds
                    return true
                }
                guard sends else { continue }
                try? await ctrl.send(EasyConnFraming.control(0x40))
            }
        }

        // 拉帧：要一帧、读一帧；读到空帧就稍等再要。
        let mediaReader = ChannelReader(media)
        var awaitingFirstFrame = true
        while !isEnded(index) {
            let held = lock.withLock { () -> Bool in
                if pullsHeld || frozen { return true }
                if let limit = holdAfterFrames, records[index].frames.count >= limit { return true }
                asked.pulls += 1
                return false
            }
            if held {
                try? await Task.sleep(nanoseconds: 1_000_000)
                continue
            }
            try? await media.send(EasyConnFraming.control(0x72))
            guard let body = await mediaReader.readPulledFrame() else { return }
            lock.withLock { answered.pulls += 1 }
            if body.isEmpty {
                try? await Task.sleep(nanoseconds: 1_000_000)
                continue
            }
            if awaitingFirstFrame {
                guard
                    EasyConnFirstFrameCheck.accepts(
                        firstFrame: body, repliedWidth: replied.width, repliedHeight: replied.height)
                else {
                    update(index) { $0.rejectedFirstFrames += 1 }
                    continue
                }
                awaitingFirstFrame = false
            }
            update(index) { $0.frames.accept(body) }
        }
    }
}
