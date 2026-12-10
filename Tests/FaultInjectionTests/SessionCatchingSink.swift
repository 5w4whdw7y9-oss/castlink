import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import EasyConnSink

/// 包在宿外面，记下它连成的每一条会话；别的原样转给里层（协议里的七样都转，行为和不包一样）。
///
/// 用例经编排器 / 控制器投屏时拿不到会话本身。要等「手机把车机的拉帧请求都处理过了」
/// （`EasyConnReverseSession.framesAheadOfTheCarsPulls`）再往下走，得有它：预先发着的时候帧先到车机、它的
/// 拉帧请求后到手机，「车机收到了第 n 帧」不等于手机处理过它跟着发的那次请求。
struct SessionCatchingSink: ProjectionSink {
    let inner: any ProjectionSink
    let caught = CaughtSessions()

    init(_ inner: any ProjectionSink) { self.inner = inner }

    var id: SinkID { inner.id }
    var capabilities: SinkCapabilities { inner.capabilities }
    var wantsGoodbyeBeforeLinkLoss: Bool { inner.wantsGoodbyeBeforeLinkLoss }
    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }
    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        inner.peerEvents(env: env)
    }
    func castBegins() { inner.castBegins() }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = try await inner.connect(to: peer, env: env)
        caught.add(session)
        return session
    }
}

/// `SessionCatchingSink` 记下的会话。只弱引用：会话什么时候放掉照旧由被测代码说了算（数「什么都不剩」的用例
/// 不受影响）。
final class CaughtSessions: @unchecked Sendable {
    private struct Entry {
        weak var session: AnyObject?
    }
    private let lock = NSLock()
    private var entries: [Entry] = []

    fileprivate func add(_ session: any SinkSession) {
        lock.withLock { entries.append(Entry(session: session as AnyObject)) }
    }

    /// 一共连成过几条。
    var count: Int { lock.withLock { entries.count } }

    /// 最近连成的那一条亿连会话（已经放掉了、或者不是亿连的，nil）。
    var latestEasyConn: EasyConnReverseSession? {
        lock.withLock { entries.last?.session as? EasyConnReverseSession }
    }

    /// 等最近那条亿连会话把车机的拉帧请求都处理完（预先发出去的每一幅，车机回头来要的那一次都记上了）。
    /// 此刻没有亿连会话（没连成过、已经放掉）就当没有要等的。
    func waitUntilThePullsAreHandled(
        _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil("\(what)：手机处理完车机的拉帧请求", timeoutSeconds: 10, file: file, line: line) {
            guard let session = self.latestEasyConn else { return true }
            return await session.framesAheadOfTheCarsPulls == 0
        }
    }

    /// 等车机跟在上一帧后面发来的那个拉帧请求到了手机、处理过了（`isWaitingForTheCarsPull` 变回 false）。
    ///
    /// 和上面那个等的不是一件事。上面等的是「预先发出去的帧都被要过了」：帧是应着早先那次请求发的时候它不算
    /// 预先发，那个条件一上来就成立，车机读到帧之后接着发的那一次请求这时可能还在路上——要拿「视频口最后一个包
    /// 是哪一刻到手机的」说事的用例，等这一个（垫慢扫把视频口垫晚 30 毫秒，那个包就必定落在断网之后）。
    /// 车机停着不拉的时候等不到；此刻没有亿连会话就当没有要等的。
    func waitUntilTheCarsNextPullArrived(
        _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil("\(what)：车机接着发的拉帧请求到了手机", timeoutSeconds: 10, file: file, line: line) {
            guard let session = self.latestEasyConn else { return true }
            return !session.isWaitingForTheCarsPull
        }
    }
}
