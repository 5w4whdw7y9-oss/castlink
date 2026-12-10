#if canImport(dnssd)
import CastLinkPorts
import Foundation
import dnssd

// 服务发现端口的真实适配器（Apple 平台），直接用 dnssd，不经过 NWBrowser / NWListener。
// 选 dnssd 的依据是在真机上量到的行为：
// - 浏览结果里只有实例名，地址与 SRV 端口要另做解析；Resolve + GetAddrInfo 不必对服务端口建连接。
// - TXT 变更不会触发浏览回调，带 TXT 的 NWBrowser 也没有及时给出变更；对实例的 TXT 记录挂长期查询才收得到。
// - 同一个实例在每块网卡上各报一次「出现」，要按实例去重；所有网卡上都消失才算消失。
// - 广播可以独立于任何监听套接字。

private enum DNSSDText {
    /// RFC 6763 的 TXT 线格式：`[len]key=value` 连续排列；键按字典序，输出稳定。
    static func encode(_ txt: [String: String]) -> [UInt8] {
        var bytes: [UInt8] = []
        for key in txt.keys.sorted() {
            let entry = Array("\(key)=\(txt[key] ?? "")".utf8)
            guard !entry.isEmpty, entry.count <= 255 else { continue }
            bytes.append(UInt8(entry.count))
            bytes.append(contentsOf: entry)
        }
        return bytes.isEmpty ? [0] : bytes
    }

    static func decode(_ pointer: UnsafeRawPointer?, _ length: Int) -> [String: String] {
        guard let pointer, length > 0 else { return [:] }
        let bytes = [UInt8](UnsafeRawBufferPointer(start: pointer, count: length))
        var result: [String: String] = [:]
        var offset = 0
        while offset < bytes.count {
            let count = Int(bytes[offset])
            offset += 1
            guard count > 0, offset + count <= bytes.count else { break }
            let entry = String(decoding: bytes[offset..<(offset + count)], as: UTF8.self)
            offset += count
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = parts.first, !key.isEmpty, result[String(key)] == nil else { continue }
            result[String(key)] = parts.count > 1 ? String(parts[1]) : ""
        }
        return result
    }

    static func failure(_ code: DNSServiceErrorType) -> ServiceDiscoveryError {
        // -65570 = kDNSServiceErr_PolicyDenied：没有本地网络权限，或 Info.plist 里没声明这个服务类型。
        code == -65570 ? .permissionDenied : .unavailable("dnssd 错误 \(code)")
    }

    static func string(_ pointer: UnsafePointer<CChar>?) -> String? {
        pointer.map { String(cString: $0) }
    }

    static func isLoopback(_ address: String) -> Bool { address.hasPrefix("127.") || address == "::1" }
}

/// dnssd 各个调用里的「哪块网卡」。
private enum DNSSDInterface {
    /// 全部网卡：广播和查询都会上局域网。
    static let any: UInt32 = 0
    /// 只在本机范围内（dns_sd.h 的 `kDNSServiceInterfaceIndexLocalOnly`，`(uint32_t)-1`）：这样注册的服务只有
    /// 本机上的浏览看得到，这样发起的浏览只查本机上注册的记录——都不往网络上发包。
    static let localOnly = UInt32.max

    static func index(localOnly: Bool) -> UInt32 { localOnly ? Self.localOnly : any }
}

/// 浏览某类服务：每个实例解析出地址、端口、TXT 之后才产出 `appeared`。
public struct DNSSDServiceBrowser: ServiceBrowser {
    /// 一次浏览最多同时跟多少个实例。每个实例要长期挂着两个到系统服务的查询（地址、TXT），各占一个描述符；
    /// 同一个网络上有人大量广播假的实例名时，不设上限会把描述符用光。真的车机一个网络上
    /// 也就一两台，64 离得很远。
    public static let defaultMaxInstances = 64

    private let interface: UInt32
    private let maxInstances: Int
    private let notes: (any DiagnosticNotes)?

