import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarLifeSink

/// 一个 UDP 端口给几个使用者合用（`SharedDatagramPort`）：人人都收到每个报、各走各的、最后一个走才放端口。
final class SharedDatagramPortTests: XCTestCase {
    private static let phone = "192.168.43.1"
    private static let car = "192.168.43.77"
    private static let sharedEndpoint = DatagramEndpoint(host: phone, port: 8999)

    private struct World {
        let lan = InMemoryDatagramNetwork()
        let shared = SharedDatagramPort(port: 8999)
        var phone: InMemoryDatagramNetwork.Host { lan.host(SharedDatagramPortTests.phone) }

        func carSocket() throws -> (socket: any DatagramSocket, log: StreamLog<DatagramPacket>) {
            let socket = try lan.host(SharedDatagramPortTests.car).bind(port: 0, options: DatagramOptions())
            return (socket, StreamLog(socket.incoming))
        }
    }

    func testEveryMemberReceivesEveryDatagram() async throws {
        let world = World()
        let first = try await unwrap(world.shared.join(world.phone))
        let second = try await unwrap(world.shared.join(world.phone))
        XCTAssertEqual(world.shared.memberCount, 2)
        XCTAssertEqual(world.lan.activeSocketCount, 1, "真正的端口只绑了一次")
        XCTAssertEqual(first.localPort, 8999)
        let atFirst = StreamLog(first.incoming)
        let atSecond = StreamLog(second.incoming)
        let car = try world.carSocket()

        for byte in UInt8(1)...3 { try await car.socket.send(Data([byte]), to: Self.sharedEndpoint) }
        let one = try await atFirst.wait(count: 3, "第一个使用者收齐")
        let two = try await atSecond.wait(count: 3, "第二个使用者收齐")
        XCTAssertEqual(one.map(\.data), [Data([1]), Data([2]), Data([3])])
        XCTAssertEqual(one, two, "两边收到的一样：内容、顺序、来源")

        await first.close()
        await second.close()
        await car.socket.close()
        XCTAssertEqual(world.lan.activeSocketCount, 0)
    }

    func testAnyMemberCanReplyFromTheSharedPort() async throws {
        let world = World()
        let first = try await unwrap(world.shared.join(world.phone))
        let second = try await unwrap(world.shared.join(world.phone))
        let car = try world.carSocket()
        let carEndpoint = DatagramEndpoint(host: Self.car, port: car.socket.localPort)

        try await first.send(Data("一".utf8), to: carEndpoint)
        try await second.send(Data("二".utf8), to: carEndpoint)
        let received = try await car.log.wait(count: 2, "车机收到两个使用者各发的一个")
        XCTAssertEqual(received.map(\.data), [Data("一".utf8), Data("二".utf8)])
        XCTAssertEqual(Set(received.map(\.from)), [Self.sharedEndpoint], "都是从 8999 发出的")

        await first.close()
        await second.close()
        await car.socket.close()
    }

    func testLeavingMemberDoesNotDisturbTheOthersAndTheLastOneReleasesThePort() async throws {
        let world = World()
        let first = try await unwrap(world.shared.join(world.phone))
        let second = try await unwrap(world.shared.join(world.phone))
        let atFirst = StreamLog(first.incoming)
        let atSecond = StreamLog(second.incoming)
        let car = try world.carSocket()

        await first.close()
        await first.close()
        try await waitUntil("离开的使用者的接收流结束") { atFirst.isFinished }
        XCTAssertEqual(world.shared.memberCount, 1)
        XCTAssertEqual(world.lan.activeSocketCount, 2, "还有人在用：端口不放（另一个是车机的）")
        do {
            try await first.send(Data([1]), to: DatagramEndpoint(host: Self.car, port: car.socket.localPort))
            XCTFail("离开之后发送应报 closed")
        } catch let error as DatagramError {
            XCTAssertEqual(error, .closed)
        }

        try await car.socket.send(Data([7]), to: Self.sharedEndpoint)
        let received = try await atSecond.wait(count: 1, "留下的使用者照常收")
        XCTAssertEqual(received[0].data, Data([7]))
        XCTAssertEqual(atFirst.elements, [], "离开的那个不再收到")

        await second.close()
        XCTAssertEqual(world.shared.memberCount, 0)
        XCTAssertEqual(world.lan.activeSocketCount, 1, "最后一个离开：端口放掉了，只剩车机的")
        let alone = try world.phone.bind(port: 8999, options: DatagramOptions())
        await alone.close()
        await car.socket.close()
    }

    func testPortTakenByAnotherAppMeansNoMembershipUntilItIsFreed() async throws {
        let world = World()
        let otherApp = try world.phone.bind(port: 8999, options: DatagramOptions())
        let refused = await world.shared.join(world.phone)
        XCTAssertNil(refused, "端口被别的 App 占着")
        XCTAssertEqual(world.shared.memberCount, 0)

        await otherApp.close()
        let member = try await unwrap(world.shared.join(world.phone))
        XCTAssertEqual(world.lan.activeSocketCount, 1)
        await member.close()
        XCTAssertEqual(world.lan.activeSocketCount, 0)
    }

    /// 最后一个刚走、端口正在放，新的使用者就来了：等放完再重新绑，不会因为「端口还占着」而进不来。
    func testJoiningWhileThePortIsBeingReleasedWaitsAndSucceeds() async throws {
        let world = World()
        for round in 0..<300 {
            let leaving = try await unwrap(world.shared.join(world.phone))
            async let left: Void = leaving.close()
            async let joined = world.shared.join(world.phone)
            let (_, member) = await (left, joined)
            let entered = try XCTUnwrap(member, "第 \(round) 轮：新使用者应当进得来")
            XCTAssertEqual(world.lan.activeSocketCount, 1)
            await entered.close()
            XCTAssertEqual(world.lan.activeSocketCount, 0, "第 \(round) 轮：都走了端口就放掉")
        }
    }

    /// 许多使用者同时进进出出：不丢成员、不重复绑定，最后端口放掉。
    func testManyMembersComingAndGoingAtOnce() async throws {
        let world = World()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<100 {
                        guard let member = await world.shared.join(world.phone) else {
                            XCTFail("合用端口进不去")
                            return
                        }
                        await Task.yield()
                        await member.close()
                    }
                }
            }
        }
        XCTAssertEqual(world.shared.memberCount, 0)
        XCTAssertEqual(world.lan.activeSocketCount, 0)
    }

    private func unwrap(
        _ socket: (any DatagramSocket)?, file: StaticString = #filePath, line: UInt = #line
    ) throws -> any DatagramSocket {
        try XCTUnwrap(socket, "应当进得了合用端口", file: file, line: line)
    }
}
