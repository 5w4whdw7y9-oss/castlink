import Foundation
import XCTest

/// App 工程这一侧和车载界面有关的几件事，Linux 上也钉得住的部分：工程只有一个 App 目标并且带着车载界面；
/// 它声明了要广播的服务类型；加进工程的东西都带着裁剪记号。
final class AppProjectShapeTests: XCTestCase {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func text(_ relative: String) throws -> String {
        try String(contentsOf: Self.repository.appendingPathComponent(relative), encoding: .utf8)
    }

    /// iOS 只许 App 广播、浏览 Info.plist 里声明过的服务类型。车载界面要广播 `_airplay._tcp`，手机靠它认出我们；
    /// 会话期间还浏览 `_carplay-ctrl._tcp`（只数手机那一侧的控制服务出没出现）。
    func testTheAppDeclaresTheServiceTypeTheInCarInterfaceAdvertises() throws {
        let data = try Data(contentsOf: Self.repository.appendingPathComponent("App/CastLinkApp/Info.plist"))
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
        let declared = try XCTUnwrap(plist["NSBonjourServices"] as? [String])
        XCTAssertEqual(declared, ["_EasyConn._tcp", "_easyconn._tcp", "_airplay._tcp", "_carplay-ctrl._tcp"])
        // 车载界面加的那两行都带着裁剪记号：整块裁掉车载界面之后，App 不再声明它用不着的服务类型。
        let lines = try text("App/CastLinkApp/Info.plist").split(separator: "\n")
        for type in ["_airplay._tcp", "_carplay-ctrl._tcp"] {
            let line = try XCTUnwrap(lines.first { $0.contains(type) }, type)
            XCTAssertTrue(line.contains("[裁:CarPlay同机]"), String(line))
        }
    }

    func testTheProjectHasOneAppTargetAndItCarriesTheInCarInterface() throws {
        let project = try text("App/CastLink.xcodeproj/project.pbxproj")
        let lines = project.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(lines.filter { $0 == "isa = PBXNativeTarget;" }.count, 1, "只该有 CastLink 一个目标")
        XCTAssertFalse(project.contains("CastLinkExperimental"))
        XCTAssertEqual(lines.filter { $0 == "INFOPLIST_FILE = CastLinkApp/Info.plist;" }.count, 2)
        for product in ["CarPlaySameDevice in Frameworks */,", "CarPlaySameDeviceApple in Frameworks */,"] {
            XCTAssertEqual(lines.filter { $0.contains(product) }.count, 1, "没有链上 \(product)")
        }
        XCTAssertEqual(
            lines.filter { $0.contains("CASTLINK_EXPERIMENTAL_CARPLAY") }.count, 2, "两种配置都要打开那一块代码")
        // 打包时放配件身份的那个脚本阶段。
        XCTAssertEqual(lines.filter { $0.contains("Tools/xcode/embed-identity.sh") }.count, 1)
        XCTAssertTrue(
            FileManager.default.isExecutableFile(
                atPath: Self.repository.appendingPathComponent("Tools/xcode/embed-identity.sh").path))
    }

