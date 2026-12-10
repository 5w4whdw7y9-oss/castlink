import CastLinkCore
import CastLinkPorts
import Foundation

/// 某一台接收端的「屏幕 DPI」：用户给这一台配的（没配过是「自动」），和它上次出画面时的像素——展示层拿
/// 像素去问 `InterfaceSizing` 这块屏「自动」是多少、能填多少。
public struct ReceiverInterfaceSize: Sendable, Equatable {
    /// 这一台配的；nil 是「自动」。
    public var choice: InterfaceSizeChoice?
    /// 这一台上次出画面时谈成的像素；没投过为 nil。
    public var pixelWidth: Int?
    public var pixelHeight: Int?

    public init(choice: InterfaceSizeChoice? = nil, pixelWidth: Int? = nil, pixelHeight: Int? = nil) {
        self.choice = choice
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    /// 快照里（`CastSnapshot.interfaceSizes`）查这一台用的键：协议加稳定身份。没有稳定身份的（车机浏览器的
    /// 接收页、手填的地址）同一种协议共用一份。
    ///
    /// 「扫描整个网段」找到的车机（`DiscoveredPeer.Origin.probed`）另给一把键：它没有身份、认不出是哪一台，落进
    /// 「协议 + 空身份」那一份共用的里，就是拿别的车机存的热点、屏幕 DPI 去用，在它身上改的又会串给
    /// 下一台。这把键下面什么都不存（`isKept(key:)`，各份存储写之前都看），所以查什么都是「没配过」——界面上
    /// 对它说的也是「按车机保存的设置对其不生效」。
    public static func key(for peer: DiscoveredPeer) -> String {
        key(sinkID: peer.sinkID.raw, identity: isKept(peer) ? peer.identity : scannedIdentity)
    }

    /// 按接收端记的那几份（车机热点、屏幕 DPI 和像素、有没有麦克风、自动连接按着
    /// 不连）认不认这一台。只有「扫描整个网段」找到的不认；别的没有稳定身份的照旧同一种协议共用一份。
    public static func isKept(_ peer: DiscoveredPeer) -> Bool { peer.origin != .probed }

    /// 这把键下面存不存东西：`key(for:)` 给扫描到的车机的那一把不存。
    public static func isKept(key: String) -> Bool { !key.hasSuffix("|" + scannedIdentity) }

    /// 扫描到的车机的键里占着「身份」位置的那一段。不是谁的身份。
    static let scannedIdentity = "(scanned)"

    public static func key(sinkID: String, identity: String?) -> String {
        "\(sinkID)|\(identity ?? "")"
    }
}

/// 每台接收端的「屏幕 DPI」存在这里（JSON 进键值存储）。最近动过的排前面，最多留 `maxEntries` 台。
struct InterfaceSizeStore: Sendable {
    static let key = "castlink.interfaceSizes"
    static let maxEntries = RememberedCars.limit

    private let store: any KeyValueStore

    init(store: any KeyValueStore) {
        self.store = store
    }

    /// 存进去的样子。
    private struct Entry: Codable, Equatable {
        let receiver: String
        var choice: InterfaceSizeChoice?
        var pixelWidth: Int?
        var pixelHeight: Int?

        var isEmpty: Bool { choice == nil && pixelWidth == nil && pixelHeight == nil }
        var value: ReceiverInterfaceSize {
            ReceiverInterfaceSize(choice: choice, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        }
    }

