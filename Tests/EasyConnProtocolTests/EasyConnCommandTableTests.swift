import EasyConnProtocol
import Foundation
import XCTest

/// 锁定手机→车机请求命令号表（全部为偶数请求号；奇数号为对应回执号，误发会被车机回 `0x80000010`）。
final class EasyConnCommandTableTests: XCTestCase {
    /// 全部「手机 → 车机」偶数请求命令号。
    private let expectedCommands: Set<UInt32> = [
        0x20010, 0x20020, 0x20030, 0x20040, 0x20050, 0x20060, 0x20070, 0x20080, 0x20090, 0x200A0,
        0x200D0, 0x200E0, 0x200F0, 0x20100, 0x20110, 0x20140, 0x20150, 0x20160, 0x20170, 0x20180,
        0x20190, 0x201A0, 0x201B0, 0x201C0, 0x201D0, 0x201E0, 0x201F0, 0x20200, 0x20210, 0x20230,
        0x20250, 0x20260, 0x20270, 0x20280, 0x20290, 0x202A0, 0x202B0, 0x202C0, 0x202D0, 0x202E0,
        0x202F0, 0x20300, 0x20310, 0x20320, 0x20330, 0x20340, 0x20350, 0x20360, 0x20370, 0x20380,
        0x20390, 0x203A0, 0x203B0, 0x203C0, 0x203D0, 0x203E0, 0x203F0, 0x20400, 0x20410, 0x20420,
        0x20430, 0x20440, 0x20450, 0x20460, 0x20470, 0x20490, 0x204B0, 0x204C0,
    ]

    /// 源文件里 `enum P2C` 声明的每一个命令常量（名字 → 值）。直接读源码：新加一个常量而没进期望表、
    /// 没进 `requests`，这里也看得见。
    private func declaredP2C() throws -> [String: UInt32] {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Protocols/EasyConnProtocol/EasyConnCommand.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "public enum P2C {"))
        let end = try XCTUnwrap(text.range(of: "public enum Sys {"))
        var declared: [String: UInt32] = [:]
        for line in text[start.upperBound..<end.lowerBound].split(separator: "\n") {
            // public static let 名字: UInt32 = 0x000200A0
            let parts = line.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")
            guard parts.count == 7, parts[0] == "public", parts[2] == "let", parts[4] == "UInt32",
                parts[6].hasPrefix("0x"), let value = UInt32(parts[6].dropFirst(2), radix: 16)
            else { continue }
            declared[String(parts[3].dropLast())] = value
        }
        return declared
    }

    func testEveryPhoneToCarCommandIsARequestNumberTheCarDispatches() throws {
        XCTAssertEqual(expectedCommands.count, 68)
        let declared = try declaredP2C()
        XCTAssertEqual(declared.count, expectedCommands.count, "声明的 P2C 常量数应与期望命令号表一致")
        for (name, command) in declared {
            XCTAssertEqual(command & 1, 0, "\(name) 是奇数号（回执号），请求号必须为偶数")
            XCTAssertTrue(
                expectedCommands.contains(command),
                "\(name)（0x\(String(command, radix: 16))）不在期望的请求命令号集合里")
        }
        XCTAssertEqual(Set(declared.values), expectedCommands, "声明的 P2C 命令号集合与期望集合完全一致")
        XCTAssertEqual(EasyConnCommand.P2C.requests, expectedCommands, "requests 与期望命令号集合一致")
    }

    /// 手机真会发的那几条，逐条写死一遍（表改错了这里最先红）。
    func testTheCommandsThePhoneActuallySends() {
        XCTAssertEqual(EasyConnAudio.startCommand, 0x20090)
        XCTAssertEqual(EasyConnAudio.stopCommand, 0x200D0)
        XCTAssertEqual(EasyConnMusic.infoCommand, 0x202B0)
        XCTAssertEqual(EasyConnMusic.coverCommand, 0x20450)
        XCTAssertEqual(EasyConnNavHud.hudCommand, 0x20110)
        XCTAssertEqual(EasyConnPhoneCall.command, 0x20080)
        XCTAssertEqual(EasyConnVRText.command, 0x202E0)
        XCTAssertEqual(EasyConnInput.startCommand, 0x202C0)
        XCTAssertEqual(EasyConnInput.cancelCommand, 0x202D0)
        XCTAssertEqual(EasyConnInput.textCommand, 0x20300)
        XCTAssertEqual(EasyConnHudPicture.junctionCommand, 0x203E0)
        XCTAssertEqual(EasyConnHudPicture.laneCommand, 0x20440)
        XCTAssertEqual(EasyConnMicUplink.startCommand, 0x200F0)
        XCTAssertEqual(EasyConnMicUplink.stopCommand, 0x20100)
        XCTAssertEqual(EasyConnCommand.P2C.weatherResult, 0x20340)
        XCTAssertEqual(EasyConnCommand.P2C.vRTipsResult, 0x20350)
    }

    /// 车机发完不读应答的单向命令（这 4 个请求不能回任何应答，否则车机后续应答全错位）。
    func testOneWayCommandsFromTheCarMatchTheCensus() {
        XCTAssertEqual(EasyConnCommand.C2P.oneWay, [0x102B0, 0x10310, 0x10320, 0x10330])
        XCTAssertEqual(EasyConnMicUplink.audioDataCommand, 0x10060)
        XCTAssertEqual(EasyConnMicUplink.audioDataReply, 0x10061, "车麦数据每包都要回执")
    }
}