    /// `localOnly`：只看本机上注册的服务，不往网络上发查询。产品用默认的 false（要找的车机在局域网上）；
    /// 在真机器上跑契约测试时给 true，测试就不往局域网发包。
    /// `maxInstances`：同时跟的实例数上限；到了上限，新冒出来的实例不理（不解析、不上报），已经在跟的照常，
    /// 有实例下线腾出位置之后再冒出来的照收。
    /// `notes`：给了它，一台实例从「听到」到「报出去」的每一步记一笔（见 `BrowseSession.noteStage`）。
    public init(
        localOnly: Bool = false, maxInstances: Int = DNSSDServiceBrowser.defaultMaxInstances,
        notes: (any DiagnosticNotes)? = nil
    ) {
        interface = DNSSDInterface.index(localOnly: localOnly)
        self.maxInstances = max(1, maxInstances)
        self.notes = notes
    }

    public func browse(_ type: ServiceType) -> AsyncThrowingStream<ServiceEvent, any Error> {
        AsyncThrowingStream { continuation in
            let session = BrowseSession(
                type: type, interface: interface, maxInstances: maxInstances, notes: notes,
                continuation: continuation)
            continuation.onTermination = { _ in session.stop() }
            session.start()
        }
    }
}

/// 一次 `browse` 调用的全部状态。可变状态只在 `queue` 上读写，dnssd 的回调也都投递到这条队列。
private final class BrowseSession: @unchecked Sendable {
    /// 只在 `queue` 上读写。
    final class Entry: @unchecked Sendable {
        unowned let session: BrowseSession
        let name: String
        var interfaces = Set<UInt32>()
        var resolveRef: DNSServiceRef?
        var addressRef: DNSServiceRef?
        var txtRef: DNSServiceRef?
        var resolved = false
        var port: UInt16 = 0
        var txt: [String: String] = [:]
        var addresses: [String] = []
        var announced: ServiceInstance?
        var settling = false
        /// 这一次浏览里它是第几个冒出来的名字（从 1 数）。记录里拿它认是哪一台——不记名字。
        let ordinal: Int
        /// 已经记过的那几步（每一步只记头一次）。
        var noted = Set<String>()
        /// 解析要用的类型和域（浏览答复里带的）、查地址要用的主机名（解析出来的）：出错重试时还要用。
        var serviceType = ""
        var domain = ""
        var host: String?
        /// 解析、查地址接连出了几次错（见 `DNSSDRetry`）。
        var resolveRetry = DNSSDRetry()
        var addressRetry = DNSSDRetry()

        init(session: BrowseSession, name: String, ordinal: Int) {
            self.session = session
            self.name = name
            self.ordinal = ordinal
        }
    }

    private let type: ServiceType
    /// 浏览、解析、查地址、盯 TXT 都用同一个范围。
    private let interface: UInt32
    /// 同时跟的实例数上限，见 `DNSSDServiceBrowser.defaultMaxInstances`。
    private let maxInstances: Int
    private let continuation: AsyncThrowingStream<ServiceEvent, any Error>.Continuation
    private let queue = DispatchQueue(label: "castlink.dnssd.browse")
    private var browseRef: DNSServiceRef?
    private var entries: [String: Entry] = [:]
    private var stopped = false
    private let notes: (any DiagnosticNotes)?
    /// 这一次浏览是什么时候开始的（记每一步离它多久）。
    private var startedAt = DispatchTime.now()
    /// 这一次浏览里冒出过几个名字。
    private var heard = 0

    init(
        type: ServiceType, interface: UInt32, maxInstances: Int, notes: (any DiagnosticNotes)?,
        continuation: AsyncThrowingStream<ServiceEvent, any Error>.Continuation
    ) {
        self.type = type
        self.interface = interface
        self.maxInstances = maxInstances
        self.notes = notes
        self.continuation = continuation
    }

