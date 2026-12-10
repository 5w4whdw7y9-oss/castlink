import CastLinkPorts
import EasyConnProtocol
import Foundation

/// 把亿连「蓝牙建网」的协议内核（`EasyConnBluetooth`：问哪几句、怎么切块、怎么读回答、用哪两个特征）接成平台
/// 那一层认的探测脚本（`BluetoothProbeScript`）。平台那一层只管连上、订通知、送块、收块，不认命令号。
///
/// 默认只问车机的能力（`0x30`）；「请车机建网」（`0x50`）不是只读的，需显式开启才带上。
public enum EasyConnBluetoothProbeScript {
    /// - Parameters:
    ///   - phoneType: 报给车机的手机种类（0 表示让车机等手机热点，1 表示请求车机开热点；按调用方需求传入）。
    ///   - phoneID: 报给车机的手机标识（我们用安装时随机生成的那一个，和 Wi‑Fi 那一路报的是同一个）。
    ///   - requestsBuildNet: 问完能力之后要不要再请车机建网。
    ///   - answered: 车机对「请建网」有了最后的回答（不是「还在办」）时叫一次，带着读出来的是哪一种；车机给了
    ///     热点的，名称和密码在里面——**只经这一个口子往上交，不进 `BluetoothProbeReply`、不进记录**。真要去
    ///     连车机热点的那一方（`BluetoothCarConnector`）才给它；只为了记录的探测不给。
    /// - Returns: 身份那一条放不下一帧（`phoneID` 太长）时是 nil。
    public static func make(
        phoneType: Int, phoneID: String, requestsBuildNet: Bool = false,
        answered: (@Sendable (BluetoothCarNetworkAnswer) -> Void)? = nil
    ) -> BluetoothProbeScript? {
        let steps = EasyConnBluetooth.probe(
            phoneType: phoneType, phoneID: phoneID, requestsBuildNet: requestsBuildNet)
        guard !steps.isEmpty else { return nil }
        // 内容上线的样子要等连上、看到特征是哪种摆法才知道（`channels` 那一下定）；切块和读回答都在那之后，照它来。
        let layout = Layout()
        return BluetoothProbeScript(
            steps: steps.map { step in
                BluetoothProbeScript.Step(
                    name: step.name, waitsBefore: step.waitBefore,
                    chunks: { step.chunks(maximumChunk: $0, coding: layout.coding) },
                    // 车机的回答和问的那一句是同一个命令号。
                    answeredBy: { $0.command == step.name || step.alsoAnsweredBy.contains($0.command) },
                    repliesWithin: step.replyWithin,
                    asksAgainAfter: step.asksAgainAfter, asksAtMost: step.asksAtMost)
            },
            makeReader: { Reader(coding: layout.coding, answered: answered) },
            channels: { listed in
                guard let wiring = wiring(of: listed) else { return nil }
                layout.settle(wiring.coding)
                return channels(for: wiring)
            },
            wholeWithin: EasyConnBluetooth.groupingWithin)
    }

    /// 建网服务下发现的特征按固定优先级选择写/通知通道（`EasyConnBluetooth.wiring`）：
    /// `b364` 单特征（带载荷变换）、`b363` 写 + `b364` 通知（明文）、`b362` 单特征（明文）。
    /// 特征不全时返回 nil，通道当场收场，什么都不写。
    public static let channels:
        @Sendable ([BluetoothServiceListing.Characteristic]) -> BluetoothLinkChannels? = { listed in
            wiring(of: listed).map(channels(for:))
        }

    private static func wiring(of listed: [BluetoothServiceListing.Characteristic]) -> EasyConnBluetooth
        .Wiring?
    {
        EasyConnBluetooth.wiring(
            of: listed.map { .init(uuid: $0.id, notifies: $0.notifies, writes: $0.writable) })
    }

    private static func channels(for wiring: EasyConnBluetooth.Wiring) -> BluetoothLinkChannels {
        switch wiring {
        case .plain(let write, let notify): return BluetoothLinkChannels(writes: write, notifies: notify)
        case .transformed(let both): return BluetoothLinkChannels(writes: both, notifies: both)
        }
    }

    /// 这一次探测连上之后定下的摆法：内容怎么上线。没定之前当明文。
    private final class Layout: @unchecked Sendable {
        private let lock = NSLock()
        private var settled = EasyConnBluetooth.PayloadCoding.plain

        var coding: EasyConnBluetooth.PayloadCoding { lock.withLock { settled } }
        func settle(_ coding: EasyConnBluetooth.PayloadCoding) { lock.withLock { settled = coding } }
    }

    /// 车机对「请建网」的回答读成哪一种；「还在办」不是最后的回答，为 nil。从宽：状态是没见过的数、没写状态，
    /// 只要给了热点的名称就照「去连它」办。
    static func answer(_ reply: EasyConnBluetooth.BuildNet) -> BluetoothCarNetworkAnswer? {
        switch reply.status {
        case .authPending?: return nil
        case .authFailed?: return .refused
        case .usesPhoneAccessPoint?: return .wantsPhoneHotspot
        case .succeeded?, .needsPhoneToJoin?, nil: break
        }
        guard let name = reply.network?.ssid, !name.isEmpty else {
            return reply.status == .succeeded ? .alreadyUp : .incomplete
        }
        // 8 是无线直连：不是能照平常那样加入的热点。
        if reply.network?.mode == 8 { return .notJoinable }
        return .join(BluetoothCarNetwork(name: name, password: reply.network?.password ?? ""))
    }

    private final class Reader: BluetoothProbeReader {
        private var reader: EasyConnBluetooth.ProbeReader
        private let answered: (@Sendable (BluetoothCarNetworkAnswer) -> Void)?

        init(
            coding: EasyConnBluetooth.PayloadCoding,
            answered: (@Sendable (BluetoothCarNetworkAnswer) -> Void)?
        ) {
            reader = EasyConnBluetooth.ProbeReader(coding: coding)
            self.answered = answered
        }

        func received(_ chunk: Data) -> [BluetoothProbeReply] {
            reader.read(chunk).map { reading in
                // 要到了（车机给了要去连的热点，或者说网已经通了）而且这个回答是要交出去用的：这条蓝牙连接留着
                // （`BluetoothProbeReply.keepsLink`）。只为了记录的那一种探测（不交回答）照旧问完就断。
                var granted = false
                if let answered, let reply = reading.buildNet,
                    let answer = EasyConnBluetoothProbeScript.answer(reply)
                {
                    answered(answer)
                    switch answer {
                    case .join, .alreadyUp: granted = true
                    case .wantsPhoneHotspot, .notJoinable, .refused, .incomplete: break
                    }
                }
                let finding = reading.finding
                // 回答要交出去的那一种（首页「蓝牙听到车机」那一组，发布构建里也走）：热点的名称不进记录——
                // `ble.probe` 的 `ssid=` 只在只记录、不往外交的那一种探测（调试构建里预约的）里有。给没给名称、
                // 多长，`fields=` 里那一项的字节数看得出。
                return BluetoothProbeReply(
                    command: finding.command, status: finding.status,
                    fields: finding.fields.map { .init($0.name, bytes: $0.bytes) },
                    networkName: answered == nil ? finding.networkName : nil, malformed: finding.malformed,
                    stops: finding.stops, asksAgain: finding.asksAgain, keepsLink: granted)
            }
        }
    }
}
