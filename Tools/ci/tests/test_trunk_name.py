"""主干叫什么，门禁这几个脚本是同一个取法：环境变量 CASTLINK_TRUNK，没给才用写在脚本里的那个名字。

有哪一个把名字写死了、不看环境变量，主干叫别的名字的那份克隆里它就是在和一条不存在的分支比（`gate.sh`
和 `affected.py` 原来就是这样）。写在脚本里的那个名字是 origin/main：克隆下来的那一份里远端的主干。

    python3 -m unittest discover -s Tools/ci/tests
"""

import os
import subprocess
import sys
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1]
DEFAULT = "origin/main"
SCRIPTS = ["gate.sh", "affected.py", "tree_checks.py", "push-when-green.sh"]


class TrunkNameTests(unittest.TestCase):
    def test_every_script_that_names_the_trunk_reads_the_environment_variable_first(self):
        for name in SCRIPTS:
            text = (CI / name).read_text(encoding="utf-8")
            self.assertIn(DEFAULT, text, f"{name}：前提——它自己带着默认的名字")
            taking = [line for line in text.splitlines() if DEFAULT in line and not line.lstrip().startswith(("#", '"""'))]
            code = [line for line in taking if "CASTLINK_TRUNK" not in line and "默认" not in line]
            self.assertEqual(code, [], f"{name}：这几行直接用了写死的名字，没先看 CASTLINK_TRUNK")

    def test_affected_compares_against_the_trunk_named_in_the_environment(self):
        # 给了个空的也当没给：两个 shell 脚本的 `${CASTLINK_TRUNK:-…}` 就是这样，Python 这两个原来会拿到空串。
        for named, expected in [("my-main", "my-main"), (None, DEFAULT), ("", DEFAULT)]:
            env = {key: value for key, value in os.environ.items() if key != "CASTLINK_TRUNK"}
            if named is not None:
                env["CASTLINK_TRUNK"] = named
            done = subprocess.run(
                [sys.executable, str(CI / "affected.py"), "--help"], env=env, capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertIn(f"默认主干 {expected}", done.stdout)

    def test_the_gate_takes_its_base_from_the_same_place(self):
        gate = (CI / "gate.sh").read_text(encoding="utf-8")
        # `:-`：没给和给了个空的都用默认的名字。
        self.assertIn('base="${CASTLINK_TRUNK:-' + DEFAULT + '}"', gate)
        self.assertIn("trunk=${CASTLINK_TRUNK:-" + DEFAULT + "}", (CI / "push-when-green.sh").read_text(encoding="utf-8"))
        # `--base` 给了就听 `--base` 的；算受影响的测试包、看脚本动没动，用的都是这一个 base。
        self.assertIn('python3 Tools/ci/affected.py --base "$base"', gate)


if __name__ == "__main__":
    unittest.main()
