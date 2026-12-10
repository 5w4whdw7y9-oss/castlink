"""Tools/ci/mac-sim-trial.sh：模拟器试跑脚本「隔几秒截一张」的秒数照墙上的钟算，换过的字号、深浅色试完换回去。

脚本只在 Mac 上跑得了（模拟器、sysctl、ioreg……）。这里把它用到的那几样 Mac 上的程序换成假的，在 Linux 上把
整个脚本走一遍，只核它自己的先后和它在日志里说的话：
- 截图那一步故意慢（每张 2 秒）：后一张的点已经过了，日志里写的得是实际第几秒，不是要的那个数
  （早先是数睡了几回，截图自己花的那几秒不算，后面每一张都比写的晚，日志里看不出来）。
- 不给 SHOT_AT 的老路：等 APP_WAIT 秒截一张 home.png，不碰字号和深浅色。
- 看门触发了（这里是用户回来了）而关模拟器很慢：触发之后一张都不再截，退出码 1
  （早先「在跑」的记号留到关完才撤，等着截图的那一头看不出来，对着正在关的模拟器又截，真机器上白等过 63 秒）。
- 看门关了模拟器的那一遍，换过的字号、深浅色换不回去（模拟器关着时 simctl 不认，退出码 149）：留下记号，
  下一次试验启动完先换回去——不然下一遍没要特大字号、截出来的却是特大字号。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "mac-sim-trial.sh"))
UDID = "ABCDEF01-2345-6789-ABCD-EF0123456789"
OTHER_UDID = "0F0F0F0F-1111-2222-3333-444455556666"

FAKES = {
    "sysctl": """#!/bin/bash
case "$2" in
kern.memorystatus_vm_pressure_level) echo 1 ;;
vm.swapusage) echo "total = 2048.00M  used = 100.00M  free = 1948.00M  (encrypted)" ;;
vm.loadavg) echo "{ 1.20 1.10 1.00 }" ;;
esac
""",
    "vm_stat": """#!/bin/bash
echo "Pages free:                               100000."
echo "Pages inactive:                           100000."
echo "Pages speculative:                        1000."
""",
    # 键鼠空闲 700 秒（脚本要 10 分钟以上才肯跑）；FAKE_USER_BACK 那个文件一出现就是用户回来了（空闲 5 秒）。
    "ioreg": """#!/bin/bash
if [ -n "${FAKE_USER_BACK:-}" ] && [ -f "$FAKE_USER_BACK" ]; then
    echo '    | |   "HIDIdleTime" = 5000000000'
else
    echo '    | |   "HIDIdleTime" = 700000000000'
fi
""",
    # 这台机器上别人多半正在编：脚本看到编译进程就不跑，这里让它看不到。
    "ps": "#!/bin/bash\nexit 0\n",
    "PlistBuddy": "#!/bin/bash\necho com.example.castlink\n",
    "xcrun": f"""#!/bin/bash
echo "$*" >> "$FAKE_XCRUN_LOG"
if [ "$1 $2 $3 $4" = "simctl list devices available" ]; then
    echo "    iPhone 17e ({UDID}) (Shutdown)"
    echo "    iPhone 17 Pro ({OTHER_UDID}) (Shutdown)"
elif [ "$1 $2" = "simctl io" ] && [ "$4" = "screenshot" ]; then
    sleep "${{FAKE_SHOT_SECONDS:-0}}"
    : > "$5"
elif [ "$1 $2" = "simctl launch" ] && [ -n "${{FAKE_USER_BACK:-}}" ]; then
    : > "$FAKE_USER_BACK"
elif [ "$1 $2" = "simctl ui" ] && [ -n "${{FAKE_USER_BACK:-}}" ] && [ -f "$FAKE_USER_BACK" ]; then
    # 用户回来了、看门把模拟器关了：真的 simctl 这时说 Unable to lookup in current state: Shutdown。
    exit 149
