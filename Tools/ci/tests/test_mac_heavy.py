"""Tools/ci/mac-heavy.sh：Mac 上重活的那几道闸（让开、等负载降下来、流水）。

脚本是给 Mac 写的（/bin/sh、lockf、ioreg、sysctl）；这里在 Linux 上拿假命令跑真脚本：
- 假 `lockf` 不真上锁，直接跑后面的命令——「一次一件」是系统的 lockf 保证的，这里不验它；
- 假 `ps` 念一份写好的进程表（有没有别的编译在跑、有几件在排）；
- 假 `sysctl` 一次念一个负载数（念到最后一个就一直是它）；假 `ioreg` 念键鼠空闲；
- 假 `sleep` 只记一笔、真歇 10 毫秒，等的那几段一下就过。
没验的：真 Mac 上这几条命令的输出格式（`sysctl -n vm.loadavg` 是 `{ 1.29 5.40 23.64 }`、`ps axo command`
里 lockf 那一行的样子）是照在那台机器上看到的写的。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import stat
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "mac-heavy.sh"))

FAKES = {
    "lockf": """#!/bin/sh
echo "$1 $2 $3 $4 $5" >> "$FAKE_DIR/lockf.calls"
shift 5
exec "$@"
""",
    # 平常念 ps.txt。给了 ps.later.txt 的：头 `ps.switch_after` 回（默认 1 回）念 ps.txt，之后念 ps.later.txt——
    # 「等着的那一阵里后面又排上了人」用。
    "ps": """#!/bin/sh
if [ -f "$FAKE_DIR/ps.later.txt" ]; then
    asked=$(cat "$FAKE_DIR/ps.asked" 2> /dev/null || echo 0)
    echo $((asked + 1)) > "$FAKE_DIR/ps.asked"
    if [ "$asked" -ge "$(cat "$FAKE_DIR/ps.switch_after" 2> /dev/null || echo 1)" ]; then
        cat "$FAKE_DIR/ps.later.txt"
        exit 0
    fi
fi
cat "$FAKE_DIR/ps.txt" 2> /dev/null
exit 0
""",
    "ioreg": """#!/bin/sh
echo "    | |   \\"HIDIdleTime\\" = $(cat "$FAKE_DIR/idle_ns")"
""",
    # loads.txt 里一行一个负载数；「没有输出」「失败」两行是那两种读不出数的样子，别的字原样放在那一栏里。
    "sysctl": """#!/bin/sh
first=$(head -n 1 "$FAKE_DIR/loads.txt")
if [ "$(wc -l < "$FAKE_DIR/loads.txt")" -gt 1 ]; then
    tail -n +2 "$FAKE_DIR/loads.txt" > "$FAKE_DIR/loads.new" && mv "$FAKE_DIR/loads.new" "$FAKE_DIR/loads.txt"
fi
case "$first" in
    没有输出) exit 0 ;;
    失败) echo "sysctl: unknown oid" >&2; exit 1 ;;
esac
echo "{ $first 5.40 23.64 }"
case "$*" in *swapusage*) echo "total = 1024.00M  used = 133.00M  free = 891.00M  (encrypted)" ;; esac
""",
    "sleep": """#!/bin/sh
echo "$1" >> "$FAKE_DIR/sleeps"
exec /bin/sleep 0.01
""",
    "nice": """#!/bin/sh
