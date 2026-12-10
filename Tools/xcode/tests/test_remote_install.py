"""Tools/xcode/remote-install.sh：手机不在 Mac 旁边时经「远程手机通道」装包的那个脚本，它的护栏。

脚本要的三样真东西这里都换成假的：pymobiledevice3（和手机说话的工具）、ssh（去 Mac 上读包）、Mac 上的那份
安装包（一个假的 CastLink.app，Info.plist 里有包名和版本戳）。核的是它自己的先后和它守的那几条：
- 没给设备所有者同意说明，什么都不碰；
- 通道上不是正好一台手机、Mac 上不是要装的那一版，不装，包也不离开 Mac；
- 手机上正在投（有一遍开了没结束、后面没有新的启动）、最近有记录、或者没法确认，不装，包也不离开 Mac；
  仅在显式开启强制安装开关时才照装；
- 检查都过了才取包；取来的和 Mac 上的对不上不装；
- 装好了、没装成、被打断，取来的包都不留；日志里没有设备标识；
- 同一台手机列了两行的算一台，后面每一句都指名对它说；一次只跑一个。

跑法：python3 -m unittest discover -s Tools/xcode/tests
"""
import datetime
import fcntl
import json
import os
import plistlib
import signal
import stat
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "remote-install.sh"))
UDID = "DEADBEEF-0000111122223333"
BUNDLE = "org.example.CastLink"
COMMIT = "24680135"
CURRENT = "castlink-device/.build/xcode-device/DerivedData/Build/Products/Debug-iphoneos"
FALLBACK = "castlink-device/.build/xcode-device/fallback"

# 假的 pymobiledevice3：每一句记进 calls；答什么照 $FAKE 里摆的文件。
FAKE_TOOL = r"""#!/bin/bash
echo "$*" >> "$FAKE/calls"
case "$1 $2" in
"usbmux list")
    [ -f "$FAKE/nochannel" ] && { echo "ConnectionRefusedError: usbmuxd" >&2; exit 1; }
    cat "$FAKE/devices.json"
    ;;
"apps query")
    [ -f "$FAKE/noquery" ] && exit 1
    cat "$FAKE/installed.json"
    ;;
"apps pull")
    # 要的是记录目录里的哪个文件，就给 $FAKE 里同名的那个；没有就是取不到。
    name=${4##*/}
    [ -f "$FAKE/$name" ] || exit 1
    if [ -f "$FAKE/pull-breaks-off" ]; then
        head -n 1 "$FAKE/$name" > "$5"
        exit 1
    fi
    cp "$FAKE/$name" "$5"
    ;;
"apps install")
    package=""
    for word in "$@"; do case "$word" in */CastLink.app) package=$word ;; esac; done
    # 先后要紧：等着的那一头看到 installed-from 就动手（「装到一半被打断」那一条当场发终止信号）。所以它最后写，
    # 进程号最先写，而且都是写到旁边再换上去——不然那一头读到的是没写、或者写了一半的进程号
    # （机器挤的时候红过：读到空的 install.pid）。
    echo $$ > "$FAKE/install.pid.new" && mv "$FAKE/install.pid.new" "$FAKE/install.pid"
    (cd "$package" && find . -type f | LC_ALL=C sort) > "$FAKE/installed-files"
    echo "$package" > "$FAKE/installed-from.new" && mv "$FAKE/installed-from.new" "$FAKE/installed-from"
    [ -f "$FAKE/slow-install" ] && sleep 30
    rc=$(cat "$FAKE/install.rc" 2> /dev/null || echo 0)
    [ "$rc" = 0 ] && echo '{"'"$BUNDLE_ID"'": {"CFBundleVersion": "1"}}' > "$FAKE/installed.json"
    echo "Installing to DEADBEEF-0000111122223333 ... done"
    exit "$rc"
    ;;
*) exit 64 ;;
esac
"""

