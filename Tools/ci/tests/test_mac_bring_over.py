"""把脚本带到 Mac 上的那一步：不往别人正要执行的那一份里写，两个人同时带也不撞。

`mac-run.sh`、`mac-follow.sh`、`mac-candidate.sh` 每次排队前都把自己要用的脚本带到 Mac 的 ~/castlink-setup/ 里。
原来 `mac-run.sh` 和 `mac-follow.sh` 是直接往原文件里写（`cat > …/mac-heavy.sh`）：两个人同时排、或者和常驻循环
撞上时，后到的会把先到的正要读的那一份截空，轻则报错退出，重则绕过排队的那把锁。
现在三个都是先写到带进程号的临时文件、再改名。

真跑要连 Mac。这里换一个假 `ssh`：带脚本的那一句在一个假的家目录里**照原样执行**（Mac 上是 zsh，这里是 bash，
这一句两边读法一样），别的答个样子。验的是结果，不是那一句怎么写的：
- 原来那一份（留了一个硬链接当「别人正开着的」）一个字节没动；
- 新的那一份内容对、能执行、没有留下临时文件；
- 一个人带到一半时另一个人带完了，前一个照样带得成（临时文件的名字各是各的）。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import glob
import os
import shutil
import stat
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
CI = os.path.normpath(os.path.join(HERE, ".."))
OLD = "旧的那一份，别人正开着\n"

# 带脚本、带命令的那几句在假的家目录里照做，并把每一句记下来；排队跑的那一句不跑。
FAKE_SSH = """#!/bin/bash
said="${@: -1}"
printf '%s\\n' "$said" | tr '\\n' ' ' >> "$FAKE_DIR/ssh.calls"
echo >> "$FAKE_DIR/ssh.calls"
case "$said" in
    *"mac-heavy.sh '"*) exit 0 ;;
    *"mac-heavy.sh mac-follow"*) echo "mac-heavy：还有 1 件在排，这一件是会让的，这次不跑"; exit 75 ;;
    *"cat > "*) HOME="$FAKE_HOME" /bin/bash -c "$said"; exit $? ;;
    *) cat > /dev/null; echo "0 999999"; exit 0 ;;
