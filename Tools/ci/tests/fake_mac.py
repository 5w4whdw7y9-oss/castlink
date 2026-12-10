"""给 Mac 这一侧脚本的用例用的「假 Mac」：不连 Mac，脚本用的是仓库里的原件。

真跑这些脚本要一台 Mac（ssh 过去，在那边 `git fetch`、`swift build`、`swift test`、`xcodebuild`）。这里把 Mac
换成本机一个临时的家目录：

- 假的 `ssh`：把要在 Mac 上跑的那一句放到这个家目录里跑（`~` 就是它）；
- 假的 `swift` / `xcodebuild`：不编译，照用例摆好的样子退出、打输出（`swift test` 跑的是用例写的一段脚本）；
- 假的 `lockf`、`sysctl`、`ioreg`、`ps`、`sw_vers`、`xcode-select`、`plutil`：答「机器闲着、没人在用」；
- 一个小仓库，带着 `Tools/ci/mac-*.sh`、`Tools/xcode/build-ios.sh`、`build-stamp.sh` 的原件；它叫 `mac` 的远端
  就是假家目录里的 `castlink.git`（Mac 上的镜像）。

所以这里验得到的是：这几个脚本之间怎么传话、怎么读对方的输出、哪一步不对时怎么收场。验不到的是：真的编译器、
真的测试程序、真的 Xcode 会打出什么——那些样子是照 Mac 上见过的输出写的。

不是用例文件（名字不以 test_ 开头），由同目录的用例引进来用。
"""
import os
import shutil
import stat
import subprocess
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", "..", ".."))

SWIFT = """#!/bin/bash
case "$1" in
    --version) echo "swift-driver version: fake"; exit 0 ;;
    build)
        echo built >> "$FAKE_CTL/builds"
        cat "$FAKE_CTL/build.out" 2> /dev/null
        exit "$(cat "$FAKE_CTL/build.rc" 2> /dev/null || echo 0)"
        ;;
    test) exec /bin/bash "$FAKE_CTL/test.sh" "$@" ;;
esac
"""
XCODEBUILD = """#!/bin/bash
echo "** BUILD SUCCEEDED **"
exit "$(cat "$FAKE_CTL/xcodebuild.rc" 2> /dev/null || echo 0)"
"""
LOCKF = """#!/bin/bash
# lockf -k -s -t <秒> <锁文件> 命令…：这里不真上锁，直接跑命令
shift 5
exec "$@"
"""
# 控制目录里有 ssh.fail：连不上。有 ssh.drop（里面是一段字样）：要跑的那一句带着这段字样时，跑到 App 那一段之前
# 连接断了——只带回断之前的输出，退出 255；别的句子照常。
SSH = """#!/bin/bash
[ -f "%(ctl)s/ssh.fail" ] && exit 255
command="${@: -1}"
export HOME="%(home)s" PATH="%(macbin)s:$PATH" FAKE_CTL="%(ctl)s" MAC_HEAVY_LOCKF="%(macbin)s/lockf"
if [ -f "%(ctl)s/ssh.drop" ] && [[ "$command" == *"$(cat "%(ctl)s/ssh.drop")"* ]]; then
    /bin/bash -c "$command" 2>&1 | sed '/^### app/,$d'
    exit 255
fi
exec /bin/bash -c "$command"
"""
SIMPLE = {
    "sw_vers": "echo 14.0",
    "xcode-select": "echo /fake/Developer",
    "sysctl": 'echo "{ 1.00 1.00 1.00 }"',
    "ioreg": 'echo "    \\"HIDIdleTime\\" = 999999000000000"',
    "ps": "exit 0",
    "plutil": "exit 1",
}
REPO_FILES = [
    "Tools/ci/mac-candidate.sh", "Tools/ci/mac-run.sh", "Tools/ci/mac-heavy.sh", "Tools/ci/mac-swiftpm.sh",
    "Tools/ci/mac-follow.sh", "Tools/ci/mac-follow-remote.sh", "Tools/xcode/build-ios.sh", "Tools/xcode/build-stamp.sh",
]


