"""Tools/xcode/deploy-device.sh 里「安装」「启动」两步的时限：拿假的 xcrun 顶在前面看。

把脚本拷到一棵临时的树里跑（它要在仓库根下找 App/Signing.local.xcconfig，不在真的仓库里造这个文件）。
假的 xcrun 的「安装」可以正常装完、可以一直拿不到设备通道、可以拿到通道之后慢慢装、可以失败。
跑法：python3 -B -m unittest discover -s Tools/xcode/tests
"""

import os
import shutil
import stat
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
XCODE = os.path.normpath(os.path.join(HERE, ".."))

FAKE_XCRUN = r"""#!/bin/bash
case "$*" in
*"device install app"*)
    echo "$*" >> "$FAKE_DIR/installs"
    if [ -f "$FAKE_DIR/install-never-gets-the-device" ]; then
        trap '' TERM
        while :; do sleep 1; done
    fi
    echo "08:00:00  Acquired tunnel connection to device."
    if [ -f "$FAKE_DIR/install-stalls-after-the-tunnel" ]; then
        while :; do sleep 1; done
    fi
    echo "08:00:00  Enabling developer disk image services."
    echo "08:00:00  Acquired usage assertion."
    [ -f "$FAKE_DIR/install-is-slow" ] && sleep 2
    [ -f "$FAKE_DIR/install-fails" ] && exit 1
    echo "App installed:"
    echo "done" >> "$FAKE_DIR/installed"
    exit 0
    ;;
*"device process launch"*)
    echo "$*" >> "$FAKE_DIR/launches"
    [ -f "$FAKE_DIR/launch-hangs" ] && /usr/bin/python3 -c "import time; time.sleep(60)" "$FAKE_DIR/child"
    exit 0
    ;;
esac
exit 64
"""


