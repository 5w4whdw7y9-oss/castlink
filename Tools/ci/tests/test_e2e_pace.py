"""Tools/browser-e2e/pace.mjs：把录下来的码流照当时每一帧到的时刻喂给预览程序的那个小工具。

它自己带着自测（Annex-B 怎么切成 NAL、NAL 怎么归成帧、一帧写出去是哪些字节、几遍连着放的时刻表），
这里让门禁每一遍都跑到它；再核一条：参数给得不对的时候它说用法、退出码 2，不往标准输出写任何字节
（标准输出是接给预览程序当码流读的）。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import shutil
import subprocess
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PACE = os.path.normpath(os.path.join(HERE, "..", "..", "browser-e2e", "pace.mjs"))


class PaceTests(unittest.TestCase):
    def run_pace(self, *arguments):
        node = shutil.which("node")
        self.assertIsNotNone(node, "这台机器上没有 node：真 Chrome 的端到端验证跑不了，这一段也核不了")
        return subprocess.run([node, PACE, *arguments], capture_output=True, timeout=60)

    def test_its_own_self_test_passes(self):
        done = self.run_pace("--self-test")
        self.assertEqual(done.returncode, 0, (done.stdout + done.stderr).decode("utf-8", "replace"))
        self.assertIn("pace 自测：过", done.stdout.decode("utf-8"))

    def test_wrong_arguments_say_the_usage_and_write_no_stream(self):
        for arguments in ([], ["只有一个文件.h264"], ["a.h264", "b.jsonl", "多出来的"]):
            done = self.run_pace(*arguments)
            self.assertEqual(done.returncode, 2, arguments)
            self.assertEqual(done.stdout, b"", "标准输出是当码流读的，说用法不能写在上面")
            self.assertIn("用法", done.stderr.decode("utf-8"))


if __name__ == "__main__":
    unittest.main()
