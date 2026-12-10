import Foundation
import XCTest

/// App 的组合根（`App/CastLinkApp/`）把哪些东西接给了控制器。
///
/// 组合根不是 SwiftPM 模块，用例调不到它，只能读它的源码文字。为什么要看：控制器要的东西里不少是「不给也行」的——
/// 不给的时候那一段默默地什么都不做，用例又都是自己搭台子、自己接，于是组合根漏接一项时所有用例照样绿，
/// 只有真机上那件事不发生（蓝牙里车机给的热点一直存不下来，就是组合根没把热点库交给控制器）。
///
/// 两条：
/// - 控制器环境和运行环境里的每一项，要么在组合根里接了，要么登记在这里「有意不接」的短表里。以后新加一项而
///   组合根忘了接，当场红。
/// - 别的用例没看着的那几处接线，按句子钉住。
final class CompositionRootWiringTests: XCTestCase {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// 去掉整行的注释：注释里提到一句不算接了。
    private func code(_ path: String) throws -> String {
        let text = try String(contentsOf: Self.repository.appendingPathComponent(path), encoding: .utf8)
        return
            text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// 一个类型的定义里（到它的 `init` 为止）声明的属性名，按声明的先后。
    private func properties(of type: String, in path: String) throws -> [String] {
        let text = try code(path)
        let opening = try XCTUnwrap(text.range(of: "public struct \(type)"), "\(path) 里没有 \(type)")
        let rest = text[opening.upperBound...]
        let body = rest.range(of: "    public init(").map { rest[..<$0.lowerBound] } ?? rest
        return body.split(separator: "\n").compactMap { line -> String? in
            let words = line.trimmingCharacters(in: .whitespaces).split(separator: " ")
            guard words.count >= 3, words[0] == "public", words[1] == "var" || words[1] == "let" else {
                return nil
            }
            return String(words[2].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
        }
    }

    /// 组合根里造某个东西的那一句里给了哪些参数：从 `名字(` 起到这一句结束。
    private func arguments(of call: String, in text: String) throws -> String {
        let opening = try XCTUnwrap(text.range(of: "\(call)("), "组合根里没有造 \(call)")
        var depth = 1
        var end = opening.upperBound
        while end < text.endIndex, depth > 0 {
            if text[end] == "(" { depth += 1 }
            if text[end] == ")" { depth -= 1 }
            end = text.index(after: end)
        }
        return String(text[opening.upperBound..<end])
    }

    func testEveryPartOfTheControllerEnvironmentIsWiredOrLeftOutOnPurpose() throws {
        let environment = try code("App/CastLinkApp/LiveEnvironment.swift")
        let app = try code("App/CastLinkApp/CastLinkApp.swift")
        let given = try arguments(of: "CastEnvironment", in: environment)
        // 有意不接的，各自的理由：
        let leftOut: [String: String] = [
            "wallClock": "默认就是真的钟；只有用例换成脚本化的",
            "reconnect": "用默认的重连策略",
        ]
        let names = try properties(of: "CastEnvironment", in: "Sources/AppCore/CastController.swift")
        XCTAssertGreaterThanOrEqual(names.count, 18, "没读全控制器环境的定义：\(names)")
        for name in names {
            let wired =
                given.contains("\(name): ") || environment.contains("environment.\(name) =")
                || app.contains("environment.\(name) =")
            if leftOut[name] != nil {
                XCTAssertFalse(wired, "\(name) 已经在组合根里接了，把它从「有意不接」的表里拿掉")
            } else {
                XCTAssertTrue(
                    wired,
                    "控制器环境的 \(name) 组合根没接：不接的话控制器里用它的那一段默默不做。要么在 App/CastLinkApp 里接上，"
                        + "要么登记进这条用例「有意不接」的表里并写明理由")
            }
        }
        for name in leftOut.keys {
            XCTAssertTrue(names.contains(name), "「有意不接」的表里有 \(name)，控制器环境里已经没有这一项了")
        }
    }

    func testEveryPortOfTheRuntimeIsGiven() throws {
        let environment = try code("App/CastLinkApp/LiveEnvironment.swift")
        let given = try arguments(of: "RuntimeEnv", in: environment)
        let names = try properties(of: "RuntimeEnv", in: "Sources/CastLinkCore/RuntimeEnv.swift")
        XCTAssertGreaterThanOrEqual(names.count, 10, "没读全运行环境的定义：\(names)")
        for name in names {
            XCTAssertTrue(given.contains("\(name): "), "运行环境的 \(name) 组合根没给：这个口子上的事在真机上不发生")
        }
    }

    func testTheLinesNothingElseWatchesAreStillThere() throws {
        let environment = try code("App/CastLinkApp/LiveEnvironment.swift")
        for wired in [
            // 设置里「实验功能」那一组拨了要生效，靠这一句把新值送到内容源和接收端读的那一份里。
            "environment.experimentsChanged = { experiments.replace(with: $0) }",
            // 投着进后台不被挂起。
            "keepAlive = LiveKeepAlive(clock: clock, notes: notes)",
            // 连成过的车机地址跨启动记着。
            "endpointMemory: EasyConnEndpointMemory(store: store),",
            // 造车载界面那个源时：存储（网段护栏的记忆）、热点库、调试给的热点、实验功能，四样都交过去。
            "notes: notes, clock: clock, localAddresses: addresses, store: store, carWiFi: carWiFi,",
            "wifiOverride: wifiOverride, experiments: experiments)",
            // 证书此刻的情形、重填热点后清旧网段。
            "ExperimentalCarPlayRegistration.makeAccessoryIdentityStatusProvider()",
            "ExperimentalCarPlayRegistration.forgetRememberedWiFiSubnet(networkName, in: store)",
        ] {
            XCTAssertTrue(environment.contains(wired), "LiveEnvironment.swift 里没有 \(wired)")
        }
        let app = try code("App/CastLinkApp/CastLinkApp.swift")
        for wired in [
            // 组合根把现场记录、热点库、调试给的热点交给造环境的那一句。
            "notes: diagnostics?.notes, carWiFi: carWiFi, wifiOverride: wifiOverride,",
            "environment.autoConnectBlocker = CarWiFiForCast.autoConnectBlocker(",
            // 界面模型：导出记录、热点表单、导入证书三样各要一个。
            "diagnostics: diagnostics?.setup, carWiFi: carWiFi,",
            "certificateImporter: certificateImporter,",
            // 设备状况、进程被冻过：造了还要开。
            "let watcher = DeviceConditionWatcher(notes: notes)\n            watcher.start()",
            "let frozen = FreezeWatch(clock: SystemClock(), wallClock: { Date() }, notes: notes)\n            frozen.start()",
            // 没接住的异常、系统说要结束进程：各记一笔并写到盘上。
            "ExperimentalCarPlayRegistration.installExceptionRecorder(notes: notes, flush: { app.flush() })",
            "forName: UIApplication.willTerminateNotification, object: nil, queue: nil",
        ] {
            XCTAssertTrue(app.contains(wired), "CastLinkApp.swift 里没有 \(wired)")
        }
    }
}