    /// 一台实例走到了哪一步，离这一次浏览开始多久（毫秒）。每台每一步只记头一次（下线的每次都记）。
    ///
    /// 从「网络上有了这台车机」到「它进了列表」有四步，哪一步慢以前读不出来（实车上见过：车连上手机热点到
    /// 车机出现在列表里隔了 52 秒）：`heard` 系统的浏览答复里出现了这个名字；`resolved`
    /// 解析出了它的主机名和端口；`addressed` 查到了它的头一个地址；`reported` 报给了上面（之后才进列表）。
    /// `gone` 它下线了。只记第几台和毫秒数，不记名字、主机名、地址。
    private func noteStage(_ stage: String, _ entry: Entry) {
        guard let notes else { return }
        if stage != "gone" {
            guard entry.noted.insert(stage).inserted else { return }
        }
        let after = (DispatchTime.now().uptimeNanoseconds &- startedAt.uptimeNanoseconds) / 1_000_000
        notes.note("dnssd.instance", ["n": "\(entry.ordinal)", "stage": stage, "afterMs": "\(after)"])
    }

    /// 解析或者查地址出了错：`op` 是哪一步，`code` 是系统给的错误号，`retry` 是还试不试。每次都记
    /// （一台实例一步最多 `DNSSDRetry.limit + 1` 笔）。
    private func noteError(_ op: String, code: DNSServiceErrorType, retry: Bool, _ entry: Entry) {
        guard let notes else { return }
        let after = (DispatchTime.now().uptimeNanoseconds &- startedAt.uptimeNanoseconds) / 1_000_000
        notes.note(
            "dnssd.instance",
            [
                "n": "\(entry.ordinal)", "stage": "error", "op": op, "code": "\(code)",
                "retry": retry ? "1" : "0", "afterMs": "\(after)",
            ])
    }

    func start() {
        queue.async { [self] in
            startedAt = DispatchTime.now()
            notes?.note("dnssd.browse", ["state": "started", "type": type.name])
            var created: DNSServiceRef?
            let context = Unmanaged.passUnretained(self).toOpaque()
            let error = DNSServiceBrowse(
                &created, 0, interface, type.name, type.domain, Self.browseReply, context)
            guard error == 0, let created else { return fail(error) }
            browseRef = created
            DNSServiceSetDispatchQueue(created, queue)
        }
    }

    func stop() {
        queue.async { [self] in tearDown() }
    }

    private func tearDown() {
        guard !stopped else { return }
        stopped = true
        entries.values.forEach(release)
        entries = [:]
        if let browseRef { DNSServiceRefDeallocate(browseRef) }
        browseRef = nil
    }

    private func fail(_ code: DNSServiceErrorType) {
        guard !stopped else { return }
        tearDown()
        continuation.finish(throwing: DNSSDText.failure(code))
    }

    private func release(_ entry: Entry) {
        for ref in [entry.resolveRef, entry.addressRef, entry.txtRef] {
            if let ref { DNSServiceRefDeallocate(ref) }
        }
        entry.resolveRef = nil
        entry.addressRef = nil
        entry.txtRef = nil
    }

    private static let browseReply: DNSServiceBrowseReply = {
        _, flags, interface, error, name, type, domain, context in
        guard let context else { return }
        let session = Unmanaged<BrowseSession>.fromOpaque(context).takeUnretainedValue()
        session.browsed(
            added: flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, interface: interface, error: error,
            name: DNSSDText.string(name), type: DNSSDText.string(type), domain: DNSSDText.string(domain))
    }

    private func browsed(
        added: Bool, interface: UInt32, error: DNSServiceErrorType, name: String?, type: String?,
        domain: String?
    ) {
        guard !stopped else { return }
        guard error == 0, let name, let type, let domain else { return fail(error) }
        if added {
            // 到上限了：没在跟的新名字不理，不为它开任何查询。已经在跟的（同一个名字在另一块网卡上又报一次）照常。
            if entries[name] == nil, entries.count >= maxInstances { return }
            let entry: Entry
            if let known = entries[name] {
                entry = known
            } else {
                heard += 1
                entry = Entry(session: self, name: name, ordinal: heard)
            }
            entries[name] = entry
            entry.interfaces.insert(interface)
            entry.serviceType = type
            entry.domain = domain
            noteStage("heard", entry)
            guard !entry.resolved, entry.resolveRef == nil else { return }
            // 又被报上来了一次，而上一回的解析没成、也没有在解析：从头试。
            entry.resolveRetry.reset()
            startResolve(entry)
        } else if let entry = entries[name] {
            entry.interfaces.remove(interface)
            guard entry.interfaces.isEmpty else { return }
            release(entry)
            entries[name] = nil
            noteStage("gone", entry)
            if entry.announced != nil {
                continuation.yield(.disappeared(ServiceInstanceID(name: name, type: self.type)))
            }
        }
    }

