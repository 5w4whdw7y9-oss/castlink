#if canImport(Security)
import CastLinkPorts
import Foundation

/// 界面导入、更换、移除配件证书用的那个口子（`AccessoryIdentityImporting`）在苹果平台的实现。
///
/// 界面只把系统文件选择给的地址交进来；开始 / 结束访问、带上限读、按内容认、解包、核对、让系统验一遍、
/// 存成钥匙串里的一项，都在这里。交回去的只有类别。还没凑齐的那一部分只在内存里（这个对象握着），
/// 界面在离开那一页、取消、退到后台时叫 `discardDraft()`，私钥当场清零。
///
/// 做成 actor：两次 `add` 不会交错着动同一份暂存。**读文件的那一段这个对象是放开的**（读在别的线程上、带时限，
/// 见 `readTimeLimit`），这中间别的调用进得来：`add` 读之前记下「丢过几回」，读完对不上就是这中间叫过丢或移除，
/// 读回来的不收。
public actor AccessoryIdentityImporter: AccessoryIdentityImporting {
    /// 把一个地址读成内容，最多读 `limit + 1` 个字节。读不出为 nil。
    public typealias Reader = @Sendable (_ file: URL, _ limit: Int) -> Data?

    /// 一次最多收这么多个文件。要的只有两样；误把一整个文件夹全选进来的，不一个个读（每个最多读 256 KB，
    /// 几百个就是上百 MB）——整个不要，请用户重新选。
    public static let maximumFilesAtOnce = 64

    /// 一批文件最多读这么久（秒），到点算读不出。云盘、别家网盘里还没下载到本机的文件，读的那一下系统可能现去
    /// 下载，多久没准；而界面那一头把「交文件」和「开始投屏」「停止投屏」排在同一条队里——读不封顶，卡住的那一段
    /// 用户点停止也不动。本机上的文件是毫秒级的。**10 秒这个数没有依据**，真机上看过「带云朵的文件要多久」再校。
    public static let readTimeLimit: TimeInterval = 10

    private var draft = AccessoryIdentityDraft()
    /// 暂存被清过几回：丢、移除、存好了各算一回（见类型上面那一段）。
    private var discards = 0
    private let readTimeLimit: TimeInterval
    private let store: KeychainAccessoryIdentityStore
    private let notes: (any DiagnosticNotes)?
    private let now: @Sendable () -> Date
    private let read: Reader

    public init(
        store: KeychainAccessoryIdentityStore, notes: (any DiagnosticNotes)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        read: @escaping Reader = AccessoryIdentityImporter.readInPlace,
        readTimeLimit: TimeInterval = AccessoryIdentityImporter.readTimeLimit
    ) {
        self.store = store
        self.notes = notes
        self.now = now
        self.read = read
        self.readTimeLimit = readTimeLimit
    }

    public func add(files: [URL]) async -> AccessoryIdentityImportOutcome {
        guard files.count <= Self.maximumFilesAtOnce else {
            notes?.record(
                DiagnosticNote(
                    topic: "carplay.identity.import",
                    fields: [
                        .init("outcome", "refused"), .init("problem", "too_many_files"),
                        .init("files", String(files.count)),
                    ]))
            return outcome(problem: .tooManyFiles)
        }
        // 读的时候就带上限：不先整个读进来再量大小（误选一个几 GB 的视频会先把内存撑爆）。多读到的那 1 个
        // 字节就是「过大」的记号——暂存那一步看到超过上限的，像压缩包的说「压缩包过大」，不像的照无关的文件算。
        let discardsBefore = discards
        guard let batch = await Self.readAll(files, with: read, within: readTimeLimit) else {
            // 到点没读完：照「读不出」说，先前选的不动。那个线程什么时候读完，读到的当场清零，不进暂存。
            notes?.record(
                DiagnosticNote(
                    topic: "carplay.identity.import",
                    fields: [
                        .init("outcome", "refused"), .init("problem", "read_timed_out"),
                        DiagnosticNote.Field("files", String(files.count)),
                    ]))
            return outcome(problem: .filesUnreadable)
        }
        guard discards == discardsBefore else {
            // 读的这一段里叫过丢 / 移除：读回来的不收（里面可能有私钥），界面那一头也不要这一次的结果。
            batch.wipe()
            return outcome(problem: nil)
        }
        let unreadable = batch.unreadable
        // 选的文件一个都读不出（多半是云盘上还没下载到本机的）：不是「一个认得出的都没有」，单说一种，
        // 先前选的不动。有读得出的就照常往下走，读不出的个数记在那一笔里。
        if batch.contents.isEmpty, unreadable > 0 {
            notes?.record(
                DiagnosticNote(
                    topic: "carplay.identity.import",
                    fields: [
                        .init("outcome", "refused"), .init("problem", "files_unreadable"),
                        .init("unreadable", String(unreadable)),
                    ]))
            return outcome(problem: .filesUnreadable)
        }
        let added = draft.add(&batch.contents)
        // 两样都在、这一次给的也没有不对：让系统验一遍，过了就存。这一次没收下新东西的（只给了一张单张证书）
        // 也验——不然上一次「对不上」之后再给一张叶证书，界面拿到的是「两样都选了、没有不对、没存」，没有下文。
        // 这一次给的有不对的不验，说这一次的不对。
        if added.problem == nil, draft.lacking.isEmpty {
            switch AccessoryIdentityImport.commit(&draft, to: store, now: now(), notes: notes) {
            case .success:
                // 存好了、暂存清了：这之前就在读的另一批（两次 `add` 交错着来的时候）是给上一套凑的，回来不收。
                discards += 1
                return AccessoryIdentityImportOutcome(stored: true)
            case .failure(let failure):
                // 没存成：暂存留着（用户换一个文件再来），钥匙串里原来那一套没动。
                return outcome(problem: Self.problem(for: failure))
            }
        }
        if let problem = added.problem {
            var fields = [
                DiagnosticNote.Field("outcome", "refused"), DiagnosticNote.Field("problem", problem.rawValue),
            ]
            if unreadable > 0 { fields.append(DiagnosticNote.Field("unreadable", String(unreadable))) }
            notes?.record(DiagnosticNote(topic: "carplay.identity.import", fields: fields))
        } else if unreadable > 0 {
            // 没凑齐、也没有不对，可这一次有读不出的：记一笔，事后分得出「只选了一样」和「选了两样、一样没读出」。
            notes?.record(
                DiagnosticNote(
                    topic: "carplay.identity.import",
                    fields: [.init("outcome", "incomplete"), .init("unreadable", String(unreadable))]))
        }
        return outcome(problem: added.problem.flatMap { AccessoryIdentityImportProblem($0) })
    }

    public func discardDraft() async {
        discards += 1
        draft.wipe()
    }

    public func remove() async -> Bool {
        discards += 1
        draft.wipe()
        do {
            try store.remove()
            notes?.record(
                DiagnosticNote(topic: "carplay.identity.import", fields: [.init("outcome", "removed")]))
            return true
        } catch {
            var fields = [DiagnosticNote.Field("outcome", "remove_failed")]
            if case KeychainAccessoryIdentityStore.Failure.deleteFailed(let status) = error {
                fields.append(DiagnosticNote.Field("osStatus", String(status)))
            }
            notes?.record(DiagnosticNote(topic: "carplay.identity.import", fields: fields))
            return false
        }
    }

    private func outcome(problem: AccessoryIdentityImportProblem?) -> AccessoryIdentityImportOutcome {
        AccessoryIdentityImportOutcome(chosen: draft.chosen.map(AccessoryIdentityPart.init), problem: problem)
    }

    /// 「导入」最后一步没成时，界面那一头的哪一种。
    static func problem(for failure: AccessoryIdentityImport.Failure) -> AccessoryIdentityImportProblem? {
        switch failure {
        case .draft(let problem): return AccessoryIdentityImportProblem(problem)
        case .rejected(.privateKeyRejected): return .privateKeyUnreadable
        case .rejected(.certificateUnreadable): return .certificateUnreadable
        case .rejected(.certificateKeyMismatch): return .mismatch
        case .rejected: return .other
        case .notStored: return .notStored
        }
    }

    /// 读出来的一批内容。放在一个对象里交接：经手的各处拿的是同一个对象，里面那份数组始终只有它一个主人，
    /// 就地清零清到的才是原件（`SecretBytes.wipe(_:)`：数组或 `Data` 另有人握着时，清的是当场拷出来的那一份）。
    /// 同一时刻只有一头在用它：读的线程建好交出去，之后只有接的那一头碰。
    private final class ReadBatch: @unchecked Sendable {
        var contents: [Data] = []
        /// 给了几个地址而读不出（或者没去读）的有几个。
        private(set) var unreadable = 0

        /// 在这里面读：读出来的直接落进这个对象的数组，外面不留第二个握着它的变量。
        /// `isOver` 答「等的人已经走了」之后，剩下的地址不再去打开——每一个都可能再卡一回。
        init(reading files: [URL], with read: Reader, unless isOver: () -> Bool) {
            for file in files {
                if !isOver(), let content = read(file, AccessoryIdentityFile.maximumArchiveBytes) {
                    contents.append(content)
                } else {
                    unreadable += 1
                }
            }
        }

        func wipe() {
            for index in contents.indices { SecretBytes.wipe(&contents[index]) }
            contents.removeAll()
        }

        /// 兜底：哪条路上漏了清，这个对象没人要的时候也清一遍（清过的再清无妨）。
        deinit { wipe() }
    }

    /// 「读完」和「到点」谁先到：先到的那一个把等的人叫醒，后到的什么都不做。
    private final class ReadRace: @unchecked Sendable {
        private let lock = NSLock()
        private var waiter: CheckedContinuation<ReadBatch?, Never>?

        init(_ waiter: CheckedContinuation<ReadBatch?, Never>) {
            self.waiter = waiter
        }

        private func claim() -> CheckedContinuation<ReadBatch?, Never>? {
            lock.lock()
            defer { lock.unlock() }
            defer { waiter = nil }
            return waiter
        }

        /// 读完了。等的人还在就交给他，回 true；已经到点了回 false——读到的由调用的人清零。
        func deliver(_ batch: ReadBatch) -> Bool {
            guard let waiter = claim() else { return false }
            waiter.resume(returning: batch)
            return true
        }

        /// 到点了：还没读完就让等的人拿 nil。
        func expire() {
            claim()?.resume(returning: nil)
        }

        /// 等的人已经走了（到点了）。读的那一头每开一个文件之前问一次。
        var isOver: Bool {
            lock.lock()
            defer { lock.unlock() }
            return waiter == nil
        }
    }

    /// 把一批地址读出来，最多等 `seconds` 秒；到点没读完为 nil。读放在别的线程上：卡在系统里的那一下读叫不停，
    /// 只能不等它——它什么时候回来，读到的当场清零（可能是私钥），线程随之结束。
    private static func readAll(
        _ files: [URL], with read: @escaping Reader, within seconds: TimeInterval
    ) async -> ReadBatch? {
        // 裸续体（照 Tools/ci/continuations-baseline.txt 开头那两句看过）：① 恢复它的只有 `ReadRace.claim()` 交出来的那一次——读完和到点各叫一次，锁里先到的
        // 拿走续体，后到的拿到 nil、不恢复。② 有时限：到点的那一下一定排上了（下面两句之间没有能失败的东西），
        // `seconds` 之后还没读完就恢复成 nil。
        await withCheckedContinuation { (continuation: CheckedContinuation<ReadBatch?, Never>) in
            let race = ReadRace(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                let batch = ReadBatch(reading: files, with: read, unless: { race.isOver })
                if !race.deliver(batch) { batch.wipe() }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
                race.expire()
            }
        }
    }

    /// 原地读：地址是系统文件选择给的、带访问范围的那一种，文件留在原处、没有拷进 App。
    /// 开始访问 → 最多读 `limit + 1` 个字节 → 结束访问。读不出（没有权限、文件没了、还在云上没下下来）为 nil。
    public static let readInPlace: Reader = { file, limit in
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: limit + 1)
    }
}
#endif
