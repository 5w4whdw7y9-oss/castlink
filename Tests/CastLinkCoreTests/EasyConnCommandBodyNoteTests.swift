import EasyConnProtocol
import Foundation
import XCTest

@testable import EasyConnSink

/// 没有专门处理的命令，内容记进记录时的写法（只在调试构建里开，见 `recordsUnhandledCommandBodies`）。
final class EasyConnCommandBodyNoteTests: XCTestCase {
    /// 内容写成十六进制：每 4 个字节一组，末尾不满一组的照写；一笔 800 字节；最多 1200 字节；空的没有。
    func testCommandContentsAreWrittenAsGroupsOfFourBytes() {
        XCTAssertEqual(EasyConnReverseSession.bodyNotes(Data()), [])
        XCTAssertEqual(EasyConnReverseSession.bodyNotes(Data([0xAB])), ["ab"])
        XCTAssertEqual(EasyConnReverseSession.bodyNotes(Data([0, 1, 2, 3, 0xFF])), ["00010203 ff"])
        let parts = EasyConnReverseSession.bodyNotes(Data(repeating: 7, count: 5000))
        XCTAssertEqual(parts.map { $0.split(separator: " ").count }, [200, 100])
        XCTAssertEqual(EasyConnReverseSession.bodyNotes(Data(repeating: 7, count: 800)).count, 1)
        XCTAssertEqual(EasyConnReverseSession.bodyNotes(Data(repeating: 7, count: 801)).last, "07")
    }

    /// 哪几条命令的内容可以记：名单写死在这里，往里加号要连这里一起改——加之前先看过那一条的内容，确认不带
    /// 口令、密钥、账号。可能带账号口令一类敏感字段的命令（`0x103A0`）、读不出来的运行
    /// 统计（`0x10370`）、授权校验的两条都不在里面。
    func testTheCommandsWhoseContentsMayBeNotedAreAShortFixedList() {
        XCTAssertEqual(EasyConnReverseSession.bodyNotedCommands, [0x10040, 0x10450])
        XCTAssertTrue(
            EasyConnReverseSession.bodyNotedCommands.isDisjoint(with: EasyConnCommand.C2P.licenseChecks))
    }
}

/// 触控总账的每一种结果各数进哪一格（会话层的用例走不到「画面尺寸还没谈好」那一种）。
final class EasyConnInputTallyTests: XCTestCase {
    func testEveryOutcomeIsCountedInItsOwnColumn() {
        var tally = TouchTally()
        XCTAssertTrue(tally.isEmpty)
        let outcomes: [TouchTally.Outcome] = [
            .down, .move, .up, .unplaced, .badSlot, .orphan, .key, .unknownKey, .tooShort, .unknownType,
        ]
        for (index, outcome) in outcomes.enumerated() {
            for _ in 0...index { tally.count(outcome, slot: outcome == .down ? 3 : nil) }
        }
        tally.count(.move, slot: 1)
        XCTAssertFalse(tally.isEmpty)
        XCTAssertEqual(
            tally.noteFields.map { "\($0.key)=\($0.value)" }.joined(separator: " "),
            "packets=0 legacy=0 downs=1 moves=3 ups=3 unplaced=4 badSlot=5 orphans=6 keys=7 unknownKeys=8 "
                + "tooShort=9 unknownType=10 highestSlot=3")
        XCTAssertEqual(TouchTally().noteFields.last?.value, "-", "没见过手指编号")
        XCTAssertEqual(
            ButtonTally(clicks: 1, longPresses: 2, ignored: 3, unmapped: 4, debounced: 5, unreadable: 6)
                .noteFields.map { "\($0.key)=\($0.value)" }.joined(separator: " "),
            "clicks=1 longPresses=2 ignored=3 unmapped=4 debounced=5 unreadable=6")
        XCTAssertTrue(ButtonTally().isEmpty)
    }
}
