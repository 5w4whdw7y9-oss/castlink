"""Tools/ci/mac-follow.sh：有人排着时让开，但让满一段时间还没跑成就不再让。

真跑要连 Mac。这里给它一个临时仓库（带一个叫 mac 的本地镜像）和一个假 `ssh`：问「Mac 闲不闲」答闲，送脚本的
读掉，排队跑的那一句一律答 75（「有人排着，让开了」）。看它头一轮带的是 MAC_HEAVY_YIELD=1，让满时限之后那一轮
带的是 0，并且记了一笔。
没验的：真 Mac 上 mac-heavy.sh 让开时确实以 75 退出（那一头的用例在 test_mac_heavy.py）。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import stat
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "mac-follow.sh"))

FAKE_SSH = """#!/bin/bash
said="${@: -1}"
echo "$said" | tr '\\n' ' ' | cut -c1-160 >> "$FAKE_DIR/ssh.calls"
echo >> "$FAKE_DIR/ssh.calls"
case "$said" in
    *"mac-heavy.sh mac-follow"*)
        echo "mac-heavy：还有 1 件在排，这一件是会让的，这次不跑"
        exit 75
        ;;
    *"cat > "*)
        cat > /dev/null
        exit 0
        ;;
    *)
        echo "0 999999"
        exit 0
        ;;
esac
"""


def git(cwd, *arguments):
    subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *arguments], cwd=cwd, check=True,
                   capture_output=True)


class FollowYields(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        root = self.scratch.name
        self.bin = os.path.join(root, "bin")
        os.mkdir(self.bin)
        path = os.path.join(self.bin, "ssh")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(FAKE_SSH)
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)

        self.repo = os.path.join(root, "repo")
        os.makedirs(os.path.join(self.repo, "Tools", "ci"))
        os.makedirs(os.path.join(self.repo, "Sources"))
        for name in ("Tools/ci/mac-heavy.sh", "Tools/ci/mac-follow-remote.sh", "Sources/a.swift"):
            with open(os.path.join(self.repo, name), "w", encoding="utf-8") as handle:
                handle.write("# 占位\n")
        git(self.repo, "init", "-q", "-b", "trunk")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "起头")
        mirror = os.path.join(root, "mirror.git")
        git(root, "init", "-q", "--bare", mirror)
        git(self.repo, "remote", "add", "mac", mirror)
        self.out = os.path.join(root, "out")
        self.calls = os.path.join(root, "ssh.calls")
        self.environment = dict(
            os.environ, PATH=self.bin + os.pathsep + os.environ["PATH"], FAKE_DIR=root,
            MAC_FOLLOW_REPO=self.repo, MAC_FOLLOW_BRANCH="trunk", MAC_FOLLOW_HOST="nobody@nowhere",
            MAC_FOLLOW_OUT=self.out, MAC_FOLLOW_INTERVAL="1")
        self.environment.pop("MAC_FOLLOW_ONCE", None)

    def tearDown(self):
        self.scratch.cleanup()

    def heavy_calls(self):
        try:
            with open(self.calls, encoding="utf-8") as handle:
                return [line for line in handle.read().splitlines() if "mac-heavy.sh mac-follow" in line]
        except FileNotFoundError:
            return []

    def follow_until(self, enough, **extra):
        process = subprocess.Popen(["/bin/bash", SCRIPT], env=dict(self.environment, **extra),
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.time() + 40
            while time.time() < deadline and not enough(self.heavy_calls()):
                time.sleep(0.2)
        finally:
            process.terminate()
            process.wait(timeout=10)
        return self.heavy_calls()

    def log(self):
        with open(os.path.join(self.out, "follow.log"), encoding="utf-8") as handle:
            return handle.read()

    def test_yields_at_first_and_stops_yielding_after_the_limit(self):
        calls = self.follow_until(lambda seen: any("MAC_HEAVY_YIELD=0" in call for call in seen),
                                  MAC_FOLLOW_YIELD_FOR="2")
        self.assertGreaterEqual(len(calls), 2, calls)
        self.assertIn("MAC_HEAVY_YIELD=1 ", calls[0])
        self.assertIn("MAC_HEAVY_YIELD=0 ", calls[-1])
        log = self.log()
        self.assertIn("这一轮没跑（mac-heavy：还有 1 件在排", log)
        self.assertIn("还没跑成，这一轮不让了，照常排队", log)

    def test_keeps_yielding_while_inside_the_limit(self):
        calls = self.follow_until(lambda seen: len(seen) >= 3, MAC_FOLLOW_YIELD_FOR="3600")
        self.assertGreaterEqual(len(calls), 3, calls)
        self.assertTrue(all("MAC_HEAVY_YIELD=1 " in call for call in calls), calls)
        self.assertNotIn("不让了", self.log())


if __name__ == "__main__":
    unittest.main()