echo "$1 $2" >> "$FAKE_DIR/nice.calls"
shift 2
exec "$@"
""",
}

LOCKF_LINE = "/usr/bin/lockf -k -s -t 3600 /Users/dev/castlink-setup/heavy.lock /bin/sh -c ... mac-heavy {who}"


class MacHeavy(unittest.TestCase):
    #: 拿着锁之后那一段由哪个壳来跑。None = 系统的 /bin/sh（Linux 上是 dash）。
    shell = None

    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.dir = self.scratch.name
        self.bin = os.path.join(self.dir, "bin")
        os.mkdir(self.bin)
        for name, body in FAKES.items():
            path = os.path.join(self.bin, name)
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(body)
            os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        self.home = os.path.join(self.dir, "home")
        os.mkdir(self.home)
        self.fixed = {"MAC_HEAVY_LOCKF": os.path.join(self.bin, "lockf")}
        if self.shell:
            # 叫 sh 的 bash 走的是 POSIX 模式，和 Mac 的 /bin/sh 一样。
            os.symlink(self.shell, os.path.join(self.dir, "sh"))
            self.fixed["MAC_HEAVY_SH"] = os.path.join(self.dir, "sh")
        self.put("idle_ns", "999999000000000")
        self.put("loads.txt", "1.29\n")
        self.put("ps.txt", LOCKF_LINE.format(who="alice") + "\n")

    def tearDown(self):
        self.scratch.cleanup()

    def put(self, name, text):
        with open(os.path.join(self.dir, name), "w", encoding="utf-8") as handle:
            handle.write(text)

    def read(self, name):
        try:
            with open(os.path.join(self.dir, name), encoding="utf-8") as handle:
                return handle.read()
        except FileNotFoundError:
            return ""

    def journal(self):
        try:
            with open(os.path.join(self.home, "castlink-setup", "heavy.log"), encoding="utf-8") as handle:
                return handle.read().splitlines()
        except FileNotFoundError:
            return []

    def run_heavy(self, *command, who="alice", **extra):
        environment = dict(os.environ)
        environment.update({
            "PATH": self.bin + os.pathsep + environment["PATH"],
            "HOME": self.home,
            "FAKE_DIR": self.dir,
        })
        for key in list(environment):
            if key.startswith("MAC_HEAVY_"):
                del environment[key]
        environment.update(self.fixed)
        environment.update({key: str(value) for key, value in extra.items()})
        return subprocess.run(
            ["/bin/sh", SCRIPT, who, *command], env=environment, capture_output=True, text=True, timeout=60)

    def waits(self):
        """等的那几段各歇了几秒；采样那只的 30 秒不算（它起没起到头一个 sleep 看先后）。"""
        return [seconds for seconds in self.read("sleeps").split() if seconds != "30"]

    def marker(self):
        return os.path.join(self.dir, "ran")

    def touch_marker(self):
        return ("/bin/sh", "-c", f"echo ran >> '{self.marker()}'")

    # MARK: 平常

    def test_runs_the_command_and_leaves_a_start_and_an_end_line(self):
        done = self.run_heavy(*self.touch_marker())
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(os.path.exists(self.marker()))
        # 平常的一件活，它自己一个字都不往调用方的输出里写（收采样那只时壳的「Terminated」也不许漏出来）。
        self.assertEqual(done.stderr, "")
        self.assertEqual(done.stdout, "")
        lines = self.journal()
        self.assertEqual([line.split("｜")[3] for line in lines], ["起", "完"], lines)
        self.assertIn("｜alice｜", lines[0])
        self.assertIn("负载 1", lines[0])
        self.assertIn("退出码 0", lines[1])
        # 走完之后「谁拿着锁」是空的。
        with open(os.path.join(self.home, "castlink-setup", "heavy.owner"), encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "")

    def test_the_exit_code_of_the_command_comes_back_and_is_written_down(self):
        done = self.run_heavy("/bin/sh", "-c", "exit 3")
        self.assertEqual(done.returncode, 3)
        self.assertIn("退出码 3", self.journal()[-1])

    def test_without_a_command_it_says_how_to_call_it(self):
        environment = dict(os.environ, HOME=self.home)
        done = subprocess.run(["/bin/sh", SCRIPT, "alice"], env=environment, capture_output=True, text=True)
        self.assertEqual(done.returncode, 2)
        self.assertIn("mac-heavy.sh <谁> <命令>", done.stdout)

    # MARK: 等负载降下来

    def test_waits_until_the_load_has_come_down(self):
        self.put("loads.txt", "249.20\n120.50\n31.00\n7.90\n")
        done = self.run_heavy(*self.touch_marker())
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(os.path.exists(self.marker()))
        self.assertEqual(done.stderr.count("机器还没缓过来"), 1, done.stderr)
        self.assertIn("1 分钟负载 249", done.stderr)
        self.assertEqual(self.waits(), ["5", "5", "5"])
        self.assertIn("其中等负载降下来 15 秒", self.journal()[0])

    def test_a_load_exactly_at_the_ceiling_still_waits(self):
        self.put("loads.txt", "8.00\n7.99\n")
        done = self.run_heavy(*self.touch_marker())
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.waits(), ["5"])

    def test_gives_up_without_running_when_the_load_never_comes_down(self):
        self.put("loads.txt", "180.00\n")
        done = self.run_heavy(*self.touch_marker(), MAC_HEAVY_COOL=20)
        self.assertEqual(done.returncode, 75)
        self.assertFalse(os.path.exists(self.marker()))
        self.assertIn("等了 20 秒，机器的负载还是 180", done.stderr)
        self.assertIn("这次不跑", done.stderr)
        lines = self.journal()
        self.assertEqual(len(lines), 1, lines)
        self.assertIn("没跑｜等了 20 秒负载还是 180", lines[0])

    def test_the_ceiling_can_be_set(self):
        self.put("loads.txt", "30.00\n")
        done = self.run_heavy(*self.touch_marker(), MAC_HEAVY_LOAD=40)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.waits(), [])

    def test_a_load_that_cannot_be_read_is_not_taken_for_zero(self):
        # 读不出数的三种样子：命令失败、什么都没打、那一栏不是一个数。哪一种都不能当成 0 放行。
        # 最后两种是整行的样子不对：少一栏（头一栏空着，后一栏会被错当成它）、多一栏。
        for unreadable in ("失败", "没有输出", "abc", "1.2.3", "-3", "", "1.00 2.00"):
            with self.subTest(unreadable=unreadable):
                for stale in ("sleeps", os.path.join("home", "castlink-setup", "heavy.log")):
                    if os.path.exists(os.path.join(self.dir, stale)):
                        os.remove(os.path.join(self.dir, stale))
                self.put("loads.txt", unreadable + "\n")
                done = self.run_heavy(*self.touch_marker(), MAC_HEAVY_COOL=10)
                self.assertEqual(done.returncode, 75, done.stderr)
                self.assertFalse(os.path.exists(self.marker()))
                self.assertIn("读不出机器的负载，当它还没缓过来，等着，最多等 10 秒", done.stderr)
                self.assertIn("等了 10 秒，一直读不出机器的负载，这次不跑", done.stderr)
                self.assertEqual(self.waits(), ["5", "5"])
                lines = self.journal()
                self.assertEqual(len(lines), 1, lines)
                self.assertIn("没跑｜等了 10 秒读不出负载", lines[0])

    def test_runs_once_the_load_can_be_read_again_and_is_low(self):
        self.put("loads.txt", "失败\nabc\n3.20\n")
        done = self.run_heavy(*self.touch_marker())
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(os.path.exists(self.marker()))
        self.assertEqual(self.waits(), ["5", "5"])
        self.assertIn("其中等负载降下来 10 秒", self.journal()[0])

    # MARK: 会让的活

    def test_a_yielding_job_steps_aside_when_someone_else_is_queued(self):
        self.put("ps.txt", "\n".join([
            LOCKF_LINE.format(who="mac-follow"),
            LOCKF_LINE.format(who="carol"),
            "/bin/sh -c ... lockf -k -s -t heavy.lock 这是拿着锁的那个壳自己的命令行，里面也有这几个词",
            "grep -c ^[^ ]*lockf -k -s -t ",
        ]) + "\n")
        done = self.run_heavy(*self.touch_marker(), who="mac-follow", MAC_HEAVY_YIELD=1)
        self.assertEqual(done.returncode, 75)
        self.assertFalse(os.path.exists(self.marker()))
        self.assertIn("还有 1 件在排", done.stderr)
        self.assertIn("让｜还有 1 件在排", self.journal()[0])

    def test_a_yielding_job_runs_when_nobody_else_is_queued(self):
        self.put("ps.txt", LOCKF_LINE.format(who="mac-follow") + "\n")
        done = self.run_heavy(*self.touch_marker(), who="mac-follow", MAC_HEAVY_YIELD=1)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(os.path.exists(self.marker()))

    def test_a_yielding_job_asks_again_after_it_has_waited(self):
        # 拿到锁时没人排；等负载降下来的那一阵里后面排上了一个：等完不抢在他前面。
        self.put("ps.txt", LOCKF_LINE.format(who="mac-follow") + "\n")
        self.put("ps.later.txt", "\n".join(
            [LOCKF_LINE.format(who="mac-follow"), LOCKF_LINE.format(who="bob")]) + "\n")
        self.put("loads.txt", "30.00\n3.00\n")
        done = self.run_heavy(*self.touch_marker(), who="mac-follow", MAC_HEAVY_YIELD=1)
        self.assertEqual(done.returncode, 75, done.stderr)
        self.assertFalse(os.path.exists(self.marker()))
        self.assertEqual(self.waits(), ["5"])
        self.assertIn("机器还没缓过来", done.stderr)
        self.assertIn("还有 1 件在排，这一件是会让的，这次不跑", done.stderr)
        lines = self.journal()
        self.assertEqual(len(lines), 1, lines)
        self.assertIn("让｜还有 1 件在排", lines[0])

    def test_an_ordinary_job_that_has_waited_still_runs_when_someone_queued_behind_it(self):
        self.put("ps.txt", LOCKF_LINE.format(who="alice") + "\n")
        self.put("ps.later.txt", "\n".join(
            [LOCKF_LINE.format(who="alice"), LOCKF_LINE.format(who="bob")]) + "\n")
        self.put("loads.txt", "30.00\n3.00\n")
        done = self.run_heavy(*self.touch_marker())
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(os.path.exists(self.marker()))

    def test_an_ordinary_job_does_not_step_aside(self):
        self.put("ps.txt", "\n".join([LOCKF_LINE.format(who="alice"), LOCKF_LINE.format(who="carol")]) + "\n")
        done = self.run_heavy(*self.touch_marker())
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(os.path.exists(self.marker()))

    # MARK: 原有的两道闸还在

    def test_waits_for_a_build_that_did_not_come_through_the_lock(self):
        self.put("ps.txt", "/usr/bin/xcodebuild -project CastLink.xcodeproj\n")
        done = self.run_heavy(*self.touch_marker(), MAC_HEAVY_WAIT=10)
        self.assertEqual(done.returncode, 75)
        self.assertFalse(os.path.exists(self.marker()))
        self.assertIn("别的编译或测试还没完", done.stderr)
        self.assertIn("没跑｜", self.journal()[0])

    def test_runs_at_the_lowest_priority_when_the_user_keeps_using_the_machine(self):
        self.put("idle_ns", "3000000000")
        done = self.run_heavy(*self.touch_marker(), MAC_HEAVY_POLITE=10)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(os.path.exists(self.marker()))
        self.assertEqual(self.read("nice.calls").split(), ["-n", "19"])

    # MARK: 流水

    def settled_journal(self, quiet=1.0, within=20.0):
        """流水连着 quiet 秒没再变时的样子；within 秒里一直在变就红（那只采样的没停）。"""
        deadline = time.time() + within
        last, since = self.journal(), time.time()
        while time.time() < deadline:
            time.sleep(0.1)
            now = self.journal()
            if now != last:
                last, since = now, time.time()
            elif time.time() - since >= quiet:
                return last
        self.fail("流水 %.0f 秒里一直在变：那只采样的没停" % within)

    def test_writes_a_line_while_the_job_runs_and_stops_when_it_ends(self):
        # 那件活自己等到流水里有了「在跑」才收场（最多等 20 秒）：机器挤的时候采样那只起得慢，不拿固定的几百毫秒去赌。
        journal = os.path.join(self.home, "castlink-setup", "heavy.log")
        wait_for_a_sample = (
            'n=0; until grep -q "｜在跑｜" "%s" 2> /dev/null || [ "$n" -ge 400 ]; do /bin/sleep 0.05; n=$((n + 1)); done'
            % journal)
        done = self.run_heavy("/bin/sh", "-c", wait_for_a_sample)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stderr, "")
        lines = self.settled_journal()
        running = [line for line in lines if "｜在跑｜" in line]
        self.assertGreaterEqual(len(running), 1, lines)
        self.assertIn("133.00M", running[0])
        self.assertEqual(lines[0].split("｜")[3], "起", lines)
        ended = [line for line in lines if line.split("｜")[3] == "完"]
        self.assertEqual(len(ended), 1, lines)
        # 「完」之后不再有「在跑」。
        self.assertEqual([line.split("｜")[3] for line in lines[lines.index(ended[0]):]], ["完"], lines)

    def test_the_sampler_stops_by_itself_when_its_owner_is_killed(self):
        # 拿着锁的那个壳被人按进程号杀掉时没机会收采样那只；它自己发现主人没了就停，不留在机器上接着写。
        environment = dict(os.environ, PATH=self.bin + os.pathsep + os.environ["PATH"], HOME=self.home,
                           FAKE_DIR=self.dir, **self.fixed)
        # 那件活一直跑到它的主人（拿着锁的那个壳）没了为止，最多一分钟：用例杀掉主人之后它自己收场，不留在机器上。
        outlives_nobody = 'n=0; while kill -0 $PPID 2> /dev/null && [ "$n" -lt 300 ]; do /bin/sleep 0.2; n=$((n + 1)); done'
        process = subprocess.Popen(["/bin/sh", SCRIPT, "alice", "/bin/sh", "-c", outlives_nobody], env=environment,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.time() + 30
            while time.time() < deadline and not any("｜在跑｜" in line for line in self.journal()):
                time.sleep(0.05)
            self.assertTrue(any("｜在跑｜" in line for line in self.journal()), "采样那只没起来")
            # 假的 lockf 是 exec 过去的，所以这个进程号就是拿着锁的那个壳。
            process.kill()
            process.wait(timeout=10)
            # 被杀的那一下采样那只可能正写到一半，多出一两行不算；一直写下去的话 settled_journal 会红。
            self.settled_journal()
        finally:
            if process.poll() is None:
                process.kill()

    def test_the_journal_is_trimmed_when_it_grows(self):
        os.makedirs(os.path.join(self.home, "castlink-setup"))
        with open(os.path.join(self.home, "castlink-setup", "heavy.log"), "w", encoding="utf-8") as handle:
            handle.write("".join(f"旧的第 {index} 行\n" for index in range(4500)))
        done = self.run_heavy(*self.touch_marker())
        self.assertEqual(done.returncode, 0, done.stderr)
        lines = self.journal()
        self.assertEqual(len(lines), 2002)
        self.assertEqual(lines[0], "旧的第 2500 行")

    def test_does_not_hold_the_callers_output_open_after_the_job(self):
        # 采样的那只带着调用方的输出的话，ssh 要等它那 30 秒的 sleep 完了才返回。
        environment = dict(os.environ, PATH=self.bin + os.pathsep + os.environ["PATH"], HOME=self.home,
                           FAKE_DIR=self.dir, **self.fixed)
        slow_sleep = os.path.join(self.bin, "sleep")
        with open(slow_sleep, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\nexec /bin/sleep 30\n")
        began = time.time()
        done = subprocess.run(["/bin/sh", SCRIPT, "alice", "/bin/true"], env=environment,
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertLess(time.time() - began, 12, "收场之后调用方还等着采样那只的 sleep（它要 30 秒）")


class MacHeavyUnderBash(MacHeavy):
    """同一套，拿着锁之后那一段换成 bash 的 POSIX 模式来跑——Mac 的 /bin/sh 就是它（版本比这里的旧）。"""
    shell = "/bin/bash"


if __name__ == "__main__":
    unittest.main()