    /// 解析这一台的主机名和端口。出不出得来都不占着句柄：出错的那一回在 `resolveFailed` 里放掉、隔一会儿再来。
    private func startResolve(_ entry: Entry) {
        guard !entry.resolved, entry.resolveRef == nil else { return }
        var created: DNSServiceRef?
        let context = Unmanaged.passUnretained(entry).toOpaque()
        let error = DNSServiceResolve(
            &created, 0, interface, entry.name, entry.serviceType, entry.domain, Self.resolveReply, context)
        guard error == 0, let created else { return resolveFailed(entry, code: error) }
        entry.resolveRef = created
        DNSServiceSetDispatchQueue(created, queue)
    }

    private static let resolveReply: DNSServiceResolveReply = {
        _, _, _, error, fullName, host, port, txtLength, txt, context in
        guard let context else { return }
        let entry = Unmanaged<Entry>.fromOpaque(context).takeUnretainedValue()
        guard error == 0, let fullName, let host else {
            return entry.session.resolveFailed(entry, code: error)
        }
        entry.session.resolved(
            entry, fullName: String(cString: fullName), host: String(cString: host),
            port: UInt16(bigEndian: port), txt: DNSSDText.decode(txt, Int(txtLength)))
    }

    /// 解析出了错：把句柄放掉（占着的话这台再也不会重新解析），隔一会儿再试；试够了就等它下一次被报上来。
    private func resolveFailed(_ entry: Entry, code: DNSServiceErrorType) {
        guard !stopped, entries[entry.name] === entry, !entry.resolved else { return }
        if let ref = entry.resolveRef { DNSServiceRefDeallocate(ref) }
        entry.resolveRef = nil
        let delay = entry.resolveRetry.failed()
        noteError("resolve", code: code, retry: delay != nil, entry)
        guard let delay else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [self] in
            guard !stopped, entries[entry.name] === entry else { return }
            startResolve(entry)
        }
    }

    private func resolved(_ entry: Entry, fullName: String, host: String, port: UInt16, txt: [String: String])
    {
        guard !stopped, !entry.resolved else { return }
        entry.resolved = true
        entry.port = port
        entry.txt = txt
        entry.host = host
        entry.resolveRetry.reset()
        noteStage("resolved", entry)
        // 主机名和端口拿到就够了，解析不必一直挂着；之后的 TXT 变更由下面的长期查询负责。
        if let ref = entry.resolveRef { DNSServiceRefDeallocate(ref) }
        entry.resolveRef = nil
        let context = Unmanaged.passUnretained(entry).toOpaque()

        startAddressQuery(entry)
        var record: DNSServiceRef?
        let txtType = UInt16(kDNSServiceType_TXT)
        let internet = UInt16(kDNSServiceClass_IN)
        let query = DNSServiceQueryRecord(
            &record, 0, interface, fullName, txtType, internet, Self.txtReply, context)
        if query == 0, let record {
            entry.txtRef = record
            DNSServiceSetDispatchQueue(record, queue)
        }
    }

    /// 查这一台的地址（长期挂着：地址一个一个到，也会变）。
    private func startAddressQuery(_ entry: Entry) {
        guard entry.resolved, entry.addressRef == nil, let host = entry.host else { return }
        var created: DNSServiceRef?
        let context = Unmanaged.passUnretained(entry).toOpaque()
        let ipv4 = DNSServiceProtocol(kDNSServiceProtocol_IPv4)
        let error = DNSServiceGetAddrInfo(&created, 0, interface, ipv4, host, Self.addressReply, context)
        guard error == 0, let created else { return addressFailed(entry, code: error) }
        entry.addressRef = created
        DNSServiceSetDispatchQueue(created, queue)
    }

    /// 查地址出了错：放掉句柄，隔一会儿重新查；试够了就不查了（这台下线再上线会从头来）。
    private func addressFailed(_ entry: Entry, code: DNSServiceErrorType) {
        guard !stopped, entries[entry.name] === entry else { return }
        if let ref = entry.addressRef { DNSServiceRefDeallocate(ref) }
        entry.addressRef = nil
        let delay = entry.addressRetry.failed()
        noteError("address", code: code, retry: delay != nil, entry)
        guard let delay else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [self] in
            guard !stopped, entries[entry.name] === entry else { return }
            startAddressQuery(entry)
        }
    }

    private static let addressReply: DNSServiceGetAddrInfoReply = {
        _, flags, _, error, _, address, _, context in
        guard let context else { return }
        guard error == 0 else {
            let entry = Unmanaged<Entry>.fromOpaque(context).takeUnretainedValue()
            return entry.session.addressFailed(entry, code: error)
        }
        guard let address else { return }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(address.pointee.sa_len)
        guard getnameinfo(address, length, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0
        else { return }
        let literal = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let entry = Unmanaged<Entry>.fromOpaque(context).takeUnretainedValue()
        entry.session.addressed(entry, literal, added: flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0)
    }

    private func addressed(_ entry: Entry, _ literal: String, added: Bool) {
        guard !stopped else { return }
        if added {
            if !entry.addresses.contains(literal) { entry.addresses.append(literal) }
            entry.addressRetry.reset()
            noteStage("addressed", entry)
        } else {
            entry.addresses.removeAll { $0 == literal }
        }
        publish(entry)
    }

    private static let txtReply: DNSServiceQueryRecordReply = {
        _, flags, _, error, _, _, _, length, data, _, context in
        guard let context, error == 0, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 else { return }
        let entry = Unmanaged<Entry>.fromOpaque(context).takeUnretainedValue()
        entry.session.txtChanged(entry, DNSSDText.decode(data, Int(length)))
    }

    private func txtChanged(_ entry: Entry, _ txt: [String: String]) {
        guard !stopped else { return }
        entry.txt = txt
        publish(entry)
    }

    /// 地址是逐个到的（实测：服务在本机时先到回环地址，几十毫秒后才到局域网地址）。第一次有地址后等这么久
    /// 再发 `appeared`，让它一次带齐，免得紧跟着再发一条只是补地址的 `updated`。
    private static let settleMillis = 200

    /// 有地址了才算「出现」；之后内容有变才发「更新」。
    private func publish(_ entry: Entry) {
        guard entry.resolved, !entry.addresses.isEmpty else { return }
        guard entry.announced == nil else { return emit(entry) }
        guard !entry.settling else { return }
        entry.settling = true
        queue.asyncAfter(deadline: .now() + .milliseconds(Self.settleMillis)) { [self] in
            entry.settling = false
            guard !stopped, entries[entry.name] === entry else { return }
            emit(entry)
        }
    }

    private func emit(_ entry: Entry) {
        guard entry.resolved, !entry.addresses.isEmpty else { return }
        // 回环地址排到最后：服务在本机时它排在最前，而从别的设备连不上它。
        let ordered =
            entry.addresses.filter { !DNSSDText.isLoopback($0) }
            + entry.addresses.filter(DNSSDText.isLoopback)
        let instance = ServiceInstance(
            id: ServiceInstanceID(name: entry.name, type: type), addresses: ordered, port: entry.port,
            txt: entry.txt)
        guard instance != entry.announced else { return }
        if entry.announced == nil { noteStage("reported", entry) }
        continuation.yield(entry.announced == nil ? .appeared(instance) : .updated(instance))
        entry.announced = instance
    }
}

