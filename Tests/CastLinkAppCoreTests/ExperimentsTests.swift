import Foundation
import XCTest

@testable import CastLinkAppCore

/// 「实验功能」那张表和用户拨成了什么。
///
/// 拨、存、读的规矩拿这里自己摆的一张表来验，不拿正在试的那几项：那张表本来就该越来越短，直到空。
final class ExperimentsTests: XCTestCase {
    /// 两个开关、一项三选一（头一档是默认）。
    private let table = [
        Experiment("alpha", effect: .nextCast),
        Experiment("report", choices: ["current", "withRelease", "withFinger"], effect: .nextCast),
        Experiment("beta", effect: .nextLaunch),
    ]

    private func decoded(_ json: String) throws -> ExperimentChoices {
        try JSONDecoder().decode(ExperimentChoices.self, from: Data(json.utf8))
    }

    private func encoded(_ choices: ExperimentChoices) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(choices), as: UTF8.self)
    }

    // MARK: 一项

    func testAToggleStartsOffAndAChoiceStartsOnItsFirstOption() {
        XCTAssertEqual(table[0].kind, .toggle)
        XCTAssertEqual(table[0].defaultValue, "off")
        XCTAssertEqual(table[0].values, ["off", "on"])
        XCTAssertEqual(table[1].kind, .choice(options: ["current", "withRelease", "withFinger"]))
        XCTAssertEqual(table[1].defaultValue, "current", "头一档是现在的做法，也是默认")
        XCTAssertEqual(table[1].values, ["current", "withRelease", "withFinger"])

        let untouched = ExperimentChoices()
        XCTAssertFalse(untouched.isOn("alpha", in: table))
        XCTAssertEqual(untouched.option("report", in: table), "current")
        XCTAssertEqual(untouched.summary(in: table), [])
        XCTAssertEqual(Experiments.find("report", in: table), table[1])
        XCTAssertNil(Experiments.find("gamma", in: table))
    }

    /// 默认开的开关（`defaultOn: true`）：没拨过为开且不记进 `summary`；明确拨成关后存 `"off"`、
    /// `isOn == false` 且 `summary` 记 `"id=off"`；存档里带着旧 `"on"` 读出来仍为开并在 `pruned()` 时清掉。
    func testADefaultOnToggleStartsOnAndPersistsExplicitOff() throws {
        let withDefaultOn = table + [Experiment("delta", defaultOn: true, effect: .nextCast)]
        let untouched = ExperimentChoices()
        XCTAssertTrue(untouched.isOn("delta", in: withDefaultOn))
        XCTAssertEqual(untouched.summary(in: withDefaultOn), [], "默认态不占 summary")

        var turnedOff = untouched
        turnedOff.set("delta", on: false, in: withDefaultOn)
        XCTAssertFalse(turnedOff.isOn("delta", in: withDefaultOn))
        XCTAssertEqual(turnedOff.summary(in: withDefaultOn), ["delta=off"])
        let json = try encoded(turnedOff)
        XCTAssertEqual(json, #"{"delta":"off"}"#)
        let back = try decoded(json)
        XCTAssertFalse(back.isOn("delta", in: withDefaultOn), "存盘往返后明确关保持关")
        XCTAssertEqual(back.pruned(in: withDefaultOn), turnedOff, "非默认的 off 清理时不丢")

        var backOn = back
        backOn.set("delta", on: true, in: withDefaultOn)
        XCTAssertTrue(backOn.isOn("delta", in: withDefaultOn))
        XCTAssertEqual(backOn, ExperimentChoices(), "拨回默认开不留冗余键值")

        let legacyOn = try decoded(#"{"delta":"on"}"#)
        XCTAssertTrue(legacyOn.isOn("delta", in: withDefaultOn))
        XCTAssertEqual(legacyOn.pruned(in: withDefaultOn), ExperimentChoices(), "旧存的默认值 on 清理掉，仍为开")
        let garbage = try decoded(#"{"delta":"bogus"}"#)
        XCTAssertTrue(garbage.isOn("delta", in: withDefaultOn), "读不懂的值退回默认开")
    }

    /// 线上实表里只有 `ignoreActivation` 默认开，其余开关仍默认关（改回默认关必红）。
    func testIgnoreActivationDefaultsToOnWhileOtherTogglesStayOff() throws {
        let untouched = ExperimentChoices()
        XCTAssertTrue(untouched.isOn(Experiments.ignoreActivation), "未拨过时 ignoreActivation 默认开")
        XCTAssertTrue(CurrentExperiments().isOn(Experiments.ignoreActivation), "刚起的盒子默认开")
        XCTAssertEqual(untouched.summary(), [], "全默认时不记非默认项")

        let explicitlyOff = try decoded(#"{"ignoreActivation":"off"}"#)
        XCTAssertFalse(explicitlyOff.isOn(Experiments.ignoreActivation), "存档里明确关时保持关")
        XCTAssertEqual(explicitlyOff.summary(), ["ignoreActivation=off"])

        let explicitlyOn = try decoded(#"{"ignoreActivation":"on"}"#)
        XCTAssertTrue(explicitlyOn.isOn(Experiments.ignoreActivation), "存档里明确开时保持开")

        for other in [
            Experiments.videoBackpressure, Experiments.quietWhenSilent,
            Experiments.cornerMasks, Experiments.audioFeedbackV2,
        ] {
            XCTAssertFalse(untouched.isOn(other), "\(other) 默认必须保持关")
        }
    }

    // MARK: 用户拨的

    func testTurningTogglesOnAndBackOff() {
        var choices = ExperimentChoices()
        choices.set("beta", on: true, in: table)
        choices.set("alpha", on: true, in: table)
        XCTAssertTrue(choices.isOn("alpha", in: table))
        XCTAssertTrue(choices.isOn("beta", in: table))
        XCTAssertEqual(choices.summary(in: table), ["alpha", "beta"], "照表里的先后，不照拨的先后")

        choices.set("alpha", on: false, in: table)
        XCTAssertFalse(choices.isOn("alpha", in: table))
        XCTAssertEqual(choices.summary(in: table), ["beta"])
        choices.set("beta", on: false, in: table)
        XCTAssertEqual(choices, ExperimentChoices(), "都拨回默认：和从没拨过一样，不留痕迹")
    }

    func testPickingOneOfSeveralAndGoingBackToTheDefault() throws {
        var choices = ExperimentChoices()
        choices.choose("report", "withFinger", in: table)
        XCTAssertEqual(choices.option("report", in: table), "withFinger")
        XCTAssertEqual(choices.summary(in: table), ["report=withFinger"])
        choices.set("beta", on: true, in: table)
        XCTAssertEqual(choices.summary(in: table), ["report=withFinger", "beta"])
        XCTAssertEqual(try encoded(choices), #"{"beta":"on","report":"withFinger"}"#)

        choices.choose("report", "noSuchOption", in: table)
        XCTAssertEqual(choices.option("report", in: table), "withFinger", "没有这一档：不记，原来选的不动")

        choices.choose("report", "current", in: table)
        XCTAssertEqual(choices.option("report", in: table), "current")
        XCTAssertEqual(try encoded(choices), #"{"beta":"on"}"#, "选回默认那一档的不再记着")
    }

    /// 开关不当几选一问、几选一不当开关拨；表里没有的一律不认、不记。
    func testEachKindOnlyAnswersToItsOwnQuestionsAndUnknownIdentifiersAreIgnored() throws {
        var choices = ExperimentChoices()
        choices.set("report", on: true, in: table)
        choices.choose("alpha", "on", in: table)
        choices.set("gamma", on: true, in: table)
        choices.choose("gamma", "current", in: table)
        XCTAssertEqual(choices, ExperimentChoices())
        XCTAssertEqual(try encoded(choices), "{}")

        XCTAssertFalse(choices.isOn("report", in: table), "几选一的不是开关")
        XCTAssertNil(choices.option("alpha", in: table), "开关没有「选的哪一档」")
        XCTAssertFalse(choices.isOn("gamma", in: table))
        XCTAssertNil(choices.option("gamma", in: table))
    }

    /// 两份选择之间哪几项不一样：比的是算数的值——存着一条已经不认的（没有这一档了、表里没有了）不算变了。
    func testWhichRowsDifferBetweenTwoSetsOfChoices() throws {
        var before = ExperimentChoices()
        var after = ExperimentChoices()
        XCTAssertEqual(after.changed(from: before, in: table), [])
        after.set("beta", on: true, in: table)
        after.choose("report", "withRelease", in: table)
        XCTAssertEqual(after.changed(from: before, in: table).map(\.id), ["report", "beta"], "照表里的先后")
        before.choose("report", "withRelease", in: table)
        XCTAssertEqual(after.changed(from: before, in: table).map(\.id), ["beta"])
        XCTAssertEqual(before.changed(from: after, in: table).map(\.id), ["beta"])

        let stale = try decoded(#"{"removedLongAgo":"on","report":"dropped"}"#)
        XCTAssertEqual(stale.changed(from: ExperimentChoices(), in: table), [])
    }

    /// 按条件合并两份选择（控制器投屏期间冻住 `.nextCast`、放行其余项用它）。
    func testMergingSelectivelyCopiesOnlyMatchingEffects() {
        var base = ExperimentChoices()
        base.set("alpha", on: false, in: table)
        base.choose("report", "current", in: table)
        base.set("beta", on: false, in: table)

        var updated = ExperimentChoices()
        updated.set("alpha", on: true, in: table)
        updated.choose("report", "withFinger", in: table)
        updated.set("beta", on: true, in: table)

        let onlyNonNextCast = base.merging(updated, where: { $0.effect != .nextCast }, in: table)
        XCTAssertFalse(onlyNonNextCast.isOn("alpha", in: table), ".nextCast 开关保持冻结")
        XCTAssertEqual(onlyNonNextCast.option("report", in: table), "current", ".nextCast 几选一保持冻结")
        XCTAssertTrue(onlyNonNextCast.isOn("beta", in: table), "非 .nextCast 项立即合入")

        let onlyNextCast = base.merging(updated, where: { $0.effect == .nextCast }, in: table)
        XCTAssertTrue(onlyNextCast.isOn("alpha", in: table))
        XCTAssertEqual(onlyNextCast.option("report", in: table), "withFinger")
        XCTAssertFalse(onlyNextCast.isOn("beta", in: table))
    }

    /// 当场读的那个盒子：换进去什么读出来就是什么；没换过的时候都是默认。
    func testTheBoxOfCurrentChoicesGivesBackWhatWasLastPutIn() {
        let current = CurrentExperiments()
        XCTAssertEqual(current.now, ExperimentChoices())
        XCTAssertFalse(current.isOn(Experiments.cornerMasks))
        XCTAssertNil(current.option(Experiments.cornerMasks), "它是开关，不是几选一")
        var choices = ExperimentChoices()
        choices.set(Experiments.cornerMasks, on: true)
        current.replace(with: choices)
        XCTAssertEqual(current.now, choices)
        XCTAssertTrue(current.isOn(Experiments.cornerMasks))
        current.replace(with: ExperimentChoices())
        XCTAssertFalse(current.isOn(Experiments.cornerMasks))
    }

    // MARK: 存档

    func testChoicesSurviveARoundTrip() throws {
        var choices = ExperimentChoices()
        choices.set("alpha", on: true, in: table)
        choices.choose("report", "withRelease", in: table)
        let json = try encoded(choices)
        XCTAssertEqual(json, #"{"alpha":"on","report":"withRelease"}"#)
        let back = try decoded(json)
        XCTAssertEqual(back, choices)
        XCTAssertTrue(back.isOn("alpha", in: table))
        XCTAssertEqual(back.option("report", in: table), "withRelease")
    }

    /// 存档里留着的一项后来转正或者删了、选的那一档后来没有了、一个开关后来改成了几选一：问的时候都照默认算，
    /// 不出怪值；存设置之前收拾一遍（`pruned`）就不在了。
    func testWhatWasArchivedForARowOrAnOptionThatIsGoneReadsAsTheDefaultAndIsPrunedAway() throws {
        let archived = try decoded(
            #"{"removedLongAgo":"on","alpha":"on","report":"dropped","beta":"current"}"#)
        XCTAssertTrue(archived.isOn("alpha", in: table))
        XCTAssertFalse(archived.isOn("removedLongAgo", in: table))
        XCTAssertEqual(archived.option("report", in: table), "current", "那一档已经没有了：照默认")
        XCTAssertFalse(archived.isOn("beta", in: table), "存的不是开关的词：照关算")
        XCTAssertEqual(archived.summary(in: table), ["alpha"])

        let kept = archived.pruned(in: table)
        XCTAssertEqual(try encoded(kept), #"{"alpha":"on"}"#)
        XCTAssertEqual(kept.pruned(in: table), kept)
        // 写成默认值的那一条也不留。
        XCTAssertEqual(
            try decoded(#"{"alpha":"off","report":"current"}"#).pruned(in: table), ExperimentChoices())
        // 表空了（都转正或者删完了）：什么都不留。
        XCTAssertEqual(archived.pruned(in: []), ExperimentChoices())
        XCTAssertEqual(archived.summary(in: []), [])
    }

    /// 读不懂的存档当成没拨过，从不抛错：这一组读坏了不能把别的设置一起带坏。一条读不懂不连累别的。
    func testAnArchiveThatCannotBeUnderstoodReadsAsNothingChosen() throws {
        struct Settings: Decodable {
            let experiments: ExperimentChoices
        }
        for garbage in [
            "[]", "true", "\"on\"", "7", "null", "{}", #"{"alpha":true}"#, #"{"alpha":1}"#,
            #"{"alpha":["on"]}"#,
        ] {
            let settings = try JSONDecoder().decode(
                Settings.self, from: Data("{\"experiments\":\(garbage)}".utf8))
            XCTAssertEqual(settings.experiments, ExperimentChoices(), garbage)
        }
        let mixed = try decoded(#"{"alpha":true,"beta":"on","report":7}"#)
        XCTAssertEqual(mixed.summary(in: table), ["beta"])
    }

    // MARK: 正在试的那张表

    /// 每一行都得填全：标识不重、写法合规矩；几选一的至少两档、各不相同。表是空的也过——
    /// 都转正或者删完的时候它就该是空的。
    func testEveryRowInTheLiveTableIsComplete() {
        let ids = Experiments.all.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "标识重了：\(ids)")
        let name = "^[a-z][A-Za-z0-9]*$"
        for experiment in Experiments.all {
            let id = experiment.id
            XCTAssertNotNil(id.range(of: name, options: .regularExpression), "标识只用字母数字、小写开头：\(id)")
            if case .choice(let options) = experiment.kind {
                XCTAssertGreaterThanOrEqual(options.count, 2, "\(id) 只有一档，不成其为选")
                XCTAssertEqual(Set(options).count, options.count, "\(id) 的档重了：\(options)")
                for option in options {
                    XCTAssertNotNil(option.range(of: name, options: .regularExpression), "\(id) 的档：\(option)")
                }
            }
        }
    }

    /// 进了表就出现在设置页上，所以表里的每一项都得真有人读：`Sources/`、`App/` 里除了表自己和字，至少有一处写着
    /// `Experiments.<标识>`（组合根里照它配内容源 / 接收端的那一句，或者别的模块里读它的地方）。拨了没反应的
    /// 开关不许进表；一项转正或者删掉时，读它的那几处跟着改，这里不用动。
    ///
    /// 只管「有人读」，读了之后做得对不对是各项自己的用例和真机的事。
    func testEveryRowInTheLiveTableIsReadSomewhere() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let notReaders = ["Sources/AppCore/Experiments.swift", "Sources/Presentation/CastCopy.swift"]
        var sources: [(path: String, text: String)] = []
        for folder in ["Sources", "App"] {
            let root = repository.appendingPathComponent(folder)
            let files = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path), "没有 \(folder)/")
            for case let relative as String in files where relative.hasSuffix(".swift") {
                let path = "\(folder)/\(relative)"
                if notReaders.contains(path) { continue }
                sources.append(
                    (path, try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)))
            }
        }
        XCTAssertGreaterThan(sources.count, 100, "没读到源码：\(repository.path)")
        for experiment in Experiments.all {
            let mention = "Experiments\\.\(experiment.id)(?![A-Za-z0-9_])"
            let readers = sources.filter { $0.text.range(of: mention, options: .regularExpression) != nil }
            XCTAssertFalse(readers.isEmpty, "\(experiment.id) 在表里，可是没有哪里读它：这个开关拨了没反应")
        }
    }

    /// 表和账对得上（门禁核「表里每项……文档里有它」）：`docs/EXPERIMENTS.md`「当前实验项」那张表里
    /// 的每一行都在 `Experiments.all` 里、状态是「测试中」，反过来表里每一项那里都有一行；「已结项」里只有
    /// 「转正」「已删」，而且不再出现在表里。别的状态词（草稿里的「待接」之类）不认——带着它进不了主干。
    func testTheLedgerInTheDocumentMatchesTheLiveTable() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(
            contentsOf: repository.appendingPathComponent("docs/EXPERIMENTS.md"), encoding: .utf8)
        let live = try Self.ledger(in: text, under: "## 当前实验项")
        let closed = try Self.ledger(in: text, under: "## 已结项")
        let ids = Experiments.all.map(\.id)

        XCTAssertEqual(live.map(\.id).sorted(), ids.sorted(), "「当前实验项」那张表和 Experiments.all 对不上")
        for row in live {
            XCTAssertEqual(row.status, "测试中", "\(row.id) 的状态：\(row.status)")
        }
        for row in closed {
            XCTAssertTrue(["转正", "已删"].contains(row.status), "\(row.id) 的状态：\(row.status)")
            XCTAssertFalse(ids.contains(row.id), "\(row.id) 已经结了，表里却还有它")
        }
        let all = (live + closed).map(\.id)
        XCTAssertEqual(Set(all).count, all.count, "账上有一项记了两回：\(all)")
    }

    /// 取文档里某一节的那张表：每一行头一格是「`标识`」、第二格是状态。
    static func ledger(in text: String, under heading: String) throws -> [(id: String, status: String)] {
        let lines = text.components(separatedBy: "\n")
        let start = try XCTUnwrap(lines.firstIndex(of: heading), "文档里没有「\(heading)」这一节")
        var rows: [(id: String, status: String)] = []
        for line in lines[(start + 1)...] {
            if line.hasPrefix("## ") { break }
            let cells = line.split(separator: "|", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard cells.count >= 3, cells[1].hasPrefix("`"), cells[1].hasSuffix("`"), cells[1].count > 2
            else { continue }
            rows.append((String(cells[1].dropFirst().dropLast()), cells[2]))
        }
        return rows
    }

    /// 上面那个读法自己也验一下：读得出行、认得出状态、到下一节就停。
    func testReadingTheLedger() throws {
        let text = """
            # 标题
            ## 当前实验项
            说明文字。
            | 标识 | 状态 | 做什么 |
            |---|---|---|
            | `alpha` | 测试中 | 甲 |
            | `report` | 待接 | 乙 |
            ### 小节
            | `beta` | 测试中 | 丙 |
            ## 已结项
            | `old` | 已删 | 甲 |
            """
        let live = try Self.ledger(in: text, under: "## 当前实验项")
        XCTAssertEqual(live.map(\.id), ["alpha", "report", "beta"])
        XCTAssertEqual(live.map(\.status), ["测试中", "待接", "测试中"])
        let closed = try Self.ledger(in: text, under: "## 已结项")
        XCTAssertEqual(closed.map(\.id), ["old"])
        XCTAssertEqual(closed.map(\.status), ["已删"])
    }
}
