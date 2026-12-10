import BrowserReceiver
import CarLifeSink
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 手机上要听的端口被别的应用占着（比如后台还开着另一个投屏应用）：用户看到的原因是「端口被占用」——
/// 建议是关掉别的投屏应用——而不是「无法访问车机」（那句的建议是去查手机和车机在不在同一个网络）。
///
/// 真的宿经真的控制器走一遍，只有网络是内存里的。亿连的宿自己会把这种情况报成「端口开不起来、是被占着」，
/// 有它自己的用例；CarLife 和车机浏览器的宿是把传输层的「本地地址已被占用」原样抛上来的，这里验的是这两种。
final class LocalPortTakenThroughControllerTests: XCTestCase {
    private func controller(_ world: FaultWorld, casting sink: any ProjectionSink) -> CastController {
        CastController(
            CastEnvironment(
                runtime: world.env, sinks: [sink],
                sources: [SourceOption(id: SourceID("scripted")) { ScriptedSource() }],
                store: InMemoryKeyValueStore()))
    }

    private func endedInFailure(_ controller: CastController) async throws -> CastFailure {
        try await waitUntil("这一次以失败结束") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastFailure != nil
        }
        let failure = await controller.snapshot.lastFailure
        return try XCTUnwrap(failure)
    }

    /// CarLife 要在手机上听七个固定端口；其中一个被占着（这里占的是第四个，前三个它已经开起来了）。
    func testCarLifeWithOneOfItsPortsTakenSaysThePortIsInUse() async throws {
        let world = FaultWorld()
        let squatter = try world.wire.listen(on: TransportEndpoint("phone:\(CarLifeSink.channelPorts[3])"))
        let sink = CarLifeSink(
            handshakeTimeoutNanos: 2_000_000_000, random: { Data(repeating: 7, count: $0) })
        let controller = controller(world, casting: sink)

        try await controller.cast(toHost: "carlife-car", port: 7999, via: sink.id)
        let failure = try await endedInFailure(controller)
        XCTAssertEqual(failure.stage, .link)
        XCTAssertEqual(failure.reason, .localPortInUse)
        let ended = try XCTUnwrap(world.notes.notes(about: "cast.end").first)
        XCTAssertEqual(
            [ended["cause"], ended["stage"], ended["reason"]], ["failed", "link", "localPortInUse"])

        await squatter.close()
        await world.assertNothingLeftBehind("CarLife 的端口被占")
    }

    /// 车机浏览器这一种要在手机上听一个固定端口；被占着。
    func testTheBrowserReceiverWithItsPortTakenSaysThePortIsInUse() async throws {
        let world = FaultWorld()
        let squatter = try world.wire.listen(on: TransportEndpoint("phone:8080"))
        var configuration = BrowserHTTPListener.Configuration()
        configuration.additionalHosts = ["phone"]
        let sink = BrowserReceiverSink.http(port: 8080, bind: "phone", configuration: configuration)
        let controller = controller(world, casting: sink)
        await controller.startDiscovery()
        try await waitUntil("车机浏览器那一行出现") { await controller.snapshot.receivers.rows.count == 1 }
        let row = await controller.snapshot.receivers.rows.first

        await controller.cast(to: try XCTUnwrap(row))
        let failure = try await endedInFailure(controller)
        XCTAssertEqual(failure.stage, .link)
        XCTAssertEqual(failure.reason, .localPortInUse)

        await controller.stopDiscovery()
        await squatter.close()
        await world.assertNothingLeftBehind("车机浏览器的端口被占")
    }
}