    /// 带不带配件证书那一项，工程设置里明写着默认「带」，只写一处，并且写在引入本地设置的那一行之前——本地那一份
    /// 写了 NO 才盖得过它。明写的用处：没人给的时候，不靠终端里碰巧有没有一个同名的环境变量。
    func testTheProjectSaysOutrightThatPackagesCarryTheIdentityUnlessToldOtherwise() throws {
        let lines = try text("App/CastLink.xcconfig").split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let setting = try XCTUnwrap(lines.firstIndex(of: "CASTLINK_EMBED_IDENTITY = YES"))
        let include = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("#include") })
        XCTAssertLessThan(setting, include)
        XCTAssertEqual(lines.filter { $0.hasPrefix("CASTLINK_EMBED_IDENTITY") }.count, 1)
        // 不签名整编的那个脚本在命令行上明说不带。
        XCTAssertTrue(try text("Tools/xcode/build-ios.sh").contains(" CASTLINK_EMBED_IDENTITY=NO "))
    }

    /// 设置里「投屏协议」列的是组合根注册了的接收端。演示世界里三种都有，真机版的组合根只在 Mac 上编——
    /// 实验开关去掉之后 CL 一直挂在一个没人传的参数上，真机上那一栏就少了它。这里按源码钉住：
    /// 三种都注册、各一次、次序 EasyConn、CL、浏览器，而且哪一种都不挂在条件上。
    func testTheLiveAppRegistersAllThreeReceiverProtocolsInOrderAndUnconditionally() throws {
        let code = try text("App/CastLinkApp/LiveEnvironment.swift")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        let registrations = ["EasyConnReverseSink(", "CarLifeSink(", "BrowserReceiverSink.http("]
        let found = registrations.map { registration in
            code.indices.filter { code[$0].contains(registration) }
        }
        for (registration, lines) in zip(registrations, found) {
            XCTAssertEqual(lines.count, 1, "\(registration) 要注册一次，不多不少")
        }
        let order = found.compactMap(\.first)
        XCTAssertEqual(order, order.sorted(), "次序要是 EasyConn、CL、浏览器：设置里那一栏照这个次序列")
        // 从接收端那个数组开始到最后一个注册为止，中间不该有条件：有的话就有一种协议可能没注册。
        let start = try XCTUnwrap(code.firstIndex { $0.contains("var sinks: [any ProjectionSink]") })
        let end = try XCTUnwrap(order.last)
        for line in code[start...end] {
            let words = line.split { !($0.isLetter || $0 == "_") }
            XCTAssertFalse(
                words.contains("if") || words.contains("guard") || words.contains("switch"), String(line))
        }
    }

    /// 调试用的启动参数（`-CastLink…`）只在调试构建里认：组合根里每一处读它们的地方都在 `#if DEBUG` 里
    /// （发布构建里没有这些代码），而且每一个都写在 `docs/DEVELOPMENT.md` 的参数表里。
    ///
    /// 规矩只有一份，在 `Tools/ci/check-debug-arguments.py`（门禁 lint 那一步每一遍都跑它——改
    /// `CastLinkApp.swift` 这类不牵动任何测试包的文件时，增量门禁跑不到这条用例）。这里叫的是同一个脚本：
    /// Mac 上 `swift test`、全量门禁照样查得到，而且两边不会各有一套规矩。
    func testEveryDebugLaunchArgumentIsReadOnlyInDebugBuildsAndIsDocumented() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "python3", Self.repository.appendingPathComponent("Tools/ci/check-debug-arguments.py").path,
            Self.repository.path,
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, said)
        // 查的确实是这个仓库、确实认出了参数：成功时它说「认出 N 个，0 处不对」。
        XCTAssertTrue(said.contains("0 处不对"), said)
    }

    /// 车载界面往工程文件里加的每一样都带记号：把带记号的行和段落删掉之后，这些字样一个都不该剩。
    func testEverythingTheInCarInterfaceAddsToTheProjectIsMarkedForCutting() throws {
        var kept: [Substring] = []
        var skipping = false
        for line in try text("App/CastLink.xcodeproj/project.pbxproj").split(
            separator: "\n", omittingEmptySubsequences: false)
        {
            if line.contains("[裁:CarPlay同机 开始]") {
                skipping = true
            } else if line.contains("[裁:CarPlay同机 结束]") {
                skipping = false
            } else if !skipping && !line.contains("[裁:CarPlay同机]") {
                kept.append(line)
            }
        }
        XCTAssertFalse(skipping, "有「开始」没有「结束」")
        let remaining = kept.joined(separator: "\n")
        for trace in [
            "CarPlaySameDevice", "CASTLINK_EXPERIMENTAL_CARPLAY", "embed-identity",
            "PBXShellScriptBuildPhase",
            "ENABLE_USER_SCRIPT_SANDBOXING = NO",
        ] {
            XCTAssertFalse(remaining.contains(trace), "裁掉之后还剩 \(trace)")
        }
        XCTAssertEqual(
            remaining.split(separator: "\n").filter { $0.contains("isa = PBXNativeTarget;") }.count, 1)
    }
}

/// 打包时放配件身份的脚本（`Tools/xcode/embed-identity.sh`）：带齐了一套才放，别的情形都让打包失败。
/// 用现造的假身份跑，要机器上有 bash 和 openssl；没有就跳过。**只有缺这两样才跳过**：造假身份的那一段自己
/// 坏了（哪一步 `cp` 没成、`openssl` 出了错）算败——以前也走到「跳过」，整个类不跑而结果是绿的。
final class EmbedIdentityScriptTests: XCTestCase {
    private var scratch: URL!