/// 广播一个服务。不依赖任何监听套接字：端口只是写进 SRV 记录的一个数。
public struct DNSSDServiceAdvertiser: ServiceAdvertiser {
    private let interface: UInt32

    /// `localOnly`：只让本机上的浏览看得到，不往网络上发通告。产品用默认的 false；
    /// 在真机器上跑契约测试时给 true。
    public init(localOnly: Bool = false) {
        interface = DNSSDInterface.index(localOnly: localOnly)
    }

    /// 等系统确认注册成功才返回（实测约 0.7 秒）；浏览方看到它还要再晚一点。
    public func advertise(_ service: ServiceAdvertisement) async throws -> any ServiceRegistration {
        let registration = DNSSDRegistration()
        try await registration.start(service, interface: interface)
        return registration
    }
}

private final class DNSSDRegistration: ServiceRegistration, @unchecked Sendable {
    /// 交给系统回调的是它，不是注册对象自己。注册对象可以在随便哪条线程上放掉，系统的回调却在队列上跑：
    /// 回调只认这个盒子，盒子弱引用注册对象（正在放掉的读出来是 nil）；注册的句柄也放在它这里，只在队列上动，
    /// 放也排到队列上放——排在已经在路上的回调后面。
    private final class Link: @unchecked Sendable {
        weak var owner: DNSSDRegistration?
        var ref: DNSServiceRef?
    }

