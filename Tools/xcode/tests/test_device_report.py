"""device-report.py：记录里的时刻是世界时，打出来的是跑脚本的这台机器的时区，并且写明是哪个时区。

原来时区写死成东八区：换一个时区的机器读同一份记录，打出来的时刻和那里的钟对不上，输出里也看不出差了几个小时。
时区用环境变量 TZ 给（POSIX 的写法，不靠系统里的时区资料）：UTC0、CST-8（东八区）、EST5（西五区）。
跑法：python3 -B -m unittest discover -s Tools/xcode/tests
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "device-report.py")


def note(stamp, topic, **fields):
    return json.dumps(
        {
            "kind": "note",
            "note": {"fields": [{"name": key, "value": value} for key, value in fields.items()], "topic": topic},
            "process": "app",
            "time": stamp,
        }
    )


class DeviceReportClockTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.directory = self.scratch.name

    def write(self, *lines):
        with open(os.path.join(self.directory, "app.jsonl"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")

    def report(self, zone):
        environment = dict(os.environ, TZ=zone)
        done = subprocess.run(
            [sys.executable, SCRIPT, self.directory], env=environment, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return done.stdout.splitlines()

    def test_the_times_follow_the_zone_of_the_machine_and_the_report_says_which(self):
        self.write(
            note("2027-01-15T04:18:39.162Z", "cast.start", n="1", by="user"),
            note("2027-01-15T04:18:43.218Z", "cast.end", n="1", cause="failed"),
        )
        for zone, said, started, ended in (
            ("UTC0", "UTC+00:00", "04:18:39.162", "04:18:43.218"),
            ("CST-8", "UTC+08:00", "12:18:39.162", "12:18:43.218"),
            ("EST5", "UTC-05:00", "23:18:39.162", "23:18:43.218"),
        ):
            with self.subTest(zone=zone):
                lines = self.report(zone)
                self.assertEqual(lines[0], "== 时间线（app.jsonl，2 条；时刻是本机时区 %s）==" % said)
                self.assertEqual(lines[1], started + "  cast.start n=1 by=user")
                self.assertEqual(lines[2], ended + "  cast.end n=1 cause=failed")
                self.assertIn("结束：" + ended + "  cast.end n=1 cause=failed", lines)

    def test_half_hour_zones_are_written_with_their_minutes(self):
        self.write(note("2027-01-15T04:18:39.162Z", "cast.start", n="1", by="user"))
        lines = self.report("IST-5:30")
        self.assertEqual(lines[0], "== 时间线（app.jsonl，1 条；时刻是本机时区 UTC+05:30）==")
        self.assertEqual(lines[1], "09:48:39.162  cast.start n=1 by=user")

    def test_the_offsets_between_steps_do_not_depend_on_the_zone(self):
        self.write(
            note("2027-01-15T04:18:39.000Z", "cast.start", n="1", by="user"),
            note("2027-01-15T04:18:40.250Z", "cast.picture.first", n="1"),
        )
        for zone in ("UTC0", "CST-8", "EST5"):
            with self.subTest(zone=zone):
                self.assertIn("  ✓  第一帧画面（cast.picture.first）  +1.250 秒", self.report(zone))

    def test_a_record_without_a_readable_time_does_not_name_a_zone(self):
        self.write(json.dumps({"kind": "launched", "process": "app", "time": "不是时刻"}))
        lines = self.report("CST-8")
        self.assertEqual(lines[0], "== 时间线（app.jsonl，1 条）==")
        self.assertTrue(lines[1].startswith("不是时刻  [launched]"), lines[1])


if __name__ == "__main__":
    unittest.main()
