import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 「取消」与「叫醒」撞在一起：一边不停地往流里送东西（每送一次就叫醒一次消费方），
/// 一边取消正在消费它的任务，反复做。取消必须马上返回。
///
/// 为什么单独测：取消一个任务时，取消回调是在调用 `cancel()` 的那个线程上、握着被取消任务的状态锁跑的；
/// 叫醒一个任务也要拿它的状态锁。所以只要有一把锁既会被取消回调（流的退订回调也算）拿、
/// 又有人握着它去叫醒续体或往流里送东西，两个线程就可能互相等死，`cancel()` 永远不返回。
/// 出过一次（屏幕镜像源的输出队列，那条线和它的用例后来随屏幕投影一起删了），这里把同一类的公共部件都过一遍。
final class CancellationDeadlockTests: XCTestCase {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// - Parameters:
    ///   - consume: 起一个正在等东西的消费任务。
    ///   - churn: 送一次东西（会被不停地调用）。
    private func assertCancellingNeverDeadlocks(
        _ what: String, rounds: Int = 300, consume: () -> Task<Void, Never>,
        churn: @escaping @Sendable (Int) -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        for round in 0..<rounds {
            let consumer = consume()
            let churning = Task {
                var count = 0
                while !Task.isCancelled {
                    churn(count)
                    count += 1
                    if count % 4 == 0 { await Task.yield() }
                }
            }
            defer { churning.cancel() }
            try await Task.sleep(nanoseconds: UInt64.random(in: 0...300_000))

            // 取消是同步调用，死锁的话调用它的线程回不来：放到另一个任务里做，这边限时等。
            let cancelled = Flag()
            Task.detached {
                consumer.cancel()
                cancelled.set()
            }
            // 超时就把错抛出去，让用例当场结束：卡死的线程还握着锁，后面的断言再去碰它只会跟着卡住。
            try await waitUntil(
                "\(what)：第 \(round) 轮，取消消费方应当马上返回", timeoutSeconds: 5, file: file, line: line
            ) { cancelled.isSet }
            await consumer.value
        }
    }

    func testCancellingAServiceBrowseWhileInstancesKeepChanging() async throws {
        let directory = InMemoryServiceDirectory()
        let type = ServiceType("_EasyConn._tcp")
        let id = ServiceInstanceID(name: "car", type: type)
        try await assertCancellingNeverDeadlocks(
            "服务目录",
            consume: {
                Task {
                    do { for try await _ in directory.browse(type) {} } catch {}
                }
            },
            churn: { count in
                if count % 3 == 2 {
                    directory.withdraw(id)
                } else {
                    directory.publish(
                        ServiceInstance(
                            id: id, addresses: ["192.168.43.77"], port: 49850, txt: ["n": "\(count)"]))
                }
            })
        XCTAssertEqual(directory.activeBrowseCount, 0, "退订之后不留订阅")
    }

    func testCancellingAConnectivitySubscriberWhileTheLinkFlaps() async throws {
        let monitor = VirtualConnectivityMonitor(initial: .up)
        try await assertCancellingNeverDeadlocks(
            "连通性监听",
            consume: {
                Task { for await _ in monitor.events {} }
            },
            churn: { count in monitor.set(count % 2 == 0 ? .down : .up) })
        XCTAssertEqual(monitor.subscriberCount, 0, "退订之后不留订阅")
    }

    func testCancellingASignalSubscriberWhileSignalsKeepComing() async throws {
        let center = InMemorySignalCenter()
        try await assertCancellingNeverDeadlocks(
            "跨进程信号",
            consume: {
                Task { for await _ in center.signals(named: "castlink.test") {} }
            },
            churn: { _ in center.post("castlink.test") })
        XCTAssertEqual(center.subscriberCount(named: "castlink.test"), 0, "退订之后不留订阅")
    }

    /// 一次性信号：一边有人来等、一边取消等的人、一边发信号。
    func testCancellingWaitersOfASignalWhileItFires() async throws {
        for round in 0..<300 {
            let signal = OneShotSignal()
            let waiters = (0..<4).map { _ in Task { _ = await signal.wait() } }
            let firing = Task.detached {
                try? await Task.sleep(nanoseconds: UInt64.random(in: 0...200_000))
                signal.fire()
            }
            try await Task.sleep(nanoseconds: UInt64.random(in: 0...200_000))
            let cancelled = Flag()
            Task.detached {
                waiters.forEach { $0.cancel() }
                cancelled.set()
            }
            try await waitUntil("一次性信号：第 \(round) 轮，取消等待者应当马上返回", timeoutSeconds: 5) {
                cancelled.isSet
            }
            await firing.value
            for waiter in waiters { await waiter.value }
        }
    }

    /// 回注输入的那一道（编排器的 `InputRouter`）握着自己的锁往回注队列里送——两头的先后靠它。
    /// 预览和接收端都在不停地送触摸的时候把这一次投屏停掉：停必须马上返回，编排器照常收尾。
    func testStoppingACastWhileThePreviewAndTheReceiverKeepTouching() async throws {
        let world = FaultWorld()
        for round in 0..<120 {
            let (source, sink, log) = (ScriptedSource(), PuppetSink(), SessionLog())
            let (coordinator, env, peer) = (SessionCoordinator(), world.env, sink.peer)
            let run = Task {
                try? await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 3,
                    backoff: .milliseconds(2), onEvent: { log.record($0) })
            }
            try await waitUntil("第 \(round) 轮：出画面了") {
                log.count("streaming") == 1 && sink.sessions.count == 1
            }
            let session = sink.sessions[0]
            let churning = Task {
                var count = 0
                while !Task.isCancelled {
                    let phase: TouchEvent.Phase = count % 2 == 0 ? .began : .ended
                    let point = NormalizedPoint(x: 0.5, y: 0.5)
                    _ = coordinator.previewTouch(TouchEvent(phase: phase, point: point, pointerID: 0))
                    session.touch(phase, slot: 0, x: 0.4, y: 0.4)
                    if count % 3 == 2 { coordinator.previewStoppedOperating() }
                    count += 1
                    if count % 4 == 0 { await Task.yield() }
                }
            }
            defer { churning.cancel() }
            try await Task.sleep(nanoseconds: UInt64.random(in: 0...300_000))

            let cancelled = Flag()
            Task.detached {
                run.cancel()
                cancelled.set()
            }
            try await waitUntil("回注输入：第 \(round) 轮，停掉这一次投屏应当马上返回", timeoutSeconds: 5) {
                cancelled.isSet
            }
            let finished = Flag()
            Task.detached {
                await run.value
                finished.set()
            }
            try await waitUntil("回注输入：第 \(round) 轮，编排器收尾", timeoutSeconds: 5) { finished.isSet }
            churning.cancel()
            await churning.value
            await source.stop()
            let press = TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5), pointerID: 0)
            XCTAssertEqual(coordinator.previewTouch(press), .notCasting, "第 \(round) 轮：收场之后不收")
        }
    }
}
