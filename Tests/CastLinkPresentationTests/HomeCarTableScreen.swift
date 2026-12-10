import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation

/// 首页那张车机表的界面替身，和真的界面一个做法：订着控制器那条快照流，每到一份就照它更新记着的先后、画一遍
/// 表。蓝牙那一头此刻说的两样（办到哪一步 / 听到没有、手机的蓝牙能不能用）有两种来法：用例直接给
/// （`bluetoothSays`、`bluetoothIs`）；或者订着连接器往外报的那两条流（`follow`），真的界面就是这样接的。
///
/// 画出来的一张表是一组一行的字（`table`）：名字｜那一句｜绿点还是灰｜小图标（点亮的带「亮」）｜按钮（点不了的带
/// 「（灰）」）｜下面那一句。没允许这个 App 用蓝牙时表下面带箭头的那一行另占一行。
final class HomeCarTableScreen: @unchecked Sendable {
    private let lock = NSLock()
    private let presentation = CastPresentation(copy: .chineseSimplified)
    private let receiverProtocol: SinkID
    private var order = CarTableOrder()
    private var connection: BluetoothCarConnection? = BluetoothCarConnection.none
    private var heardName: String?
    private var bluetooth: BluetoothAvailability? = .usable
    private var snapshot: CastSnapshot?
    private var lines: [String] = []
    private var snapshots = 0
    private var observer: (@Sendable (CastSnapshot) -> Void)?
    private var tasks: [Task<Void, Never>] = []

    init(_ snapshots: AsyncStream<CastSnapshot>, receiverProtocol: SinkID) {
        self.receiverProtocol = receiverProtocol
        let task = Task { [weak self] in
            for await snapshot in snapshots { self?.draw(snapshot) }
        }
        lock.withLock { tasks.append(task) }
    }

    /// 蓝牙那一头的两样从这台连接器往外报的流里来。
    func follow(_ connector: BluetoothCarConnector) {
        let (connections, availabilities) = (connector.connections(), connector.availabilities())
        let following = [
            Task { [weak self] in
                for await connection in connections { self?.bluetoothSays(connection) }
            },
            Task { [weak self] in
                for await availability in availabilities { self?.bluetoothIs(availability) }
            },
        ]
        lock.withLock { tasks += following }
    }

    /// 每到一份快照顺带说给这一处（听车机的那一圈要知道此刻有没有在投；快照那条流只有界面这一个订的）。
    func whenASnapshotArrives(_ tell: @escaping @Sendable (CastSnapshot) -> Void) {
        lock.withLock { observer = tell }
    }

    private func draw(_ snapshot: CastSnapshot) {
        let tell = lock.withLock { () -> (@Sendable (CastSnapshot) -> Void)? in
            self.snapshot = snapshot
            snapshots += 1
            redraw()
            return observer
        }
        tell?(snapshot)
    }

    /// 蓝牙那一头此刻说的换了：照最近到的那一份快照再画一遍（真的界面也是两头有变化都画）。听到的那一台的名字
    /// 照真的界面那样记：听到了、带着名字的记下，不听了 / 没听到的清掉。
    func bluetoothSays(_ connection: BluetoothCarConnection) {
        lock.withLock {
            if case .heard(let name) = connection, let name, !name.isEmpty { heardName = name }
            switch connection {
            case .none, .notHeard: heardName = nil
            case .heard, .working, .failed: break
            }
            self.connection = connection
            redraw()
        }
    }

    /// 手机的蓝牙能不能用换了（关了、没允许 App 用、又打开了；还没问过许可为 nil）。
    func bluetoothIs(_ availability: BluetoothAvailability?) {
        lock.withLock {
            bluetooth = availability
            redraw()
        }
    }

    private func redraw() {
        guard let snapshot else { return }
        order = CastPresentation.carTableOrder(
            order, for: snapshot, connection: connection, bluetooth: bluetooth)
        let home = presentation.castHome(
            snapshot, receiverProtocol: receiverProtocol, savedWiFi: nil,
            now: Date(timeIntervalSince1970: 1_800_000_000))
        let cars = presentation.carsAtHome(
            connection, name: heardName, home: home, snapshot: snapshot, bluetooth: bluetooth, order: order)
        lines = (cars.table ?? []).map(Self.line)
        if case .below(let sentence)? = cars.bluetoothPermission {
            lines.append("表下面｜\(sentence)｜带箭头")
        }
    }

    private static func line(_ group: CarTableGroup) -> String {
        let (title, subtitle, button, canAct, footer): (String, String, String, Bool, String?)
        switch group.body {
        case .row(let row):
            let name: String
            switch row.action {
            case .start: name = "开始投屏"
            case .stop: name = "停止投屏"
            case .retry: name = "重试"
            default: name = "别的按钮"
            }
            (title, subtitle, button, canAct, footer) = (row.title, row.subtitle, name, row.canAct, nil)
        case .card(let card):
            let name: String
            switch card.action {
            case .start, .joinAndCast: name = "开始投屏"
            case .stop: name = "停止投屏"
            case .retry, .retryJoin: name = "重试"
            }
            (title, subtitle, button, canAct, footer) = (
                card.title, card.subtitle, name, card.canAct, card.footer
            )
        }
        let icons = group.links.map { link in
            (link == .wifi ? "Wi‑Fi" : "蓝牙") + (group.inUse == link ? "亮" : "")
        }.joined(separator: "+")
        return [
            title, subtitle, group.found ? "绿点" : "灰", icons.isEmpty ? "无图标" : icons,
            button + (canAct ? "" : "（灰）"), footer ?? "",
        ].joined(separator: "｜")
    }

    /// 最近画的那一张是照哪一份快照、蓝牙那一头的哪两样画的。
    var drawnFrom: CastSnapshot? { lock.withLock { snapshot } }
    var drawnConnection: BluetoothCarConnection? { lock.withLock { connection } }
    var drawnAvailability: BluetoothAvailability? { lock.withLock { bluetooth } }
    /// 最近画的那一张：一行一组，自上而下。
    var table: [String] { lock.withLock { lines } }
    /// 到过界面的快照有多少份。
    var snapshotsReceived: Int { lock.withLock { snapshots } }

    func close() {
        lock.withLock { tasks }.forEach { $0.cancel() }
    }
}
