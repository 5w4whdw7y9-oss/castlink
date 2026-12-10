"""Tools/xcode/device-launch.sh 的用例：拿一个假的 xcrun 顶在前面，看这个门在各种情形下动没动手机。

假的 xcrun 只认两条命令：`devicectl device copy from …`（把准备好的记录拷到要的地方，或者卡住不理 TERM）
和 `devicectl device process launch …`（把收到的参数记一笔，或者卡住、或者失败）。
跑法：python3 -B -m unittest discover -s Tools/xcode/tests（十来秒，有几条要等命令超时；gate 只在动了这些脚本时跑）
"""

import hashlib
import json
import os
import shutil
import stat
import subprocess
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
DOOR = os.path.normpath(os.path.join(HERE, "..", "device-launch.sh"))

FAKE_XCRUN = r"""#!/bin/bash
case "$*" in
*"device copy from"*)
    if [ -f "$FAKE_DIR/copy-hangs" ]; then
        trap '' TERM
        while :; do sleep 1; done
    fi
    while [ $# -gt 0 ]; do
        [ "$1" = "--destination" ] && destination=$2
        shift
    done
    [ -f "$FAKE_DIR/record.jsonl" ] && cp "$FAKE_DIR/record.jsonl" "$destination"
    # 拷到一半断了：只留下开头的一部分，命令自己说没成。
    if [ -f "$FAKE_DIR/copy-breaks-off" ]; then
        head -n 1 "$FAKE_DIR/record.jsonl" > "$destination"
        exit 1
    fi
    exit 0
    ;;
*"device process launch"*)
    echo "$*" >> "$FAKE_DIR/launched"
    # 卡住的时候带一个子进程（命令行里有这个目录，好认）：超时只杀父进程的话它会留下来。
    [ -f "$FAKE_DIR/launch-hangs" ] && /usr/bin/python3 -c "import time; time.sleep(60)" "$FAKE_DIR/child"
    [ -f "$FAKE_DIR/launch-fails" ] && exit 1
    exit 0
    ;;
esac
exit 64
"""


