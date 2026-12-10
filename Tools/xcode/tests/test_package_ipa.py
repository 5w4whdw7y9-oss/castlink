"""Tools/xcode/package-ipa.sh：换包名换名字那一份包，真的按给的包名打了、没按的时候停下来。

这台机器上没有 Xcode（也不该有）：用一个假的 xcodebuild 顶在前面，按 xcodebuild 收到的那几个构建设置
摆出一个安装包的样子，再让 plutil 从包里把包名读回来——脚本自己就是这么对「命令行给的值有没有真进包」的。
假的 xcodebuild 可以按文件里的开关把包名写错，看脚本会不会当场停下。

跑法：python3 -B -m unittest discover -s Tools/xcode/tests
"""

import os
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
XCODE = os.path.normpath(os.path.join(HERE, ".."))

FAKE_UNAME = r"""#!/bin/bash
# 这台机器不是 mac，跑这一份用例时得让脚本以为它是：默认答 Darwin；$FAKE_DIR/not-a-mac 在的时候答 Linux
# （那一条用例看的是「不是 mac 就停下来」）。
if [ "$1" = "-s" ]; then
    if [ -f "$FAKE_DIR/not-a-mac" ]; then echo Linux; else echo Darwin; fi
    exit 0
fi
exec /usr/bin/uname "$@"
"""

FAKE_PLUTIL = r"""#!/bin/bash
# 只认 -extract <键> raw -o - <plist>，和脚本里用的那一处对得上。
exec python3 - "$@" <<'PY'
import plistlib, sys
a = sys.argv[1:]
key = a[a.index("-extract") + 1]
value = plistlib.load(open(a[-1], "rb")).get(key)
if value is None:
    sys.exit(1)
print(value)
PY
"""

FAKE_XCODEBUILD = r"""#!/bin/bash
# 认 archive 和 -exportArchive。archive 时按构建设置摆出 Products/Applications/CastLink.app/Info.plist；
# $FAKE_DIR/wrong-bundle 在的时候故意写成别的包名（看脚本会不会发现）。
echo "$*" > "$FAKE_DIR/xcodebuild-args"
prefix=com.forgot.the.prefix; display=; commit=
for a in "$@"; do
    case "$a" in
    CASTLINK_BUNDLE_PREFIX=*) prefix=${a#*=} ;;
    CASTLINK_DISPLAY_NAME=*) display=${a#*=} ;;
    CASTLINK_GIT_COMMIT=*) commit=${a#*=} ;;
    esac
done
[ -f "$FAKE_DIR/wrong-bundle" ] && prefix=com.somebody.else
archive=; export=
prev=
for a in "$@"; do
    case "$prev" in
    -archivePath) archive=$a ;;
    -exportPath) export=$a ;;
    esac
    prev=$a
done
if [ -n "$export" ]; then
    mkdir -p "$export"
    printf 'ipa' > "$export/CastLink.ipa"
    exit 0
fi
app="$archive/Products/Applications/CastLink.app"
mkdir -p "$app"
python3 - "$app/Info.plist" "$prefix.CastLink" "$display" "$commit" <<'PY'
import plistlib, sys
plistlib.dump({"CFBundleIdentifier": sys.argv[2], "CFBundleDisplayName": sys.argv[3],
               "CastLinkGitCommit": sys.argv[4], "CastLinkBuildTime": "2026-12-10T21:00"},
              open(sys.argv[1], "wb"))
PY
exit 0
"""


@unittest.skipUnless(
    shutil.which("bash") and shutil.which("zip") and shutil.which("python3"),
    "要有 bash、zip 和 python3",
)
class PackageIPATests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="castlink-fake-ipa-")
        self.addCleanup(shutil.rmtree, self.root, True)
        scripts = os.path.join(self.root, "Tools", "xcode")
        os.makedirs(scripts)
        for name in ("package-ipa.sh", "build-stamp.sh", "check-release-package.sh"):
            shutil.copy(os.path.join(XCODE, name), scripts)
        os.makedirs(os.path.join(self.root, "App"))
        with open(os.path.join(self.root, "App", "CastLink.xcconfig"), "w") as handle:
            handle.write("CASTLINK_BUNDLE_PREFIX = com.castlink.media\n")
            handle.write("CASTLINK_DISPLAY_NAME = CastLink 媒体键\n")
        open(os.path.join(self.root, "Package.resolved"), "w").close()

        self.fake = os.path.join(self.root, "fake-bin")
        self.scripts_dir = scripts
        os.makedirs(self.fake)
        self.fake_dir = os.path.join(self.root, "fake")
        os.makedirs(self.fake_dir)
        for name, body in (
            ("uname", FAKE_UNAME),
            ("plutil", FAKE_PLUTIL),
            ("xcodebuild", FAKE_XCODEBUILD),
        ):
            path = os.path.join(self.fake, name)
            with open(path, "w") as handle:
                handle.write(body)
            os.chmod(path, 0o755)

    def run_script(self, *args, fake_bin=True):
        env = dict(os.environ)
        env["FAKE_DIR"] = self.fake_dir
        if fake_bin:
            env["PATH"] = self.fake + os.pathsep + env["PATH"]
        return subprocess.run(
            [os.path.join(self.scripts_dir, "package-ipa.sh")] + list(args),
            cwd=self.root, env=env, capture_output=True, text=True, timeout=300,
        )

    def testOutsideMacItStopsAndSaysSo(self):
        # 没有 Xcode 的机器上不该假装打出了包：说清楚是「只能在 mac 上」，退出码 2。
        open(os.path.join(self.fake_dir, "not-a-mac"), "w").close()
        done = self.run_script()
        self.assertEqual(done.returncode, 2, done.stdout)
        self.assertIn("只能在 mac 上", done.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.root, "build")))

    def testSignedNeedsATeam(self):
        done = self.run_script("signed")
        self.assertEqual(done.returncode, 2, done.stdout)
        self.assertIn("团队标识", done.stderr)

    def testTheBundleNameAndDisplayNameReachThePackage(self):
        done = self.run_script("--bundle-prefix", "com.try.me", "--display-name", "测试名")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        # 结果那一行里的包名和名字是从打出来的包里读回来的，不是回显命令行。
        self.assertIn("com.try.me.CastLink", done.stdout)
        self.assertIn("测试名", done.stdout)
        ipa = [name for name in os.listdir(os.path.join(self.root, "build", "ipa"))
               if name.endswith("-unsigned.ipa")]
        self.assertEqual(len(ipa), 1, os.listdir(os.path.join(self.root, "build", "ipa")))

    def testItStopsWhenThePackageCarriesAnotherBundleName(self):
        # 命令行要给的值没进包（Xcode 工程里被写死了、或者构建设置没传下去）时不能当成功：装到手机上会和
        # 原来那份抢同一个包名，而这正是换包名要避开的事。
        open(os.path.join(self.fake_dir, "wrong-bundle"), "w").close()
        done = self.run_script("--bundle-prefix", "com.try.me")
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("包里是", done.stdout + done.stderr)

    def testTheUnsignedPackageIsAPayloadZip(self):
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        ipa = [name for name in os.listdir(os.path.join(self.root, "build", "ipa"))
               if name.endswith(".ipa")][0]
        listing = subprocess.run(["unzip", "-l", os.path.join(self.root, "build", "ipa", ipa)],
                                 capture_output=True, text=True).stdout
        self.assertIn("Payload/CastLink.app/Info.plist", listing)


if __name__ == "__main__":
    unittest.main()
