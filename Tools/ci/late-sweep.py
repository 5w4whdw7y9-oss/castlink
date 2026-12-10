#!/usr/bin/env python3
"""让内存连接的一头晚点收到，把用到内存网络的测试包逐个端点扫一遍：找「等到了甲就当乙也到了」的用例和代码。

开关在仿真件里（`InMemoryLateDelivery`，Sources/Simulation/InMemoryTransport.swift）：
  CASTLINK_LATE_MS=<毫秒>              晚多久（正整数才算开）
  CASTLINK_LATE_SIDE=accepted|dialed   哪一头晚收到：听的那一头（默认）/ 连出去的那一头
  CASTLINK_LATE_ENDPOINT=<端点,端点>   只管连到这几个端点的连接；不给是全部
  CASTLINK_ENDPOINT_LIST=<文件>        每建一条连接往文件里添一行端点（这里拿它列端点）
手工跑一条用例时直接带这几个变量起测试程序就行；这个脚本做的是「排一张表、并排跑、归一归」。

用法（在工作树的根目录里；测试程序先编好：swift build --build-tests）：
  Tools/ci/late-sweep.py CastLinkCoreTests FaultInjectionTests CarPlaySameDeviceTests CastLinkAppCoreTests
只动了一种接收端、补扫它的端点就够的时候（比方亿连宿：邀请口 10930、业务口 10922、视频口 10710、控制口 10711）：
  Tools/ci/late-sweep.py --endpoints ':(10930|10922|10710|10711)$' CastLinkCoreTests FaultInjectionTests CastLinkAppCoreTests

每个测试包：
  1. 先不晚、照常跑一遍：列出它连过哪些端点（各几回）、有哪些用例。这一遍有红就停——底子不干净，扫出来的红
     分不清是谁的。一条内存连接都没建的测试包扫不到，说一声就过。
  2. 两个方向各跑：全部端点一遍，再逐个端点各一遍（一遍里连过 --min-connections 回以上的端点）。
     **逐个端点那几遍才是要紧的**：全部连接一起晚，各条通道之间的先后不变，撞不出跨通道的问题。
  3. 归一归：哪条用例在哪几遍里红。有红退出码 1，全过 0，起不来（没编、底子有红、参数不对）2。

不跑的用例写在 Tools/ci/late-sweep-skip.txt（一行一个「测试包.类」或「测试包.类/用例」，# 后面写原因）：
晚的是真实时间，在安静点上拨虚拟钟的那几类开了必然败；还有几条借了「发了就到」来收尾的。名单里的每一条
都得有原因——那是「这个办法查不了它」，不是「它红了先放着」。
"""
import argparse
import concurrent.futures
import os
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SKIP_FILE = os.path.join(HERE, "late-sweep-skip.txt")
CASE = re.compile(r"^Test Case '(?:-\[)?(?:\w+\.)?(\w+)[. ](\w+)\]?' (passed|failed)")
EXECUTED = re.compile(r"Executed (\d+) tests?, with (\d+) failures?")
SIDES = (("accepted", "听的那头晚"), ("dialed", "连出去的那头晚"))


