"""Tools/xcode/install-ticket.sh 的用例：装机把正在跑的 App 结束掉之后，给重开 App 的门开一张只管这一次的票。

拿 test_device_launch.py 里那个假的 xcrun 顶在前面（`devicectl device copy from …` 把准备好的记录拷过去）。
最后一组把票交给真的门（device-launch.sh），看整条路：装机前后是同一个进程写的那一份 → 门放行；装完有人点开过
App → 没有票，或者票对不上，门照旧不动。
跑法：python3 -B -m unittest discover -s Tools/xcode/tests
"""

import hashlib
import os
import shutil
import stat
import subprocess
import tempfile
import unittest

from test_device_launch import DOOR, FAKE_XCRUN, note

HERE = os.path.dirname(os.path.abspath(__file__))
TICKET = os.path.normpath(os.path.join(HERE, "..", "install-ticket.sh"))


@unittest.skipUnless(shutil.which("bash") and os.path.exists("/usr/bin/python3"), "要有 bash 和 /usr/bin/python3")
class InstallTicketTests(unittest.TestCase):
    def setUp(self):
        self.fake = tempfile.mkdtemp(prefix="castlink-fake-xcrun-")
        self.addCleanup(shutil.rmtree, self.fake, True)
        xcrun = os.path.join(self.fake, "xcrun")
        with open(xcrun, "w", encoding="utf-8") as handle:
            handle.write(FAKE_XCRUN)
        os.chmod(xcrun, os.stat(xcrun).st_mode | stat.S_IXUSR)
        self.kept = os.path.join(self.fake, "first-line")
        self.pulled = os.path.join(self.fake, "pulled-before-install.jsonl")

    def on_the_phone(self, *lines):
        """手机上此刻的记录。"""
        with open(os.path.join(self.fake, "record.jsonl"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")

    def run_script(self, script, *arguments, **environment):
        env = dict(os.environ, PATH=self.fake + os.pathsep + os.environ["PATH"], FAKE_DIR=self.fake)
        env.update(environment)
        done = subprocess.run(["bash", script, *arguments], env=env, capture_output=True, text=True, timeout=60)
        return done.returncode, done.stdout.strip(), done.stderr.strip()

    def before(self):
        """装机脚本在装之前取到的那一份，就是手机上此刻的记录。"""
        shutil.copyfile(os.path.join(self.fake, "record.jsonl"), self.pulled)
        code, said, _ = self.run_script(TICKET, "before", self.pulled, self.kept)
        self.assertEqual((code, said), (0, ""))

    def after(self, **environment):
        return self.run_script(TICKET, "after", "DEVICE-1", "org.example.CastLink", self.kept, **environment)

    def digest_on_the_phone(self):
        with open(os.path.join(self.fake, "record.jsonl"), "rb") as handle:
            return hashlib.sha256(handle.read()).hexdigest()

    def launched(self):
        try:
            with open(os.path.join(self.fake, "launched"), encoding="utf-8") as handle:
                return handle.read().splitlines()
        except OSError:
            return []

    # 一个正在后台投着的进程：头一行是它启动时记的，之后是开投和进度。
    def casting(self, started_ago=600):
        return [
            note("device.thermal", started_ago + 1, state="nominal"),
            note("cast.start", started_ago, n="1", by="auto"),
            note("easyconn.progress", 90, afterMs="510000"),
        ]

    def test_the_same_process_before_and_after_gets_a_ticket_for_the_record_as_it_is_now(self):
        self.on_the_phone(*self.casting())
        self.before()
        code, ticket, why = self.after()
        self.assertEqual(code, 0, why)
        self.assertEqual(ticket, self.digest_on_the_phone())
        self.assertEqual(len(ticket), 64)

    def test_lines_the_process_wrote_between_the_look_and_the_install_are_part_of_the_ticket(self):
        # 装机前看了一眼之后、被装机结束之前，它又记了一笔：还是那个进程（头一行没变），票照给，算的是现在这一份。
        lines = self.casting()
        self.on_the_phone(*lines)
        self.before()
        self.on_the_phone(*lines, note("easyconn.progress", 5, afterMs="600000"))
        code, ticket, _ = self.after()
        self.assertEqual(code, 0)
        self.assertEqual(ticket, self.digest_on_the_phone())

    def test_an_app_opened_after_the_install_gets_no_ticket(self):
        # 装完到取之间用户自己点开了 App：它另起了一份记录，头一行是这一次启动的。
        self.on_the_phone(*self.casting())
        self.before()
        self.on_the_phone(note("device.thermal", 2, state="nominal"), note("cast.start", 1, n="1", by="auto"))
        code, ticket, why = self.after()
        self.assertEqual((code, ticket), (1, ""))
        self.assertIn("不是装机前那一份", why)

    def test_a_record_that_cannot_be_read_after_the_install_gets_no_ticket(self):
        self.on_the_phone(*self.casting())
        self.before()
        # 新进程刚把旧的那一份挪走、新的一份还是空的。
        open(os.path.join(self.fake, "record.jsonl"), "w").close()
        code, ticket, why = self.after()
        self.assertEqual((code, ticket), (1, ""))
        self.assertIn("读不到", why)
        # 拷到一半断了，留下半份（头一行还在）：命令没成，不给票。
        self.on_the_phone(*self.casting())
        open(os.path.join(self.fake, "copy-breaks-off"), "w").close()
        code, ticket, why = self.after()
        self.assertEqual((code, ticket), (1, ""))
        self.assertIn("读不到", why)
        os.remove(os.path.join(self.fake, "copy-breaks-off"))
        # 取记录的命令卡住：到时限撤掉，不给票。
        self.on_the_phone(*self.casting())
        open(os.path.join(self.fake, "copy-hangs"), "w").close()
        code, ticket, _ = self.after(CASTLINK_LAUNCH_TIMEOUT="1")
        self.assertEqual((code, ticket), (1, ""))

    def test_nothing_recorded_before_the_install_means_no_ticket(self):
        # 装机前没取到记录（没装过、取不到）：存下来的是空的，装完不管手机上有什么都不给票。
        code, _, _ = self.run_script(TICKET, "before", os.path.join(self.fake, "missing.jsonl"), self.kept)
        self.assertEqual(code, 0)
        self.assertEqual(os.path.getsize(self.kept), 0)
        self.on_the_phone(*self.casting())
        code, ticket, why = self.after()
        self.assertEqual((code, ticket), (1, ""))
        self.assertIn("装机前没有记录", why)
        # 装机前那一份头一行是空的（坏了）：也不给。
        with open(self.pulled, "w", encoding="utf-8") as handle:
            handle.write("\n" + "\n".join(self.casting()) + "\n")
        self.run_script(TICKET, "before", self.pulled, self.kept)
        shutil.copyfile(self.pulled, os.path.join(self.fake, "record.jsonl"))
        self.assertEqual(self.after()[:2], (1, ""))

    def test_how_it_is_called_wrong(self):
        for arguments in ([], ["before", "one"], ["after", "DEVICE-1", "bundle"], ["later", "a", "b"]):
            code, said, _ = self.run_script(TICKET, *arguments)
            self.assertEqual(code, 2, arguments)
            self.assertIn("install-ticket.sh after", said)

    # —— 整条路：票交给真的门 ——

    def door(self, ticket, *arguments):
        environment = {"CASTLINK_RECORD_AFTER_INSTALL": ticket} if ticket else {}
        code, said, _ = self.run_script(DOOR, "DEVICE-1", "org.example.CastLink", "first", *arguments, **environment)
        return code, said

    def test_the_door_opens_once_for_the_cast_the_install_cut_off(self):
        self.on_the_phone(*self.casting())
        self.assertEqual(self.door(None)[0], 4)
        self.before()
        ticket = self.after()[1]
        code, said = self.door(ticket, "-CastLinkAutoCast", "easyconn.reverse")
        self.assertEqual(code, 0, said)
        self.assertIn("被装机结束了", said)
        self.assertEqual(len(self.launched()), 1)
        # 那一次启动之后记录换了一份，还在投着：同一张票再也开不了门。
        self.on_the_phone(note("device.thermal", 200, state="nominal"), note("cast.start", 199, n="1", by="user"))
        self.assertEqual(self.door(ticket)[0], 4)
        self.assertEqual(len(self.launched()), 1)

    def test_an_app_opened_after_the_ticket_was_issued_keeps_the_door_shut(self):
        # 票给出去之后、门来看之前，用户点开了 App 并投上了一种不怎么记进度的接收端：记录不是那一份了。
        self.on_the_phone(*self.casting())
        self.before()
        ticket = self.after()[1]
        self.on_the_phone(note("device.thermal", 200, state="nominal"), note("cast.start", 199, n="1", by="user"))
        code, said = self.door(ticket)
        self.assertEqual(code, 4)
        self.assertIn("正在投", said)
        self.assertEqual(self.launched(), [])


if __name__ == "__main__":
    unittest.main()
