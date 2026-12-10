"""Tools/ci/mac-candidate.sh：Mac 上点名的用例有败的时候，结果那一行下面带着断言的原话。

真跑要连 Mac。这里把它连 Mac 的三样（往镜像推、ssh 送脚本、mac-run.sh 排队跑）换成假的，喂一段照 Mac 上输出的
样子写的文字，只核本机这一头怎么读、怎么报——早先只带回败了哪几条用例的名字，断言的原话要另去读 Mac 上的日志
。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import shutil
import stat
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
CI = os.path.normpath(os.path.join(HERE, ".."))

FAILING = """\
swiftpm-rc=1
编译：退出码 0，182 秒
测试：退出码 1，失败 2 例
--- 编译错误（去重）
--- 测试类
Test Suite 'FooTests' failed
\t Executed 5 tests, with 3 failures (0 unexpected) in 0.812 (0.815) seconds
--- 跳过的
--- 失败的
Test Case '-[CastLinkCoreTests.FooTests testA]' failed
Test Case '-[CastLinkCoreTests.FooTests testB]' failed
--- 失败的原话
Tests/CastLinkCoreTests/FooTests.swift:12: error: -[CastLinkCoreTests.FooTests testA] : XCTAssertEqual failed: ("1") is not equal to ("2") - 数不对
Tests/CastLinkCoreTests/FooTests.swift:30: error: -[CastLinkCoreTests.FooTests testB] : XCTAssertTrue failed - 没等到
--- 原话完
--- 跑了的用例
CastLinkCoreTests.FooTests/testA
CastLinkCoreTests.FooTests/testB
CastLinkCoreTests.FooTests/testC
CastLinkCoreTests.FooTests/testD
CastLinkCoreTests.FooTests/testE
--- 用例完
app-rc=0
build-ios｜1a2b3c4｜Debug｜编过｜用时 41 秒
"""

PASSING = """\
swiftpm-rc=0
编译：退出码 0，182 秒
测试：退出码 0，失败 0 例
--- 编译错误（去重）
--- 测试类
Test Suite 'FooTests' passed
\t Executed 5 tests, with 0 failures (0 unexpected) in 0.812 (0.815) seconds
--- 跳过的
--- 失败的
--- 失败的原话
--- 原话完
--- 跑了的用例
CastLinkCoreTests.FooTests/testA
CastLinkCoreTests.FooTests/testB
CastLinkCoreTests.FooTests/testC
CastLinkCoreTests.FooTests/testD
CastLinkCoreTests.FooTests/testE
--- 用例完
app-rc=0
build-ios｜1a2b3c4｜Debug｜编过｜用时 41 秒
"""


def executable(path, body):
    with open(path, "w", encoding="utf-8") as script:
        script.write(body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)


class MacCandidateOutputTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="mac-candidate-test-")
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        # 被测的脚本连同它带到 Mac 上的那一份，放到一个目录里；排队跑的那一个换成假的：只把备好的文字打出来。
        self.ci = os.path.join(self.root, "ci")
        os.mkdir(self.ci)
        for name in ("mac-candidate.sh", "mac-swiftpm.sh"):
            shutil.copy(os.path.join(CI, name), os.path.join(self.ci, name))
        self.remote = os.path.join(self.root, "remote.txt")
        executable(os.path.join(self.ci, "mac-run.sh"), '#!/bin/bash\ncat "$FAKE_REMOTE_OUTPUT"\n')
        # 假的 ssh：把送过去的脚本读掉，什么都不做。
        self.bin = os.path.join(self.root, "bin")
        os.mkdir(self.bin)
        executable(os.path.join(self.bin, "ssh"), "#!/bin/bash\ncat > /dev/null\nexit 0\n")
        # 一个有一笔提交的仓库，带一个叫 mac 的镜像（本机上的空仓库）。
        self.repo = os.path.join(self.root, "repo")
        mirror = os.path.join(self.root, "mac.git")
        self.git("init", "-q", self.repo, cwd=self.root)
        self.git("init", "-q", "--bare", mirror, cwd=self.root)
        with open(os.path.join(self.repo, "file"), "w", encoding="utf-8") as file:
            file.write("x\n")
        self.git("add", "file")
        self.git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "one")
        self.git("remote", "add", "mac", mirror)
        self.short = self.git("rev-parse", "--short", "HEAD").strip()

    def git(self, *arguments, cwd=None):
        done = subprocess.run(
            ["git", *arguments], cwd=cwd or self.repo, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout

    def run_candidate(self, remote_output):
        with open(self.remote, "w", encoding="utf-8") as file:
            file.write(remote_output)
        environment = dict(os.environ)
        environment["PATH"] = self.bin + os.pathsep + environment["PATH"]
        environment["FAKE_REMOTE_OUTPUT"] = self.remote
        environment["MAC_LOG"] = os.path.join(self.root, "candidate.log")
        environment["CASTLINK_MAC_HOST"] = "nobody@nowhere"
        return subprocess.run(
            [os.path.join(self.ci, "mac-candidate.sh"), "erin", "HEAD", "FooTests"],
            cwd=self.repo, env=environment, capture_output=True, text=True, timeout=120)

    def test_failed_cases_come_back_with_what_the_assertions_said(self):
        done = self.run_candidate(FAILING)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        lines = done.stdout.splitlines()
        self.assertEqual(
            lines[0],
            f"mac-candidate｜{self.short}｜SwiftPM：不过（退出码 1）｜用例：实际跑了 5 条（1 个类：FooTests），2 败，0 跳过｜App：编过（41 秒）")
        # 结果那一行下面：两条断言的原话（哪个文件第几行、期望的和实际的），然后才是完整输出在哪。
        self.assertEqual(
            lines[1:3],
            [
                'Tests/CastLinkCoreTests/FooTests.swift:12: error: -[CastLinkCoreTests.FooTests testA] : '
                'XCTAssertEqual failed: ("1") is not equal to ("2") - 数不对',
                "Tests/CastLinkCoreTests/FooTests.swift:30: error: -[CastLinkCoreTests.FooTests testB] : "
                "XCTAssertTrue failed - 没等到",
            ])
        self.assertTrue(lines[3].startswith("完整输出："), lines)
        self.assertEqual(len(lines), 4, lines)

    def test_when_everything_passes_nothing_is_added(self):
        done = self.run_candidate(PASSING)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        lines = done.stdout.splitlines()
        self.assertEqual(
            lines[0],
            f"mac-candidate｜{self.short}｜SwiftPM：过（182 秒）｜用例：实际跑了 5 条（1 个类：FooTests），0 败，0 跳过｜App：编过（41 秒）")
        self.assertTrue(lines[1].startswith("完整输出："), lines)
        self.assertEqual(len(lines), 2, lines)

    def test_the_script_asks_the_mac_for_those_lines_and_caps_them(self):
        with open(os.path.join(CI, "mac-candidate.sh"), encoding="utf-8") as script:
            source = script.read()
        # Mac 那一头：从测试日志里取 error: 行，去掉工作副本的路径，每行最多 300 个字、最多 20 行，两头有记号。
        self.assertIn("echo '--- 失败的原话'", source)
        self.assertIn(
            "grep -E ': error: ' \\$tests | sed 's|.*/castlink-src/||' | cut -c1-300 | head -20", source)
        self.assertIn("echo '--- 原话完'", source)
        # push-when-green 把结果那一行和它下面的都打出来，不是只打最后三行（那样原话一多，结果那一行就被挤掉了）。
        with open(os.path.join(CI, "push-when-green.sh"), encoding="utf-8") as script:
            self.assertIn("sed -n '/^mac-candidate｜/,$p' \"$mac_log\"", script.read())


if __name__ == "__main__":
    unittest.main()