def read_skips(path):
    """名单：{测试包: {类: None（整个类）或 {用例, …}}}。没写原因的、写法不对的当场报错。"""
    skips = {}
    problems = []
    if not os.path.exists(path):
        return skips, problems
    with open(path, encoding="utf-8") as source:
        for number, raw in enumerate(source, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            entry, _, reason = line.partition("#")
            entry = entry.strip()
            match = re.fullmatch(r"(\w+)\.(\w+)(?:/(\w+))?", entry)
            if not match or not reason.strip():
                problems.append(f"{os.path.basename(path)}:{number}：要写成「测试包.类[/用例]  # 原因」：{line}")
                continue
            bundle, klass, case = match.groups()
            classes = skips.setdefault(bundle, {})
            if case is None:
                classes[klass] = None
            elif classes.get(klass, set()) is not None:
                classes.setdefault(klass, set()).add(case)
    return skips, problems


def parse_output(text):
    """一遍的输出里：(跑了的用例 [(类, 用例)]，红的 [(类, 用例)]，「Executed」那一行说的条数或 None)。"""
    ran = []
    failed = []
    executed = None
    for line in text.split("\n"):
        case = CASE.match(line.strip())
        if case:
            ran.append((case.group(1), case.group(2)))
            if case.group(3) == "failed":
                failed.append((case.group(1), case.group(2)))
        total = EXECUTED.search(line)
        if total:
            executed = int(total.group(1))
    return ran, failed, executed


def selection(bundle, cases, skipped):
    """点名的参数：跳过名单里的不点。没有要跳的返回 None（整个测试包照跑）。"""
    if not skipped:
        return None
    by_class = {}
    for klass, case in cases:
        by_class.setdefault(klass, []).append(case)
    picked = []
    for klass in sorted(by_class):
        if klass not in skipped:
            picked.append(f"{bundle}.{klass}")
        elif skipped[klass] is not None:
            picked.extend(f"{bundle}.{klass}/{case}" for case in by_class[klass] if case not in skipped[klass])
    return ",".join(picked)


class Sweep:
    def __init__(self, options):
        self.options = options
        self.out = options.out
        os.makedirs(self.out, exist_ok=True)

    def runner(self, bundle):
        return os.path.join(self.options.products, f"{bundle}-test-runner")

    def run(self, bundle, tag, environment, pick):
        """起一遍。返回 (退出码, 输出)；超时杀掉，退出码记 124。"""
        command = [self.runner(bundle)] + ([pick] if pick else [])
        if self.options.cores:
            command = ["taskset", "-c", self.options.cores] + command
        env = {name: value for name, value in os.environ.items() if not name.startswith("CASTLINK_LATE_")}
        env.pop("CASTLINK_ENDPOINT_LIST", None)
        env.update(environment)
        log = os.path.join(self.out, f"{tag}.out")
        with open(log, "w", encoding="utf-8") as sink:
            try:
                code = subprocess.run(
                    command, env=env, stdout=sink, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                    timeout=self.options.timeout,
                ).returncode
            except subprocess.TimeoutExpired:
                code = 124
        with open(log, encoding="utf-8", errors="replace") as source:
            return code, source.read()

    def baseline(self, bundle):
        """不晚的那一遍：(端点 {名字: 连了几回}，用例 [(类, 用例)])；有红返回 None。"""
        with tempfile.NamedTemporaryFile(prefix="endpoints-", dir=self.out, delete=False) as holder:
            listing = holder.name
        code, text = self.run(bundle, f"{bundle}-baseline", {"CASTLINK_ENDPOINT_LIST": listing}, None)
        ran, failed, executed = parse_output(text)
        endpoints = {}
        with open(listing, encoding="utf-8", errors="replace") as source:
            for line in source:
                name = line.strip()
                if name:
                    endpoints[name] = endpoints.get(name, 0) + 1
        os.remove(listing)
        if code != 0 or failed or not executed:
            print(f"{bundle}：不晚的那一遍就不干净（退出码 {code}，红 {len(failed)} 条，跑了 {executed or 0} 条），不扫。"
                  f"输出：{os.path.join(self.out, bundle + '-baseline.out')}")
            return None
        return endpoints, ran

    def sweep(self, bundle, skipped):
        """扫一个测试包。返回 (各遍 [(说明, 退出码, 红的, 跑了几条)], 起不来?)。"""
        found = self.baseline(bundle)
        if found is None:
            return [], True
        endpoints, cases = found
        if not endpoints:
            print(f"{bundle}：一条内存连接都没建，这个办法扫不到它。")
            return [], False
        pick = selection(bundle, cases, skipped)
        if pick == "":
            print(f"{bundle}：用例全在跳过名单里，没有可扫的。")
            return [], False
        single = sorted(name for name, count in endpoints.items() if count >= self.options.min_connections)
        if self.options.endpoints:
            # 只补扫一种接收端的时候：逐个扫的只留名字对得上的端点，「全部端点」那两遍照跑。
            wanted = re.compile(self.options.endpoints)
            single = [name for name in single if wanted.search(name)]
        targets = [None] + ([] if self.options.only_whole else single)
        jobs = []
        for side, _ in SIDES:
            for endpoint in targets:
                environment = {"CASTLINK_LATE_MS": str(self.options.ms), "CASTLINK_LATE_SIDE": side}
                if endpoint is not None:
                    environment["CASTLINK_LATE_ENDPOINT"] = endpoint
                where = endpoint or "全部端点"
                tag = f"{bundle}-{side}-" + re.sub(r"[^A-Za-z0-9]+", "_", endpoint or "all")
                jobs.append((f"{side}/{where}", tag, environment))
        print(f"{bundle}：{len(endpoints)} 个端点，逐个扫其中 {len(targets) - 1} 个；一共 {len(jobs)} 遍，"
              f"每遍{'点名跑（跳过名单里的不跑）' if pick else '整包跑'}。", flush=True)

        def one(job):
            label, tag, environment = job
            code, text = self.run(bundle, tag, environment, pick)
            _, failed, executed = parse_output(text)
            return label, code, failed, executed

        with concurrent.futures.ThreadPoolExecutor(max_workers=self.options.lanes) as pool:
            return list(pool.map(one, jobs)), False


def report(bundle, runs):
    """打一个测试包的结果，返回有没有红。"""
    where = {}
    broken = []
    for label, code, failed, executed in runs:
        for klass, case in failed:
            where.setdefault(f"{klass}.{case}", []).append(label)
        # 没有点到名的红却不干净：超时被杀、崩了、一条都没跑。
        if not failed and (code != 0 or not executed):
            broken.append(f"{label}（退出码 {code}，跑了 {executed or 0} 条）")
    clean = sum(1 for _, code, failed, executed in runs if code == 0 and not failed and executed)
    print(f"== {bundle}：{len(runs)} 遍，{clean} 遍全过")
    for name in sorted(where):
        print(f"   红 {len(where[name])} 遍：{name} ← {'；'.join(where[name])}")
    for line in broken:
        print(f"   没跑完：{line}")
    return bool(where or broken)


def main():
    parser = argparse.ArgumentParser(description="让内存连接的一头晚点收到，逐个端点扫测试包")
    parser.add_argument("bundles", nargs="+", metavar="测试包")
    parser.add_argument("--ms", type=int, default=30, help="晚多少毫秒（默认 30）")
    parser.add_argument("--lanes", type=int, default=2, help="几路并排（默认 2）")
    parser.add_argument("--cores", default="", help="绑在哪几个核上（taskset 的写法）；不给不绑")
    parser.add_argument("--min-connections", type=int, default=5, help="连过这么多回以上的端点才逐个扫（默认 5）")
    parser.add_argument("--only-whole", action="store_true", help="只跑「全部端点」的两遍")
    parser.add_argument(
        "--endpoints", default="", metavar="正则",
        help="逐个扫的只留名字对得上这个正则的端点（「全部端点」那两遍照跑）；不给就都扫")
    parser.add_argument("--timeout", type=int, default=3600, help="一遍最多跑多少秒（默认 3600）")
    parser.add_argument("--products", default=".build/out/Products/Debug-linux-x86_64", help="测试程序在哪个目录")
    parser.add_argument("--out", default=".build/late-sweep", help="各遍的输出放哪")
    parser.add_argument("--skip-file", default=SKIP_FILE, help="跳过名单")
    options = parser.parse_args()
    if options.ms <= 0 or options.lanes <= 0:
        print("--ms 和 --lanes 都得是正数。")
        return 2
    try:
        re.compile(options.endpoints)
    except re.error as problem:
        print(f"--endpoints 不是一个读得懂的正则：{problem}")
        return 2

    skips, problems = read_skips(options.skip_file)
    if problems:
        print("\n".join(problems))
        return 2
    sweep = Sweep(options)
    missing = [bundle for bundle in options.bundles if not os.path.exists(sweep.runner(bundle))]
    if missing:
        print(f"没找到测试程序（先 swift build --build-tests）：{'、'.join(missing)}（在 {options.products} 里找的）")
        return 2

    results = []
    stuck = False
    for bundle in options.bundles:
        runs, failed_to_start = sweep.sweep(bundle, skips.get(bundle, {}))
        stuck = stuck or failed_to_start
        results.append((bundle, runs))
    red = False
    print(f"\n晚 {options.ms} 毫秒，各遍的输出在 {options.out}：")
    for bundle, runs in results:
        if runs:
            red = report(bundle, runs) or red
    if stuck:
        return 2
    return 1 if red else 0


if __name__ == "__main__":
    sys.exit(main())
