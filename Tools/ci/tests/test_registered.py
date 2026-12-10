"""Tools/ci/registered.py：几样登记在册、只降不升的写法，门禁靠它拦「新写了一处」。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import importlib.util
import io
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("registered", os.path.join(HERE, "..", "registered.py"))
registered = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(registered)

WAITS = """final class SomeTests: XCTestCase {
    func testOne() async throws {
        try await waitUntil("挂上了") { clock.pendingDelays.contains(.seconds(1)) }
        clock.advance(by: .seconds(1))
        try await waitUntil("只剩这一只") { clock.pendingDelays == [.seconds(2)] }
    }
}
"""


class Tree(unittest.TestCase):
    """一棵临时的树，里面只有用例要的那几个文件。"""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.previous = os.getcwd()
        os.chdir(self.directory.name)
        self.addCleanup(os.chdir, self.previous)
        os.makedirs("Tools/ci")

    def put(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as out:
            out.write(text)

    def run_tool(self, *arguments):
        output = io.StringIO()
        status = registered.main(list(arguments), out=output)
        return status, output.getvalue().splitlines()

    def register(self, kind):
        status, _ = self.run_tool("--write", kind)
        self.assertEqual(status, 0)


class ClockWaitTests(Tree):
    def test_what_counts(self):
        counted = [
            "try await waitUntil(\"挂上了\") { clock.pendingDelays.contains(.seconds(1)) }",
            "clock.scheduledCount > before && clock.pendingDelays.contains(step)",
            "XCTAssertTrue(rig.clock.pendingDelays == [.milliseconds(500)])",
            "while !clock.pendingDelays.contains { $0 == wait } { await Task.yield() }",
        ]
        ignored = [
            "XCTAssertEqual(clock.pendingDelays, [.seconds(1)], \"只挂着这一只\")",
            "XCTFail(\"没等到（挂着的：\\(clock.pendingDelays)）\")",
            "try await waitUntil(\"都撤了\") { clock.pendingDelays.isEmpty }",
            "guard await clock.newTimer(since: mark, lasting: span) else { return }",
        ]
        for line in counted:
            self.assertIsNotNone(registered.CLOCK_WAIT.search(line), line)
        for line in ignored:
            self.assertIsNone(registered.CLOCK_WAIT.search(line), line)

    def test_what_is_registered_passes_and_a_new_wait_fails_with_its_line(self):
        self.put("Tests/SomeTests/SomeTests.swift", WAITS)
        self.register("clock-waits")
        status, lines = self.run_tool("clock-waits")
        self.assertEqual(status, 0)
        self.assertEqual(lines, ["clock-waits：共 2 处。"])

        self.put(
            "Tests/SomeTests/MoreTests.swift",
            "// clock.pendingDelays.contains(.seconds(9)) 写在注释里的不算\n"
            "let armed = clock.pendingDelays.contains(.seconds(5))\n")
        status, lines = self.run_tool("clock-waits")
        self.assertEqual(status, 1)
        self.assertEqual(
            lines[0],
            "多出来（clock-waits）：Tests/SomeTests/MoreTests.swift:2: let armed = clock.pendingDelays.contains(.seconds(5))")
        self.assertTrue(any("多出 1 处" in line and "--write clock-waits" in line for line in lines), lines)

    def test_a_wait_that_is_gone_passes_with_a_reminder(self):
        self.put("Tests/SomeTests/SomeTests.swift", WAITS)
        self.register("clock-waits")
        self.put("Tests/SomeTests/SomeTests.swift", WAITS.replace("clock.pendingDelays == [.seconds(2)]", "true"))
        status, lines = self.run_tool("clock-waits")
        self.assertEqual(status, 0)
        self.assertIn(
            "少了（clock-waits）：Tests/SomeTests/SomeTests.swift: "
            "try await waitUntil(\"只剩这一只\") { clock.pendingDelays == [.seconds(2)] }", lines)
        self.assertTrue(any("少了 1 处" in line for line in lines), lines)

    def test_only_tests_are_looked_at(self):
        self.put("Tests/SomeTests/SomeTests.swift", WAITS)
        self.register("clock-waits")
        self.put("Sources/Simulation/Clock.swift", "let same = pendingDelays == other.pendingDelays\n")
        status, _ = self.run_tool("clock-waits")
        self.assertEqual(status, 0)


POLLS = """final class SomeTests: XCTestCase {
    func testOne() async throws {
        clock.advance(by: .seconds(1))
        try await waitUntil("稳住了") {
            clock.advance(by: .milliseconds(250))
            return call.nightModes == [true, false]
        }
        try await waitUntil("到了") { seen.count == 2 }
    }
}
"""


class PollAdvanceTests(Tree):
    def found(self, text):
        return registered.poll_advances(text)

    def test_what_counts(self):
        self.assertEqual(self.found(POLLS), [(5, "clock.advance(by: .milliseconds(250))")])
        # 条件写在一行里的、带着别的参数的、闭包里还有闭包的、一个条件里拨两回的。
        self.assertEqual(
            self.found('try await waitUntil("连上了") { rig.clock.advance(by: step); return log.count == 2 }\n'),
            [(1, 'try await waitUntil("连上了") { rig.clock.advance(by: step); return log.count == 2 }')])
        self.assertEqual(
            self.found(
                'try await waitUntil("收尾了", timeoutSeconds: 2, file: file, line: line) {\n'
                "    await self.settle()\n"
                "    if finished.isSet { return true }\n"
                "    clock.advance(by: .milliseconds(100))\n"
                "    return false\n"
                "}\n"),
            [(4, "clock.advance(by: .milliseconds(100))")])
        self.assertEqual(
            len(self.found(
                'try await waitUntil("两只钟") {\n    a.advance(by: one)\n    b.advance(by: one)\n    return done\n}\n')),
            2)
        # 条件没写成尾随闭包、直接放在括号里的。
        self.assertEqual(
            self.found('try await waitUntil("连上了", { clock.advance(by: step); return log.count == 2 })\n'),
            [(1, 'try await waitUntil("连上了", { clock.advance(by: step); return log.count == 2 })')])

    def test_what_does_not_count(self):
        ignored = [
            # 条件外面拨的：拨够了再等。
            'clock.advance(by: .seconds(1))\ntry await waitUntil("到了") { seen.count == 2 }\n',
            # 封了顶的拨法。
            'try await waitUntil("稳住了") {\n    steps.next()\n    return seen.count == 2\n}\n',
            # 注释里、失败信息里写着的。
            'try await waitUntil("到了") {\n    // 以前这里 clock.advance(by: .seconds(1))\n    return seen.count == 2\n}\n',
            'try await waitUntil("别写 clock.advance(by: x) { }") { seen.count == 2 }\n',
            # 不是 waitUntil 的条件：数着圈拨的、别的闭包里拨的。
            "for _ in 0..<8 {\n    clock.advance(by: quarter)\n    _ = await controller.snapshot\n}\n",
            "sink.onConnect = { clock.advance(by: .seconds(1)) }\n",
            # waitUntil 自己的定义。
            "func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {\n"
            "    clock.advance(by: .milliseconds(1))\n}\n",
        ]
        for text in ignored:
            self.assertEqual(self.found(text), [], text)

    def test_braces_and_parentheses_inside_strings_do_not_confuse_the_counting(self):
        text = (
            'try await waitUntil("右括号 ) 和花括号 } 写在说明里：\\(what)") {\n'
            '    log.add("又一个 }")\n'
            "    clock.advance(by: .milliseconds(1))\n"
            "    return done\n"
            "}\n"
            "clock.advance(by: .seconds(5))\n")
        self.assertEqual(self.found(text), [(3, "clock.advance(by: .milliseconds(1))")])

    def test_what_is_registered_passes_and_a_new_one_fails_with_its_line_and_the_way_out(self):
        self.put("Tests/SomeTests/SomeTests.swift", POLLS)
        self.register("poll-advances")
        status, lines = self.run_tool("poll-advances")
        self.assertEqual((status, lines), (0, ["poll-advances：共 1 处。"]))

        self.put(
            "Tests/SomeTests/MoreTests.swift",
            'func testTwo() async throws {\n    try await waitUntil("重连上了") {\n'
            "        clock.advance(by: .milliseconds(100))\n        return log.count == 2\n    }\n}\n")
        status, lines = self.run_tool("poll-advances")
        self.assertEqual(status, 1)
        self.assertEqual(
            lines[0],
            "多出来（poll-advances）：Tests/SomeTests/MoreTests.swift:3: clock.advance(by: .milliseconds(100))")
        told = [line for line in lines if "多出 1 处" in line]
        self.assertEqual(len(told), 1, lines)
        self.assertIn("steps.next()", told[0])
        self.assertIn("--write poll-advances", told[0])

    def test_one_that_is_gone_passes_with_a_reminder(self):
        self.put("Tests/SomeTests/SomeTests.swift", POLLS)
        self.register("poll-advances")
        self.put("Tests/SomeTests/SomeTests.swift", POLLS.replace("clock.advance(by: .milliseconds(250))", "steps.next()"))
        status, lines = self.run_tool("poll-advances")
        self.assertEqual(status, 0)
        self.assertIn(
            "少了（poll-advances）：Tests/SomeTests/SomeTests.swift: clock.advance(by: .milliseconds(250))", lines)

    def test_only_tests_are_looked_at(self):
        self.put("Tests/SomeTests/SomeTests.swift", POLLS)
        self.register("poll-advances")
        self.put("Sources/Tools/Lab/Checks.swift", POLLS)
        status, _ = self.run_tool("poll-advances")
        self.assertEqual(status, 0)


class TaskTests(Tree):
    def test_what_counts(self):
        counted = [
            "Task { await self.run() }",
            "let task = Task { [weak self] in",
            "pump = Task(priority: .userInitiated) {",
            "entries = await Task.detached(priority: .userInitiated) {",
            "readTask = Task<Void, Never> { [weak self] in",
            "readTask = Task<Void, Never>(priority: .utility) { [weak self] in",
            "func start() -> Task<Void, Never> { Task { await work() } }",
        ]
        ignored = [
            "private var pump: Task<Void, Never>?",
            "func run(on car: Car) -> Task<Void, Never> {",
            "try await Task.sleep(nanoseconds: 1_000_000)",
            "guard !Task.isCancelled else { return }",
            "group.addTask { await self.read() }",
            "await withTaskGroup(of: Void.self) { group in",
            "let pending = lock.withLock { () -> [Task<Void, Never>] in",
            "var pending = [Task<Void, Never>]()",
            "struct BackgroundTask {",
        ]
        find = lambda line: registered.UNSTRUCTURED_TASK.search(line) and not registered.excluded("tasks", line)
        for line in counted:
            self.assertTrue(find(line), line)
        for line in ignored:
            self.assertFalse(find(line), line)

    def test_a_new_task_in_sources_or_the_app_fails_and_tests_are_not_looked_at(self):
        self.put("Sources/Core/Pump.swift", "func start() {\n    Task { await pump() }\n}\n")
        self.put("Tools/ci/clock-waits-baseline.txt", "# 空的\n")
        self.put("Tools/ci/poll-advances-baseline.txt", "# 空的\n")
        self.put("Tools/ci/continuations-baseline.txt", "# 空的\n")
        self.put("Tools/ci/skips-baseline.txt", "# 空的\n")
        self.put("Tools/ci/dir-scans-baseline.txt", "# 空的\n")
        self.register("tasks")
        self.put("Tests/CoreTests/PumpTests.swift", "func testIt() {\n    Task { await pump() }\n}\n")
        status, lines = self.run_tool()
        self.assertEqual(status, 0, lines)

        self.put("App/CastLinkApp/Root.swift", "func boot() {\n    Task { @MainActor in start() }\n}\n")
        status, lines = self.run_tool()
        self.assertEqual(status, 1)
        self.assertIn("多出来（tasks）：App/CastLinkApp/Root.swift:2: Task { @MainActor in start() }", lines)
        self.assertTrue(any("多出 1 处" in line and "--write tasks" in line for line in lines), lines)

    def test_a_second_task_written_the_same_way_in_the_same_file_still_shows(self):
        self.put("Sources/Core/Pump.swift", "func start() {\n    Task {\n        await pump()\n    }\n}\n")
        self.put("Tools/ci/clock-waits-baseline.txt", "# 空的\n")
        self.register("tasks")
        self.put(
            "Sources/Core/Pump.swift",
            "func start() {\n    Task {\n        await pump()\n    }\n    Task {\n        await drain()\n    }\n}\n")
        status, lines = self.run_tool("tasks")
        self.assertEqual(status, 1)
        self.assertIn("多出来（tasks）：Sources/Core/Pump.swift:5: Task {", lines)


class ContinuationTests(Tree):
    def test_what_counts(self):
        counted = [
            "await withCheckedContinuation { waiters.append($0) }",
            "return await withCheckedContinuation { (continuation: CheckedContinuation<Rest, Never>) in",
            "try await withCheckedThrowingContinuation { continuation in",
            "await withUnsafeContinuation { parked = $0 }",
            "let value = try await withUnsafeThrowingContinuation { box.store($0) }",
        ]
        ignored = [
            "private var waiters: [CheckedContinuation<Void, Never>] = []",
            "waiter.continuation.resume(returning: .reached)",
            "let (stream, continuation) = AsyncStream<Int>.makeStream()",
            "await withTaskCancellationHandler {",
            "func withContinuationOfMyOwn() {}",
        ]
        for line in counted:
            self.assertIsNotNone(registered.CONTINUATION.search(line), line)
        for line in ignored:
            self.assertIsNone(registered.CONTINUATION.search(line), line)

    def test_a_new_bare_continuation_fails_with_its_line_and_asks_the_two_questions(self):
        self.put(
            "Sources/Simulation/Ledger.swift",
            "func waitUntilSettled() async {\n    await withCheckedContinuation { waiters.append($0) }\n}\n")
        self.register("continuations")
        status, lines = self.run_tool("continuations")
        self.assertEqual((status, lines), (0, ["continuations：共 1 处。"]))

        self.put(
            "Tests/SomeTests/RigTests.swift",
            "// await withCheckedContinuation { … } 写在注释里的不算\n"
            "func parked() async {\n    await withCheckedContinuation { gate.park($0) }\n}\n")
        status, lines = self.run_tool("continuations")
        self.assertEqual(status, 1)
        self.assertEqual(
            lines[0],
            "多出来（continuations）：Tests/SomeTests/RigTests.swift:3: await withCheckedContinuation { gate.park($0) }")
        told = [line for line in lines if "多出 1 处" in line]
        self.assertEqual(len(told), 1, lines)
        self.assertIn("每一条路都有人恢复它吗", told[0])
        self.assertIn("StallWatch.beginWaiting", told[0])
        self.assertIn("--write continuations", told[0])
class SkipTests(Tree):
    def test_what_counts(self):
        counted = [
            "throw XCTSkip(\"这台机器上没有复用服务\")",
            "throw XCTSkip(",
            "else { throw XCTSkip(\"displays[0] 应存在\") }",
            "try XCTSkipIf(addresses.isEmpty, \"本机没有非回环的 IPv4 地址\")",
            "try XCTSkipUnless(machineHasALocalNetwork, \"本机没有连着本地网络\")",
        ]
        ignored = [
            "} catch is XCTSkip {",
            "throw Missing(\"displays 应存在\")",
            "XCTFail(\"早先这里抛 XCTSkip\")",
            "let skipped = XCTSkipped.count",
        ]
        for line in counted:
            self.assertIsNotNone(registered.SKIP.search(line), line)
        for line in ignored:
            self.assertIsNone(registered.SKIP.search(line), line)

    def test_a_new_skip_in_a_test_fails_with_its_line_and_says_what_to_do_instead(self):
        self.put(
            "Tests/SomeTests/SomeTests.swift",
            "func testOne() throws {\n    try XCTSkipIf(addresses.isEmpty, \"没有地址\")\n}\n")
        self.register("skips")
        status, lines = self.run_tool("skips")
        self.assertEqual((status, lines), (0, ["skips：共 1 处。"]))

        self.put(
            "Tests/SomeTests/MoreTests.swift",
            "/// 早先这里抛 XCTSkip(\"…\")，写在注释里的不算\n"
            "func testTwo() throws {\n    guard let data = reference() else { throw XCTSkip(\"参考数据读不到\") }\n}\n")
        status, lines = self.run_tool("skips")
        self.assertEqual(status, 1)
        self.assertEqual(
            lines[0],
            "多出来（skips）：Tests/SomeTests/MoreTests.swift:3: "
            "guard let data = reference() else { throw XCTSkip(\"参考数据读不到\") }")
        told = [line for line in lines if "多出 1 处" in line]
        self.assertEqual(len(told), 1, lines)
        self.assertIn("要失败", told[0])
        self.assertIn("--write skips", told[0])

    def test_skips_outside_the_tests_are_not_looked_at(self):
        self.put("Tests/SomeTests/SomeTests.swift", "func testOne() throws {\n    throw XCTSkip(\"没有地址\")\n}\n")
        self.register("skips")
        self.put("Sources/Tools/Lab/Checks.swift", "func check() throws {\n    throw XCTSkip(\"实验室工具里的\")\n}\n")
        status, _ = self.run_tool("skips")
        self.assertEqual(status, 0)


class DirectoryScanTests(Tree):
    def test_what_counts_as_listing_a_directory(self):
        counted = [
            "let files = try FileManager.default.contentsOfDirectory(atPath: module.path).filter {",
            "FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))",
            "let all = try manager.subpathsOfDirectory(atPath: root.path)",
            "for name in manager.subpaths(atPath: root.path) ?? [] {",
        ]
        ignored = [
            "let text = try String(contentsOf: file, encoding: .utf8)",
            "for (index, line) in text.split(separator: \"\\n\").enumerated() {",
            "let data = try Data(contentsOf: root.appendingPathComponent(\"Info.plist\"))",
        ]
        for line in counted:
            self.assertIsNotNone(registered.DIRECTORY_LISTING.search(line), line)
        for line in ignored:
            self.assertIsNone(registered.DIRECTORY_LISTING.search(line), line)

    def test_a_new_listing_in_a_test_fails_with_its_line_and_points_at_the_table_of_readers(self):
        self.put(
            "Tests/SomeTests/LeakTests.swift",
            "func testOne() throws {\n    let open = try FileManager.default.contentsOfDirectory(atPath: \"/proc/self/fd\")\n}\n")
        self.register("dir-scans")
        status, lines = self.run_tool("dir-scans")
        self.assertEqual((status, lines), (0, ["dir-scans：共 1 处。"]))

        self.put(
            "Tests/SomeTests/ScanTests.swift",
            "/// 原来用 enumerator(atPath:) 扫，写在注释里的不算\n"
            "func testTwo() throws {\n    let files = FileManager.default.enumerator(atPath: sources.path)\n}\n")
        status, lines = self.run_tool("dir-scans")
        self.assertEqual(status, 1)
        self.assertEqual(
            lines[0],
            "多出来（dir-scans）：Tests/SomeTests/ScanTests.swift:3: "
            "let files = FileManager.default.enumerator(atPath: sources.path)")
        told = [line for line in lines if "多出 1 处" in line]
        self.assertEqual(len(told), 1, lines)
        self.assertIn("Tools/ci/source-readers.txt", told[0])
        self.assertIn("--write dir-scans", told[0])

    def test_listings_outside_the_tests_are_not_looked_at(self):
        self.put("Tests/SomeTests/SomeTests.swift", "func testOne() {}\n")
        self.register("dir-scans")
        self.put(
            "Sources/Tools/Lab/Walk.swift",
            "func walk() {\n    _ = FileManager.default.enumerator(atPath: \"/tmp\")\n}\n")
        status, _ = self.run_tool("dir-scans")
        self.assertEqual(status, 0)


class ToolTests(Tree):
    def test_a_missing_register_is_an_error_not_a_pass(self):
        self.put("Tests/SomeTests/SomeTests.swift", WAITS)
        status, _ = self.run_tool("clock-waits")
        self.assertEqual(status, 2)

    def test_an_unknown_name_is_an_error(self):
        status, _ = self.run_tool("no-such-thing")
        self.assertEqual(status, 2)

    def test_listing_gives_line_numbers(self):
        self.put("Tests/SomeTests/SomeTests.swift", WAITS)
        status, lines = self.run_tool("--list", "clock-waits")
        self.assertEqual(status, 0)
        self.assertEqual([line.split(": ")[0] for line in lines], [
            "Tests/SomeTests/SomeTests.swift:3", "Tests/SomeTests/SomeTests.swift:5"])


if __name__ == "__main__":
    unittest.main()
