"""phone_in_use.py 的用例：脚本重开手机上的 App 之前，从记录里认「有人在用」。

样本的形状：脚本自动点的一遍结束之后，人自己点了四遍，最后一遍还在投。
跑法：python3 -B -m unittest discover -s Tools/xcode/tests
"""

import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import phone_in_use  # noqa: E402

NOW = datetime(2027, 1, 15, 8, 0, 51, tzinfo=timezone.utc)


def note(topic, seconds_ago, **fields):
    moment = NOW - timedelta(seconds=seconds_ago)
    return json.dumps(
        {
            "kind": "note",
            "note": {"fields": [{"name": key, "value": value} for key, value in fields.items()], "topic": topic},
            "process": "app",
            "time": moment.strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (moment.microsecond // 1000),
        }
    )


def automatic_pass(started_ago, ended_ago=None):
    lines = [
        note("debug.autocast", started_ago + 1, sink="browser.receiver", state="waiting"),
        note("debug.autocast", started_ago, sink="browser.receiver", state="starting"),
        note("cast.start", started_ago, n="1", by="user"),
    ]
    if ended_ago is not None:
        lines.append(note("debug.autocast", ended_ago, sink="browser.receiver", state="stopping"))
        lines.append(note("cast.end", ended_ago, n="1", cause="stoppedInApp"))
    return lines


def by_hand(started_ago, ended_ago=None):
    lines = [note("cast.start", started_ago, n="2", by="user")]
    if ended_ago is not None:
        lines.append(note("cast.end", ended_ago, n="2", cause="stoppedInApp"))
    return lines


class PhoneInUseTests(unittest.TestCase):
    def verdict(self, mode, lines, quiet=60):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False, encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
        self.addCleanup(os.remove, handle.name)
        return phone_in_use.judge(mode, phone_in_use.read(handle.name), NOW, quiet)

    def test_a_pass_the_script_started_and_ended_may_be_followed_by_the_next(self):
        allowed, _ = self.verdict("mine", automatic_pass(150, 138))
        self.assertTrue(allowed)

    def test_the_scripts_own_pass_still_casting_does_not_count_as_someone_using_the_phone(self):
        # 准备遍带着编造的网络名，到下一遍启动时还没结束：那是脚本自己的。
        allowed, _ = self.verdict("mine", automatic_pass(50))
        self.assertTrue(allowed)

    def test_a_cast_started_by_hand_after_the_scripts_pass_stops_the_script(self):
        # 自动的那一遍结束之后，用户自己点的那一遍一直在投，这时脚本来重开。
        lines = automatic_pass(147, 135) + by_hand(121, 120) + by_hand(119, 117) + by_hand(116, 115) + by_hand(106)
        allowed, why = self.verdict("mine", lines)
        self.assertFalse(allowed)
        self.assertIn("有 4 遍投屏是人点的", why)

    def test_a_cast_started_and_stopped_by_hand_still_stops_the_script(self):
        allowed, _ = self.verdict("mine", automatic_pass(147, 135) + by_hand(121, 120))
        self.assertFalse(allowed)

    def test_an_automatic_cast_that_never_started_does_not_excuse_one_started_by_hand(self):
        # 带着自动投的参数起来、还在等（没点下去），这时人自己点了开始：算人点的。
        # 自动投随后看到「已经在投了」，记的是 already_casting，不是 starting。
        waiting = [note("debug.autocast", 30, sink="browser.receiver", state="waiting")]
        self.assertFalse(self.verdict("mine", waiting + by_hand(20))[0])
        already = [note("debug.autocast", 19, sink="browser.receiver", state="already_casting")]
        self.assertFalse(self.verdict("mine", waiting + by_hand(20) + already)[0])

    def test_a_cast_the_controller_started_for_the_remembered_receiver_is_not_a_person(self):
        # 手机记着上次的车机：脚本带自动投参数起来，控制器先自己去连（by=auto），自动投只记 already_casting。
        lines = [
            note("debug.autocast", 30, sink="easyconn.reverse", state="waiting"),
            note("cast.start", 29, n="1", by="auto"),
            note("debug.autocast", 29, sink="easyconn.reverse", state="already_casting"),
        ]
        self.assertTrue(self.verdict("mine", lines)[0])
        self.assertTrue(self.verdict("mine", lines + [note("cast.end", 10, n="1")])[0])

    def test_a_cast_the_controller_started_for_a_car_heard_over_bluetooth_is_not_a_person(self):
        # 蓝牙里听到了认得出的车机，控制器自己经蓝牙要到热点去连（by=heard）：和 by=auto 一样没有人点。
        lines = [
            note("debug.autocast", 30, sink="easyconn.reverse", state="waiting"),
            note("cast.start", 29, n="1", by="heard"),
            note("debug.autocast", 29, sink="easyconn.reverse", state="already_casting"),
        ]
        self.assertTrue(self.verdict("mine", lines)[0])

    def test_a_restart_for_a_new_picture_format_is_not_a_person(self):
        lines = automatic_pass(40) + [note("cast.end", 30, n="1"), note("cast.start", 30, n="1", by="format")]
        self.assertTrue(self.verdict("mine", lines)[0])
        # 同一个进程里再有一遍人点的，照样算。
        self.assertFalse(self.verdict("mine", lines + by_hand(5))[0])

    def test_a_cast_start_that_does_not_say_who_started_it_counts_as_a_person(self):
        lines = automatic_pass(147, 135) + [note("cast.start", 20, n="2")]
        self.assertFalse(self.verdict("mine", lines)[0])

    def test_a_process_the_script_did_not_start_is_judged_like_the_first_launch(self):
        # 上一遍结束之后用户划掉 App 自己重开了（不带自动投参数）：进程里没有 debug.autocast。
        just_opened = [note("link.local", 8, state="present")]
        allowed, why = self.verdict("mine", just_opened)
        self.assertFalse(allowed)
        self.assertIn("不是脚本", why)
        self.assertFalse(self.verdict("mine", just_opened + [note("cast.start", 5, n="1", by="user")])[0])
        self.assertFalse(self.verdict("mine", [note("cast.start", 600, n="1", by="user")])[0])
        # 没人动它满了安静的秒数，才当它是闲着的（比如上一轮收尾时脚本自己不带参数重开的那个进程）。
        self.assertTrue(self.verdict("mine", [note("link.local", 80, state="present")])[0])

    def test_the_first_launch_of_a_run_leaves_a_cast_in_progress_alone(self):
        allowed, why = self.verdict("first", by_hand(600))
        self.assertFalse(allowed)
        self.assertIn("正在投", why)

    def test_the_first_launch_of_a_run_waits_for_the_phone_to_be_quiet(self):
        recent = by_hand(600, 500) + [note("link.local", 10, state="present")]
        self.assertFalse(self.verdict("first", recent)[0])
        self.assertTrue(self.verdict("first", recent, quiet=5)[0])

    def test_the_first_launch_of_a_run_goes_ahead_when_nothing_is_casting_and_the_phone_is_quiet(self):
        allowed, _ = self.verdict("first", by_hand(600, 500))
        self.assertTrue(allowed)

    def test_the_first_launch_does_not_treat_a_cast_the_script_left_running_as_free(self):
        # 上一轮的脚本没收好场、自动点的那一遍还在投：头一次启动一样不动它，先弄清是谁的。
        self.assertFalse(self.verdict("first", automatic_pass(600))[0])

    # 装机会结束正在跑的 App，可它来不及记收场（换版时撞上过）。记录和装机刚完成时取到的一字不差
    # → 写它的进程没了：没收场的、人点过的都不再拦；「够不够安静」照旧拦。
    def ended_by_install(self, mode, lines, quiet=60):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False, encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
        self.addCleanup(os.remove, handle.name)
        return phone_in_use.judge(mode, phone_in_use.read(handle.name), NOW, quiet, ended_by_install=True)

    def test_a_cast_cut_off_by_an_install_no_longer_counts_as_casting(self):
        # 用户自己打开、自动连上、一直在后台投着，装机把它结束了：平常两种问法都不许。
        cut_off = [note("cast.start", 600, n="1", by="auto"), note("easyconn.progress", 90, afterMs="510000")]
        self.assertFalse(self.verdict("first", cut_off)[0])
        self.assertFalse(self.verdict("mine", cut_off)[0])
        allowed, why = self.ended_by_install("first", cut_off)
        self.assertTrue(allowed, why)
        self.assertIn("被装机结束了", why)
        self.assertIn("1 遍没收场", why)

    def test_a_pass_that_hung_and_was_replaced_by_an_install_does_not_block_the_next(self):
        # 新版试投到一半挂住、人又点过一遍，然后装回了旧版：脚本要能接着起旧版试投（装机之后的头一次是 first）。
        hung = automatic_pass(300) + by_hand(200)
        self.assertFalse(self.verdict("first", hung)[0])
        self.assertTrue(self.ended_by_install("first", hung)[0])

    def test_the_install_only_opens_the_first_launch_after_it(self):
        # 口子只开给装机之后的头一次启动：mine（这一轮里后面的启动）照平常的规矩。
        hung = automatic_pass(300) + by_hand(200)
        self.assertFalse(self.ended_by_install("mine", hung)[0])
        cut_off = [note("cast.start", 600, n="1", by="auto"), note("easyconn.progress", 90, afterMs="510000")]
        self.assertFalse(self.ended_by_install("mine", cut_off)[0])

    def test_after_an_install_the_phone_still_has_to_be_quiet(self):
        # 装完到取那一份记录之间有人开过 App 的话，记录会接着长；这里只管「最后一笔离现在够不够久」这一道还在。
        fresh = [note("cast.start", 40, n="1", by="auto"), note("easyconn.progress", 10, afterMs="30000")]
        allowed, why = self.ended_by_install("first", fresh)
        self.assertFalse(allowed)
        self.assertIn("再等等", why)
        self.assertTrue(self.ended_by_install("first", fresh, quiet=5)[0])
        # 记录里一个带时刻的都没有（坏了、截断了）：平常算安静，靠装机放行时不算。
        self.assertTrue(self.verdict("first", ["not json"])[0])
        allowed, why = self.ended_by_install("first", ["not json"])
        self.assertFalse(allowed)
        self.assertIn("没有带时刻", why)

    def test_the_install_only_counts_when_the_record_is_byte_for_byte_the_same(self):
        # 从命令行进去用的是真的现在：这里的时刻照真的现在往前造（别的用例照固定的 NOW）。
        def lately(topic, seconds_ago, **fields):
            moment = datetime.now(timezone.utc) - timedelta(seconds=seconds_ago)
            row = json.loads(note(topic, 0, **fields))
            row["time"] = moment.strftime("%Y-%m-%dT%H:%M:%S.000Z")
            return json.dumps(row)

        cut_off = [lately("cast.start", 600, n="1", by="auto"), lately("easyconn.progress", 90, afterMs="510000")]
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False, encoding="utf-8") as handle:
            handle.write("\n".join(cut_off) + "\n")
        self.addCleanup(os.remove, handle.name)
        same = phone_in_use.digest(handle.name)
        with redirect_stdout(io.StringIO()) as printed:
            self.assertEqual(phone_in_use.main(["phone_in_use.py", "first", handle.name]), 4)
            self.assertEqual(
                phone_in_use.main(["phone_in_use.py", "first", handle.name, "--unchanged-since-install", same]), 0)
            self.assertEqual(
                phone_in_use.main(["phone_in_use.py", "--unchanged-since-install", same.upper(), "first", handle.name, "60"]), 0)
            self.assertEqual(
                phone_in_use.main(["phone_in_use.py", "mine", handle.name, "--unchanged-since-install", same]), 4)
            # 之后有人写过一笔（哪怕一个字节）、给的不是这一份的、给的不像：都照平常的规矩。
            with open(handle.name, "a", encoding="utf-8") as more:
                more.write(lately("link.local", 80, state="present") + "\n")
            self.assertEqual(
                phone_in_use.main(["phone_in_use.py", "first", handle.name, "--unchanged-since-install", same]), 4)
            self.assertEqual(
                phone_in_use.main(["phone_in_use.py", "first", handle.name, "--unchanged-since-install", "0" * 64]), 4)
            self.assertEqual(
                phone_in_use.main(["phone_in_use.py", "first", handle.name, "--unchanged-since-install", "abc"]), 4)
            self.assertEqual(
                phone_in_use.main(["phone_in_use.py", "first", handle.name, "--unchanged-since-install"]), 2)
        self.assertEqual(len(printed.getvalue().strip().splitlines()), 8)

    def test_lines_that_are_not_records_are_skipped(self):
        lines = ["", "not json", "[1, 2]", json.dumps({"kind": "launched", "time": "bad"})] + automatic_pass(150, 138)
        self.assertTrue(self.verdict("mine", lines)[0])

    def test_a_process_with_no_timed_records_is_quiet(self):
        allowed, _ = self.verdict("first", ["not json"])
        self.assertTrue(allowed)

    def test_exit_codes(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False, encoding="utf-8") as handle:
            handle.write("\n".join(by_hand(600)) + "\n")
        self.addCleanup(os.remove, handle.name)
        with redirect_stdout(io.StringIO()) as printed:
            self.assertEqual(phone_in_use.main(["phone_in_use.py", "mine", handle.name]), 4)
            self.assertEqual(phone_in_use.main(["phone_in_use.py", "first", handle.name]), 4)
            self.assertEqual(phone_in_use.main(["phone_in_use.py", "first", handle.name + ".missing"]), 2)
            self.assertEqual(phone_in_use.main(["phone_in_use.py", "other", handle.name]), 2)
            self.assertEqual(phone_in_use.main(["phone_in_use.py", "first", handle.name, "soon"]), 2)
        self.assertEqual(len(printed.getvalue().strip().splitlines()), 5)

    def test_the_records_it_counts_are_still_written_that_way_in_the_sources(self):
        # 它认的是记录的主题和「自动点的」那一条的写法：源码里改了，它不会报错，只会把自动点的也当成人点的
        # （或者一遍都数不到）。
        here = os.path.dirname(os.path.abspath(__file__))
        root = os.path.normpath(os.path.join(here, "..", "..", ".."))
        if not os.path.isdir(os.path.join(root, "Sources")):
            self.skipTest("不在仓库里跑（只拷了工具），没有源码可对")
        written = []
        for top in ("Sources", "App"):
            for folder, _, names in os.walk(os.path.join(root, top)):
                for name in names:
                    if name.endswith(".swift"):
                        with open(os.path.join(folder, name), encoding="utf-8", errors="replace") as handle:
                            written.append(handle.read())
        written = "\n".join(written)
        for wording in (
            '"cast.start"',
            '"cast.end"',
            '"by": startedBy',
            'automatic ? (becauseHeard ? "heard" : "auto") : "user"',
            'startedBy: "format"',
            'note("debug.autocast", ["sink": sink, "state": "waiting"])',
            'note("debug.autocast", ["sink": sink, "state": "starting"])',
            'note("debug.autocast", ["sink": sink, "state": "already_casting"])',
        ):
            self.assertIn(wording, written, "源码里已经不这么写了，phone_in_use.py 要跟着改：%s" % wording)


if __name__ == "__main__":
    unittest.main()
