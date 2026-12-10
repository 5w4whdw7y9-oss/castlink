#!/usr/bin/env python3
"""按改动的文件算出受影响的测试包：改到哪、测到哪。

用法（在要查的工作树目录里）：
  Tools/ci/affected.py                     # 和主干比：主干之后的提交 + 没提交的改动
  Tools/ci/affected.py --base <提交>        # 和给定的提交比
  Tools/ci/affected.py --files a.swift b.md # 直接给文件（相对仓库根）
  Tools/ci/affected.py --format filter     # 只打 `swift test --filter` 用的那一段正则
  Tools/ci/affected.py --format names      # 只打测试包的名字，一行一个
  Tools/ci/affected.py --all --format names # 不看改了什么：全部测试包的名字
  Tools/ci/affected.py --self-test         # 用一份造出来的包描述核对算法本身

怎么算：
- 没提交的改动（改了的、暂存的、新加还没跟踪的）也算，仓库里哪儿的都算；被忽略的文件不算。
- 文件在哪个目标的目录下，那个目标就算改了；依赖它的目标（一层层往上）都算受影响；
  受影响的目标里是测试包的，就是要跑的。目标和依赖从 `swift package describe` 读，不另记一份。
- `Package.swift` / `Package.resolved` 改了：全部测试包。
- 读文件内容来核对的用例（读某个源文件、工程文件、脚本、文档的文字）不在依赖关系里，另算两样：
  - 点名读的：哪个测试包的代码里提到这个文件的文件名，就算哪个包——不管这个文件属不属于哪个目标
    （读别的目标的源码的用例，它的测试包多半不依赖那个目标）。只看代码，不看注释——注释里写一句
    「见 docs/某某.md」的用例到处都是，那不是在读它。
  - 扫目录的：登记在 Tools/ci/source-readers.txt（测试包 → 它扫的目录），那个目录下有文件改了就算那个包。
    这张表读不到、有一行读不懂、写的测试包不存在，都停下——当成「没有登记」的话，那些包就悄悄不跑了。
- 不在任何目标目录下、也没有哪个测试包读它的文件（文档、脚本、工程文件）不牵动任何包。
- 删掉的文件照它原来所在的目录算；改名、挪了目录的，新旧两个名字都算。

退出码：算出来了是 0（没有要跑的包也是 0，`--format filter` 打空行）；算不出来（git 或
`swift package describe` 失败、上面那张表有问题）是 1，原因打在标准错误上。
"""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile

# 主干叫什么：环境变量 CASTLINK_TRUNK，没给（或者给的是空的）就是这个名字（克隆下来的那一份里远端的主干）——
# gate.sh、tree_checks.py、push-when-green.sh 同一个取法。两个 shell 脚本用的是 `${CASTLINK_TRUNK:-…}`，空的
# 也当没给，这里跟它们一样。
TRUNK = os.environ.get("CASTLINK_TRUNK") or "origin/main"
EVERYTHING = {"Package.swift", "Package.resolved"}


def run(arguments):
    return subprocess.run(arguments, capture_output=True, text=True, check=False)


def describe_package():
    result = run(["swift", "package", "describe", "--type", "json"])
    if result.returncode != 0:
        sys.exit("swift package describe 失败：" + result.stderr.strip()[:300])
    return json.loads(result.stdout)


def changed_files(base):
    names = set()
    # 两处都带 -z：名字原样给、用 NUL 隔开。不带的话 git 给带空格、非 ASCII 字符的名字加引号和转义，照字面拿
    # 就对不上任何目标的目录——那个文件等于没改，也不出声。
    # --no-renames：改名、挪目录的文件两头的名字都要（不带的话只给新名字，文件挪走的那个目标就算漏了）。
    committed = run(["git", "diff", "--name-only", "-z", "--no-renames", f"{base}...HEAD"])
    if committed.returncode != 0:
        sys.exit("git diff 失败：" + committed.stderr.strip()[:300])
    names.update(name for name in committed.stdout.split("\0") if name)
    # 没提交的改动：改了的、暂存的、新加还没跟踪的，仓库里哪儿的都算（被忽略的文件不算）。读源码文字的用例
    # 读的不只是 Sources 和 Tests——App/ 下的、脚本、文档改了没提交，照样要算到读它的测试包头上。
    status = run(["git", "status", "--porcelain", "-z", "--untracked-files=all"])
    if status.returncode != 0:
        sys.exit("git status 失败：" + status.stderr.strip()[:300])
    entries = iter(status.stdout.split("\0"))
    for entry in entries:
        # 一项是「两个状态字符、一个空格、名字」；暂存的改名、复制后面再跟一项，是原来的名字。
        if len(entry) < 4:
            continue
        names.add(entry[3:])
        if "R" in entry[:2] or "C" in entry[:2]:
            names.add(next(entries, ""))
    names.discard("")
    return sorted(names)