@unittest.skipUnless(shutil.which("bash") and os.path.exists("/usr/bin/python3"), "要有 bash 和 /usr/bin/python3")
class DeployDeviceTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="castlink-fake-deploy-")
        self.addCleanup(shutil.rmtree, self.root, True)
        scripts = os.path.join(self.root, "Tools", "xcode")
        os.makedirs(scripts)
        for name in ("deploy-device.sh", "bounded.sh"):
            shutil.copy(os.path.join(XCODE, name), scripts)
        os.makedirs(os.path.join(self.root, "App"))
        open(os.path.join(self.root, "App", "Signing.local.xcconfig"), "w").close()
        # 一个编好了的安装包的样子（这棵树不是 git 仓库：装之前「包是不是这一笔编的」那一道没有号可比，不拦）。
        app = os.path.join(self.root, ".build", "xcode-device", "DerivedData", "Build", "Products", "Debug-iphoneos",
                           "CastLink.app")
        os.makedirs(app)
        open(os.path.join(app, "Info.plist"), "w").close()
        self.fake = os.path.join(self.root, "fake")
        os.makedirs(self.fake)
        xcrun = os.path.join(self.fake, "xcrun")
        with open(xcrun, "w", encoding="utf-8") as handle:
            handle.write(FAKE_XCRUN)
        os.chmod(xcrun, os.stat(xcrun).st_mode | stat.S_IXUSR)

    def flag(self, name):
        open(os.path.join(self.fake, name), "w").close()

    def lines(self, name):
        try:
            with open(os.path.join(self.fake, name), encoding="utf-8") as handle:
                return handle.read().splitlines()
        except OSError:
            return []

    def deploy(self, *steps, **environment):
        env = dict(os.environ, PATH=self.fake + os.pathsep + os.environ["PATH"], FAKE_DIR=self.fake)
        env.update(environment)
        done = subprocess.run(
            ["bash", os.path.join(self.root, "Tools", "xcode", "deploy-device.sh"), "DEVICE-1", *steps],
            env=env, capture_output=True, text=True, timeout=60,
        )
        return done.returncode, done.stdout.strip().splitlines()[-1]

    def left_behind(self):
        return subprocess.run(["pgrep", "-f", self.root], capture_output=True, text=True).stdout.split()

    def test_install_then_launch(self):
        code, summary = self.deploy("install", "launch")
        self.assertEqual(code, 0, summary)
        self.assertTrue(summary.endswith("｜安装：过｜启动：过"), summary)
        self.assertEqual(len(self.lines("installs")), 1)
        self.assertIn("--device DEVICE-1", self.lines("installs")[0])
        self.assertEqual(len(self.lines("launches")), 1)
        self.assertNotIn("--terminate-existing", self.lines("launches")[0])

    def test_an_install_that_never_gets_the_device_is_withdrawn_and_nothing_else_runs(self):
        self.flag("install-never-gets-the-device")
        began = time.monotonic()
        code, summary = self.deploy("install", "launch", CASTLINK_INSTALL_START_TIMEOUT="1")
        self.assertEqual(code, 1)
        self.assertIn("安装：1 秒还没轮到动手，已撤掉", summary)
        self.assertLess(time.monotonic() - began, 15)
        self.assertEqual(self.lines("installed"), [])
        self.assertEqual(self.lines("launches"), [])
        time.sleep(1.2)
        self.assertEqual(self.left_behind(), [], "撤掉的安装命令还留着进程，过后可能再执行")

    def test_getting_the_tunnel_is_not_yet_touching_the_phone(self):
        # 头一句（拿到通道）打出来之后又卡了一分半才动手的那种命令：卡着的这段也要撤得掉。
        self.flag("install-stalls-after-the-tunnel")
        code, summary = self.deploy("install", "launch", CASTLINK_INSTALL_START_TIMEOUT="1")
        self.assertEqual(code, 1, summary)
        self.assertIn("已撤掉", summary)
        self.assertEqual(self.lines("installed"), [])
        self.assertEqual(self.lines("launches"), [])
        time.sleep(1.2)
        self.assertEqual(self.left_behind(), [], "撤掉的安装命令还留着进程")

    def test_the_last_installs_log_does_not_count_as_this_one_getting_the_device(self):
        # 装机每次都写同一个 install.log：上一次装成功留下的那句话还在里面。
        log_dir = os.path.join(self.root, ".build", "xcode-device")
        os.makedirs(log_dir, exist_ok=True)
        with open(os.path.join(log_dir, "install.log"), "w", encoding="utf-8") as handle:
            handle.write(
                "08:00:00  Acquired tunnel connection to device.\n08:00:00  Acquired usage assertion.\nApp installed:\n"
            )
        self.flag("install-never-gets-the-device")
        code, summary = self.deploy("install", "launch", CASTLINK_INSTALL_START_TIMEOUT="1")
        self.assertEqual(code, 1, summary)
        self.assertIn("已撤掉", summary)
        self.assertEqual(self.lines("launches"), [])

    def test_the_log_is_emptied_before_the_command_is_started_not_by_it(self):
        # 上一条用例说的那个毛病是抢先后：不先清日志的写法十次里九次也能过（后台那个进程通常来得及先把文件截断），
        # 所以另外盯着写法本身——清空要在起命令之前、由等的这一方自己做；起命令的那一行只许往后接着写。
        with open(os.path.join(XCODE, "bounded.sh"), encoding="utf-8") as handle:
            body = handle.read().split("bounded_start() {", 1)[1].split("\n}\n", 1)[0]
        lines = [line.strip() for line in body.splitlines()]
        self.assertIn(': > "$log"', lines)
        self.assertIn('"$@" >> "$log" 2>&1 &', lines)
        self.assertLess(lines.index(': > "$log"'), lines.index('"$@" >> "$log" 2>&1 &'))

    def test_an_install_that_has_started_is_not_interrupted(self):
        # 动手之前的最后一句打出来之后装了 2 秒，时限只有 1 秒：不打断，等它装完。
        self.flag("install-is-slow")
        code, summary = self.deploy("install", CASTLINK_INSTALL_START_TIMEOUT="1")
        self.assertEqual(code, 0, summary)
        self.assertTrue(summary.endswith("｜安装：过"), summary)
        self.assertEqual(self.lines("installed"), ["done"])

    def test_a_failed_install_stops_before_launching(self):
        self.flag("install-fails")
        code, summary = self.deploy("install", "launch")
        self.assertEqual(code, 1)
        self.assertIn("安装：不过", summary)
        self.assertEqual(self.lines("launches"), [])

    def test_a_launch_that_does_not_come_back_is_withdrawn(self):
        self.flag("launch-hangs")
        code, summary = self.deploy("launch", CASTLINK_LAUNCH_TIMEOUT="1")
        self.assertEqual(code, 1)
        self.assertIn("启动：1 秒没回来，已撤掉", summary)
        time.sleep(0.3)
        self.assertEqual(self.left_behind(), [], "超时的启动命令还留着进程")


