import Foundation

/// 「去看一眼」排成的一条队：谁想让某件事再被看一眼，就往里送一声；一个常在的任务来一声办一件，办完才办下
/// 一件。一眼开始看的时候已经送到的那几声都算它看过了，不再各看一遍——每一眼看的都是那一刻的账，多看几眼
/// 和看一眼落在同一个结果上。
///
/// 为什么不「说一声就另起一个任务去看」：另起的几个任务谁先轮到没有先后，早先说的那一声可以拖到后来的几声
/// 都办完了才轮到。结果没错（每一眼都照此刻的账重新算），可从外面看不出「还有没有一眼没看完」：用例数着钟上
/// 的闹钟往下拨钟，晚到的那一眼正好把闹钟撤了又重挂，就对不上了（控制器里停住的预览那一处：挤着跑 200 遍里
/// 撞到 1 遍；把头一声带起的那个任务故意拖 10 毫秒，4 遍里红 1 遍）。排成一队、盖住的不再看之后，把每一眼都
/// 故意拖 2 / 10 / 30 毫秒，预览那一组用例 36 遍 0 红；只排队、盖住的照样再看一遍的话，30 遍里红 3 遍。
/// 和 `KeepAliveLane` 是一个路数。
///
/// 送一声不等、不在送的那一头办，可以在任何线程、在锁外叫。队跟着拿着它的那一位走：它没了，常在的那个任务
/// 把手上那一件办完就收。
final class LookLane: @unchecked Sendable {
    private let stream: AsyncStream<Void>
    private let again: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var tally = LookTally()

    init() {
        // 流里送的只是「醒一下」，不带是第几声：送过几声、看到第几声都记在 `tally` 里，醒来的那一下去那里看。
        // 留一个「醒一下」就够了——醒来看到的总是最新的数。
        //
        // 不能让流里带着号、醒来拿那个号去比：几条线程同时送的时候，谁先把号领走和谁先送进流里不是一个先后，
        // 晚送到的旧号会把先送到的新号从流里顶掉；醒来拿到的是一个已经被盖住的旧号，就以为没有要看的了，
        // 新的那一声从此没人看。
        (stream, again) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    deinit {
        again.finish()
    }

    /// 起那个常在的任务：来一声办一件（`look`），办完才办下一件。只叫一次；`look` 不要强拿着这条队的主人。
    func run(_ look: @escaping @Sendable () async -> Void) {
        let stream = self.stream
        Task { [weak self] in
            for await _ in stream {
                guard let covering = self?.begin() else { continue }
                await look()
                self?.end(covering: covering)
            }
        }
    }

    /// 送一声「再看一眼」。先记上这一声，再让常在的那个任务醒一下：次序不能反——醒在记之前的话，它醒来看到
    /// 的还是旧数，以为没有要看的，而之后不会再有人叫它。
    func lookAgain() {
        lock.withLock { tally.ask() }
        again.yield(())
    }

    /// 送过的每一声都看过了，手上也没有正在看的。用例拿它确认「该看的都看完了」，再往下摆先后、再断言
    /// 「什么都没发生」。
    var isSettled: Bool { lock.withLock { tally.isSettled } }

    private func begin() -> Int? { lock.withLock { tally.begin() } }

    private func end(covering: Int) { lock.withLock { tally.end(covering: covering) } }
}

/// `LookLane` 的账：送过几声、看过的那几眼盖住了前几声。
///
/// 规矩只有一条：**一眼开始看的时候已经送到的那几声，都算它看过了**；醒来时没有还没盖住的，就不看。
/// 说话的人都是先把自己的账改了再来送这一声的，所以开始看的那一刻已经送到的，那一眼都看得到。不这样的话，
/// 被盖住的那一声叫醒的那一下还要多看一遍——结果不会错，可它什么时候轮到说不准，又是一眼「从外面看不出还有
/// 没有」的。看的当中送到的不算盖住：那一眼可能已经看过了它要看的地方，得再看一遍。
///
/// 醒来该不该看只看这两个数，不看是哪一声叫醒的（见 `LookLane.init` 里的话）。
struct LookTally {
    private var asked = 0
    private var covered = 0

    /// 送了一声。
    mutating func ask() {
        asked += 1
    }

    /// 醒了一下：有还没盖住的，返回这一眼会盖住到第几声；都盖住了返回 nil（不用看）。
    func begin() -> Int? {
        asked > covered ? asked : nil
    }

    /// 那一眼看完了。
    mutating func end(covering: Int) {
        covered = max(covered, covering)
    }

    /// 送过的每一声都看过了，手上也没有正在看的。
    var isSettled: Bool { covered == asked }
}