esac
"""


def executable(path, body):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)


def git(cwd, *arguments):
    subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *arguments], cwd=cwd,
                   check=True, capture_output=True)


class BringOver(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="mac-bring-over-")
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.bin = os.path.join(self.root, "bin")
        os.mkdir(self.bin)
        executable(os.path.join(self.bin, "ssh"), FAKE_SSH)
        self.home = os.path.join(self.root, "home")
        self.setup = os.path.join(self.home, "castlink-setup")
        os.makedirs(self.setup)
        self.environment = {key: value for key, value in os.environ.items() if not key.startswith("MAC_")}
        self.environment.update(
            PATH=self.bin + os.pathsep + os.environ["PATH"], FAKE_DIR=self.root, FAKE_HOME=self.home,
            CASTLINK_MAC_HOST="nobody@nowhere")

    def someone_has_it_open(self, name):
        """Mac 上已经有一份旧的，另留一个硬链接：别人正开着读的就是这个文件本身。"""
        with open(os.path.join(self.setup, name), "w", encoding="utf-8") as handle:
            handle.write(OLD)
        os.link(os.path.join(self.setup, name), os.path.join(self.root, "in-use-" + name))

    def calls(self):
        try:
            with open(os.path.join(self.root, "ssh.calls"), encoding="utf-8") as handle:
                return handle.read().splitlines()
        except FileNotFoundError:
            return []

    def assert_brought_over(self, name, source):
        with open(source, encoding="utf-8") as handle:
            wanted = handle.read()
        arrived = os.path.join(self.setup, name)
        with open(arrived, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), wanted, name + " 带过去的内容不对")
        self.assertTrue(os.stat(arrived).st_mode & stat.S_IXUSR, name + " 带过去之后不能执行")
        with open(os.path.join(self.root, "in-use-" + name), encoding="utf-8") as handle:
            self.assertEqual(handle.read(), OLD, name + "：别人正开着的那一份被写了")
        leftovers = [os.path.basename(path) for path in glob.glob(os.path.join(self.setup, ".*"))
                     if os.path.basename(path) not in (".", "..")]
        self.assertEqual(leftovers, [], "留下了临时文件")

    def assert_two_at_once(self, name):
        """拿刚才记下的、带 `name` 的那一句原文：甲带到一半停住、乙整个带完、甲接着带完。两个都得成，留下的是
        后带完的那一份，没有临时文件——临时文件的名字不是各是各的话，乙会把甲写了一半的那个改名拿走。"""
        bring = [call for call in self.calls() if "/" + name in call and "cat > " in call]
        self.assertGreaterEqual(len(bring), 1, self.calls())
        command = bring[0].strip()
        environment = dict(self.environment, HOME=self.home)
        first_half, second_half = "#!/bin/sh\n# 甲带的\n", "echo 甲\n"
        slow = subprocess.Popen(["/bin/bash", "-c", command], env=environment, stdin=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True)
        slow.stdin.write(first_half)
        slow.stdin.flush()
        deadline = time.time() + 10
        while time.time() < deadline and not glob.glob(os.path.join(self.setup, ".*incoming*")):
            time.sleep(0.01)
        quick = subprocess.run(["/bin/bash", "-c", command], env=environment, input="#!/bin/sh\necho 乙\n",
                               capture_output=True, text=True, timeout=30)
        self.assertEqual(quick.returncode, 0, quick.stderr)
        slow.stdin.write(second_half)
        slow.stdin.close()
        code = slow.wait(timeout=30)
        complaint = slow.stderr.read()
        slow.stderr.close()
        self.assertEqual(code, 0, name + "：两个人同时带，先起的那个没带成：" + complaint)
        with open(os.path.join(self.setup, name), encoding="utf-8") as handle:
            self.assertEqual(handle.read(), first_half + second_half, name)
        self.assertEqual(glob.glob(os.path.join(self.setup, ".*incoming*")), [], "留下了临时文件")

    # MARK: mac-run.sh

    def run_mac_run(self):
        return subprocess.run(["/bin/bash", os.path.join(CI, "mac-run.sh"), "alice", "echo 重活"],
                              env=self.environment, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                              timeout=30)

    def test_mac_run_does_not_write_into_the_script_someone_is_running(self):
        self.someone_has_it_open("mac-heavy.sh")
        done = self.run_mac_run()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(sorted(name for name in os.listdir(self.setup) if not name.startswith("run.")),
                         ["mac-heavy.sh"])
        self.assert_brought_over("mac-heavy.sh", os.path.join(CI, "mac-heavy.sh"))

    def test_two_people_running_mac_run_at_once_both_bring_it_over(self):
        self.assertEqual(self.run_mac_run().returncode, 0)
        self.assert_two_at_once("mac-heavy.sh")

    # MARK: mac-follow.sh

    def test_mac_follow_does_not_write_into_the_scripts_someone_is_running(self):
        repo = os.path.join(self.root, "repo")
        os.makedirs(os.path.join(repo, "Tools", "ci"))
        os.makedirs(os.path.join(repo, "Sources"))
        for name in ("mac-heavy.sh", "mac-follow-remote.sh"):
            with open(os.path.join(repo, "Tools", "ci", name), "w", encoding="utf-8") as handle:
                handle.write("#!/bin/sh\n# 新带来的 " + name + "\n")
            self.someone_has_it_open(name)
        with open(os.path.join(repo, "Sources", "a.swift"), "w", encoding="utf-8") as handle:
            handle.write("// 占位\n")
        git(repo, "init", "-q", "-b", "trunk")
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "起头")
        mirror = os.path.join(self.root, "mirror.git")
        git(self.root, "init", "-q", "--bare", mirror)
        git(repo, "remote", "add", "mac", mirror)
        environment = dict(
            self.environment, MAC_FOLLOW_REPO=repo, MAC_FOLLOW_BRANCH="trunk", MAC_FOLLOW_HOST="nobody@nowhere",
            MAC_FOLLOW_OUT=os.path.join(self.root, "out"), MAC_FOLLOW_INTERVAL="1")
        process = subprocess.Popen(["/bin/bash", os.path.join(CI, "mac-follow.sh")], env=environment,
                                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL)
        try:
            deadline = time.time() + 40
            while time.time() < deadline and not any("mac-heavy.sh mac-follow" in call for call in self.calls()):
                time.sleep(0.2)
        finally:
            process.terminate()
            process.wait(timeout=10)
        self.assertTrue(any("mac-heavy.sh mac-follow" in call for call in self.calls()), self.calls())
        for name in ("mac-heavy.sh", "mac-follow-remote.sh"):
            self.assert_brought_over(name, os.path.join(repo, "Tools", "ci", name))
        for name in ("mac-heavy.sh", "mac-follow-remote.sh"):
            self.assert_two_at_once(name)

    # MARK: mac-candidate.sh

    def test_mac_candidate_does_not_write_into_the_script_someone_is_running(self):
        ci = os.path.join(self.root, "ci")
        os.mkdir(ci)
        for name in ("mac-candidate.sh", "mac-swiftpm.sh"):
            shutil.copy(os.path.join(CI, name), os.path.join(ci, name))
        executable(os.path.join(ci, "mac-run.sh"), "#!/bin/bash\necho swiftpm-rc=0\necho app-rc=0\n")
        repo = os.path.join(self.root, "repo")
        mirror = os.path.join(self.root, "mac.git")
        os.mkdir(repo)
        git(repo, "init", "-q")
        git(self.root, "init", "-q", "--bare", mirror)
        with open(os.path.join(repo, "file"), "w", encoding="utf-8") as handle:
            handle.write("x\n")
        git(repo, "add", "file")
        git(repo, "commit", "-q", "-m", "one")
        git(repo, "remote", "add", "mac", mirror)
        self.someone_has_it_open("mac-swiftpm.sh")
        environment = dict(self.environment, MAC_LOG=os.path.join(self.root, "candidate.log"))
        subprocess.run([os.path.join(ci, "mac-candidate.sh"), "erin", "HEAD"], cwd=repo, env=environment,
                       stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
        self.assert_brought_over("mac-swiftpm.sh", os.path.join(CI, "mac-swiftpm.sh"))
        self.assert_two_at_once("mac-swiftpm.sh")


if __name__ == "__main__":
    unittest.main()