def owner_of(path, targets):
    """这个文件属于哪个目标：目录前缀最长的那个。"""
    best = None
    for target in targets:
        prefix = target["path"].rstrip("/") + "/"
        if path.startswith(prefix) and (best is None or len(prefix) > len(best["path"]) + 1):
            best = target
    return best


def code_only(text):
    """去掉注释：块注释、整行的 `//`、代码后面跟着的 ` // …`。字符串里的 `rtsp://` 这种前面没有空白，不受影响。"""
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    kept = []
    for line in text.splitlines():
        if line.lstrip().startswith("//"):
            continue
        kept.append(re.sub(r"\s//\s.*$", "", line))
    return "\n".join(kept)


def test_code(tests, root):
    """各测试包去掉注释之后的代码，一包一份。读一遍，每个改动的文件都拿它查。"""
    code = {}
    for target in tests:
        base = os.path.join(root, target["path"])
        parts = []
        for source in target.get("sources", []):
            try:
                with open(os.path.join(base, source), encoding="utf-8", errors="replace") as handle:
                    parts.append(code_only(handle.read()))
            except OSError:
                continue
        code[target["name"]] = "\n".join(parts)
    return code


def mentioned_by(path, code):
    """哪些测试包的代码里（注释不算）提到了这个文件的名字。`code` 是 `test_code` 给的。"""
    name = os.path.basename(path)
    if not name:
        return set()
    return {bundle for bundle, text in code.items() if name in text}


# 扫目录的用例登记在这里：一行「测试包<TAB>目录<TAB>说明」，`#` 开头的是注释。
READERS = "Tools/ci/source-readers.txt"