    private struct FakeIdentityScriptFailed: Error, CustomStringConvertible {
        let status: Int32
        let output: String
        var description: String { "造假身份的那一段脚本退出码 \(status)（工具都在，是脚本自己坏了）：\(output)" }
    }

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("castlink-embed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        // 起不来 bash（`run` 抛错）和找不到 openssl 是同一种：这台机器上做不了。
        let status = (try? run("command -v openssl > /dev/null", environment: [:]))?.status ?? 127
        try XCTSkipIf(status != 0, "这台机器上没有 bash 或 openssl，造不出假身份")
        let made = try run(
            """
            set -e
            command -v openssl > /dev/null
            make() {
              d="$1"; mkdir -p "$d"
              openssl ecparam -genkey -name prime256v1 -noout -out "$d/k.pem" 2> /dev/null
              openssl req -new -x509 -key "$d/k.pem" -subj /CN=test -days 1 -outform DER -out "$d/leaf.cer" 2> /dev/null
              openssl x509 -inform DER -in "$d/leaf.cer" -out "$d/leaf.pem"
              openssl crl2pkcs7 -nocrl -certfile "$d/leaf.pem" -outform DER -out "$d/certificate.p7b"
              openssl ec -in "$d/k.pem" -pubout -outform DER 2> /dev/null | tail -c 65 > "$d/pub.bin"
              openssl ec -in "$d/k.pem" -outform DER 2> /dev/null | dd bs=1 skip=7 count=32 2> /dev/null > "$d/priv.bin"
              cat "$d/pub.bin" "$d/priv.bin" > "$d/private.x963"
              rm -f "$d/k.pem" "$d/leaf.pem" "$d/pub.bin" "$d/priv.bin"
            }
            make "$SCRATCH/good"; make "$SCRATCH/other"
            mkdir -p "$SCRATCH/mixed" "$SCRATCH/partial" "$SCRATCH/out/Demo.app"
            cp "$SCRATCH/good/certificate.p7b" "$SCRATCH/good/leaf.cer" "$SCRATCH/mixed/"
            cp "$SCRATCH/other/private.x963" "$SCRATCH/mixed/"
            cp "$SCRATCH/good/leaf.cer" "$SCRATCH/partial/"
            # 一份假的「仓库」：脚本按自己所在的位置认仓库在哪。
            mkdir -p "$SCRATCH/repo/Tools/xcode" "$SCRATCH/repo/secrets" "$SCRATCH/repo-neighbour"
            cp "$SCRIPT" "$SCRATCH/repo/Tools/xcode/embed-identity.sh"
            cp "$SCRATCH/good/"* "$SCRATCH/repo/secrets/"
            cp "$SCRATCH/good/"* "$SCRATCH/repo-neighbour/"
            ln -s "$SCRATCH/repo/secrets" "$SCRATCH/link-into-repo"
            mkdir -p "$SCRATCH/linked-file"
            cp "$SCRATCH/good/certificate.p7b" "$SCRATCH/good/leaf.cer" "$SCRATCH/linked-file/"
            ln -s "$SCRATCH/good/private.x963" "$SCRATCH/linked-file/private.x963"
            # 一个没有 openssl 的 PATH：脚本用到的别的工具都在。
            mkdir -p "$SCRATCH/bin"
            for tool in rm wc tr head od dirname cat cmp tail cp chmod mkdir; do
              ln -s "$(command -v $tool)" "$SCRATCH/bin/$tool"
            done
            """, environment: ["SCRIPT": Self.script])
        guard made.status == 0 else {
            throw FakeIdentityScriptFailed(
                status: made.status, output: String(decoding: made.output, as: UTF8.self))
        }
    }

    override func tearDown() {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private static let script = AppProjectShapeTests.repository
        .appendingPathComponent("Tools/xcode/embed-identity.sh").path

    @discardableResult
    private func run(_ script: String, environment: [String: String]) throws -> (status: Int32, output: Data)
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script]
        var values = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
        values["HOME"] = scratch.appendingPathComponent("home").path
        values["SCRATCH"] = scratch.path
        values.merge(environment) { _, new in new }
        process.environment = values
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    /// 跑一遍脚本。`script` 不给就是仓库里的那一份；给的是它在临时目录里的一份拷贝时，脚本会把那里当成仓库。
    private func embed(
        from directory: String?, extra: [String: String] = [:], script: String? = nil
    ) throws -> (status: Int32, text: String) {
        var environment = [
            "TARGET_BUILD_DIR": scratch.appendingPathComponent("out").path,
            "UNLOCALIZED_RESOURCES_FOLDER_PATH": "Demo.app",
        ]
        if let directory {
            environment["CASTLINK_IDENTITY_DIR"] = scratch.appendingPathComponent(directory).path
        }
        environment.merge(extra) { _, new in new }
        let result = try run("/bin/bash \"\(script ?? Self.script)\"", environment: environment)
        return (result.status, String(decoding: result.output, as: UTF8.self))
    }