FAKE_XCODEBUILD = r"""#!/bin/bash
# 记下这一次的参数（一个参数一行）和在哪个目录里被叫的；「编」出一个带版本戳的假安装包。
printf '%s\n' "$@" > "$FAKE_DIR/xcodebuild.args"
pwd -P > "$FAKE_DIR/xcodebuild.cwd"
echo "run" >> "$FAKE_DIR/xcodebuild.runs"
destination=""; derived=""; commit=""; previous=""
for argument in "$@"; do
    [ "$previous" = "-destination" ] && destination=$argument
    [ "$previous" = "-derivedDataPath" ] && derived=$argument
    case "$argument" in CASTLINK_GIT_COMMIT=*) commit=${argument#CASTLINK_GIT_COMMIT=} ;; esac
    previous=$argument
done
if [ -f "$FAKE_DIR/no-destination-at-all" ] ||
    { [ -f "$FAKE_DIR/the-phone-is-not-there" ] && [ "${destination#id=}" != "$destination" ]; }; then
    echo "xcodebuild: error: Unable to find a destination matching the provided destination specifier:"
    echo "		{ ${destination/=/:} }"
    exit 70
fi
if [ -f "$FAKE_DIR/build-fails" ]; then
    echo "/tree/Sources/Thing.swift:3:5: error: cannot find 'boom' in scope"
    exit 65
fi
app="$derived/Build/Products/Debug-iphoneos/CastLink.app"
mkdir -p "$app/AccessoryIdentity"
for name in certificate.p7b leaf.cer private.x963; do : > "$app/AccessoryIdentity/$name"; done
printf 'CastLinkGitCommit=%s\nCastLinkBuildTime=2027-01-15T08:00\n' "$commit" > "$app/Info.plist"
echo "** BUILD SUCCEEDED **"
"""

# 只认脚本用到的那一种问法：plutil -extract <键> raw -o - <文件>。
FAKE_PLUTIL = r"""#!/bin/bash
[ "$1" = "-extract" ] || exit 64
sed -n "s/^$2=//p" "$6" | grep . || exit 1
"""


