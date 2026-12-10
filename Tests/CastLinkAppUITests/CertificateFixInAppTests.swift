#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 仿真里那台车机的投屏协议。写在类外面：用例类隔离在主线程上，等待用的闭包不在。
private let easyConn = SinkID("easyconn.reverse")
/// 导入过、已经过期的一套，和换上去的没过期的一套（只有「情形」，没有证书的字节）。同样写在类外面。
private let expired = AccessoryIdentityStatus.imported(
    validFrom: nil, validUntil: Date(timeIntervalSince1970: 1_000_000_000))
private let fresh = AccessoryIdentityStatus.imported(
    validFrom: nil, validUntil: Date(timeIntervalSince1970: 4_000_000_000))

/// 上一次是因为 MFi 证书没投成的，视图模型这一层：
/// 从失败的那一行、详情点进去换证书，存好了接着投那一台；读文件期间用户自己点过开始 / 停止的不投；从设置里导入
/// 不替用户投；「重试」只是把证书再读一遍，不把那一次失败清掉。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的），控制器是演示世界里
/// 的那一个：内容源照吩咐起不来（`DemoWorld.refuseCasts(because:)`），证书的情形照这里给的答。按钮换不换、
/// 建议怎么写在 `CertificateFailureFixTests`，存好接着投哪一台怎么记在 `CertificateImportFlowTests`。
///
/// 证书是假的：这里只有「情形」这一个词，没有任何证书的字节。
@MainActor
final class CertificateFixInAppTests: XCTestCase {
    /// 控制器来问证书的情形时答什么；用例中途可以换。
    private final class Identity: @unchecked Sendable {
        private let lock = NSLock()
        private var status: AccessoryIdentityStatus

        init(_ status: AccessoryIdentityStatus) {
            self.status = status
        }

        var current: AccessoryIdentityStatus {
            lock.lock()
            defer { lock.unlock() }
            return status
        }

        func become(_ next: AccessoryIdentityStatus) {
            lock.lock()
            status = next
            lock.unlock()
        }
    }

    /// 一道闸：导入器读文件读到一半停在这里，等用例放行（读文件可能很久：云盘上的要现去下载）。
    /// 等的那一头隔几毫秒看一眼、最多等十秒，不用续体：用例没放行的话红在断言上，不会停在这里不动。
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var lifted = false
        private var arrived = false

        /// 导入器到了闸前、还没放行。
        var isHolding: Bool {
            lock.lock()
            defer { lock.unlock() }
            return arrived && !lifted
        }