elif [ "$1 $2 $3" = "simctl shutdown all" ]; then
    sleep "${{FAKE_SHUTDOWN_ALL_SECONDS:-0}}"
fi
exit 0
""",
}


class MacSimTrialTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="mac-sim-trial-test-")
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.bin = os.path.join(self.root, "bin")
        os.mkdir(self.bin)
        for name, body in FAKES.items():
            path = os.path.join(self.bin, name)
            with open(path, "w", encoding="utf-8") as fake:
                fake.write(body)
            os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        self.home = os.path.join(self.root, "home")
        os.mkdir(self.home)
        self.out = os.path.join(self.home, "castlink-setup", "sim-trial")
        self.calls = os.path.join(self.root, "xcrun.log")

    def trial(self, device="iPhone 17e", **settings):
        environment = {
            "PATH": self.bin + os.pathsep + os.environ["PATH"],
            "HOME": self.home,
            "PLIST_BUDDY": os.path.join(self.bin, "PlistBuddy"),
            "FAKE_XCRUN_LOG": self.calls,
        }
        environment.update(settings)
        # 输出写到文件里：脚本后台那只看门的还要再转一圈才收，接着管道的话这里就得陪它等。
        with open(os.path.join(self.root, "stdout.txt"), "w", encoding="utf-8") as output:
            done = subprocess.run(
                ["bash", SCRIPT, "/nowhere/CastLink.app", device, "-CastLinkDemo"],
                env=environment, stdout=output, stderr=subprocess.STDOUT, timeout=120)
        with open(os.path.join(self.out, "trial.log"), encoding="utf-8") as log:
            said = log.read()
        with open(self.calls, encoding="utf-8") as calls:
            called = calls.read().splitlines()
        return done.returncode, said, called

    def test_shots_follow_the_wall_clock_and_the_log_says_when_each_was_really_taken(self):
        code, said, called = self.trial(
            SHOT_AT="1 2", FAKE_SHOT_SECONDS="2", CONTENT_SIZE="accessibility-extra-large", APPEARANCE="dark")
        self.assertEqual(code, 0, said)
        shots = re.findall(r"shot-(\d+)\.png），要的是启动 App 后第 (\d+) 秒，实际是第 (\d+) 秒", said)
        self.assertEqual([shot[:2] for shot in shots], [("1", "1"), ("2", "2")], said)
        # 头一张自己截了 2 秒：第二张的点（第 2 秒）已经过了，实际最早也是第 3 秒，日志里照实写。
        self.assertGreaterEqual(int(shots[0][2]), 1, said)
        self.assertGreaterEqual(int(shots[1][2]), 3, said)
        for second in ("1", "2"):
            self.assertTrue(os.path.exists(os.path.join(self.out, f"shot-{second}.png")), second)
        self.assertFalse(os.path.exists(os.path.join(self.out, "home.png")), "给了 SHOT_AT 就不出 home.png")
        # 先后：换字号、换深浅色 → 装 → 启动（启动参数原样带过去）→ 两张图 → 字号、深浅色换回去 → 关模拟器。
        order = [
            f"simctl ui {UDID} content_size accessibility-extra-large",
            f"simctl ui {UDID} appearance dark",
            f"simctl install {UDID} /nowhere/CastLink.app",
            f"simctl launch {UDID} com.example.castlink -CastLinkDemo",
            f"simctl io {UDID} screenshot {self.out}/shot-1.png",
            f"simctl io {UDID} screenshot {self.out}/shot-2.png",
            f"simctl ui {UDID} content_size large",
            f"simctl ui {UDID} appearance light",
            f"simctl shutdown {UDID}",
        ]
        self.assertEqual([call for call in called if call in order], order, called)

    def test_without_the_options_it_waits_and_takes_the_one_home_shot(self):
        code, said, called = self.trial(APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertIn(f"（{self.out}/home.png），启动 App 后 2 秒", said)
        self.assertTrue(os.path.exists(os.path.join(self.out, "home.png")))
        self.assertEqual([name for name in os.listdir(self.out) if name.startswith("shot-")], [])
        self.assertEqual([call for call in called if call.startswith("simctl ui ")], [], "没给字号、深浅色就不碰")
        self.assertIn(f"simctl shutdown {UDID}", called)

    def test_once_the_watchdog_trips_no_more_shots_are_taken_even_while_the_shutdown_is_slow(self):
        # App 一启动用户就回来了：看门 3 秒内看到、去关模拟器，这一关要 12 秒。要的那张图在第 8 秒——
        # 模拟器正在关的当中。
        code, said, called = self.trial(
            SHOT_AT="8", FAKE_USER_BACK=os.path.join(self.root, "user-back"), FAKE_SHUTDOWN_ALL_SECONDS="12")
        self.assertEqual(code, 1, said)
        self.assertRegex(said, r"看门触发：压力 1，交换区 100 MB，已 \d+ 秒，键鼠空闲 5 秒 → 关掉模拟器")
        self.assertIn("看门触发：是", said)
        self.assertNotIn("截图：", said)
        self.assertNotIn("截完了", said)
        self.assertEqual([call for call in called if call.startswith("simctl io ")], [], "触发之后不再截图")
        self.assertEqual([name for name in os.listdir(self.out) if name.endswith(".png")], [])
        self.assertIn("simctl shutdown all", called)
        self.assertTrue(os.path.exists(os.path.join(self.out, "tripped")))

    def test_settings_the_watchdog_left_changed_are_put_back_by_the_next_trial(self):
        left = os.path.join(self.out, f"ui-left-{UDID}")
        code, said, called = self.trial(
            SHOT_AT="8", CONTENT_SIZE="accessibility-extra-large", APPEARANCE="dark",
            FAKE_USER_BACK=os.path.join(self.root, "user-back"))
        self.assertEqual(code, 1, said)
        self.assertIn("字号换成 accessibility-extra-large：退出码 0", said)
        self.assertIn(f"字号 / 深浅色没换回去（模拟器已经关了）：记在 {left}，下一次试验启动完先换回去", said)
        with open(left, encoding="utf-8") as marks:
            self.assertEqual(marks.read().split(), ["content_size", "appearance"])
        before = len(called)

        # 中间插一遍另一台模拟器的（两种机型换着截）：记号是各台各一个，这一遍不替那一台换、也不收它的记号。
        code, said, called = self.trial(device="iPhone 17 Pro", APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertNotIn("上一次试验没换回去", said)
        self.assertEqual([call for call in called[before:] if call.startswith("simctl ui ")], [])
        self.assertIn(f"simctl install {OTHER_UDID} /nowhere/CastLink.app", called[before:])
        self.assertTrue(os.path.exists(left), "那一台的记号还在")
        before = len(called)

        # 那一台的下一遍什么都没要：启动完先把上一遍留下的换回去，再装 App；记号收掉。
        code, said, called = self.trial(APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertIn("上一次试验没换回去的字号 / 深浅色：现在换回 large / light，退出码 0 / 0", said)
        self.assertNotIn("没换回去（", said)
        order = [
            f"simctl ui {UDID} content_size large",
            f"simctl ui {UDID} appearance light",
            f"simctl install {UDID} /nowhere/CastLink.app",
        ]
        self.assertEqual([call for call in called[before:] if call in order], order, called[before:])
        self.assertFalse(os.path.exists(left))
        self.assertTrue(os.path.exists(os.path.join(self.out, "home.png")))
        self.assertFalse(os.path.exists(os.path.join(self.out, "tripped")), "上一遍的看门没管到这一遍头上")

        # 再下一遍：没有记号了，没要字号、深浅色就不碰。
        before = len(called)
        code, said, called = self.trial(APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertEqual([call for call in called[before:] if call.startswith("simctl ui ")], [])


if __name__ == "__main__":
    unittest.main()