    private let queue = DispatchQueue(label: "castlink.dnssd.register")
    private let link = Link()
    private var pending: CheckedContinuation<Void, any Error>?
    private var cancelled = false

    init() {
        link.owner = self
    }

    deinit {
        let link = link
        queue.async { DNSSDRegistration.release(link) }
    }

    /// 放掉注册的句柄。只在队列上叫。
    private static func release(_ link: Link) {
        if let ref = link.ref { DNSServiceRefDeallocate(ref) }
        link.ref = nil
    }

    func start(_ service: ServiceAdvertisement, interface: UInt32) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                queue.async { [self] in
                    guard !cancelled else {
                        return continuation.resume(throwing: CancellationError())
                    }
                    let txt = DNSSDText.encode(service.txt)
                    var created: DNSServiceRef?
                    let context = Unmanaged.passUnretained(link).toOpaque()
                    let error = DNSServiceRegister(
                        &created, 0, interface, service.name, service.type.name,
                        service.type.domain, nil, service.port.bigEndian, UInt16(txt.count), txt,
                        Self.registerReply, context)
                    guard error == 0, let created else {
                        return continuation.resume(throwing: DNSSDText.failure(error))
                    }
                    link.ref = created
                    pending = continuation
                    DNSServiceSetDispatchQueue(created, queue)
                }
            }
        } onCancel: {
            abortRegistration()
        }
    }

    private func abortRegistration() {
        queue.async { [self] in
            cancelled = true
            Self.release(link)
            if let waiting = pending {
                pending = nil
                waiting.resume(throwing: CancellationError())
            }
        }
    }

    private static let registerReply: DNSServiceRegisterReply = { _, _, error, _, _, _, context in
        guard let context else { return }
        Unmanaged<Link>.fromOpaque(context).takeUnretainedValue().owner?.registered(error)
    }

    private func registered(_ error: DNSServiceErrorType) {
        guard let waiting = pending else { return }
        pending = nil
        if error == 0 {
            waiting.resume()
        } else {
            Self.release(link)
            waiting.resume(throwing: DNSSDText.failure(error))
        }
    }

    func update(txt: [String: String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard let ref = link.ref else {
                    return continuation.resume(throwing: ServiceDiscoveryError.unavailable("广播已取消"))
                }
                let bytes = DNSSDText.encode(txt)
                let error = DNSServiceUpdateRecord(ref, nil, 0, UInt16(bytes.count), bytes, 0)
                if error == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: DNSSDText.failure(error))
                }
            }
        }
    }

    func cancel() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                cancelled = true
                Self.release(link)
                pending?.resume(throwing: ServiceDiscoveryError.unavailable("广播已取消"))
                pending = nil
                continuation.resume()
            }
        }
    }
}
#endif