# 假的 ssh：把「在 Mac 上跑的那一句」拿到假的家目录里跑。Mac 上才有的两样换成这里有的。
FAKE_SSH = r"""#!/bin/bash
shift
command=$1
echo "$command" >> "$FAKE/mac-calls"
command=${command//\~\//$FAKE/mac/}
case "$command" in
/usr/libexec/PlistBuddy*)
    plist=${command##* }
    python3 - "${plist//\'/}" << 'PY'
import plistlib, sys
info = plistlib.load(open(sys.argv[1], "rb"))
print(info["CFBundleIdentifier"])
print(info["CastLinkGitCommit"])
PY
    ;;
*tar\ -cf*)
    bash -c "$command" || exit 1
    ;;
*)
    bash -c "${command//shasum -a 256/sha256sum}"
    ;;
esac
"""


def text_of(path):
    if not os.path.exists(path):
        return ""
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def record(seconds_ago, topic=None, number=None, kind=None):
    moment = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=seconds_ago)
    row = {"kind": kind or ("note" if topic else "snapshot"), "time": moment.strftime("%Y-%m-%dT%H:%M:%S.%fZ")}
    if topic:
        row["note"] = {"topic": topic, "fields": [{"name": "n", "value": str(number)}]}
    return json.dumps(row)


def launched(seconds_ago):
    """App 启动时记的头一笔。"""
    return record(seconds_ago, kind="launched")


def throughput(seconds_ago):
    """投着而且出了画面时，速率汇总那一路每 10 秒记的一行。"""
    return record(seconds_ago, kind="throughput")


class RemoteInstallTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="remote-install-")
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", self.root]))
        self.fake = os.path.join(self.root, "fake")
        self.channel = os.path.join(self.root, "channel")
        self.scratch = os.path.join(self.root, "scratch")
        for folder in (self.fake, self.channel, self.scratch):
            os.makedirs(folder)
        self.tool = self.executable("pymobiledevice3", FAKE_TOOL)
        self.ssh = self.executable("ssh", FAKE_SSH)
        self.package(CURRENT, COMMIT)
        self.package(FALLBACK, "97531024")
        self.devices([{"Identifier": UDID, "ConnectionType": "USB", "DeviceName": "iPhone"}])
        self.write("installed.json", json.dumps({BUNDLE: {"CFBundleVersion": "1"}}))
        # 平常的样子：两个小时前投过一遍、收了场，之后没动静。
        self.records([record(7300, "cast.start", 1), record(7200, "cast.end", 1), record(7190)])

    def executable(self, name, text):
        path = os.path.join(self.fake, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)
        return path

    def write(self, name, text):
        with open(os.path.join(self.fake, name), "w", encoding="utf-8") as handle:
            handle.write(text)

    def devices(self, rows):
        self.write("devices.json", json.dumps(rows))

    def records(self, lines, name="app.jsonl"):
        self.write(name, "\n".join(lines) + "\n")

    def package(self, folder, commit):
        app = os.path.join(self.fake, "mac", folder, "CastLink.app")
        os.makedirs(os.path.join(app, "_CodeSignature"))
        with open(os.path.join(app, "Info.plist"), "wb") as handle:
            plistlib.dump(
                {"CFBundleIdentifier": BUNDLE, "CastLinkGitCommit": commit}, handle, fmt=plistlib.FMT_BINARY)
        for name, text in (("CastLink", "binary " + commit), ("private.x963", "KEY"), ("_CodeSignature/CodeResources", "seal")):
            with open(os.path.join(app, name), "w", encoding="utf-8") as handle:
                handle.write(text)
        return app

    def environment(self, said="设备所有者已同意安装", **extra):
        env = dict(os.environ)
        env.update({
            "FAKE": self.fake, "BUNDLE_ID": BUNDLE, "PHONE_REMOTE": self.channel, "PHONE_REMOTE_TOOL": self.tool,
            "CASTLINK_MAC_SSH": self.ssh, "CASTLINK_MAC": "mac", "CASTLINK_SCRATCH": self.scratch,
        })
        for name in ("CASTLINK_USER_SAID", "CASTLINK_INSTALL_FORCE", "PYMOBILEDEVICE3_USBMUX"):
            env.pop(name, None)
        if said is not None:
            env["CASTLINK_USER_SAID"] = said
        env.update(extra)
        return env

    def run_script(self, *arguments, **environment):
        arguments = arguments or ("current", COMMIT)
        return subprocess.run(
            ["bash", SCRIPT, *arguments], env=self.environment(**environment), capture_output=True, text=True,
            timeout=120)

    def calls(self, name="calls"):
        return text_of(os.path.join(self.fake, name)).splitlines()

    def fetched(self):
        """包离开过 Mac 没有：去 Mac 上打过包没有。"""
        return any("tar -cf" in call for call in self.calls("mac-calls"))

    def installs(self):
        return [call for call in self.calls() if call.startswith("apps install")]

    def assertNothingLeftBehind(self):
        self.assertEqual(os.listdir(self.scratch), [], "临时目录里还留着东西")

    def log(self):
        return text_of(os.path.join(self.channel, "install.log"))

    # ---- 前提 ----

    def test_without_the_users_word_nothing_is_touched(self):
        done = self.run_script(said=None)
        self.assertEqual(done.returncode, 2, done.stdout)
        self.assertIn("设备所有者的明确同意", done.stdout)
        self.assertEqual(self.calls(), [], "连通道都不该问")
        self.assertEqual(self.calls("mac-calls"), [])
        self.assertNothingLeftBehind()
        only_checking = self.run_script("current", COMMIT, "--dry-run", said=None)
        self.assertEqual(only_checking.returncode, 2, "只检查也要读手机上的记录，同样须有设备所有者同意")
        self.assertEqual(self.calls(), [])

    def test_a_channel_without_exactly_one_phone_stops_before_the_mac_is_asked(self):
        for rows, said in (
            ([], "通道上没有手机"),
            ([{"Identifier": UDID}, {"Identifier": "DEADBEEF-4444555566667777"}], "2 台设备"),
        ):
            with self.subTest(said):
                self.devices(rows)
                done = self.run_script()
                self.assertEqual(done.returncode, 2, done.stdout)
                self.assertIn(said, done.stdout)
                self.assertEqual(self.calls("mac-calls"), [])
                self.assertEqual(self.installs(), [])
        self.write("nochannel", "")
        done = self.run_script()
        self.assertEqual(done.returncode, 2, done.stdout)
        self.assertIn("通道不通", done.stdout)
        self.assertNothingLeftBehind()

    def test_the_wrong_build_on_the_mac_never_leaves_it(self):
        done = self.run_script("current", "1234567")
        self.assertEqual(done.returncode, 2, done.stdout)
        self.assertIn("是 %s，不是要装的 1234567" % COMMIT, done.stdout)
        self.assertFalse(self.fetched())
        self.assertEqual(self.installs(), [])
        self.assertNothingLeftBehind()
        # 给的是完整的那一串、包里记的是短的（或者反过来）：算同一版。
        longer = self.run_script("current", COMMIT + "0f0f", "--dry-run")
        self.assertEqual(longer.returncode, 0, longer.stdout)

    def test_bad_arguments_only_print_the_usage(self):
        for arguments in (("somewhere", COMMIT), ("current", "xyz"), ("current", "abc"), ("current", COMMIT, "--now")):
            with self.subTest(arguments):
                done = self.run_script(*arguments)
                self.assertEqual(done.returncode, 2)
                self.assertEqual(self.calls(), [])

    # ---- 手机闲不闲 ----

    def test_a_phone_in_use_is_left_alone_and_the_package_stays_on_the_mac(self):
        # 正在投：有一遍开了没结束、后面没有新的启动，速率汇总 20 秒前还在记。
        self.records([launched(8000), record(7900, "cast.start", 4), record(7800)])
        self.records([throughput(40), throughput(30), throughput(20)], name="app.periodic.jsonl")
        done = self.run_script()
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("BUSY 正在投：最近一次开投（第 4 遍）没有结束、后面没有新的启动", done.stdout)
        self.assertIn("安装包没有离开 Mac", done.stdout)
        self.assertFalse(self.fetched())
        self.assertEqual(self.installs(), [])
        self.assertNothingLeftBehind()

    def test_a_long_quiet_log_does_not_mean_the_cast_is_over(self):
        # 平稳投着的时候事件记录没有新的一条：开投在两个多小时前、之后一片空白，速率汇总还在动——正在投。
        # 「最后一条记录在半小时以前就不算正在投」那种按时间猜的规矩会在这里放行。
        self.records([launched(8000), record(7900, "cast.start", 2), record(7890)])
        self.records([throughput(30), throughput(20), throughput(10)], name="app.periodic.jsonl")
        done = self.run_script("current", COMMIT, "--dry-run")
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("BUSY 正在投", done.stdout)

    def test_an_unfinished_cast_with_nothing_to_tell_by_is_not_known_and_not_installed(self):
        cases = (
            ("速率汇总停了很久", [throughput(7000), throughput(6990)], "速率汇总最后一行在 69"),
            ("速率汇总一行都没有", None, "速率汇总取不到或者一行都没有"),
        )
        for name, periodic, said in cases:
            with self.subTest(name):
                self.records([launched(8000), record(7900, "cast.start", 2), record(7890)])
                path = os.path.join(self.fake, "app.periodic.jsonl")
                if periodic is None:
                    if os.path.exists(path):
                        os.remove(path)
                else:
                    self.records(periodic, name="app.periodic.jsonl")
                done = self.run_script()
                self.assertEqual(done.returncode, 3, done.stdout)
                self.assertIn("UNKNOWN 不知道：最近一次开投（第 2 遍）没有结束、后面没有新的启动", done.stdout)
                self.assertIn(said, done.stdout)
                self.assertFalse(self.fetched())
                self.assertEqual(self.installs(), [])

    def test_a_cast_whose_start_carries_no_number_does_not_borrow_the_one_before(self):
        # 上一遍（第 1 遍）开了、收了场；后一遍只留下不带编号的那种开头，没结束。说的是「最近一次开投没有结束」，
        # 不能安上上一遍的编号。
        self.records([launched(8000), record(7900, "cast.start", 1), record(7800, "cast.end", 1),
                      record(7000, kind="sessionStarted"), record(6990)])
        self.records([throughput(30), throughput(20)], name="app.periodic.jsonl")
        done = self.run_script()
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("BUSY 正在投：最近一次开投（认不出是第几遍）没有结束、后面没有新的启动", done.stdout)
        self.assertNotIn("第 1 遍", done.stdout)

        # 同一遍里两种开头挨着：编号是这一遍自己的，照写。
        self.records([launched(8000), record(7900, "cast.start", 3), record(7900, kind="sessionStarted"), record(7890)])
        done = self.run_script()
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("BUSY 正在投：最近一次开投（第 3 遍）没有结束", done.stdout)

    def test_an_end_that_cannot_be_told_to_be_this_casts_own_does_not_let_the_install_through(self):
        # 各种先后。记号：L 启动；S1 带编号的开投（cast.start n=1）；s 不带编号的开头（sessionStarted）；
        # E1 带编号的结束（cast.end n=1），E 是没带编号的 cast.end；e 不带编号的结束（sessionEnded）。
        # 规矩：知道是第几遍时只认编号对得上的 cast.end（不带编号的、别的编号的可能是上一遍迟到的）；
        # 认不出是第几遍时后面的结束不拿来放行；后面有一次新的启动的那一遍已经没了。
        orders = (
            ("L S1 s E1 e s", False, "上一遍有头有尾，后一遍只有不带编号的开头、没结束"),
            ("L S1 s E1 e s E1", False, "同上，之后上一遍的 cast.end 又来了一笔（迟到 / 重复）"),
            ("L S1 s E1 s e", False, "上一遍带编号的结束先到，后一遍只有不带编号的开头，之后上一遍不带编号的结束才到"),
            ("L S1 s E1 e S2 s", False, "上一遍有头有尾，后一遍两种开头都有、没结束"),
            ("L S1 s e S2 s E1", False, "后一遍带编号开了投，上一遍的 cast.end 迟到"),
            ("L S1 s E1 S2 s e", False, "后一遍带编号开了投，上一遍不带编号的结束迟到"),
            ("L S1 s L s", False, "上一遍没结束，新的启动之后只有不带编号的开头"),
            ("L s e", False, "只有不带编号的开头和不带编号的结束"),
            ("L S3 s s", False, "一遍里两个不带编号的开头，没结束"),
            ("L S3 s s E3 e", True, "一遍里两个不带编号的开头，带编号地结束了"),
            ("L S1 s E1 e", True, "平常的一遍：有头有尾"),
            ("L S1 s e", False, "带编号开了投，只来了不带编号的结束"),
            ("L S2 s E1", False, "带编号开了投，来的是别的编号的 cast.end"),
            ("L s L", True, "只有不带编号的开头、没结束，后面有一次新的启动"),
            ("L s e L", True, "认不出第几遍、后面有结束，再后面有一次新的启动"),
            ("L S1 s E1 S2 E2 e", True, "上一遍的 cast.end 之后紧跟着下一遍带编号开投，下一遍自己的 cast.end 之后才来不带编号的结束"),
            ("L S1 s E1 S2", False, "同上，停在下一遍开了投、还没结束的那一刻"),
            ("L S1 s E", False, "带编号开了投，来的 cast.end 自己不带编号"),
        )
        for order, installs, name in orders:
            with self.subTest(order=order, name=name):
                lines = []
                for index, token in enumerate(order.split()):
                    ago = 9000 - index * 60
                    if token == "L":
                        lines.append(launched(ago))
                    elif token == "s":
                        lines.append(record(ago, kind="sessionStarted"))
                    elif token == "e":
                        lines.append(record(ago, kind="sessionEnded"))
                    elif token[0] == "S":
                        lines.append(record(ago, "cast.start", int(token[1:])))
                    elif token == "E":
                        row = json.loads(record(ago, "cast.end", 0))
                        row["note"]["fields"] = []
                        lines.append(json.dumps(row))
                    else:
                        lines.append(record(ago, "cast.end", int(token[1:])))
                self.records(lines)
                done = self.run_script("current", COMMIT, "--dry-run", CASTLINK_QUIET_SECONDS="0")
                if installs:
                    self.assertEqual(done.returncode, 0, done.stdout)
                    self.assertIn("OK 没在投", done.stdout)
                else:
                    self.assertEqual(done.returncode, 3, done.stdout)
                    self.assertNotIn("OK 没在投", done.stdout)
                    self.assertFalse(self.fetched())

    def test_a_cast_that_ended_or_was_followed_by_a_new_launch_does_not_block(self):
        cases = (
            ("后面有结束", [launched(8000), record(7900, "cast.start", 1), record(7000, "cast.end", 1)], "后面有结束"),
            # App 被系统收走、没来得及记收场：记录里留着开了没结束的一遍，后面跟着一次新的启动。
            ("没结束、后面有新的启动", [launched(8000), record(7900, "cast.start", 2), launched(3000), record(2990)],
             "后面有一次新的启动"),
            ("这一次启动以来没开过投", [launched(3000), record(2990)], "这一次启动以来没有开过投"),
        )
        for name, lines, said in cases:
            with self.subTest(name):
                self.records(lines)
                done = self.run_script("current", COMMIT, "--dry-run")
                self.assertEqual(done.returncode, 0, done.stdout)
                self.assertIn("OK 没在投", done.stdout)
                self.assertIn(said, done.stdout)
                self.assertFalse(any("app.periodic" in call for call in self.calls()), "能装的时候不用取速率汇总")

    def test_recent_records_still_block_after_the_cast_is_known_to_be_over(self):
        # 另加的那一道：判成没在投之后，最近 CASTLINK_QUIET_SECONDS 秒里有新记录也不装。
        self.records([launched(8000), record(7200, "cast.start", 1), record(7100, "cast.end", 1), record(30)])
        done = self.run_script()
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("BUSY 最后一条记录在 3", done.stdout)
        self.assertFalse(self.fetched())
        done = self.run_script("current", COMMIT, "--dry-run", CASTLINK_QUIET_SECONDS="0")
        self.assertEqual(done.returncode, 0, done.stdout)

    def test_records_that_cannot_be_read_whole_are_not_known_and_not_installed(self):
        whole = [launched(8000), record(7900, "cast.start", 1), record(7000, "cast.end", 1)]
        cases = (
            ("空的", "", "取回来的记录是空的"),
            ("读不懂", "这不是记录\n{{{{\n", "里有 2 行读不懂"),
            # 断掉的正好是结束那一笔：看得到的部分不能当全部。
            ("最后一行断在中间", "\n".join(whole[:2]) + "\n" + whole[2][:40], "里有 1 行读不懂"),
        )
        for name, text, said in cases:
            with self.subTest(name):
                self.write("app.jsonl", text)
                done = self.run_script()
                self.assertEqual(done.returncode, 3, done.stdout)
                self.assertIn("UNKNOWN 不知道", done.stdout)
                self.assertIn(said, done.stdout)
                self.assertFalse(self.fetched())
                self.assertEqual(self.installs(), [])

    def test_what_a_failed_pull_left_behind_is_not_looked_at(self):
        # 取的命令没成、却留下了头一行：那一行是「启动」，照它判会是「这一次启动以来没开过投」。
        self.records([launched(8000), record(7900, "cast.start", 3), record(7890)])
        self.write("pull-breaks-off", "")
        done = self.run_script()
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("UNKNOWN 不知道：取不到 App 的记录", done.stdout)
        self.assertEqual(self.installs(), [])

    def test_a_log_that_does_not_begin_with_a_launch_is_read_together_with_the_one_before(self):
        # 这一份里没有开投也没有启动：前面那一遍收没收场，要连上一份一起看。
        self.records([record(600), record(500)])
        self.records([launched(9000), record(8900, "cast.start", 6), record(8800)], name="app.previous.jsonl")
        self.records([throughput(30), throughput(20)], name="app.periodic.jsonl")
        done = self.run_script()
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("BUSY 正在投：最近一次开投（第 6 遍）", done.stdout)

        self.records([launched(9000), record(8900, "cast.start", 6), record(8000, "cast.end", 6)],
                     name="app.previous.jsonl")
        done = self.run_script("current", COMMIT, "--dry-run", CASTLINK_QUIET_SECONDS="0")
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn("OK 没在投：最近一次开投（第 6 遍）后面有结束", done.stdout)

        os.remove(os.path.join(self.fake, "app.previous.jsonl"))
        done = self.run_script()
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("UNKNOWN 不知道：这一份记录不是从一次启动的开头记起的，上一份又取不到", done.stdout)

    def test_what_cannot_be_confirmed_counts_as_in_use_unless_the_user_said_install_anyway(self):
        os.remove(os.path.join(self.fake, "app.jsonl"))
        done = self.run_script()
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("取不到 App 的记录", done.stdout)
        self.assertFalse(self.fetched())
        self.write("noquery", "")
        done = self.run_script()
        self.assertEqual(done.returncode, 3, done.stdout)
        self.assertIn("问不到手机上装没装", done.stdout)
        self.assertFalse(self.fetched())
        os.remove(os.path.join(self.fake, "noquery"))
        forced = self.run_script(CASTLINK_INSTALL_FORCE="1")
        self.assertEqual(forced.returncode, 0, forced.stdout)
        self.assertIn("照装", forced.stdout)
        # 带着这个开关跑，输出里要有显眼的记号：开头一行、照装那一下一行。
        self.assertEqual(forced.stdout.count("!!!"), 4, forced.stdout)
        self.assertIn("只在设备所有者明确要求强制安装时才许带", forced.stdout)
        self.assertEqual(len(self.installs()), 1)
        self.assertNothingLeftBehind()

    def test_a_phone_that_never_had_the_app_needs_no_check(self):
        self.write("installed.json", "{}")
        os.remove(os.path.join(self.fake, "app.jsonl"))
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn("还没有装这个 App", done.stdout)
        self.assertEqual(len(self.installs()), 1)
        self.assertFalse(any(call.startswith("apps pull") for call in self.calls()))

    def test_checking_only_never_fetches(self):
        done = self.run_script("current", COMMIT, "--dry-run")
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn("可以装", done.stdout)
        self.assertFalse(self.fetched())
        self.assertEqual(self.installs(), [])
        self.assertNothingLeftBehind()
        self.assertIn("只检查", self.log())

    # ---- 取包、装、收场 ----

    def test_an_idle_phone_gets_exactly_the_package_from_the_mac_and_nothing_stays_here(self):
        done = self.run_script(said="设备所有者已确认安装")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("装好了：%s" % COMMIT, done.stdout)
        self.assertIn("没有启动", done.stdout)
        # 先问通道、再读 Mac 上是哪一版、再看手机闲不闲，都过了才去取包，最后才装。
        self.assertEqual(
            [" ".join(call.split()[:2]) for call in self.calls()],
            ["usbmux list", "apps query", "apps pull", "apps install", "apps query"])
        mac = self.calls("mac-calls")
        self.assertIn("PlistBuddy", mac[0])
        self.assertIn("tar -cf", mac[1])
        self.assertEqual(len(mac), 3)
        # 装的是临时目录里的那一份，装的时候它和 Mac 上那一份一个文件不差。
        source = text_of(os.path.join(self.fake, "installed-from")).strip()
        self.assertTrue(source.startswith(self.scratch + "/castlink-pkg."), source)
        self.assertEqual(
            text_of(os.path.join(self.fake, "installed-files")).split(),
            ["./CastLink", "./Info.plist", "./_CodeSignature/CodeResources", "./private.x963"])
        self.assertIn("--developer", self.installs()[0])
        self.assertNothingLeftBehind()
        # 每一句都指名对那一台说；标识不进输出、不进日志。
        for call in self.calls()[1:]:
            self.assertTrue(call.endswith("--udid " + UDID), call)
        self.assertNotIn(UDID, done.stdout)
        self.assertNotIn("0000111122223333", done.stdout)
        log = self.log()
        self.assertIn("装好了：%s" % COMMIT, log)
        self.assertIn("同意说明：设备所有者已确认安装", log)
        self.assertNotIn(UDID, log)

    def test_the_fallback_package_is_another_folder_on_the_mac(self):
        done = self.run_script("fallback", "9753102")
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn("装好了：97531024", done.stdout)
        self.assertTrue(all("xcode-device/fallback" in call for call in self.calls("mac-calls")))

    def test_the_same_phone_listed_twice_is_one_phone(self):
        self.devices([
            {"Identifier": UDID, "ConnectionType": "USB"}, {"Identifier": UDID, "ConnectionType": "Network"}])
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertEqual(len(self.installs()), 1)

    def test_a_package_that_arrives_different_is_not_installed(self):
        # Mac 那一头多带了一个没签过名的附属文件（「._」开头的那种）：打包时有它、Mac 上数摘要时没有它。
        real = self.ssh + ".real"
        os.rename(self.ssh, real)
        self.executable("ssh", r"""#!/bin/bash
case "$2" in
*tar\ -cf*)
    extra="$FAKE/mac/%s/CastLink.app/._Info.plist"
    echo resource-fork > "$extra"
    "%s" "$@"
    rc=$?
    rm -f "$extra"
    exit $rc
    ;;
esac
exec "%s" "$@"
""" % (CURRENT, real, real))
        done = self.run_script()
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("对不上", done.stdout)
        self.assertEqual(self.installs(), [])
        self.assertNothingLeftBehind()

    def test_a_failed_install_is_said_so_and_the_package_is_still_removed(self):
        self.write("install.rc", "1")
        done = self.run_script()
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("没装成", done.stdout)
        self.assertNothingLeftBehind()
        self.assertIn("没装成", self.log())
        self.assertNotIn(UDID, done.stdout, "工具的输出里带着标识，打出来之前要掩掉")

    def test_being_interrupted_while_installing_removes_the_package_at_once(self):
        self.write("slow-install", "")
        process = subprocess.Popen(
            ["bash", SCRIPT, "current", COMMIT], env=self.environment(), stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True)
        deadline = time.time() + 30
        while not os.path.exists(os.path.join(self.fake, "installed-from")) and time.time() < deadline:
            time.sleep(0.05)
        self.assertTrue(os.path.exists(os.path.join(self.fake, "installed-from")), "没走到安装那一步")
        self.assertNotEqual(os.listdir(self.scratch), [], "装的时候包该在临时目录里")
        began = time.time()
        process.send_signal(signal.SIGTERM)
        process.communicate(timeout=20)
        self.assertEqual(process.returncode, 143)
        self.assertLess(time.time() - began, 10, "不该等那一句自己跑完（假的那一句要 30 秒）")
        self.assertNothingLeftBehind()
        # 正在装的那一句也收掉了：包删了，它不该还拿着删掉的文件接着往手机上传。
        installer = int(text_of(os.path.join(self.fake, "install.pid")))
        gone = False
        for _ in range(100):
            try:
                os.kill(installer, 0)
            except ProcessLookupError:
                gone = True
                break
            time.sleep(0.05)
        self.assertTrue(gone, "装包的那个进程还在跑")

    def test_the_tool_may_be_a_command_with_arguments_and_defaults_to_the_wrapper_in_the_channel_folder(self):
        # 给的是一条带参数的命令（解释器 + 脚本）：照样用，参数原样在前面。
        done = self.run_script("current", COMMIT, "--dry-run", PHONE_REMOTE_TOOL="/bin/bash " + self.tool)
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertEqual(self.calls()[0], "usbmux list")
        # 没给：通道目录里有 rphone.py 就用 venv 里的解释器跑它；没有就用 venv 里的 pymobiledevice3。
        os.makedirs(os.path.join(self.channel, "venv", "bin"))
        for name in ("python", "pymobiledevice3"):
            path = os.path.join(self.channel, "venv", "bin", name)
            with open(path, "w", encoding="utf-8") as handle:
                handle.write('#!/bin/bash\necho "%s $*" >> "$FAKE/which-tool"\nexit 1\n' % name)
            os.chmod(path, 0o755)
        env = self.environment()
        del env["PHONE_REMOTE_TOOL"]
        subprocess.run(["bash", SCRIPT, "current", COMMIT], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(text_of(os.path.join(self.fake, "which-tool")).splitlines(), ["pymobiledevice3 usbmux list"])
        wrapper = os.path.join(self.channel, "rphone.py")
        with open(wrapper, "w", encoding="utf-8") as handle:
            handle.write("")
        os.remove(os.path.join(self.fake, "which-tool"))
        subprocess.run(["bash", SCRIPT, "current", COMMIT], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(
            text_of(os.path.join(self.fake, "which-tool")).splitlines(), ["python %s usbmux list" % wrapper])

    def test_only_one_runs_at_a_time(self):
        with open(os.path.join(self.channel, "install.lock"), "w") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            done = self.run_script()
        self.assertEqual(done.returncode, 2, done.stdout)
        self.assertIn("另一遍正在装", done.stdout)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
