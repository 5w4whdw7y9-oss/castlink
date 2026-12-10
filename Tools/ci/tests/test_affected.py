"""Tools/ci/affected.py：按改动的文件算受影响的测试包。

算法本身的核对写在脚本里（`--self-test`，拿一份造出来的包描述走）；这里把它接进门禁每遍都跑的这一组，
另外看两样脚本自己核不到的：仓库里那张「扫目录的用例」的表（Tools/ci/source-readers.txt）写得对不对，
表读不到、写坏了的时候脚本停不停。

    python3 -m unittest discover -s Tools/ci/tests
"""

import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1]
ROOT = CI.parents[1]
SPEC = importlib.util.spec_from_file_location("affected", CI / "affected.py")
affected = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(affected)

LISTING = re.compile(r"\b(enumerator|contentsOfDirectory|subpathsOfDirectory|subpaths)\s*\(")


def target(name, kind, path, dependencies=(), sources=()):
    return {"name": name, "type": kind, "path": path, "target_dependencies": list(dependencies), "sources": list(sources)}


PACKAGE = {
    "targets": [
        target("Core", "library", "Sources/Core"),
        target("Sink", "library", "Sources/Sinks/Sink", ["Core"]),
        target("CoreTests", "test", "Tests/CoreTests", ["Core"], ["A.swift"]),
        target("SinkTests", "test", "Tests/SinkTests", ["Sink"], ["B.swift"]),
    ]
}