def note(topic, seconds_ago, **fields):
    moment = datetime.now(timezone.utc) - timedelta(seconds=seconds_ago)
    return json.dumps(
        {
            "kind": "note",
            "note": {"fields": [{"name": key, "value": value} for key, value in fields.items()], "topic": topic},
            "process": "app",
            "time": moment.strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (moment.microsecond // 1000),
        }
    )


@unittest.skipUnless(shutil.which("bash") and os.path.exists("/usr/bin/python3"), "要有 bash 和 /usr/bin/python3")
class DeviceLaunchTests(unittest.TestCase):
    def setUp(self):
        self.fake = tempfile.mkdtemp(prefix="castlink-fake-xcrun-")
        self.addCleanup(shutil.rmtree, self.fake, True)
        xcrun = os.path.join(self.fake, "xcrun")
        with open(xcrun, "w", encoding="utf-8") as handle:
            handle.write(FAKE_XCRUN)
        os.chmod(xcrun, os.stat(xcrun).st_mode | stat.S_IXUSR)

    def record(self, *lines):
        with open(os.path.join(self.fake, "record.jsonl"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")

    def flag(self, name):
        open(os.path.join(self.fake, name), "w").close()

    def launched(self):
        try:
            with open(os.path.join(self.fake, "launched"), encoding="utf-8") as handle:
                return handle.read().splitlines()
        except OSError:
            return []

    def run_door(self, mode, *arguments, **environment):
        env = dict(os.environ, PATH=self.fake + os.pathsep + os.environ["PATH"], FAKE_DIR=self.fake)
        env.update(environment)
        done = subprocess.run(
            ["bash", DOOR, "DEVICE-1", "org.example.CastLink", mode, *arguments],
            env=env, capture_output=True, text=True, timeout=60,
        )
        return done.returncode, done.stdout.strip()

    def test_a_quiet_phone_is_relaunched_with_the_arguments_given(self):
        self.record(note("link.local", 300, state="present"))
        code, said = self.run_door("first", "-CastLinkAutoCast", "browser.receiver", "-CastLinkAutoStopAfter", "12")
        self.assertEqual(code, 0, said)
        self.assertIn("重开了", said)
        (line,) = self.launched()
        self.assertIn("--device DEVICE-1 --terminate-existing -- org.example.CastLink "
                      "-CastLinkAutoCast browser.receiver -CastLinkAutoStopAfter 12", line)

    def test_no_arguments_relaunches_the_plain_app(self):
        self.record(note("link.local", 300, state="present"))
        code, _ = self.run_door("first")
        self.assertEqual(code, 0)
        self.assertTrue(self.launched()[0].endswith("-- org.example.CastLink"))

    def test_someone_casting_is_left_alone(self):
        self.record(note("cast.start", 100, n="1", by="user"))
        code, said = self.run_door("first", "-CastLinkAutoCast", "browser.receiver")
        self.assertEqual(code, 4)
        self.assertIn("有人在用手机", said)
        self.assertEqual(self.launched(), [])

    def test_a_cast_by_hand_in_the_scripts_own_process_is_left_alone(self):
        self.record(
            note("debug.autocast", 100, sink="browser.receiver", state="starting"),
            note("cast.start", 100, n="1", by="user"),
            note("cast.end", 88, n="1"),
            note("cast.start", 30, n="2", by="user"),
        )
        code, _ = self.run_door("mine")
        self.assertEqual(code, 4)
        self.assertEqual(self.launched(), [])

    def test_the_scripts_own_cast_still_running_does_not_stop_the_next_launch(self):
        # 同一份记录，两种问法答得不一样：mine 认得正在投的那一遍是脚本自动点的，first 不动它。
        self.record(
            note("debug.autocast", 40, sink="browser.receiver", state="starting"),
            note("cast.start", 40, n="1", by="user"),
        )
        self.assertEqual(self.run_door("first")[0], 4)
        self.assertEqual(self.launched(), [])
        self.assertEqual(self.run_door("mine", "-CastLinkAutoCast", "easyconn.reverse")[0], 0)
        self.assertEqual(len(self.launched()), 1)

    # 装机把正在投的 App 结束了，记录里留着没收场的一遍（换版时撞上过）：给了装机刚完成时那份记录的
    # SHA-256、手机上的记录又和它一字不差，门就放行；对不上、或者不够安静，照旧不动。
    def digest_of_record(self):
        with open(os.path.join(self.fake, "record.jsonl"), "rb") as handle:
            return hashlib.sha256(handle.read()).hexdigest()

    def test_a_cast_cut_off_by_the_install_does_not_block_the_first_launch_after_it(self):
        self.record(note("cast.start", 600, n="1", by="auto"), note("easyconn.progress", 90, afterMs="510000"))
        self.assertEqual(self.run_door("first", "-CastLinkAutoCast", "easyconn.reverse")[0], 4)
        self.assertEqual(self.launched(), [])
        code, said = self.run_door(
            "first", "-CastLinkAutoCast", "easyconn.reverse", CASTLINK_RECORD_AFTER_INSTALL=self.digest_of_record())
        self.assertEqual(code, 0, said)
        self.assertIn("被装机结束了", said)
        self.assertEqual(len(self.launched()), 1)

    def test_a_record_that_grew_after_the_install_is_judged_as_usual(self):
        self.record(note("cast.start", 600, n="1", by="auto"), note("easyconn.progress", 90, afterMs="510000"))
        before = self.digest_of_record()
        # 装完之后有人开过 App、又投上了：记录不是那一份了。
        self.record(note("cast.start", 30, n="1", by="auto"), note("easyconn.progress", 15, afterMs="15000"))
        code, said = self.run_door("first", CASTLINK_RECORD_AFTER_INSTALL=before)
        self.assertEqual(code, 4)
        self.assertIn("正在投", said)
        self.assertEqual(self.launched(), [])

    def test_after_the_install_the_door_still_waits_for_the_phone_to_be_quiet(self):
        self.record(note("cast.start", 40, n="1", by="auto"), note("easyconn.progress", 10, afterMs="30000"))
        code, said = self.run_door("first", CASTLINK_RECORD_AFTER_INSTALL=self.digest_of_record())
        self.assertEqual(code, 4)
        self.assertIn("再等等", said)
        self.assertEqual(self.launched(), [])
        code, _ = self.run_door(
            "first", CASTLINK_RECORD_AFTER_INSTALL=self.digest_of_record(), CASTLINK_QUIET_SECONDS="5")
        self.assertEqual(code, 0)

    def test_half_a_record_from_a_copy_that_failed_is_not_judged(self):
        # 末尾那条「开始投屏」没拷到的半份记录，单看是「没人在用、够安静」；拷的命令没成，这半份不能信。
        self.record(note("link.local", 300, state="present"), note("cast.start", 100, n="1", by="user"))
        self.flag("copy-breaks-off")
        code, said = self.run_door("first", "-CastLinkAutoCast", "easyconn.reverse")
        self.assertEqual(code, 6)
        self.assertIn("记录读不到", said)
        self.assertEqual(self.launched(), [])

    def test_only_asking_does_not_relaunch(self):
        self.record(note("link.local", 300, state="present"))
        code, said = self.run_door("first", CASTLINK_LAUNCH_DRYRUN="1")
        self.assertEqual(code, 0)
        self.assertIn("没有重开", said)
        self.assertEqual(self.launched(), [])

    def test_a_record_that_cannot_be_read_means_hands_off(self):
        code, said = self.run_door("first")
        self.assertEqual(code, 6)
        self.assertIn("记录读不到", said)
        self.assertEqual(self.launched(), [])

    def test_a_stuck_read_is_killed_even_when_it_ignores_being_asked(self):
        self.flag("copy-hangs")
        began = time.monotonic()
        code, _ = self.run_door("first", CASTLINK_LAUNCH_TIMEOUT="1")
        self.assertEqual(code, 6)
        self.assertLess(time.monotonic() - began, 15)
        self.assertEqual(self.launched(), [])
        time.sleep(1.2)
        left = subprocess.run(["pgrep", "-f", self.fake], capture_output=True, text=True).stdout.split()
        self.assertEqual(left, [], "卡住的那条命令还留着进程")

    def test_a_stuck_relaunch_is_withdrawn(self):
        self.record(note("link.local", 300, state="present"))
        self.flag("launch-hangs")
        began = time.monotonic()
        code, said = self.run_door("first", CASTLINK_LAUNCH_TIMEOUT="1")
        self.assertEqual(code, 5)
        self.assertIn("已撤掉", said)
        self.assertLess(time.monotonic() - began, 15)
        time.sleep(0.3)
        left = subprocess.run(["pgrep", "-f", self.fake], capture_output=True, text=True).stdout.split()
        self.assertEqual(left, [], "超时的重开命令还留着进程，过后可能再执行")

    def test_a_failed_relaunch_is_reported_as_a_failure(self):
        self.record(note("link.local", 300, state="present"))
        self.flag("launch-fails")
        code, said = self.run_door("first")
        self.assertEqual(code, 1)
        self.assertIn("重开失败", said)

    def test_wrong_usage(self):
        self.assertEqual(self.run_door("sometimes")[0], 2)
        done = subprocess.run(["bash", DOOR, "DEVICE-1"], capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, 2)
        self.assertIn("用法", done.stdout)


if __name__ == "__main__":
    unittest.main()
