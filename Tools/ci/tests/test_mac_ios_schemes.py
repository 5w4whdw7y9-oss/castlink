"""Tools/ci/mac-ios-schemes.sh：scheme 的名单取不到时停下，不报「失败 0 个」。

这只脚本在 Mac 上把库产品逐个对着 iOS 编一遍，名单是从 `.github/workflows/ci.yml` 里按「for scheme in … ; do」
那一段取的。那个文件不在、或者那一段换了写法，取出来是空的——原来就这样往下走：一个都不编，最后一行
「DONE 失败 0 个」，退出码 0。

这里给它一个临时仓库和一只假的 `xcodebuild`（记下被叫去编了哪个 scheme、照摆好的结果退出），看三种：
名单取不到、取到了都编过、取到了有一个编不过。真跑要 Mac 和 Xcode。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import stat
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "mac-ios-schemes.sh"))

CI = """jobs:
  build-ios:
    steps:
      - run: |
          for scheme in Alpha Beta \\
            Gamma; do
            xcodebuild build -quiet -scheme "$scheme"
          done
"""
XCODEBUILD = """#!/bin/bash
if [ "$1" = "-version" ]; then echo "Xcode 0.0"; exit 0; fi
scheme=""
while [ $# -gt 0 ]; do
    [ "$1" = "-scheme" ] && scheme=$2
    shift
done
echo "$scheme" >> "$FAKE_BUILT"
case " $FAKE_BROKEN " in *" $scheme "*) echo "/x/a.swift:1:1: error: 编不过"; exit 65 ;; esac
exit 0
"""


class SchemeListMustNotBeEmpty(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        root = self.scratch.name
        self.repo = os.path.join(root, "repo")
        os.makedirs(self.repo)
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q",
                        "--allow-empty", "-m", "起头"], cwd=self.repo, check=True)
        self.bin = os.path.join(root, "bin")
        os.mkdir(self.bin)
        path = os.path.join(self.bin, "xcodebuild")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(XCODEBUILD)
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        self.built = os.path.join(root, "built")
        self.home = os.path.join(root, "home")

    def workflow(self, text):
        os.makedirs(os.path.join(self.repo, ".github", "workflows"))
        with open(os.path.join(self.repo, ".github", "workflows", "ci.yml"), "w", encoding="utf-8") as handle:
            handle.write(text)

    def run_script(self, broken=""):
        environment = dict(os.environ, PATH=self.bin + os.pathsep + os.environ["PATH"], HOME=self.home,
                           FAKE_BUILT=self.built, FAKE_BROKEN=broken)
        done = subprocess.run(["/bin/sh", SCRIPT], cwd=self.repo, env=environment, capture_output=True, text=True,
                              timeout=60)
        try:
            with open(self.built, encoding="utf-8") as handle:
                built = handle.read().split()
        except FileNotFoundError:
            built = []
        return done, built

    def test_without_the_workflow_file_it_stops_instead_of_reporting_zero_failures(self):
        done, built = self.run_script()
        self.assertEqual(done.returncode, 99, done.stdout + done.stderr)
        self.assertEqual(built, [])
        self.assertIn("一个 scheme 都没有", done.stdout)
        self.assertNotIn("失败 0 个", done.stdout)

    def test_when_the_loop_in_the_workflow_is_written_another_way_it_stops_too(self):
        self.workflow("jobs:\n  build-ios:\n    steps:\n      - run: xcodebuild build -scheme Alpha\n")
        done, built = self.run_script()
        self.assertEqual(done.returncode, 99, done.stdout + done.stderr)
        self.assertEqual(built, [])

    def test_with_the_list_every_scheme_is_built(self):
        self.workflow(CI)
        done, built = self.run_script()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(built, ["Alpha", "Beta", "Gamma"])
        self.assertIn("DONE 失败 0 个", done.stdout)

    def test_a_scheme_that_does_not_build_is_counted(self):
        self.workflow(CI)
        done, built = self.run_script(broken="Beta")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertEqual(built, ["Alpha", "Beta", "Gamma"])
        self.assertIn("DONE 失败 1 个", done.stdout)


if __name__ == "__main__":
    unittest.main()