    private var copyInsideFakeRepository: String {
        scratch.appendingPathComponent("repo/Tools/xcode/embed-identity.sh").path
    }

    private var embedded: [String] {
        let directory = scratch.appendingPathComponent("out/Demo.app/AccessoryIdentity").path
        return ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
    }

    func testACompleteMatchingSetIsCopiedIntoTheAppAndNothingOfItIsPrinted() throws {
        let result = try embed(from: "good")
        XCTAssertEqual(result.status, 0, result.text)
        XCTAssertEqual(embedded, ["certificate.p7b", "leaf.cer", "private.x963"])
        for name in embedded {
            let source = try Data(contentsOf: scratch.appendingPathComponent("good/\(name)"))
            let copy = try Data(
                contentsOf: scratch.appendingPathComponent("out/Demo.app/AccessoryIdentity/\(name)"))
            XCTAssertEqual(copy, source, name)
            XCTAssertTrue(result.text.contains("\(name)（\(source.count) 字节）"), result.text)
            // 输出里只有文件名和字节数：文件里任意连着的 8 个字节，原样和十六进制写法都不该出现。
            let printed = Data(result.text.utf8)
            for offset in stride(from: 0, to: max(0, source.count - 8), by: 4) {
                let piece = source.subdata(in: offset..<(offset + 8))
                XCTAssertNil(printed.range(of: piece), "\(name) 的内容出现在输出里")
                let hex = piece.map { String(format: "%02x", $0) }.joined()
                XCTAssertFalse(result.text.lowercased().contains(hex), "\(name) 的内容以十六进制出现在输出里")
            }
        }
    }

    func testWithoutTheCertificatePackagingFails() throws {
        let missing = try embed(from: "nowhere")
        XCTAssertEqual(missing.status, 1, missing.text)
        XCTAssertTrue(missing.text.contains("error: "), missing.text)
        XCTAssertTrue(missing.text.contains("certificate.p7b leaf.cer private.x963"), missing.text)
        // 没带齐的那句话里说得出另一条路：要打不带证书的包该怎么给。
        XCTAssertTrue(missing.text.contains("CASTLINK_EMBED_IDENTITY=NO"), missing.text)
        XCTAssertEqual(embedded, [])

        let partial = try embed(from: "partial")
        XCTAssertEqual(partial.status, 1, partial.text)
        XCTAssertTrue(partial.text.contains("缺：certificate.p7b private.x963"), partial.text)
        XCTAssertEqual(embedded, [])
    }

    /// 证书是一套、私钥是另一套：打包失败。上一次放进去的那一份也要清掉，不能留在包里。
    func testACertificateAndKeyThatDoNotBelongTogetherFailAndLeaveNothingBehind() throws {
        XCTAssertEqual(try embed(from: "good").status, 0)
        XCTAssertEqual(embedded.count, 3)
        let mixed = try embed(from: "mixed")
        XCTAssertEqual(mixed.status, 1, mixed.text)
        XCTAssertTrue(mixed.text.contains("不是一套"), mixed.text)
        XCTAssertEqual(embedded, [])
    }

    /// 证书放在仓库的工作树里：不放，报错。经符号链接绕进去的也一样；名字只是以仓库名开头的旁边的目录不算。
    func testAnIdentityKeptInsideTheRepositoryIsRefused() throws {
        let inside = try embed(from: "repo/secrets", script: copyInsideFakeRepository)
        XCTAssertEqual(inside.status, 1, inside.text)
        XCTAssertTrue(inside.text.contains("在仓库的工作树里"), inside.text)
        XCTAssertEqual(embedded, [])

        let linked = try embed(from: "link-into-repo", script: copyInsideFakeRepository)
        XCTAssertEqual(linked.status, 1, linked.text)
        XCTAssertTrue(linked.text.contains("在仓库的工作树里"), linked.text)
        XCTAssertEqual(embedded, [])

        let neighbour = try embed(from: "repo-neighbour", script: copyInsideFakeRepository)
        XCTAssertEqual(neighbour.status, 0, neighbour.text)
        XCTAssertEqual(embedded.count, 3)
    }

    /// 三个文件里有一个是符号链接：它指到哪里查不出来，不收。
    func testASymbolicLinkInPlaceOfAFileIsRefused() throws {
        let result = try embed(from: "linked-file")
        XCTAssertEqual(result.status, 1, result.text)
        XCTAssertTrue(result.text.contains("private.x963 是符号链接"), result.text)
        XCTAssertEqual(embedded, [])
    }

