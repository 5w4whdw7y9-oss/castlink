import XCTest

@testable import ArchiveReading

/// 真工具打出来的包（Info-ZIP、7-Zip、GNU tar、gzip、Python 的 zipfile / tarfile）。
/// 数据是 `Tools/reference-vectors/archive_fixtures.py` 生成的；每个包「该读出什么」是那个脚本拿 Python 自己的
/// 读法列出来、照写明的规矩筛的，不是拿被测的代码算的。
final class RealToolArchiveTests: XCTestCase {
    struct Fixture {
        let name: String
        let madeWith: String
        let expected: String
        let archive: Data
    }

    static func fixtures() throws -> [Fixture] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "archives", withExtension: "txt"))
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter {
            !$0.hasPrefix("#")
        }.map {
            let fields = $0.split(separator: "\t").map(String.init)
            return Fixture(
                name: fields[0], madeWith: fields[1], expected: fields[2],
                archive: try XCTUnwrap(Data(base64Encoded: fields[3]), fields[0]))
        }
    }

    func testEveryFixtureReadsAsThePythonReaderSaysItShould() throws {
        let fixtures = try Self.fixtures()
        XCTAssertGreaterThanOrEqual(fixtures.count, 30, "对照的包少了：文件没读全？")
        var kinds: [String: Int] = [:]
        for fixture in fixtures {
            let what = "\(fixture.name)（\(fixture.madeWith)）"
            if fixture.expected.hasPrefix("failure:") {
                let word = String(fixture.expected.dropFirst("failure:".count))
                XCTAssertThrowsError(try ArchiveReader.files(in: fixture.archive), what) {
                    XCTAssertEqual("\($0)", word, what)
                }
                kinds[word, default: 0] += 1
            } else {
                let names = fixture.expected.dropFirst("files:".count).split(separator: ",")
                let expected = try names.map { try XCTUnwrap(Fake(rawValue: String($0)), what).data }
                XCTAssertEqual(try ArchiveReader.files(in: fixture.archive), expected, what)
                kinds["files", default: 0] += 1
            }
        }
        // 这几类都得有，免得哪天重新生成数据时悄悄少了一类。
        for kind in ["files", "encrypted", "zip64", "unsupportedCompression"] {
            XCTAssertGreaterThan(kinds[kind, default: 0], 0, "对照的包里没有「\(kind)」这一类了")
        }
    }

    /// 这台机器自己的 tar、zip 现打一个，读出来就是放进去的那三样。
    /// （对照数据是在 Linux 上生成的；这一条在 Mac 上跑的时候用的是 Mac 自己的 tar 和 zip。）
    func testArchivesMadeOnThisMachineRightNow() throws {
        let folder = try makeIdentityFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let expected = Set([Fake.chain.data, Fake.cert.data, Fake.key.data])

        for (tool, arguments, output) in [
            ("/usr/bin/tar", ["-cf", "plain.tar", "identity"], "plain.tar"),
            ("/usr/bin/tar", ["-czf", "packed.tgz", "identity"], "packed.tgz"),
            ("/usr/bin/zip", ["-q", "-r", "packed.zip", "identity"], "packed.zip"),
        ] {
            try run(tool, arguments, in: folder)
            let archive = try Data(contentsOf: folder.appendingPathComponent(output))
            XCTAssertEqual(
                Set(try ArchiveReader.files(in: archive)), expected,
                "\(tool) \(arguments.joined(separator: " "))")
        }
    }

    #if os(macOS)
    /// 访达「压缩」打出来的那种包：文件带着扩展属性时，包里会多出 `__MACOSX/` 下面的 `._` 文件。
    /// 下载来的文件都带着系统加的「隔离」属性，所以用户自己压的包多半是这个样子。
    func testWhatFinderCompressProduces() throws {
        let folder = try makeIdentityFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let expected = Set([Fake.chain.data, Fake.cert.data, Fake.key.data])
        for name in ["certificate.p7b", "leaf.cer", "private.x963"] {
            let path = folder.appendingPathComponent("identity").appendingPathComponent(name).path
            // 用一个自己起名的属性（系统的那几个名字不一定让写）：有扩展属性，打包时就会带上那一份 `._` 文件。
            let value = [UInt8]("made for a test".utf8)
            XCTAssertEqual(
                setxattr(path, "com.castlink.test.note", value, value.count, 0, 0), 0, "给 \(name) 加扩展属性")
        }

        try run(
            "/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", "identity", "finder.zip"],
            in: folder)
        let zip = try Data(contentsOf: folder.appendingPathComponent("finder.zip"))
        XCTAssertNotNil(zip.range(of: Data("__MACOSX/".utf8)), "这个包里得真有 __MACOSX：不然这一条没测到要测的")
        XCTAssertEqual(
            Set(try ArchiveReader.files(in: zip)), expected, "ditto -c -k --sequesterRsrc --keepParent")

        try run("/usr/bin/tar", ["-czf", "with-attributes.tgz", "identity"], in: folder)
        let tar = try Data(contentsOf: folder.appendingPathComponent("with-attributes.tgz"))
        XCTAssertEqual(Set(try ArchiveReader.files(in: tar)), expected, "Mac 的 tar，文件带着扩展属性")
    }
    #endif

    private func makeIdentityFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "archive-reading-\(UUID().uuidString)")
        let identity = folder.appendingPathComponent("identity")
        try FileManager.default.createDirectory(at: identity, withIntermediateDirectories: true)
        try Fake.chain.data.write(to: identity.appendingPathComponent("certificate.p7b"))
        try Fake.cert.data.write(to: identity.appendingPathComponent("leaf.cer"))
        try Fake.key.data.write(to: identity.appendingPathComponent("private.x963"))
        return folder
    }

    private struct ToolFailed: Error, CustomStringConvertible {
        let description: String
    }

    private func run(_ tool: String, _ arguments: [String], in folder: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: tool) else {
            throw ToolFailed(description: "这台机器上没有 \(tool)：这一条要它现打一个包")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ToolFailed(description: "\(tool) 退出码 \(process.terminationStatus)：\(said.prefix(300))")
        }
    }
}