@unittest.skipUnless(shutil.which("bash") and shutil.which("git"), "要有 bash 和 git")
class DeployDeviceBuildTests(unittest.TestCase):
    """「编译并签名」的两种编法：指着那台手机（build）、不指着手机（build-any）。假的 xcodebuild 只记参数。

    看得到的只有脚本给 xcodebuild 传了什么、之后怎么报；真的签名、签出来的包装不装得上，这里看不到。
    """

    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="castlink-fake-sign-")
        self.addCleanup(shutil.rmtree, self.root, True)
        self.fake = os.path.join(self.root, "fake")
        os.makedirs(self.fake)
        for name, body in (("xcodebuild", FAKE_XCODEBUILD), ("plutil", FAKE_PLUTIL), ("xcrun", FAKE_XCRUN)):
            path = os.path.join(self.fake, name)
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(body)
            os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        self.tree = self.checkout("tree")

    def checkout(self, name):
        """一份带着签名脚本的假检出，是个只有一笔提交的 git 仓库。"""
        tree = os.path.join(self.root, name)
        scripts = os.path.join(tree, "Tools", "xcode")
        os.makedirs(scripts)
        for script in ("deploy-device.sh", "bounded.sh", "build-stamp.sh"):
            shutil.copy(os.path.join(XCODE, script), scripts)
        os.makedirs(os.path.join(tree, "App"))
        with open(os.path.join(tree, "Package.resolved"), "w", encoding="utf-8") as handle:
            handle.write("{}\n")
        with open(os.path.join(tree, "note.txt"), "w", encoding="utf-8") as handle:
            handle.write(name + "\n")
        with open(os.path.join(tree, ".gitignore"), "w", encoding="utf-8") as handle:
            handle.write(".build/\nApp/Signing.local.xcconfig\nApp/CastLink.xcodeproj/\n")
        git = ["git", "-C", tree, "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        subprocess.run(git + ["init", "-q"], check=True)
        subprocess.run(git + ["add", "-A"], check=True)
        subprocess.run(git + ["commit", "-q", "-m", name], check=True)
        # 签名的本机配置不进仓库（真的也是这样）。
        open(os.path.join(tree, "App", "Signing.local.xcconfig"), "w").close()
        return tree

    def head(self, tree, length):
        done = subprocess.run(
            ["git", "-C", tree, "rev-parse", "--short=%d" % length, "HEAD"], capture_output=True, text=True, check=True
        )
        return done.stdout.strip()

    def flag(self, name):
        open(os.path.join(self.fake, name), "w").close()

    def lines(self, name):
        try:
            with open(os.path.join(self.fake, name), encoding="utf-8") as handle:
                return handle.read().splitlines()
        except OSError:
            return []

    def deploy(self, *steps, script_in=None, **environment):
        env = dict(os.environ, PATH=self.fake + os.pathsep + os.environ["PATH"], FAKE_DIR=self.fake)
        env.pop("CASTLINK_DEPLOY_TREE", None)
        env.update(environment)
        script = os.path.join(script_in or self.tree, "Tools", "xcode", "deploy-device.sh")
        done = subprocess.run(
            ["bash", script, "DEVICE-1", *steps], env=env, capture_output=True, text=True, timeout=60
        )
        return done.returncode, done.stdout.strip().splitlines()[-1], done.stdout

    def destination(self):
        arguments = self.lines("xcodebuild.args")
        return arguments[arguments.index("-destination") + 1]

    def test_build_is_aimed_at_the_phone(self):
        code, summary, _ = self.deploy("build")
        self.assertEqual(code, 0, summary)
        self.assertEqual(self.destination(), "id=DEVICE-1")
        self.assertIn("｜编译并签名：过（", summary)
        self.assertIn("带配件身份 3 个文件", summary)
        self.assertIn("版本 %s · 2027-01-15T08:00" % self.head(self.tree, 7), summary)

    def test_build_any_names_no_phone_at_all(self):
        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)
        self.assertEqual(self.destination(), "generic/platform=iOS")
        self.assertEqual([a for a in self.lines("xcodebuild.args") if "DEVICE-1" in a], [], "参数里不该出现那台手机")
        self.assertIn("｜编译并签名（不指着手机）：过（", summary)
        self.assertIn("版本 %s · " % self.head(self.tree, 7), summary)
        self.assertEqual(self.lines("installs") + self.lines("launches"), [], "只编不装：不该叫到 xcrun")

    def test_the_two_builds_differ_only_in_the_destination(self):
        def arguments(step):
            code, summary, _ = self.deploy(step)
            self.assertEqual(code, 0, summary)
            kept = self.lines("xcodebuild.args")
            kept[kept.index("-destination") + 1] = "<目标>"
            return [a for a in kept if not a.startswith("CASTLINK_BUILD_TIME=")]

        self.assertEqual(arguments("build"), arguments("build-any"))

    def test_what_build_any_built_is_what_install_puts_on_the_named_phone(self):
        code, summary, _ = self.deploy("build-any", "install")
        self.assertEqual(code, 0, summary)
        self.assertTrue(summary.endswith("｜安装：过（装的是 %s）" % self.head(self.tree, 7)), summary)
        self.assertEqual(len(self.lines("installs")), 1)
        installed = self.lines("installs")[0]
        self.assertIn("--device DEVICE-1", installed)
        self.assertTrue(installed.endswith(".build/xcode-device/DerivedData/Build/Products/Debug-iphoneos/CastLink.app"))

    def test_a_phone_that_is_not_there_stops_build_and_says_so_but_not_build_any(self):
        self.flag("the-phone-is-not-there")
        code, summary, output = self.deploy("build", "install")
        self.assertEqual(code, 1, summary)
        self.assertIn("｜编译并签名：不过（", summary)
        self.assertIn("找不到 DEVICE-1 这台手机", summary)
        self.assertIn("build-any", summary)
        self.assertIn("Unable to find a destination matching", output)
        self.assertEqual(self.lines("installs"), [], "没编成不该去装")

        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)

    def test_build_any_finding_no_destination_is_not_blamed_on_the_phone(self):
        # 不指着手机的那种编法也可能找不到目标（没装 iOS 的 SDK）：那不关手机的事。
        self.flag("no-destination-at-all")
        code, summary, output = self.deploy("build-any", "install")
        self.assertEqual(code, 1, summary)
        self.assertIn("｜编译并签名（不指着手机）：不过（", summary)
        self.assertNotIn("这台手机", summary)
        self.assertIn("Unable to find a destination matching", output)
        self.assertEqual(self.lines("installs"), [])

    def test_code_that_does_not_compile_is_not_blamed_on_the_phone(self):
        self.flag("build-fails")
        for step, label in (("build", "编译并签名"), ("build-any", "编译并签名（不指着手机）")):
            code, summary, output = self.deploy(step, "install")
            self.assertEqual(code, 1, summary)
            self.assertIn("｜%s：不过（" % label, summary)
            self.assertNotIn("这台手机", summary)
            self.assertIn("cannot find 'boom' in scope", output)
        self.assertEqual(self.lines("installs"), [])

    def test_a_script_kept_elsewhere_builds_the_other_checkout_with_that_checkouts_stamp(self):
        # 脚本是新的、要签的是一笔老提交：脚本放在另一个仓库里，要编的那份检出由 CASTLINK_DEPLOY_TREE 说。
        newer = self.checkout("newer-scripts")
        self.assertNotEqual(self.head(newer, 7), self.head(self.tree, 7))
        code, summary, _ = self.deploy("build-any", script_in=newer, CASTLINK_DEPLOY_TREE=self.tree)
        self.assertEqual(code, 0, summary)
        self.assertEqual(self.lines("xcodebuild.cwd"), [os.path.realpath(self.tree)], "要在那份检出里编")
        self.assertIn("CASTLINK_GIT_COMMIT=%s" % self.head(self.tree, 7), self.lines("xcodebuild.args"))
        self.assertTrue(summary.startswith("deploy-device｜%s｜" % self.head(self.tree, 7)), summary)
        self.assertIn("版本 %s · " % self.head(self.tree, 7), summary)
        self.assertFalse(os.path.exists(os.path.join(newer, ".build")), "脚本所在的那个仓库里不该编出东西")
        self.assertTrue(os.path.isdir(os.path.join(self.tree, ".build", "xcode-device")))

    def test_a_checkout_with_uncommitted_changes_is_stamped_as_such(self):
        with open(os.path.join(self.tree, "note.txt"), "a", encoding="utf-8") as handle:
            handle.write("改了没提交\n")
        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)
        self.assertIn("CASTLINK_GIT_COMMIT=%s+" % self.head(self.tree, 7), self.lines("xcodebuild.args"))

    def test_a_checkout_that_is_not_there_is_refused_before_anything_runs(self):
        code, summary, _ = self.deploy("build-any", CASTLINK_DEPLOY_TREE=os.path.join(self.root, "nowhere"))
        self.assertEqual(code, 2, summary)
        self.assertIn("进不去要编的那份检出", summary)
        self.assertEqual(self.lines("xcodebuild.runs"), [])

    # ---- 只做 install：装的是包里的那一版，它得是这份检出此刻这一笔编出来的（或者明说了要装哪一版）。

    def commit_another(self):
        """这份检出往前走一笔（包还是上一笔编的）。交回新旧两个 7 位的号。"""
        before = self.head(self.tree, 7)
        with open(os.path.join(self.tree, "note.txt"), "a", encoding="utf-8") as handle:
            handle.write("又一笔\n")
        git = ["git", "-C", self.tree, "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        subprocess.run(git + ["commit", "-q", "-a", "-m", "又一笔"], check=True)
        return before, self.head(self.tree, 7)

    def test_install_alone_refuses_a_package_built_from_another_commit(self):
        # 上一笔编好签好了，检出挪到了下一笔（下一版还没编成）：只做 install 的话装上去的是上一版的包，
        # 结果那一行开头却是下一笔的号。不装，说清两边各是哪一版。
        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)
        built, now = self.commit_another()
        code, summary, _ = self.deploy("install")
        self.assertEqual(code, 1, summary)
        self.assertTrue(summary.startswith("deploy-device｜%s｜安装：没装——签好的包是 %s，这份检出在 " % (now, built)),
                        summary)
        self.assertIn("CASTLINK_INSTALL_STAMP=%s" % built, summary)
        self.assertEqual(self.lines("installs"), [], "对不上就不该去装")

    def test_install_alone_puts_on_the_older_package_when_told_which_one(self):
        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)
        built, now = self.commit_another()
        code, summary, _ = self.deploy("install", CASTLINK_INSTALL_STAMP=built)
        self.assertEqual(code, 0, summary)
        self.assertEqual(summary, "deploy-device｜%s｜安装：过（装的是 %s）" % (now, built))
        self.assertEqual(len(self.lines("installs")), 1)

    def test_install_refuses_when_told_a_version_the_package_is_not(self):
        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)
        code, summary, _ = self.deploy("install", CASTLINK_INSTALL_STAMP="0000000")
        self.assertEqual(code, 1, summary)
        self.assertIn("｜安装：没装——签好的包是 %s，不是要装的 0000000" % self.head(self.tree, 7), summary)
        self.assertEqual(self.lines("installs"), [])

    def test_a_stamp_that_is_not_a_commit_number_is_refused_rather_than_matching_anything(self):
        # 只给一个「+」、给两三个字：去掉 + 之后是空的或者太短，拿去比「谁是谁的开头」和哪个包都对得上。
        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)
        self.commit_another()
        for stamp in ("+", self.head(self.tree, 7)[:3], "不是号", "ABCDEF0"):
            with self.subTest(stamp):
                code, summary, _ = self.deploy("install", CASTLINK_INSTALL_STAMP=stamp)
                self.assertEqual(code, 1, summary)
                self.assertIn("｜安装：没装——CASTLINK_INSTALL_STAMP 要给包里的提交号", summary)
        self.assertEqual(self.lines("installs"), [])

    def test_a_package_whose_version_is_too_short_to_be_a_commit_number_is_not_installed(self):
        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)
        plist = os.path.join(self.tree, ".build", "xcode-device", "DerivedData", "Build", "Products", "Debug-iphoneos",
                             "CastLink.app", "Info.plist")
        short = self.head(self.tree, 7)[:2]
        with open(plist, "w", encoding="utf-8") as handle:
            handle.write("CastLinkGitCommit=%s\nCastLinkBuildTime=2027-01-15T08:00\n" % short)
        code, summary, _ = self.deploy("install")
        self.assertEqual(code, 1, summary)
        self.assertIn("｜安装：没装——签好的包是 %s，这份检出在 " % short, summary)
        code, summary, _ = self.deploy("install", CASTLINK_INSTALL_STAMP=self.head(self.tree, 7))
        self.assertEqual(code, 1, summary)
        self.assertEqual(self.lines("installs"), [])

    def test_install_alone_of_what_this_commit_built_says_which_version_went_on(self):
        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)
        code, summary, _ = self.deploy("install")
        self.assertEqual(code, 0, summary)
        self.assertEqual(summary, "deploy-device｜{0}｜安装：过（装的是 {0}）".format(self.head(self.tree, 7)))

    def test_a_package_built_with_uncommitted_changes_still_installs_and_shows_the_mark(self):
        with open(os.path.join(self.tree, "note.txt"), "a", encoding="utf-8") as handle:
            handle.write("改了没提交\n")
        code, summary, _ = self.deploy("build-any", "install")
        self.assertEqual(code, 0, summary)
        self.assertTrue(summary.endswith("｜安装：过（装的是 %s+）" % self.head(self.tree, 7)), summary)

    def test_install_with_no_package_at_all_says_so(self):
        code, summary, _ = self.deploy("install")
        self.assertEqual(code, 1, summary)
        self.assertIn("｜安装：没装——没有签好的安装包（", summary)
        self.assertEqual(self.lines("installs"), [])

    def test_a_package_whose_version_cannot_be_read_is_not_installed(self):
        code, summary, _ = self.deploy("build-any")
        self.assertEqual(code, 0, summary)
        plist = os.path.join(self.tree, ".build", "xcode-device", "DerivedData", "Build", "Products", "Debug-iphoneos",
                             "CastLink.app", "Info.plist")
        with open(plist, "w", encoding="utf-8") as handle:
            handle.write("CastLinkBuildTime=2027-01-15T08:00\n")
        code, summary, _ = self.deploy("install")
        self.assertEqual(code, 1, summary)
        self.assertIn("｜安装：没装——签好的包是 读不出版本的，这份检出在 ", summary)
        self.assertEqual(self.lines("installs"), [])


if __name__ == "__main__":
    unittest.main()