    /// 机器上没有 openssl，核不了证书和私钥是不是一套：停下，不放没核过的。
    func testWithoutOpenSSLNothingUnverifiedIsEmbedded() throws {
        let result = try embed(from: "good", extra: ["PATH": scratch.appendingPathComponent("bin").path])
        XCTAssertEqual(result.status, 1, result.text)
        XCTAssertTrue(result.text.contains("没有 openssl"), result.text)
        XCTAssertEqual(embedded, [])
    }

    /// 模拟器构建不放也不算错：只做界面的人不带证书也能在模拟器里跑。
    func testASimulatorBuildEmbedsNothingAndDoesNotFail() throws {
        XCTAssertEqual(try embed(from: "good").status, 0)
        let simulator = try embed(from: "good", extra: ["PLATFORM_NAME": "iphonesimulator"])
        XCTAssertEqual(simulator.status, 0, simulator.text)
        XCTAssertEqual(embedded, [], "模拟器的包里不该有私钥；上一次放的也要清掉")
        let without = try embed(from: "nowhere", extra: ["PLATFORM_NAME": "iphonesimulator"])
        XCTAssertEqual(without.status, 0, without.text)
        XCTAssertFalse(without.text.contains("error: "), without.text)
    }

    /// 明说不带（要发给别人的包、还没有证书的人、只验证编译的构建）：什么都不放、不检查、不失败，
    /// 说清楚这个包装上之后要在设置里导入。证书目录里明明有一套也不放。
    func testAPackageSaidToCarryNoIdentityCarriesNoneAndSaysItMustBeImportedAfterInstalling() throws {
        XCTAssertEqual(try embed(from: "good").status, 0)
        let skipped = try embed(from: "nowhere", extra: ["CASTLINK_EMBED_IDENTITY": "NO"])
        XCTAssertEqual(skipped.status, 0, skipped.text)
        XCTAssertFalse(skipped.text.contains("error: "), skipped.text)
        XCTAssertEqual(embedded, [], "上一次放的要清掉")
        XCTAssertTrue(skipped.text.contains("不带配件证书"), skipped.text)
        XCTAssertTrue(skipped.text.contains("设置 → MFi 证书"), skipped.text)

        XCTAssertEqual(try embed(from: "good").status, 0)
        let withASetAtHand = try embed(from: "good", extra: ["CASTLINK_EMBED_IDENTITY": "NO"])
        XCTAssertEqual(withASetAtHand.status, 0, withASetAtHand.text)
        XCTAssertEqual(embedded, [], "说了不带，目录里有一套也不放")
    }

    /// 明说带，和不给一样：带齐了放，没带齐失败。
    func testSayingYesIsTheSameAsSayingNothing() throws {
        let complete = try embed(from: "good", extra: ["CASTLINK_EMBED_IDENTITY": "YES"])
        XCTAssertEqual(complete.status, 0, complete.text)
        XCTAssertEqual(embedded, ["certificate.p7b", "leaf.cer", "private.x963"])
        let missing = try embed(from: "nowhere", extra: ["CASTLINK_EMBED_IDENTITY": "YES"])
        XCTAssertEqual(missing.status, 1, missing.text)
        XCTAssertEqual(embedded, [])
    }

    /// 只认 YES 和 NO。想打不带的包而写错了字（小写、0、false、空着、「自动」）不能照「带」的办——那样打出来的
    /// 是一个带着私钥的包，退出码还是 0。一律停下，上一次放的也清掉；模拟器构建里写错了同样当场知道。
    func testAnythingOtherThanYesOrNoStopsThePackagingAndEmbedsNothing() throws {
        for word in ["no", "No", "0", "false", "AUTO", "auto", "", " NO", "NO ", "YES ", "yes", "1"] {
            XCTAssertEqual(try embed(from: "good").status, 0)
            XCTAssertEqual(embedded.count, 3)
            let result = try embed(from: "good", extra: ["CASTLINK_EMBED_IDENTITY": word])
            XCTAssertEqual(result.status, 1, "「\(word)」：\(result.text)")
            XCTAssertTrue(result.text.contains("error: "), result.text)
            XCTAssertTrue(result.text.contains("只认 YES"), result.text)
            XCTAssertEqual(embedded, [], "「\(word)」：写错了字不放，上一次放的也不留")
        }
        let simulator = try embed(
            from: "good", extra: ["CASTLINK_EMBED_IDENTITY": "no", "PLATFORM_NAME": "iphonesimulator"])
        XCTAssertEqual(simulator.status, 1, simulator.text)
        XCTAssertEqual(embedded, [])
    }
}