class SelfTestIsPartOfTheGate(unittest.TestCase):
    def test_the_algorithm_checks_itself_and_all_of_it_passes(self):
        done = subprocess.run([sys.executable, str(CI / "affected.py"), "--self-test"], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertRegex(done.stdout, r"自检：\d+ 过 / 0 败")


class TableOfDirectoryReaders(unittest.TestCase):
    """仓库里那张表：写的测试包、目录都在；写了的测试包里确实有列目录的用例。"""

    def setUp(self):
        self.rows = affected.declared_readers(str(ROOT))

    def test_the_table_is_there_and_has_rows(self):
        # 表读不到的话 setUp 里就停下了（declared_readers 说原因）。
        self.assertGreater(len(self.rows), 0, "Tools/ci/source-readers.txt 里一行登记都没有")

    def test_every_row_names_a_test_bundle_and_a_directory_that_exist(self):
        for bundle, directory in self.rows:
            self.assertTrue((ROOT / "Tests" / bundle).is_dir(), f"{bundle}：Tests/ 下没有这个测试包")
            self.assertTrue((ROOT / directory).is_dir(), f"{bundle} 那一行的目录 {directory} 不在")

    def test_every_bundle_in_the_table_really_lists_a_directory_somewhere(self):
        # 表里留着一行、那个包里却没有一处列目录的调用了：这一行多半是那条用例删掉之后忘了去的。
        for bundle in sorted({bundle for bundle, _ in self.rows}):
            listing = False
            for source in sorted((ROOT / "Tests" / bundle).rglob("*.swift")):
                if LISTING.search(affected.code_only(source.read_text(encoding="utf-8", errors="replace"))):
                    listing = True
                    break
            self.assertTrue(listing, f"{bundle} 登记了扫目录，可是它的用例里没有列目录的调用")


class TableGoneWrong(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = self.directory.name
        for folder, name in (("Tests/CoreTests", "A.swift"), ("Tests/SinkTests", "B.swift")):
            os.makedirs(os.path.join(self.root, folder))
            Path(self.root, folder, name).write_text("let x = 1\n", encoding="utf-8")
        os.makedirs(os.path.join(self.root, "Tools/ci"))

    def table(self, text):
        Path(self.root, affected.READERS).write_text(text, encoding="utf-8")

    def bundles(self, *files):
        return affected.affected(list(files), PACKAGE, self.root)[0]

    def stops_saying(self, *files):
        with self.assertRaises(SystemExit) as stopped:
            self.bundles(*files)
        return str(stopped.exception.code)

    def test_a_table_with_no_rows_adds_nothing(self):
        self.table("# 只有说明，一行登记都没有\n\n")
        self.assertEqual(self.bundles("Sources/Sinks/Sink/S.swift"), ["SinkTests"])

    def test_without_the_table_it_stops_instead_of_counting_no_rows(self):
        # 表是仓库里的文件：不在了就是坏了。当成「没有登记」的话，扫目录的那些测试包就悄悄不跑了。
        said = self.stops_saying("Sources/Sinks/Sink/S.swift")
        self.assertIn("读不到 " + affected.READERS, said)

    def test_a_table_that_cannot_be_opened_stops_too(self):
        os.makedirs(os.path.join(self.root, affected.READERS))  # 同一个名字的目录：在，可是读不了
        self.assertIn("读不到 " + affected.READERS, self.stops_saying("Sources/Sinks/Sink/S.swift"))

    def test_a_table_that_is_not_text_stops_too(self):
        Path(self.root, affected.READERS).write_bytes(b"CoreTests\tSources/Sinks\t\xff\xfe\n")
        self.assertIn("读不到 " + affected.READERS, self.stops_saying("Sources/Sinks/Sink/S.swift"))

    def test_it_stops_whatever_changed_this_time(self):
        # 停不停不看这一回改了什么：改的是别处、什么都没改、改的是 Package.swift（反正全部要跑），一样停。
        for files in (("docs/x.md",), (), ("Package.swift",)):
            self.assertIn("读不到", self.stops_saying(*files), files)

    def test_a_bad_row_stops_even_when_everything_runs_anyway(self):
        self.table("CoreTest\tSources/Sinks\t包名少了一个字母\n")
        self.assertIn("不存在", self.stops_saying("Package.swift"))

    def test_a_row_adds_its_bundle_for_changes_under_its_directory_only(self):
        self.table("# 说明\nCoreTests\tSources/Sinks\t扫接收端\n")
        self.assertEqual(self.bundles("Sources/Sinks/Sink/S.swift"), ["CoreTests", "SinkTests"])
        self.assertEqual(self.bundles("Sources/SinksOther/S.swift"), [])

    def test_a_row_naming_a_bundle_that_does_not_exist_stops_instead_of_being_skipped(self):
        self.table("CoreTest\tSources/Sinks\t包名少了一个字母\n")
        with self.assertRaises(SystemExit) as stopped:
            self.bundles("Sources/Sinks/Sink/S.swift")
        self.assertIn("CoreTest", str(stopped.exception.code))
        self.assertIn("不存在", str(stopped.exception.code))

    def test_a_row_that_cannot_be_read_stops_too(self):
        self.table("CoreTests Sources/Sinks 用空格隔开的\n")
        with self.assertRaises(SystemExit) as stopped:
            self.bundles("Sources/Sinks/Sink/S.swift")
        self.assertIn("读不懂", str(stopped.exception.code))


class ScratchRepository(unittest.TestCase):
    """一个临时的 git 仓库，changed_files 在里面问 git。自己不带用例。"""

    COMMITTED = {
        ".gitignore": ".build/\n*.log\n",
        "Package.swift": "// swift-tools-version: 6.0\n",
        "Package.resolved": "{}\n",
        "Sources/Core/A.swift": "let a = 1\n",
        "Tests/CoreTests/A.swift": "let x = 1\n",
        "App/Main.swift": "let main = 1\n",
        "Tools/pack.sh": "exit 0\n",
        "Tools/ci/source-readers.txt": "# 说明\n",
        "docs/notes.md": "说明\n",
    }

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        for name, text in self.COMMITTED.items():
            self.write(name, text)
        self.git("init", "-q", "-b", "trunk")
        self.git("add", "-A")
        self.commit("起头")
        # changed_files 在当前目录里问 git。
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.root)

    def git(self, *arguments):
        done = subprocess.run(["git", *arguments], cwd=self.root, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)

    def commit(self, message):
        self.git("-c", "user.name=test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", message)

    def write(self, name, text="改了\n"):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def seen(self, base="HEAD"):
        return affected.changed_files(base)


class EveryBundle(unittest.TestCase):
    """`--all`：不看改了什么，全部测试包的名字（全量门禁拿它要包名，逐个去问各包有几条用例）。"""

    def test_all_lists_every_test_bundle_whatever_changed(self):
        with tempfile.TemporaryDirectory() as root:
            os.makedirs(os.path.join(root, "Tools/ci"))
            Path(root, affected.READERS).write_text("# 说明\n", encoding="utf-8")
            script = (
                "import importlib.util, sys\n"
                f"spec = importlib.util.spec_from_file_location('affected', {str(CI / 'affected.py')!r})\n"
                "module = importlib.util.module_from_spec(spec)\n"
                "spec.loader.exec_module(module)\n"
                f"module.describe_package = lambda: {PACKAGE!r}\n"
                "sys.argv = ['affected.py', '--all', '--format', 'names']\n"
                "module.main()\n")
            done = subprocess.run([sys.executable, "-c", script], cwd=root, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.split(), ["CoreTests", "SinkTests"])


class UncommittedChanges(ScratchRepository):
    """没提交的改动：改了的、暂存的、新加还没跟踪的，仓库里哪儿的都看得到；被忽略的不算。

    原来只看 Sources、Tests、Package.swift：App/ 下的、脚本、文档、Package.resolved 改了没提交就先跑一遍
    增量门禁的话，读它们的用例算不进来。
    """

    def test_a_clean_tree_has_nothing_uncommitted(self):
        self.assertEqual(self.seen(), [])

    def test_a_tracked_file_changed_anywhere_in_the_repository_is_seen(self):
        for name in sorted(set(self.COMMITTED) - {".gitignore"}):
            with self.subTest(name):
                self.write(name)
                self.assertEqual(self.seen(), [name])
                self.git("checkout", "-q", "--", name)

    def test_a_new_file_is_seen_untracked_and_after_git_add(self):
        self.write("App/New.swift")
        self.assertEqual(self.seen(), ["App/New.swift"], "新加、还没跟踪")
        self.git("add", "App/New.swift")
        self.assertEqual(self.seen(), ["App/New.swift"], "git add 了、还没提交")

    def test_a_deleted_file_and_both_names_of_a_renamed_one_are_seen(self):
        os.remove(self.root / "docs/notes.md")
        self.git("mv", "Tools/pack.sh", "Tools/ship.sh")
        self.assertEqual(self.seen(), ["Tools/pack.sh", "Tools/ship.sh", "docs/notes.md"])

    def test_ignored_files_are_not_seen(self):
        self.write(".build/debug/a.o")
        self.write("run.log")
        self.assertEqual(self.seen(), [])

    def test_a_stray_untracked_file_is_listed_but_does_not_make_everything_run(self):
        self.write("notes.txt")
        self.assertEqual(self.seen(), ["notes.txt"])
        bundles, changed, untouched, everything = affected.affected(self.seen(), PACKAGE, str(self.root))
        self.assertEqual((bundles, changed, untouched, everything), ([], [], ["notes.txt"], False))

    def test_only_the_manifest_at_the_root_makes_everything_run(self):
        self.write("scratch/Package.swift")
        self.assertFalse(affected.affected(self.seen(), PACKAGE, str(self.root))[3], "别处一个同名的文件不算")
        self.write("Package.resolved")
        self.assertTrue(affected.affected(self.seen(), PACKAGE, str(self.root))[3], "根目录的 Package.resolved 没提交也算")

    def test_committed_and_uncommitted_changes_add_up(self):
        self.write("Sources/Core/A.swift", "let a = 2\n")
        self.git("add", "-A")
        self.commit("改一处")
        self.write("docs/notes.md")
        self.assertEqual(self.seen("HEAD~1"), ["Sources/Core/A.swift", "docs/notes.md"])

    def test_a_failing_git_status_stops_instead_of_meaning_nothing_is_uncommitted(self):
        real = affected.run

        def failing(arguments):
            if arguments[:2] == ["git", "status"]:
                return subprocess.CompletedProcess(arguments, 128, "", "fatal: 坏了")
            return real(arguments)

        affected.run = failing
        self.addCleanup(setattr, affected, "run", real)
        with self.assertRaises(SystemExit) as stopped:
            self.seen()
        self.assertIn("git status 失败", str(stopped.exception.code))


class NamesAsTheyAre(ScratchRepository):
    """文件名原样认；改名、挪了目录的，新旧两个名字都算。

    git 默认给带空格、非 ASCII 字符的名字加引号和转义（`"Sources/Core/\\346\\227\\266….swift"`）。照字面拿的话
    它对不上任何目标的目录：那个文件等于没改，一个包都不跑，也不出声。改名的默认只给新名字：文件挪走的那个
    目标（少了一个文件）算不到。
    """

    ODD = ("Sources/Core/My File.swift", "Sources/Core/时钟.swift")

    def test_a_committed_file_with_a_space_or_a_non_ascii_name_is_seen_as_it_is(self):
        for name in self.ODD:
            self.write(name, "let odd = 1\n")
        self.git("add", "-A")
        self.commit("两个不寻常的名字")
        self.assertEqual(self.seen("HEAD~1"), sorted(self.ODD))

    def test_so_is_an_uncommitted_one_untracked_staged_or_modified(self):
        for name in self.ODD:
            with self.subTest(name):
                self.write(name, "let odd = 1\n")
                self.assertEqual(self.seen(), [name], "新加、还没跟踪")
                self.git("add", "-A")
                self.assertEqual(self.seen(), [name], "git add 了、还没提交")
                self.commit("加上")
                self.write(name, "let odd = 2\n")
                self.assertEqual(self.seen(), [name], "已跟踪、改了没提交")
                self.git("checkout", "-q", "--", name)

    def test_such_a_file_counts_for_the_target_whose_directory_it_is_in(self):
        for name in self.ODD:
            with self.subTest(name):
                self.write(name, "let odd = 1\n")
                bundles, changed, _, _ = affected.affected(self.seen(), PACKAGE, str(self.root))
                self.assertEqual(changed, ["Core"])
                self.assertEqual(bundles, ["CoreTests", "SinkTests"])
                os.remove(self.root / name)

    def test_a_committed_rename_gives_the_old_name_too(self):
        # 文件从一个目标挪到别处：它原来所在的那个目标也改了（少了一个文件），依赖它的测试包要跑。
        self.write("Sources/Sinks/Sink/B.swift", "let a = 1\nlet b = 2\nlet c = 3\n")
        self.git("add", "-A")
        self.commit("加一个文件")
        self.git("mv", "Sources/Sinks/Sink/B.swift", "docs/B.swift")
        self.commit("挪走")
        self.assertEqual(self.seen("HEAD~1"), ["Sources/Sinks/Sink/B.swift", "docs/B.swift"])
        self.assertEqual(affected.affected(self.seen("HEAD~1"), PACKAGE, str(self.root))[0], ["SinkTests"])

    def test_a_staged_rename_of_an_oddly_named_file_gives_both_names(self):
        self.write("docs/旧 名字.md", "说明\n说明\n说明\n")
        self.git("add", "-A")
        self.commit("加")
        self.git("mv", "docs/旧 名字.md", "docs/新 名字.md")
        self.assertEqual(self.seen(), sorted(["docs/新 名字.md", "docs/旧 名字.md"]))


if __name__ == "__main__":
    unittest.main()