def executable(path, body):
    with open(path, "w", encoding="utf-8") as script:
        script.write(body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def suite(name, count):
    """一个测试类跑完时 XCTest 打的那几行（`count` 条都过）。给 `swift test` 的那段脚本用。"""
    lines = ["Test Suite '%s' started" % name]
    for index in range(count):
        lines.append("Test Case '-[Module.%s test%d]' started." % (name, index))
        lines.append("Test Case '-[Module.%s test%d]' passed (0.1 seconds)." % (name, index))
    lines.append("Test Suite '%s' passed at 2027-01-15 08:00:00.000." % name)
    lines.append("\t Executed %d tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds" % count)
    return "\n".join(lines)


def total(count, failures=0):
    """整轮跑完时最后那一条总数。"""
    return "\t Executed %d tests, with %d failures (0 unexpected) in 0.2 (0.2) seconds" % (count, failures)


class FakeMac:
    def __init__(self, logs_exist=True):
        self.root = tempfile.mkdtemp(prefix="fake-mac-")
        self.home = os.path.join(self.root, "machome")
        self.ctl = os.path.join(self.root, "ctl")
        self.bin = os.path.join(self.root, "bin")
        self.macbin = os.path.join(self.root, "macbin")
        self.repo = os.path.join(self.root, "repo")
        self.mirror = os.path.join(self.home, "castlink.git")
        self.follow_out = os.path.join(self.root, "follow-out")
        self.log = os.path.join(self.root, "candidate.log")
        for directory in (self.home, self.ctl, self.bin, self.macbin):
            os.makedirs(directory)
        if logs_exist:
            os.makedirs(os.path.join(self.home, "castlink-setup", "logs"))
        executable(os.path.join(self.macbin, "swift"), SWIFT)
        executable(os.path.join(self.macbin, "xcodebuild"), XCODEBUILD)
        executable(os.path.join(self.macbin, "lockf"), LOCKF)
        for name, body in SIMPLE.items():
            executable(os.path.join(self.macbin, name), "#!/bin/bash\n%s\n" % body)
        executable(os.path.join(self.bin, "ssh"), SSH % {"ctl": self.ctl, "home": self.home, "macbin": self.macbin})
        for name in REPO_FILES:
            target = os.path.join(self.repo, name)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copy(os.path.join(ROOT, name), target)
        os.makedirs(os.path.join(self.repo, "Sources", "A"))
        os.makedirs(os.path.join(self.repo, "App", "CastLink.xcodeproj"))
        self.write("Package.resolved", "{}\n")
        self.write("Sources/A/a.swift", "// a\n")
        self.write("App/CastLink.xcodeproj/project.pbxproj", "x\n")
        self.write(".gitignore", ".build\nApp/CastLink.xcodeproj/project.xcworkspace/\n"
                                 ".build-follow-swiftpm.txt\n.follow-out.txt\n")
        subprocess.run(["git", "init", "-q", "-b", "trunk", self.repo], check=True, capture_output=True)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "起头")
        subprocess.run(["git", "init", "-q", "--bare", self.mirror], check=True, capture_output=True)
        self.git("remote", "add", "mac", self.mirror)
        self.tests_pass(("FooTests", 5))

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)

    # ---- 本机这一头的小仓库
    def git(self, *arguments, cwd=None):
        done = subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *arguments],
            cwd=cwd or self.repo, check=True, capture_output=True, text=True)
        return done.stdout.strip()

    def write(self, name, text):
        with open(os.path.join(self.repo, name), "w", encoding="utf-8") as handle:
            handle.write(text)

    def commit(self, name, text, message="又一笔"):
        """改一个文件、提一笔，交回短号。"""
        self.write(name, text)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.short()

    def short(self, revision="HEAD"):
        return self.git("rev-parse", "--short", revision)

    # ---- 「Mac」那一头
    def mac_path(self, *parts):
        return os.path.join(self.home, *parts)

    def control(self, name, text):
        with open(os.path.join(self.ctl, name), "w", encoding="utf-8") as handle:
            handle.write(text)

    def builds(self):
        """假的 swift 被叫去编了几次。"""
        try:
            with open(os.path.join(self.ctl, "builds"), encoding="utf-8") as handle:
                return len(handle.read().split())
        except FileNotFoundError:
            return 0

    def test_script(self, body):
        """`swift test` 跑的那一段（bash）。"""
        self.control("test.sh", "#!/bin/bash\n" + body + "\n")

    def tests_pass(self, *suites):
        """摆好：这几个类各跑若干条、都过。"""
        printed = "\n".join(suite(name, count) for name, count in suites)
        printed += "\n" + total(sum(count for _, count in suites))
        self.control("printed.txt", printed + "\n")
        self.test_script('cat "$FAKE_CTL/printed.txt"')

    # ---- 跑被测的脚本
    def environment(self, **extra):
        environment = dict(os.environ, PATH=self.bin + os.pathsep + os.environ["PATH"])
        for name in ("CASTLINK_TRUNK", "MAC_FOLLOW_BRANCH", "MAC_HOST", "MAC_TEST_LIMIT", "MAC_FOLLOW_ONCE"):
            environment.pop(name, None)
        environment.update(CASTLINK_MAC_HOST="nobody@nowhere", MAC_LOG=self.log)
        environment.update(extra)
        return environment

    def candidate(self, test_filter=None, commit="HEAD", **extra):
        arguments = [os.path.join(self.repo, "Tools", "ci", "mac-candidate.sh"), "tester", commit]
        if test_filter is not None:
            arguments.append(test_filter)
        return subprocess.run(arguments, cwd=self.repo, env=self.environment(**extra), capture_output=True,
                              text=True, timeout=120)

    def follow_once(self, branch="trunk", **extra):
        settings = dict(MAC_FOLLOW_HOST="nobody@nowhere", MAC_FOLLOW_OUT=self.follow_out, MAC_FOLLOW_ONCE="1")
        if branch is not None:
            settings["MAC_FOLLOW_BRANCH"] = branch
        settings.update(extra)
        return subprocess.run(["/bin/bash", os.path.join(self.repo, "Tools", "ci", "mac-follow.sh")], cwd=self.repo,
                              env=self.environment(**settings), capture_output=True, text=True, timeout=120)

    def follow_file(self, name):
        try:
            with open(os.path.join(self.follow_out, name), encoding="utf-8") as handle:
                return handle.read()
        except FileNotFoundError:
            return ""
