import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

private let narrow = NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: false)
private let wide = NegotiatedFormat(width: 2336, height: 816, fps: 60, videoCodec: .h264, hasAudio: false)

/// 车机现在记着的格式（和控制器用的是同一份存储）。
private func remembered(_ world: World, _ row: ReceiverRow) -> NegotiatedFormat? {
    ReceiverMemory(store: world.store).lastFormat(of: row.peer)
}

/// 控制器替每台接收端记着上次出画面时谈成的画面格式（`ReceiverMemory.lastFormat`）：下一次投这一台，
/// 内容源可以在连上它之前就按这个尺寸准备。整条链路是真的：内容源 → 编排器 → 亿连宿 → 虚拟车机。
final class CastControllerFormatMemoryTests: XCTestCase {
    private func discoverCar(_ world: World, _ controller: CastController) async throws -> ReceiverRow {
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        return try unwrap(await controller.snapshot.receivers.rows.first)
    }

    /// 出了画面才记（和「上次用的接收端」同一个时刻）：连上了、还在等第一帧的时候不记。
    func testTheFormatIsRememberedOnceTheCastShowsPicture() async throws {
        let world = World(picturesLater: true)
        let car = world.startCar()
        let controller = world.controller()
        let row = try await discoverCar(world, controller)
        await controller.cast(to: row)
        try await waitUntil("连上了，在等第一帧") {
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return world.captures.latestSource?.isStarted == true
        }
        XCTAssertNil(remembered(world, row), "还没出画面：不记")

        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        try await waitUntil("记下了这台车机的格式") { remembered(world, row) == narrow }
        await controller.stopCasting()
        XCTAssertEqual(remembered(world, row), narrow, "停了之后还记着")
    }

    /// 出着画面时车机换了布局：记的跟着换成新的。
    func testAResizeInTheMiddleOfACastUpdatesWhatIsRemembered() async throws {
        let world = World()
        let car = world.startCar()
        let controller = world.controller()
        let row = try await discoverCar(world, controller)
        await controller.cast(to: row)
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        try await waitUntil("记下了原来的格式") { remembered(world, row) == narrow }

        await car.reconfigure(width: 2348, height: 816)
        try await waitUntil("记的换成了新的格式") { remembered(world, row) == wide }
        await controller.stopCasting()
    }

    /// 忘掉这台接收端时，记着的格式一起忘。
    func testForgettingTheReceiverForgetsItsFormat() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        let row = try await discoverCar(world, controller)
        await controller.cast(to: row)
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        try await waitUntil("记下了格式") { remembered(world, row) == narrow }
        await controller.stopCasting()

        let deleted = await controller.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: row.peer))
        XCTAssertTrue(deleted)
        XCTAssertNil(remembered(world, row))
    }
}
