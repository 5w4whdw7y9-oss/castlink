import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 事件通道（加密 HID 上行）的保序性。
///
/// HAP 帧的 nonce 是逐帧递增的计数器：线上只要有两帧次序颠倒，对端解密即失败，
/// 通道从此作废——表现为「触控/按键突然失灵，直到重连」。所以高频输入下必须逐帧保序。
final class EventChannelOrderingTests: XCTestCase {
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private let startCode = Data([0, 0, 0, 1])

    private struct ChannelNeverCameUp: Error {}

    /// 起一条完整的回环会话（配对 + SETUP + 事件通道），返回源与虚拟手机。
    private func makeSession(connectionID: UInt64) async throws -> (
        CarPlayLoopbackSource, VirtualCarPlayPhone
    ) {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        _ = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: connectionID)
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps,
            frames: [startCode + Data([0x65, 0x88, 0x01])], closeMedia: false)

        // 事件通道在 SETUP 之后异步挂接，挂接前的命令按设计被丢弃：先用探针确认通道可用。
        // 探针是 setNightMode，与下面断言的 hidSendReport 序列互不干扰。
        let deadline = Date().addingTimeInterval(20)
        while await phone.commands.count() == 0 {
            guard Date() < deadline else { throw ChannelNeverCameUp() }
            await source.inject(.nightMode(false))
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return (source, phone)
    }

    /// 画面一出来就操作：第一帧到达后立刻注入的输入不能因为「事件通道还没挂好」而落空。
    /// 事件通道只依赖配对密钥，应当早在投屏流建立（两次控制面往返之后）之前就挂接完毕。
    func testFirstInputAfterFirstFrameIsDelivered() async throws {
        for round in 0..<60 {
            let fabric = InMemoryFabric()
            let env = RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
            let accessory = CarPlayCrypto.generateEd25519()
            let controller = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone".utf8)
            let source = CarPlayLoopbackSource(
                accessoryID: Data("castlink".utf8),
                accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controller.publicKey])
            let frames = try await source.start(prefer: .hd1080p30, env: env)
            let phone = VirtualCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controller.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: UInt64(300 + round))
            _ = try await phone.project(
                env: env, host: "carplay-receiver", sps: sps, pps: pps,
                frames: [startCode + Data([0x65, 0x88, 0x01])], closeMedia: false)
            for await frame in frames {
                if case .video = frame { break }
            }

            await source.inject(.key(KeyEvent(.next)))
            let reports = await awaitReports(phone, 2, timeoutSeconds: 5)
            XCTAssertEqual(
                reports, [Data([0x04]), Data([0x00])], "第 \(round) 轮：首帧后的第一次按键丢了")
            await source.stop()
            if reports.count != 2 { break }
        }
    }

    /// 手机按到达次序收到的 HID 上报载荷。
    private func hidReports(_ phone: VirtualCarPlayPhone) async -> [Data] {
        await phone.commands.received.compactMap { command in
            guard case .dict(let fields) = command, fields["type"] == .string("hidSendReport"),
                case .data(let report)? = fields["hidReport"]
            else { return nil }
            return report
        }
    }

    /// 限时等手机收到 `target` 条 HID 上报；超时也返回已到的部分，由调用方断言失败（不跳过）。
    private func awaitReports(
        _ phone: VirtualCarPlayPhone, _ target: Int, timeoutSeconds: Double = 20
    ) async -> [Data] {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var reports = await hidReports(phone)
        while reports.count < target, Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
            reports = await hidReports(phone)
        }
        return reports
    }

    /// 连续的按下/抬起（每条都是状态跳变，不可合并）必须全部、按序到达手机。
    func testRapidTouchTransitionsArriveCompleteAndInOrder() async throws {
        let (source, phone) = try await makeSession(connectionID: 201)
        let total = 1800
        for i in 0..<total {
            let phase: TouchEvent.Phase = i % 2 == 0 ? .began : .ended
            // 像素除以宽得到归一化值；换算回 HID 坐标时取最近的整数，正好还是 i。
            let point = NormalizedPoint(x: Double(i) / 1920.0, y: 0.5)
            await source.inject(.touch(TouchEvent(phase: phase, point: point)))
        }

        let reports = await awaitReports(phone, total)
        XCTAssertEqual(
            reports.count, total,
            "事件通道中途作废：只到了 \(reports.count)/\(total) 条（线上乱序导致对端解密失败）")
        for (index, report) in reports.enumerated() {
            guard report.count >= 6 else { return XCTFail("第 \(index) 条触控上报过短") }
            let x = Int(report[report.startIndex + 2]) | Int(report[report.startIndex + 3]) << 8
            let tip = report[report.startIndex + 1]
            guard x == index, tip == (index % 2 == 0 ? 1 : 0) else {
                return XCTFail("第 \(index) 条应为 x=\(index)，实际 x=\(x) tip=\(tip)（次序被打乱）")
            }
        }
        await source.stop()
    }

    /// 成对的「按下 + 释放」（方向盘切歌、旋钮、Siri 都是这种模式）反复触发，每一对都必须按序到达。
    func testPressReleasePairsNeverSwap() async throws {
        let (source, phone) = try await makeSession(connectionID: 202)
        let pairs = 600
        for _ in 0..<pairs {
            await source.inject(.key(KeyEvent(.next)))
        }

        let reports = await awaitReports(phone, pairs * 2)
        XCTAssertEqual(
            reports.count, pairs * 2, "事件通道中途作废：只到了 \(reports.count)/\(pairs * 2) 条")
        for (index, report) in reports.enumerated() {
            let expected = index % 2 == 0 ? Data([0x04]) : Data([0x00])
            guard report == expected else {
                return XCTFail("第 \(index) 条应为\(index % 2 == 0 ? "按下" : "释放")，实际 \(Array(report))")
            }
        }
        await source.stop()
    }

    /// 双指捏合整链：两根手指的事件经回环源到手机后，每份 HID 报告都带全两指状态
    /// （第二指落下时第一指仍按着；一指抬起不影响另一指）。
    func testTwoFingerPinchReachesPhoneWithBothContacts() async throws {
        let (source, phone) = try await makeSession(connectionID: 204)
        func touch(_ phase: TouchEvent.Phase, _ x: Double, _ y: Double, finger: Int) async {
            let point = NormalizedPoint(x: x / 1920.0, y: y / 1080.0)
            await source.inject(.touch(TouchEvent(phase: phase, point: point, pointerID: finger)))
        }
        await touch(.began, 600, 500, finger: 0)
        await touch(.began, 1300, 500, finger: 1)
        await touch(.ended, 1300, 500, finger: 1)
        await touch(.ended, 600, 500, finger: 0)

        let reports = await awaitReports(phone, 4)
        XCTAssertEqual(reports.count, 4, "应收到 4 条双指 HID 报告，实际 \(reports.count)")
        guard reports.count == 4 else { return await source.stop() }
        // 每槽 6 字节：[槽号, 按下, xL, xH, yL, yH]；600=0x0258，1300=0x0514，500=0x01F4。
        let finger0Down: [UInt8] = [0, 1, 0x58, 0x02, 0xF4, 0x01]
        let finger0Up: [UInt8] = [0, 0, 0x58, 0x02, 0xF4, 0x01]
        let finger1Untouched: [UInt8] = [1, 0, 0, 0, 0, 0]
        let finger1Down: [UInt8] = [1, 1, 0x14, 0x05, 0xF4, 0x01]
        let finger1Up: [UInt8] = [1, 0, 0x14, 0x05, 0xF4, 0x01]
        XCTAssertEqual(
            reports,
            [
                Data(finger0Down + finger1Untouched),
                Data(finger0Down + finger1Down),
                Data(finger0Down + finger1Up),
                Data(finger0Up + finger1Up),
            ])
        await source.stop()
    }

    /// 多个任务同时注入（控制通道触控 + 业务通道按键并发到达是常态）：
    /// 各自的先后次序可以交错，但通道不能因此作废，命令一条都不能少。
    func testConcurrentInjectorsKeepChannelAlive() async throws {
        let (source, phone) = try await makeSession(connectionID: 203)
        let injectors = 8
        let perInjector = 150
        await withTaskGroup(of: Void.self) { group in
            for injector in 0..<injectors {
                group.addTask {
                    for i in 0..<perInjector {
                        let point = NormalizedPoint(x: Double(i) / 1920.0, y: Double(injector) / 1080.0)
                        await source.inject(.touch(TouchEvent(phase: .began, point: point)))
                    }
                }
            }
        }

        let total = injectors * perInjector
        let reports = await awaitReports(phone, total)
        XCTAssertEqual(reports.count, total, "并发注入后只到了 \(reports.count)/\(total) 条")

        // 每个注入者自己的序列必须保持递增（y 标识注入者，x 是它的序号）。
        var nextExpected = [Int](repeating: 0, count: injectors)
        for report in reports {
            guard report.count >= 6 else { return XCTFail("触控上报过短") }
            let x = Int(report[report.startIndex + 2]) | Int(report[report.startIndex + 3]) << 8
            let y = Int(report[report.startIndex + 4]) | Int(report[report.startIndex + 5]) << 8
            guard y < injectors, x == nextExpected[y] else {
                return XCTFail("注入者 \(y) 的序列乱了：期望 \(y < injectors ? nextExpected[y] : -1)，实际 \(x)")
            }
            nextExpected[y] += 1
        }
        await source.stop()
    }
}
