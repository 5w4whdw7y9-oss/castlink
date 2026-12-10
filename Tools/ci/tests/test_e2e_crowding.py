"""Tools/browser-e2e/crowding.mjs：真 Chrome 端到端里量「这几秒机器有多挤」的那一段。

它自己带着自测（读 /proc 的那几样怎么解、别人占几成怎么算、多挤算挤），这里让门禁每一遍都跑到它，
并且核一条：看帧率的用例没过而机器正挤着的时候，端到端脚本报的是「没法判」、退出码不是 0 也不是 1。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import re
import shutil
import subprocess
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
E2E = os.path.normpath(os.path.join(HERE, "..", "..", "browser-e2e"))


class CrowdingTests(unittest.TestCase):
    def test_its_own_self_test_passes(self):
        node = shutil.which("node")
        self.assertIsNotNone(node, "这台机器上没有 node：真 Chrome 的端到端验证跑不了，这一段也核不了")
        done = subprocess.run(
            [node, os.path.join(E2E, "crowding.mjs"), "--self-test"], capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("crowding 自测：过", done.stdout)

    def test_the_runner_keeps_too_crowded_apart_from_failed_and_from_passed(self):
        with open(os.path.join(E2E, "run.mjs"), encoding="utf-8") as script:
            source = script.read()
        # 「没法判」单算一种结果，不混进失败，也不混进通过。
        self.assertIn("results.push([name, 'BUSY'])", source)
        # 退出码三种：有失败 1；没有失败、有没法判的 3；都过 0。
        self.assertRegex(source, r"process\.exit\(count\('FAIL'\) \? 1 : busy\.length \? 3 : 0\)")
        # 只有看快慢的那几条检查才会变成「没法判」；别的检查照常是失败。
        timed = re.findall(r"\btimed\((.+?), `", source)
        self.assertEqual(len(timed), 6, timed)
        for condition in timed:
            self.assertRegex(condition, r"Rate|slowSeconds|Lag|maxQueue|fit", condition)


if __name__ == "__main__":
    unittest.main()