def declared_readers(root):
    """登记的「测试包 → 它扫的目录」：[(测试包, 目录)]。

    这张表是仓库里的文件，读不到（没有了、打不开、不是文字）就是坏了：停下，不当成一行都没有。
    """
    try:
        with open(os.path.join(root, READERS), encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except (OSError, UnicodeError) as error:
        sys.exit(f"读不到 {READERS}（扫目录的用例登记在这里，少了它那些测试包算不进来）：{error}")
    rows = []
    for line in lines:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = [field.strip() for field in line.split("\t")]
        if len(fields) < 2 or not fields[0] or not fields[1]:
            sys.exit(f"{READERS} 里这一行读不懂（要「测试包<TAB>目录<TAB>说明」）：{line[:120]}")
        rows.append((fields[0], fields[1].rstrip("/")))
    return rows


def scanned_by(path, declared):
    """这个文件落在哪些测试包登记的目录下。"""
    return {bundle for bundle, directory in declared if path == directory or path.startswith(directory + "/")}


def affected(files, package, root=".", readers_of=None):
    """返回（要跑的测试包名、改到的目标名、没牵动任何包的文件、是不是全部）。

    `readers_of` 给一个字典的话，顺带记下「哪个测试包是因为读了哪些改动的文件才算进来的」（报告用）。
    """
    targets = package["targets"]
    tests = [target for target in targets if target["type"] == "test"]
    # 表先看：它有问题就停在这里，不看这一回改了什么（哪怕改的是 Package.swift、反正全部要跑）。
    declared = declared_readers(root)
    unknown = sorted({bundle for bundle, _ in declared} - {target["name"] for target in tests})
    if unknown:
        # 表里的包名写错了的话，那一行等于没登记：不悄悄放过。
        sys.exit(f"{READERS} 里写的测试包不存在：{'、'.join(unknown)}")
    if any(path in EVERYTHING for path in files):
        return sorted(target["name"] for target in tests), [], [], True

    dependents = {}
    for target in targets:
        for dependency in target.get("target_dependencies") or []:
            dependents.setdefault(dependency, set()).add(target["name"])

    code = test_code(tests, root) if files else {}

    changed, bundles, untouched = set(), set(), []
    for path in files:
        owner = owner_of(path, targets)
        if owner is not None:
            changed.add(owner["name"])
        readers = mentioned_by(path, code) | scanned_by(path, declared)
        if readers:
            bundles.update(readers)
            if readers_of is not None:
                for bundle in readers:
                    readers_of.setdefault(bundle, []).append(path)
        elif owner is None:
            untouched.append(path)

    reached, queue = set(changed), list(changed)
    while queue:
        for name in dependents.get(queue.pop(), ()):
            if name not in reached:
                reached.add(name)
                queue.append(name)
    bundles.update(target["name"] for target in tests if target["name"] in reached)
    return sorted(bundles), sorted(changed), untouched, False


def filter_expression(bundles):
    """`swift test --filter` 认的正则：这几个测试包里的全部用例。"""
    if not bundles:
        return ""
    return "^(" + "|".join(re.escape(name) for name in bundles) + r")\."


def self_test():
    """用一份造出来的包描述核对算法：依赖一层层往上、目录前缀、不属于目标的文件。"""

    def target(name, kind, path, dependencies=(), sources=()):
        return {
            "name": name, "type": kind, "path": path, "target_dependencies": list(dependencies),
            "sources": list(sources),
        }

    package = {
        "targets": [
            target("Core", "library", "Sources/Core"),
            target("Proto", "library", "Sources/Protocols/Proto", ["Core"]),
            target("Sink", "library", "Sources/Sinks/Sink", ["Proto"]),
            target("Tool", "executable", "Sources/Tools/Tool", ["Sink"]),
            target("CoreTests", "test", "Tests/CoreTests", ["Core"], ["A.swift"]),
            target("ProtoTests", "test", "Tests/ProtoTests", ["Proto"], ["B.swift"]),
            target("SinkTests", "test", "Tests/SinkTests", ["Sink", "Core"], ["C.swift"]),
        ]
    }
    everything = ["CoreTests", "ProtoTests", "SinkTests"]
    with tempfile.TemporaryDirectory() as root:
        for folder, name, text in [
            (
                "Tests/CoreTests", "A.swift",
                "// 见 docs/notes.md\nlet x = 1  // 另见 docs/more.md\n/* docs/block.md */\n"
                + 'let wiring = "Sources/Sinks/Sink/Wiring.swift"  // 读它的文字核对\n// 不读 Sources/Sinks/Sink/Other.swift',
            ),
            ("Tests/ProtoTests", "B.swift", 'let table = "docs/table.md"  // 读它核对'),
            ("Tests/SinkTests", "C.swift", 'let script = "Tools/pack.sh"\nlet url = "rtsp://host/x.sdp"'),
        ]:
            os.makedirs(os.path.join(root, folder), exist_ok=True)
            with open(os.path.join(root, folder, name), "w", encoding="utf-8") as handle:
                handle.write(text)
        # 扫目录的那张表：先放一张只有说明、一行登记都没有的（表不在是要停下的，见最后一条）。
        os.makedirs(os.path.join(root, "Tools/ci"), exist_ok=True)
        with open(os.path.join(root, READERS), "w", encoding="utf-8") as handle:
            handle.write("# 说明\n")

        def bundles(*files):
            return affected(list(files), package, root)[0]

        checks = [
            ("最上层的目标只牵动它自己的测试包", bundles("Sources/Sinks/Sink/S.swift"), ["SinkTests"]),
            ("中间的目标牵动依赖它的", bundles("Sources/Protocols/Proto/P.swift"), ["ProtoTests", "SinkTests"]),
            ("最底层的目标牵动全部", bundles("Sources/Core/C.swift"), everything),
            ("改测试包自己只跑它", bundles("Tests/ProtoTests/B.swift"), ["ProtoTests"]),
            ("删掉的文件照原来的目录算", bundles("Sources/Sinks/Sink/Gone.swift"), ["SinkTests"]),
            ("可执行目标没有测试包依赖它", bundles("Sources/Tools/Tool/main.swift"), []),
            ("目录名只是前缀相同的不算", bundles("Sources/CoreExtras/X.swift"), []),
            ("文档谁也没提到", bundles("docs/other.md"), []),
            ("只在注释里提到的文档不算", bundles("docs/notes.md", "docs/more.md", "docs/block.md"), []),
            ("字符串里带双斜杠的照样认", bundles("x.sdp"), ["SinkTests"]),
            ("用例提到的文档牵动那个包", bundles("docs/table.md"), ["ProtoTests"]),
            ("用例提到的脚本牵动那个包", bundles("Tools/pack.sh"), ["SinkTests"]),
            ("几处一起改取并集", bundles("Tools/pack.sh", "Tests/CoreTests/A.swift"), ["CoreTests", "SinkTests"]),
            ("Package.swift 改了是全部", bundles("Package.swift", "docs/other.md"), everything),
            ("什么都没改", bundles(), []),
            (
                "点名读别的目标的源文件的用例：那个文件改了，它的包也跑（它并不依赖那个目标）",
                bundles("Sources/Sinks/Sink/Wiring.swift"), ["CoreTests", "SinkTests"],
            ),
            ("只在注释里提到的源文件不算", bundles("Sources/Sinks/Sink/Other.swift"), ["SinkTests"]),
        ]
        untouched = affected(["docs/other.md", "Sources/Core/C.swift"], package, root)[2]
        checks.append(("没牵动任何包的文件列出来", untouched, ["docs/other.md"]))
        why = {}
        affected(["Sources/Sinks/Sink/Wiring.swift"], package, root, readers_of=why)
        checks.append(("是因为读了哪个文件才算进来的，记得下来", why, {"CoreTests": ["Sources/Sinks/Sink/Wiring.swift"]}))

        # 扫目录的用例：登记了「测试包 → 目录」，那个目录下有文件改了就算。
        with open(os.path.join(root, READERS), "w", encoding="utf-8") as handle:
            handle.write("# 说明\n\nProtoTests\tSources/Sinks\t扫接收端的源码\nCoreTests\tApp/\t扫 App 的源码\n")
        checks += [
            ("登记了扫这个目录的测试包也跑", bundles("Sources/Sinks/Sink/S.swift"), ["ProtoTests", "SinkTests"]),
            ("登记的目录不属于任何目标也算", bundles("App/Main.swift"), ["CoreTests"]),
            ("登记的目录只是前缀相同的不算", bundles("Sources/SinksExtra/X.swift", "Application/Main.swift"), []),
            ("别的目录下的改动不受登记影响", bundles("Sources/Core/C.swift"), everything),
        ]
        checks.append(("登记的目录下的文件不算「没牵动任何包」", affected(["App/Main.swift"], package, root)[2], []))
        checks.append(("全部的标记", affected(["Package.resolved"], package, root)[3], True))
        checks.append(("正则", filter_expression(["A.B", "C"]), r"^(A\.B|C)\."))
        checks.append(("没有包时正则是空的", filter_expression([]), ""))

        # 那张表不在了：停下，不当成「一行登记都没有」接着算。
        os.remove(os.path.join(root, READERS))
        try:
            said = f"没停下，算出了 {bundles('Sources/Sinks/Sink/S.swift')}"
        except SystemExit as stop:
            said = str(stop.code)
        checks.append(("那张表读不到就停下", said.split("（")[0], f"读不到 {READERS}"))
    failed = [(what, got, want) for what, got, want in checks if got != want]
    for what, got, want in failed:
        print(f"不对：{what}：得到 {got}，应为 {want}")
    print(f"affected.py 自检：{len(checks) - len(failed)} 过 / {len(failed)} 败")
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description="按改动的文件算出受影响的测试包")
    parser.add_argument("--base", default=TRUNK, help=f"和哪个提交比（默认主干 {TRUNK}）")
    parser.add_argument("--files", nargs="*", help="直接给改动的文件（相对仓库根），不问 git")
    parser.add_argument("--all", action="store_true", help="不看改了什么：全部测试包（全量门禁拿它要包名）")
    parser.add_argument("--format", choices=["report", "filter", "names"], default="report")
    parser.add_argument("--self-test", action="store_true", help="核对算法本身，不看仓库")
    options = parser.parse_args()
    if options.self_test:
        sys.exit(self_test())

    package = describe_package()
    if options.all:
        # 当成改了 Package.swift：走「全部」那条路。
        files = ["Package.swift"]
    else:
        files = sorted(set(options.files)) if options.files is not None else changed_files(options.base)
    readers_of = {}
    bundles, changed, untouched, everything = affected(files, package, readers_of=readers_of)
    total = sum(1 for target in package["targets"] if target["type"] == "test")

    if options.format == "filter":
        print(filter_expression(bundles))
        return
    if options.format == "names":
        print("\n".join(bundles))
        return
    print(f"改动的文件 {len(files)} 个；受影响的测试包 {len(bundles)} / {total} 个")
    if everything:
        print("Package.swift / Package.resolved 改了：全部测试包")
    if changed:
        print("改到的目标：" + "、".join(changed))
    if bundles:
        print("要跑的测试包：" + "、".join(bundles))
    for bundle in sorted(readers_of):
        read = sorted(set(readers_of[bundle]))
        shown = "、".join(read[:4]) + ("…" if len(read) > 4 else "")
        print(f"  {bundle} 里有用例读这些文件的内容（{len(read)} 个）：{shown}")
    if untouched:
        shown = "、".join(untouched[:8]) + ("…" if len(untouched) > 8 else "")
        print(f"不牵动任何测试包的文件 {len(untouched)} 个：{shown}")
    if bundles:
        print("swift test --filter 用：" + filter_expression(bundles))


if __name__ == "__main__":
    main()
