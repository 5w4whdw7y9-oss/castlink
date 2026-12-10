import CastLinkCore
import CastLinkPorts
import Foundation

/// 车载界面的昼夜这一次投屏里听谁的：接收端报过（车灯、车机自己的设置）就一直听接收端的；没报过，用手机
/// 自己的深浅色。
///
/// 两头报的排进同一条队，由一个任务按先后送进内容源。各走各的任务的话，「听谁的」会被两个任务跑的先后
/// 搅乱：手机的那一条查过「接收端还没报」、还没送到，接收端的报告插进来先到了，手机的值反而落在最后，
/// 而且之后一直留着（接收端报过之后手机的不再转）。
///
/// 内容源起来之前不送：车载界面的源那时还收不了回注，送了也是丢掉。先记着，起来之后送最新的那一个。
final class DayNightLane: Sendable {
    enum Origin: String, Sendable {
        case receiver
        case phone
    }

    private enum Item: Sendable {
        /// - Parameter done: 这一条办完时叫一声（接收端的报告要等它办完，和它前后的回注保持先后）。
        case report(night: Bool, from: Origin, done: CheckedContinuation<Void, Never>?)
        case sourceStarted
    }

    private let input: AsyncStream<Item>.Continuation
    private let heard = HeardFromReceiver()

    /// - Parameters:
    ///   - source: 昼夜送进哪个内容源。
    ///   - number: 控制器给这一次投屏的编号（和 `cast.start` 里的 `n` 是同一个）。
    ///   - receiverSaid: 这一遍投屏里接收端已经报过的昼夜（换布局重来的那一次从上一个源带过来）。
    ///   - phoneSaid: 手机此刻的深浅色（深色 = true）；界面还没报过为 nil。
    init(
        into source: any ProjectionSource, number: Int, notes: (any DiagnosticNotes)?, receiverSaid: Bool?,
        phoneSaid: Bool?
    ) {
        let (items, input) = AsyncStream<Item>.makeStream()
        self.input = input
        let heard = self.heard
        if let receiverSaid { heard.set(receiverSaid) }
        Task {
            var wanted: (night: Bool, from: Origin)? =
                receiverSaid.map { ($0, .receiver) } ?? phoneSaid.map { ($0, .phone) }
            var noted: (night: Bool, from: Origin)?
            var sourceIsUp = false
            for await item in items {
                var done: CheckedContinuation<Void, Never>?
                switch item {
                case .sourceStarted:
                    sourceIsUp = true
                case .report(let night, .receiver, let waiter):
                    done = waiter
                    wanted = (night, .receiver)
                case .report(let night, .phone, let waiter):
                    done = waiter
                    // 接收端报过的听接收端的；手机的值没变不重发（界面出现、回到前台时都会再报一遍）。
                    if heard.value != nil || wanted?.night == night {
                        done?.resume()
                        continue
                    }
                    wanted = (night, .phone)
                }
                if sourceIsUp, let wanted {
                    // 先记、后送：记的是「这一刻决定把它交给内容源」。值和来处都没变的不重记。
                    if noted?.night != wanted.night || noted?.from != wanted.from {
                        noted = wanted
                        notes?.note(
                            "cast.daynight",
                            [
                                "n": "\(number)", "from": wanted.from.rawValue,
                                "night": wanted.night ? "1" : "0",
                            ])
                    }
                    await source.inject(.nightMode(wanted.night))
                }
                done?.resume()
            }
        }
    }

    deinit { input.finish() }

    /// 内容源停了：之后报来的不再送。已经排着的照常办完（等着的调用方不会被晾着）。
    func close() { input.finish() }

    /// 这一遍投屏里接收端最近一次报的昼夜；没报过为 nil。
    var receiverSaid: Bool? { heard.value }

    /// 内容源的 `start` 返回了：记着的昼夜现在送得进去了。
    func sourceStarted() {
        input.yield(.sourceStarted)
    }

    /// 接收端报了昼夜。送进内容源之后才返回——接收端的回注是一个任务按序送的，这一条不能落到它后面
    /// 那些的后头去。内容源已经停了的话什么都不做。
    func receiverSays(night: Bool) async {
        // 「接收端报过」从这一刻就算数，不等排到它：排在它前面还没办的手机的值就不用再送一遍；紧接着
        // 换布局重来的话，带给下一个内容源的也已经是这一个。
        heard.set(night)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            if case .terminated = input.yield(.report(night: night, from: .receiver, done: done)) {
                done.resume()
            }
        }
    }

    /// 手机的深浅色（深色 = true）。排进队就返回。
    func phoneSays(dark: Bool) {
        input.yield(.report(night: dark, from: .phone, done: nil))
    }

    private final class HeardFromReceiver: @unchecked Sendable {
        private let lock = NSLock()
        private var night: Bool?

        var value: Bool? { lock.withLock { night } }
        func set(_ night: Bool) { lock.withLock { self.night = night } }
    }
}