        private var isLifted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return lifted
        }

        private func arrive() {
            lock.lock()
            arrived = true
            lock.unlock()
        }

        func pass() async {
            arrive()
            for _ in 0..<2000 where !isLifted {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        func lift() {
            lock.lock()
            lifted = true
            lock.unlock()
        }
    }

    /// 交了文件就说两样齐了、存好了的导入器；存好的那一下做 `stored` 里的事（把证书的情形换成新的那一套）。
    /// 给了闸的：读到一半先停在闸前，放行了才存。
    private final class StoringImporter: AccessoryIdentityImporting, Sendable {
        private let gate: Gate?
        private let stored: @Sendable () -> Void

        init(gate: Gate? = nil, stored: @escaping @Sendable () -> Void) {
            self.gate = gate
            self.stored = stored
        }

        func add(files: [URL]) async -> AccessoryIdentityImportOutcome {
            await gate?.pass()
            stored()
            return AccessoryIdentityImportOutcome(stored: true)
        }

        func discardDraft() async {}

        func remove() async -> Bool { true }
    }

    private struct Rig {
        let world: DemoWorld
        let model: CastViewModel
        let car: ReceiverRow
        let identity: Identity
    }

    /// 投了一次、内容源说是 `ending` 这一种原因起不来，证书是 `status` 这一种情形；视图模型订着快照。
    /// 导入器存好的那一下，证书换成没过期的一套，内容源恢复正常。给了闸的，导入器读到一半停在闸前。
    private func failedRig(
        _ ending: ContentSourceEnding, identity status: AccessoryIdentityStatus, gate: Gate? = nil
    ) async throws -> Rig {
        let identity = Identity(status)
        let world = DemoWorld(clock: VirtualClock(), accessoryIdentity: { identity.current })
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == easyConn }
        }
        let listed = await world.controller.snapshot
        let car = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == easyConn })
        world.refuseCasts(because: ending)
        await world.controller.cast(to: car)
        try await world.waitUntil("这一次没成") { $0.session == nil && $0.lastFailure != nil }
        let failed = await world.controller.snapshot
        let importer = StoringImporter(gate: gate) {
            identity.become(fresh)
            world.refuseCasts(because: nil)
        }
        let model = CastViewModel(
            controller: world.controller, initial: failed, copy: .chineseSimplified,
            certificateImporter: importer)
        model.start()
        return Rig(world: world, model: model, car: car, identity: identity)
    }

    /// 手机没接受、导入的那一套已经过期：从失败的那一行点「更换 MFi 证书」，选了文件、存好了，接着投的就是那一台，
    /// 那一次失败不再提。视图模型存好之后不接着投的话，这里等不到新的会话，红。
    func testReplacingTheCertificateFromTheFailureCastsThatCarAgain() async throws {
        let rig = try await failedRig(.identityRejected, identity: expired)
        let before = await rig.world.controller.snapshot
        XCTAssertEqual(before.lastFailure?.reason, .identityRejected, "前提：上一次是手机没接受证书")

        rig.model.chooseCertificateFiles(thenCasting: rig.car.peer.id)
        XCTAssertTrue(rig.model.showsCertificatePicker, "点了就弹系统的文件选择")
        rig.model.certificateFilesPicked(.success([URL(fileURLWithPath: "/dev/null")]))

        let peer = rig.car.peer.id
        try await rig.world.waitUntil("存好了接着投那一台", seconds: 5) { $0.session?.peer.id == peer }
        let casting = await rig.world.controller.snapshot
        XCTAssertNil(casting.lastFailure, "证书换过了，那一次失败不再提")
        XCTAssertEqual(casting.accessoryIdentity, fresh, "快照里是新的那一套")
        await rig.world.controller.stopCasting()
    }

    /// 读文件的那一段可能很久。这期间用户自己点了「停止投屏」（或者投了别的）：存好之后证书照换、那一次失败照清，
    /// 可是不再替他投原来失败的那一台。视图模型不在
    /// 开始 / 停止的入口上把记着的那一台忘掉的话，这里放行之后会起一次新的投屏，红。
    func testReplacingDoesNotCastIfTheUserTappedStopWhileTheFilesWereBeingRead() async throws {
        let gate = Gate()
        let rig = try await failedRig(.identityRejected, identity: expired, gate: gate)

        rig.model.chooseCertificateFiles(thenCasting: rig.car.peer.id)
        rig.model.certificateFilesPicked(.success([URL(fileURLWithPath: "/dev/null")]))
        for _ in 0..<500 where !gate.isHolding {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(gate.isHolding, "前提：文件交出去了，还在读")
        XCTAssertTrue(rig.model.certificateReading, "界面上是「正在读取所选文件」")

        rig.model.stopCasting()
        gate.lift()

        try await rig.world.waitUntil("证书换过了、那一次失败清掉了", seconds: 5) { snapshot in
            snapshot.lastFailure == nil && snapshot.accessoryIdentity == fresh
        }
        // 清失败和（要是有的话）接着投排在同一条队上、挨着：清掉之后再等一会儿还没有会话，就是没投
        try await Task.sleep(nanoseconds: 300_000_000)
        let after = await rig.world.controller.snapshot
        XCTAssertNil(after.session, "读文件期间用户点过停止：存好了不替他投")
        XCTAssertFalse(rig.model.certificateReading)
    }

    /// 存好的那一下，那一台正好不在清单里。平常是这样碰到的：重新开始找的那一下清单先清空、车机一两拍之后才报
    /// 回来（回到前台就会重新找）；这里把车机的宣告撤掉再重新找一遍，稳稳停在「清单空着」上。证书照换、那一次
    /// 失败照清，视图模型把那一台交给控制器等着——它一报回来就投，不用再点一次。视图模型只认「存好的那一下它在
    /// 手里这份清单里」的话，这里既不等、也不投，红。
    func testReplacingCastsThatCarOnceItIsListedAgainIfItWasNotListedWhenTheCertificateWasStored()
        async throws
    {
        let gate = Gate()
        let rig = try await failedRig(.identityRejected, identity: expired, gate: gate)
        let peer = rig.car.peer.id

        rig.model.chooseCertificateFiles(thenCasting: peer)
        rig.model.certificateFilesPicked(.success([URL(fileURLWithPath: "/dev/null")]))
        for _ in 0..<500 where !gate.isHolding {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(gate.isHolding, "前提：文件交出去了，还在读")

        // 撤了宣告再重新找一遍：这一轮从头到尾没有它，更早那几轮晚到的不算数——清单空着不会再变。
        rig.world.withdrawCar()
        await rig.world.controller.startDiscovery()
        for _ in 0..<500 where !rig.model.snapshot.receivers.rows.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(rig.model.snapshot.receivers.rows.isEmpty, "前提：视图模型手里的清单空着")
        gate.lift()

        try await rig.world.waitUntil("证书换过了，等着那一台重新出现", seconds: 5) { snapshot in
            snapshot.lastFailure == nil && snapshot.accessoryIdentity == fresh
                && snapshot.awaitedReceiver?.peer.id == peer
        }
        let waiting = await rig.world.controller.snapshot
        XCTAssertNil(waiting.session, "它不在清单里：先等着")
        XCTAssertEqual(waiting.awaitedReceiver?.state, .waiting)

        rig.world.announceCar()
        try await rig.world.waitUntil("它一报回来就投", seconds: 5) { $0.session?.peer.id == peer }
        await rig.world.controller.stopCasting()
    }

    /// 读文件的那一段里用户把这台车机删了：存好之后证书照换、那一次失败照清，可是不再投它——它还在网络上
    /// 报着到、清单里有它那一行，视图模型不在删车时把记着的那一台忘掉的话，放行之后投的就是刚删掉的那一台，红。
    func testReplacingDoesNotCastACarThatWasDeletedWhileTheFilesWereBeingRead() async throws {
        let gate = Gate()
        let rig = try await failedRig(.identityRejected, identity: expired, gate: gate)

        rig.model.chooseCertificateFiles(thenCasting: rig.car.peer.id)
        rig.model.certificateFilesPicked(.success([URL(fileURLWithPath: "/dev/null")]))
        for _ in 0..<500 where !gate.isHolding {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(gate.isHolding, "前提：文件交出去了，还在读")

        // 界面上「删除此车机」只给用过的车机；这里的车机没投成过，走的是同一个入口。
        let deleted = await rig.model.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: rig.car.peer))
        XCTAssertTrue(deleted, "前提：没在投，删得掉")
        let peer = rig.car.peer.id
        XCTAssertTrue(
            rig.model.snapshot.receivers.rows.contains { $0.peer.id == peer }, "前提：它还在清单里（还在网络上）")
        gate.lift()

        try await rig.world.waitUntil("证书换过了、那一次失败清掉了", seconds: 5) { snapshot in
            snapshot.lastFailure == nil && snapshot.accessoryIdentity == fresh
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let after = await rig.world.controller.snapshot
        XCTAssertNil(after.session, "读文件期间这台车机被删了：存好了不投它")
    }

    /// 同一个失败，从设置里（不带「接着投哪一台」）导入：证书换过了，那一次失败清掉，可是不替用户投。
    func testImportingWithoutComingFromTheFailureDoesNotCast() async throws {
        let rig = try await failedRig(.identityRejected, identity: expired)

        rig.model.chooseCertificateFiles()
        rig.model.certificateFilesPicked(.success([URL(fileURLWithPath: "/dev/null")]))

        try await rig.world.waitUntil("那一次失败清掉了", seconds: 5) { snapshot in
            snapshot.lastFailure == nil && snapshot.accessoryIdentity == fresh
        }
        // 清失败和（要是有的话）接着投排在同一条队上、挨着：清掉之后再等一会儿还没有会话，就是没投
        try await Task.sleep(nanoseconds: 300_000_000)
        let after = await rig.world.controller.snapshot
        XCTAssertNil(after.session, "不是从失败那里点进来的：存好了不替用户投")
    }

    /// 存着的那一套这一刻读不出、所以没投成；之后读得出来了，点「重试」只是把证书再读一遍：状态变成「已导入」，
    /// 可是那一次失败还在——证书没有换过，界面还该说上一次为什么没成。对照：真的换了一套（导入成了的那一句）才清。
    /// 「重试」要是叫成了「换过了」那一句，这里的失败就被清掉，红。
    func testRetryOnlyReadsTheCertificateAgainAndKeepsTheFailure() async throws {
        let rig = try await failedRig(.identityUnreadable, identity: .unreadable)
        let before = await rig.world.controller.snapshot
        XCTAssertEqual(before.lastFailure?.reason, .identityUnreadable)
        XCTAssertEqual(before.accessoryIdentity, .unreadable)

        rig.identity.become(fresh)
        rig.model.rereadCertificate()
        try await rig.world.waitUntil("重读之后状态是已导入", seconds: 5) { $0.accessoryIdentity == fresh }
        let reread = await rig.world.controller.snapshot
        XCTAssertEqual(reread.lastFailure?.reason, .identityUnreadable, "只是再读了一遍：上一次为什么没成还在")

        await rig.world.controller.accessoryIdentityChanged()
        let changed = await rig.world.controller.snapshot
        XCTAssertNil(changed.lastFailure, "对照：导入 / 更换成了的那一句才把那一次失败清掉")
    }
}
#endif
