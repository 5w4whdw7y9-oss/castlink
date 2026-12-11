import CastLinkPorts
import Foundation

/// 「记一笔」端口的仿真实现：按到达的先后收着，给用例核对。
public final class RecordingNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [DiagnosticNote] = []

    public init() {}

    public func record(_ note: DiagnosticNote) {
        lock.withLock { recorded.append(note) }
    }

    /// 到目前为止记下的每一笔。
    public var notes: [DiagnosticNote] { lock.withLock { recorded } }

    /// 某个主题下记的每一笔。
    public func notes(about topic: String) -> [DiagnosticNote] {
        notes.filter { $0.topic == topic }
    }

    /// 依次记过的主题（**不含逐包的流水**）。
    ///
    /// `easyconn.c2p.packet` / `easyconn.packet.hex` 是「车机发来的每一个包」那本流水账，按设计一秒钟能有几十笔；
    /// 把它们算进「这一趟记了哪几笔」里，任何一条核对主题次序的用例都会被它淹没，也没有意义。要看流水用
    /// `packetTopics`。
    public var topics: [String] { notes.map(\.topic).filter { !Self.isPacketTrace($0) } }

    /// 逐包流水记过的主题（`easyconn.c2p.packet` / `easyconn.packet.hex`）。
    public var packetTopics: [String] { notes.map(\.topic).filter(Self.isPacketTrace) }

    static func isPacketTrace(_ topic: String) -> Bool {
        topic == "easyconn.c2p.packet" || topic == "easyconn.packet.hex"
    }

    /// 亿连画面的那两条口，手机读到头了几条：第一条记 `easyconn.mirror.closed`，已经在等（或者车机先说了
    /// 在后台）之后的记 `easyconn.mirror.closed.later`，这里是两种加起来。
    ///
    /// 用例让虚拟车机关口之后拿它等「关掉的几条手机都处理完了」再往下（`VirtualEasyConnCar.goToBackground`
    /// 返回关了几条）。只等到第一笔的话，车机紧接着连回来时另一条的断开可能还没读到：新的控制口先和
    /// 还没断的旧视频口凑成一对，画面接上多算一次、车机少收一个关键帧。
    public var easyConnMirrorEndsNoted: Int {
        notes.filter { $0.topic == "easyconn.mirror.closed" || $0.topic == "easyconn.mirror.closed.later" }
            .count
    }
}