    /// 全部记着的，按 `ReceiverInterfaceSize.key` 查。
    func all() -> [String: ReceiverInterfaceSize] {
        Dictionary(entries().map { ($0.receiver, $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    /// 名下记着东西的那几台的键，最近动过的在前。
    func receivers() -> [String] {
        entries().map(\.receiver)
    }

    func contains(_ key: String) -> Bool {
        entries().contains { $0.receiver == key }
    }

    func remove(for key: String) {
        var all = entries()
        let before = all.count
        all.removeAll { $0.receiver == key }
        if all.count != before {
            store.set(all.isEmpty ? nil : try? JSONEncoder().encode(all), forKey: Self.key)
        }
    }

    /// 这一台配的；没配过（「自动」）为 nil。
    func choice(for peer: DiscoveredPeer) -> InterfaceSizeChoice? {
        let key = ReceiverInterfaceSize.key(for: peer)
        return entries().first { $0.receiver == key }?.choice
    }

    /// 这一台上次出画面时的像素（或者它最近一次说要的像素）；没有为 nil。
    func pixels(of peer: DiscoveredPeer) -> (width: Int, height: Int)? {
        let key = ReceiverInterfaceSize.key(for: peer)
        guard let entry = entries().first(where: { $0.receiver == key }), let width = entry.pixelWidth,
            let height = entry.pixelHeight
        else { return nil }
        return (width, height)
    }

    /// 记下这一台配的；nil 是改回「自动」。返回有没有变。
    @discardableResult
    func setChoice(_ choice: InterfaceSizeChoice?, for peer: DiscoveredPeer) -> Bool {
        update(ReceiverInterfaceSize.key(for: peer)) { $0.choice = choice }
    }

    /// 记下这一台出画面时的像素。返回有没有变。
    @discardableResult
    func rememberPixels(width: Int, height: Int, of peer: DiscoveredPeer) -> Bool {
        update(ReceiverInterfaceSize.key(for: peer)) {
            $0.pixelWidth = width
            $0.pixelHeight = height
        }
    }

    private func update(_ key: String, _ change: (inout Entry) -> Void) -> Bool {
        guard ReceiverInterfaceSize.isKept(key: key) else { return false }
        var all = entries()
        let index = all.firstIndex { $0.receiver == key }
        var entry = index.map { all[$0] } ?? Entry(receiver: key)
        let before = entry
        change(&entry)
        guard entry != before else { return false }
        if let index { all.remove(at: index) }
        if !entry.isEmpty { all.insert(entry, at: 0) }
        store.set(try? JSONEncoder().encode(Array(all.prefix(Self.maxEntries))), forKey: Self.key)
        return true
    }

    /// 读不出来（没存过、存档损坏）就当没有。
    private func entries() -> [Entry] {
        guard let stored = store.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: stored)) ?? []
    }
}

/// 启动内容源之前（中途换格式之前也一样），按这一次要的像素和这台接收端配的「屏幕 DPI」现算该报多少毫米，交给内容源
/// （`ProjectionSource.useDisplay`），并记一笔。包在最里面：平常的次序、先起、先起没接上之后新起的那一个，启动都经过它。
struct SizedSource: ProjectionSource {
    let inner: any ProjectionSource
    /// 这一次投屏用的选择：这台接收端配的；没配过（「自动」）为 nil。
    let choice: InterfaceSizeChoice?
    /// 控制器给这一次投屏的编号（和 `cast.start` 里的 `n` 是同一个）。
    let number: Int
    let notes: (any DiagnosticNotes)?
    /// 设置里「圆角」开关（`CastSettings.cornerMasks`，默认 false）。
    var cornerMasks: Bool = false
    /// 算法。平时就是 `InterfaceSizing.resolve`；用例换一个，好看到算法给了高度、画布时这一层怎么交、怎么记
    /// （实测的表出来之前真算法不出这两样）。
    var resolve: @Sendable (InterfaceSizeChoice?, _ width: Int, _ height: Int) -> InterfaceSizeResolution = {
        InterfaceSizing.resolve($0, width: $1, height: $2)
    }

    var id: SourceID { inner.id }
    var capabilities: SourceCapabilities { inner.capabilities }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let resolution = resolve(choice, prefer.width, prefer.height)
        note(resolution, for: prefer)
        inner.useDisplay(display(resolution))
        return try await inner.start(prefer: prefer, env: env)
    }

    /// 中途换格式也是「知道了新像素」的一刻：先按新像素把毫米算好交给里面那个源，再让它换——它换得了的话，
    /// 报给手机的就是新像素对应的毫米，不是旧像素算的那个（不然画布和像素又对不上了）。换成了记一笔。
    /// 换不了的（车载界面现在就换不了；控制器会按新格式重新开始，那时 `start` 再交一次）不记。
    func reformat(to format: NegotiatedFormat) async -> Bool {
        let resolution = resolve(choice, format.width, format.height)
        inner.useDisplay(display(resolution))
        let followed = await inner.reformat(to: format)
        if followed { note(resolution, for: format) }
        return followed
    }

    private func display(_ resolution: InterfaceSizeResolution) -> SourceDisplay {
        SourceDisplay(
            physicalWidthMM: resolution.physicalWidthMM, physicalHeightMM: resolution.physicalHeightMM,
            cornerMasks: cornerMasks)
    }

    /// 只有车载界面那一类（画面是手机画的，「启动之后画面才来」）才有界面大小这回事：别的源不记这一笔。
    private func note(_ resolution: InterfaceSizeResolution, for format: NegotiatedFormat) {
        guard inner.capabilities.firstPictureComesLater else { return }
        var fields: [DiagnosticNote.Field] = [
            .init("n", "\(number)"), .init("pixels", "\(format.width)x\(format.height)"),
            .init("choice", Self.describe(choice)),
        ]
        // 配的是每英寸像素数：配的那个数写在 `dpi`，`mm` 是按这一次的像素折出来的。这块屏上用不上（折出来的
        // 毫米手机不认）时改写在 `rejectedDpi`，`mm` 是按「自动」报的。
        if let rejected = resolution.rejectedDotsPerInch {
            fields.append(.init("rejectedDpi", Self.trimmed(rejected)))
        } else if case .dotsPerInch(let density)? = choice {
            fields.append(.init("dpi", Self.trimmed(density)))
        }
        fields.append(.init("mm", Self.trimmed(resolution.physicalWidthMM)))
        if let tall = resolution.physicalHeightMM { fields.append(.init("mmHigh", Self.trimmed(tall))) }
        // 直接填的毫米没用上（不在手机认的范围里）：填的数写在这里，`mm` 是替它报的。
        if let rejected = resolution.rejectedPhysicalWidthMM {
            fields.append(.init("rejected", Self.trimmed(rejected)))
        }
        fields.append(
            .init(
                "canvas",
                resolution.canvasWidth.flatMap { width in
                    resolution.canvasHeight.map { "\(width)x\($0)" }
                } ?? "unknown"))
        fields.append(
            .init(
                "scale",
                resolution.scale(toPixelWidth: format.width).map { String(format: "%.3f", $0) }
                    ?? "unknown"))
        if cornerMasks { fields.append(.init("cornerMasks", "1")) }
        notes?.record(DiagnosticNote(topic: "cast.interface.size", fields: fields))
    }

    private static func describe(_ choice: InterfaceSizeChoice?) -> String {
        switch choice {
        case nil: return "default"
        case .physicalWidth?: return "custom"
        case .dotsPerInch?: return "dpi"
        }
    }

    /// 毫米写成最短的样子：200 不写成 200.0，241.2 照写。不是数的、大得装不进整数的也照写（被拒的值
    /// 什么样的都可能有）。
    private static func trimmed(_ millimeters: Double) -> String {
        guard millimeters.isFinite, abs(millimeters) < 1e15, millimeters == millimeters.rounded() else {
            return String(millimeters)
        }
        return String(Int(millimeters))
    }

    func inject(_ event: InputEvent) async { await inner.inject(event) }
    func stop() async { await inner.stop() }
    func endingBeforeFirstPicture() async -> ContentSourceEnding? { await inner.endingBeforeFirstPicture() }
    func endingAfterPicture() async -> ContentSourceInterruption? { await inner.endingAfterPicture() }
    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        inner.observeActivity(onChange)
    }
    func useDisplay(_ display: SourceDisplay) { inner.useDisplay(display) }
    func microphoneRequests() -> AsyncStream<MicrophoneRequest?> { inner.microphoneRequests() }
    func deliverMicrophoneAudio(_ audio: MicrophoneAudio) { inner.deliverMicrophoneAudio(audio) }
    func setSinkSuspended(_ suspended: Bool) async { await inner.setSinkSuspended(suspended) }
    var holdsSinkUntilWiFiReady: Bool { inner.holdsSinkUntilWiFiReady }
    func setVideoBackpressure(_ active: Bool) async { await inner.setVideoBackpressure(active) }
    func setReceiverHoldsAudio(_ held: Bool) async { await inner.setReceiverHoldsAudio(held) }
    func audioReclaims() async -> AsyncStream<Void> { await inner.audioReclaims() }
}
