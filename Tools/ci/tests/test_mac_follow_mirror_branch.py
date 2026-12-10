"""Tools/ci/mac-follow.sh：往 Mac 的镜像上推主干时，那条分支叫什么。

主干名带着远端那一截（`origin/main`）时，镜像上要叫 `main`：Mac 上的工作副本是从镜像克隆的，在那边它是
`origin/main`，`mac-swiftpm.sh` 不给提交时默认取的就是这个名字。原样推成 `refs/heads/origin/main` 的话，Mac 上
默认的名字取不到东西。主干是本地的一条分支（名字里有没有斜杠都算）时照原样推。

真跑要连 Mac。这里给它三个临时仓库——主干所在的那一个、干活的这一个（克隆出来的）、一个叫 mac 的本地镜像——
和一个假 `ssh`：问「Mac 闲不闲」答闲，送脚本的读掉，排队跑的那一句答两段都编过。只跑一圈（MAC_FOLLOW_ONCE=1），
然后看镜像上多了哪条分支、指着哪一笔。
没验的：真 Mac 上取不取得到（那一头是 `git fetch origin` 再按提交号检出，这里只看镜像上的名字）。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import stat
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "mac-follow.sh"))
SWIFTPM = os.path.normpath(os.path.join(HERE, "..", "mac-swiftpm.sh"))

FAKE_SSH = """#!/bin/bash
said="${@: -1}"
case "$said" in
    *"mac-heavy.sh mac-follow"*)
        echo "swiftpm rc=0 seconds=1"
        echo "app rc=0 seconds=1"
        exit 0
        ;;
    *"cat > "*)
        cat > /dev/null
        exit 0
        ;;
    *)
        echo "0 999999"
        exit 0
        ;;
esac
"""


def git(cwd, *arguments):
    done = subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *arguments], cwd=cwd, check=True,
                          capture_output=True, text=True)
    return done.stdout.strip()


class MirrorBranchName(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        root = self.scratch.name
        self.bin = os.path.join(root, "bin")
        os.mkdir(self.bin)
        path = os.path.join(self.bin, "ssh")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(FAKE_SSH)
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)

        # 主干所在的那个仓库：别人也往这里推。
        self.upstream = os.path.join(root, "upstream.git")
        git(root, "init", "-q", "--bare", "-b", "main", self.upstream)
        self.other = os.path.join(root, "other")
        git(root, "clone", "-q", self.upstream, self.other)
        os.makedirs(os.path.join(self.other, "Tools", "ci"))
        os.makedirs(os.path.join(self.other, "Sources"))
        for name in ("Tools/ci/mac-heavy.sh", "Tools/ci/mac-follow-remote.sh", "Sources/a.swift"):
            with open(os.path.join(self.other, name), "w", encoding="utf-8") as handle:
                handle.write("# 占位\n")
        git(self.other, "add", "-A")
        git(self.other, "commit", "-q", "-m", "起头")
        git(self.other, "push", "-q", "origin", "HEAD:main")

        self.mirror = os.path.join(root, "mirror.git")
        git(root, "init", "-q", "--bare", self.mirror)
        self.out = os.path.join(root, "out")
        self.root = root

    def tearDown(self):
        self.scratch.cleanup()

    def clone(self, remote_name):
        repo = os.path.join(self.root, "repo-" + remote_name)
        git(self.root, "clone", "-q", "-o", remote_name, self.upstream, repo)
        git(repo, "remote", "add", "mac", self.mirror)
        return repo

    def follow_once(self, repo, **settings):
        environment = dict(
            os.environ, PATH=self.bin + os.pathsep + os.environ["PATH"], MAC_FOLLOW_REPO=repo,
            MAC_FOLLOW_HOST="nobody@nowhere", MAC_FOLLOW_OUT=self.out, MAC_FOLLOW_ONCE="1")
        for name in ("MAC_FOLLOW_BRANCH", "CASTLINK_TRUNK"):
            environment.pop(name, None)
        environment.update(settings)
        done = subprocess.run(["/bin/bash", SCRIPT], env=environment, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        with open(os.path.join(self.out, "follow.log"), encoding="utf-8") as handle:
            self.assertIn("：过（swiftpm rc=0", handle.read())

    def mirror_branches(self):
        listed = git(self.mirror, "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads")
        return dict(line.split(" ") for line in listed.splitlines())

    def test_a_trunk_named_with_its_remote_lands_on_the_mirror_without_the_remote_part(self):
        repo = self.clone("elsewhere")
        self.follow_once(repo, CASTLINK_TRUNK="elsewhere/main")
        self.assertEqual(self.mirror_branches(), {"refs/heads/main": git(self.upstream, "rev-parse", "main")})

    def test_the_name_the_mac_takes_by_default_is_the_one_the_default_trunk_lands_on(self):
        # 两个脚本各自带着默认的名字：这一个不给主干名时跟 origin/main，Mac 上那一个不给提交时取 origin/main。
        # 镜像在 Mac 上就是 origin，所以这边推上去的那条分支得叫 main。
        repo = self.clone("origin")
        self.follow_once(repo)
        self.assertEqual(list(self.mirror_branches()), ["refs/heads/main"])
        with open(SWIFTPM, encoding="utf-8") as handle:
            self.assertIn('rev="${1:-origin/main}"', handle.read())

    def test_a_push_someone_else_made_to_the_trunk_is_seen_and_moves_the_same_mirror_branch(self):
        repo = self.clone("elsewhere")
        self.follow_once(repo, CASTLINK_TRUNK="elsewhere/main")
        with open(os.path.join(self.other, "Sources", "a.swift"), "a", encoding="utf-8") as handle:
            handle.write("// 又一笔\n")
        git(self.other, "commit", "-q", "-a", "-m", "又一笔")
        git(self.other, "push", "-q", "origin", "HEAD:main")
        newer = git(self.upstream, "rev-parse", "main")
        self.assertNotEqual(git(repo, "rev-parse", "elsewhere/main"), newer, "前提：干活的这一份还没取过")

        self.follow_once(repo, CASTLINK_TRUNK="elsewhere/main")
        self.assertEqual(self.mirror_branches(), {"refs/heads/main": newer})

    def test_a_local_trunk_keeps_its_whole_name_even_with_a_slash_in_it(self):
        repo = self.clone("elsewhere")
        git(repo, "branch", "-q", "team/trunk", "elsewhere/main")
        self.follow_once(repo, MAC_FOLLOW_BRANCH="team/trunk")
        self.assertEqual(list(self.mirror_branches()), ["refs/heads/team/trunk"])


if __name__ == "__main__":
    unittest.main()
