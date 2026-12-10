#!/usr/bin/env python3
"""从手机上 CastLink 的诊断记录判断：现在由脚本去重开 App，会不会打断正在用手机的人。

用法：phone_in_use.py <first|mine> <app.jsonl> [安静多少秒，默认 60] [--unchanged-since-install <sha256>]

两种问法（脚本只该在这两种时候重开 App）：
  first  这一轮自动跑的头一次启动：现在这个进程是别人（多半是用户）留下的。
         有一遍正在投 → 不许；最后一条记录离现在不到「安静秒数」→ 不许。
  mine   这一轮里后面的启动：现在这个进程是脚本上一遍自己带 -CastLinkAutoCast 起的。
         这个进程里人点的投屏（cast.start 的 by 不是 auto / heard / format）比脚本自动点的
         （debug.autocast state=starting）多 → 不许：有人拿起手机自己点了开始。
         正在投的那一遍是自动点的、是「上次的车机出现了控制器自己去连的」（by=auto，这时自动投只记
         already_casting）、是蓝牙里听到车机控制器自己去连的（by=heard）、或者是换画面格式重开的
         （by=format），都不算人点的。
         进程里一条 debug.autocast 都没有 → 它不是脚本起的（多半是用户划掉 App 自己重开的）：
         按 first 的规矩判。

`--unchanged-since-install <sha256>`：装机刚完成时取到的那份记录的 SHA-256。装机会把正在跑的 App 结束掉，
  可它来不及记收场：记录里留着「开始了没结束」的一遍，光看记录分不出「正在投」和「进程没了」，于是装完
  之后谁也重开不了它（换版、新版试投到一半挂住再装回旧版都是这一种；没有这一项就只能先让旧版自己收场再装）。
  现在这份记录要是和那一份一字不差，说明装机之后没有哪个进程再写过它——写它的进程是被装机结束的，里面没
  收场的、人点过的投屏都不再算「有人在用」。**只松这两条，只在 first 问法里认**（装机之后的头一次启动）；
  「最后一条记录不到安静秒数」照旧拦，记录里一个带时刻的都没有（坏了、截断了）也拦。
  那一份是不是真是「被装机结束的那个进程」写的，由取它的一方保证（`Tools/xcode/install-ticket.sh`：装机前
  后记录的头一行一样才给这个数——装完到取之间用户自己开了 App 的话，头一行就换了）。

退出码：0 可以重开；4 不许（有人在用）；2 用法不对或记录读不了（读不了也不许，调用方按不许处理）。
只打印一行理由，不含画面内容和地址。调用它的是 Tools/xcode/device-launch.sh。
"""

import hashlib
import json
import sys
from datetime import datetime, timezone

USAGE = 2
BUSY = 4


def parse_time(text):
    if not isinstance(text, str):
        return None
    try:
        return datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return None


class Seen:
    """一个进程的记录里数出来的东西。"""

    def __init__(self):
        self.starts = 0  # cast.start 一共几条
        self.ends = 0  # cast.end 一共几条
        self.by_person = 0  # 其中 by 不是 auto / format 的：人点的，或者脚本的自动投替人点的
        self.autos = 0  # debug.autocast state=starting：脚本的自动投点下去了几次
        self.scripted = False  # 见过 debug.autocast：这个进程是带 -CastLinkAutoCast 起的
        self.last = None  # 最后一条带时刻的记录


def fields_of(note):
    fields = note.get("fields")
    if not isinstance(fields, list):
        return {}
    return {
        field.get("name"): field.get("value")
        for field in fields
        if isinstance(field, dict) and isinstance(field.get("name"), str)
    }


def read(path):
    seen = Seen()
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            if not isinstance(entry, dict):
                continue
            moment = parse_time(entry.get("time"))
            if moment is not None and (seen.last is None or moment > seen.last):
                seen.last = moment
            note = entry.get("note")
            if entry.get("kind") != "note" or not isinstance(note, dict):
                continue
            topic = note.get("topic")
            if topic == "cast.start":
                seen.starts += 1
                if fields_of(note).get("by") not in ("auto", "heard", "format"):
                    seen.by_person += 1
            elif topic == "cast.end":
                seen.ends += 1
            elif topic == "debug.autocast":
                seen.scripted = True
                if fields_of(note).get("state") == "starting":
                    seen.autos += 1
    return seen


def digest(path):
    """这份记录的 SHA-256（十六进制）。"""
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def judge(mode, seen, now, quiet, ended_by_install=False):
    """返回 (可不可以重开, 一行理由)。

    `ended_by_install`：这份记录和装机刚完成时取到的一字不差——写它的进程已经被装机结束。
    """
    prefix = ""
    if ended_by_install and mode == "first":
        # 进程没了：里面是谁点的、收没收场都不论，只剩「够不够安静」。
        left = seen.starts - seen.ends
        prefix = "这份记录和装机刚完成时取到的一字不差，写它的进程被装机结束了%s；" % (
            "（留着 %d 遍没收场的，不算正在投）" % left if left > 0 else "")
        if seen.last is None:
            # 平常「一个带时刻的都没有」是刚启动、还没记；这里是靠这份记录放行，读不出时刻就不放。
            return False, f"{prefix}可记录里没有带时刻的记录，说不出安静了多久"
        age = (now - seen.last).total_seconds()
        if age < quiet:
            return False, f"{prefix}可最后一条记录在 {max(0, int(age))} 秒前，不到 {quiet} 秒：再等等"
        return True, f"{prefix}最后一条记录在 {int(age)} 秒前"
    if mode == "mine":
        if seen.scripted:
            by_hand = seen.by_person - seen.autos
            if by_hand > 0:
                return False, (
                    f"这个进程里有 {by_hand} 遍投屏是人点的（共 {seen.starts} 遍，脚本自动点的 {seen.autos} 遍）：有人在用手机"
                )
            return True, f"这个进程里的 {seen.starts} 遍没有一遍是人点的"
        prefix = "这个进程不是脚本带自动投参数起的；"
    if seen.starts > seen.ends:
        return False, f"{prefix}有一遍正在投（开始了 {seen.starts} 遍，结束了 {seen.ends} 遍）"
    if seen.last is None:
        return True, f"{prefix}这个进程还没有带时刻的记录"
    age = (now - seen.last).total_seconds()
    if age < quiet:
        return False, f"{prefix}最后一条记录在 {max(0, int(age))} 秒前，不到 {quiet} 秒：手机可能正有人在用"
    return True, f"{prefix}没有正在投的，最后一条记录在 {int(age)} 秒前"


def main(argv):
    argv = list(argv)
    installed = None
    if "--unchanged-since-install" in argv:
        at = argv.index("--unchanged-since-install")
        if at + 1 >= len(argv):
            print("--unchanged-since-install 后面要跟那份记录的 SHA-256")
            return USAGE
        installed = argv[at + 1].strip().lower()
        del argv[at:at + 2]
    if len(argv) not in (3, 4) or argv[1] not in ("first", "mine"):
        print(__doc__.strip().splitlines()[2])
        return USAGE
    quiet = 60
    if len(argv) == 4:
        try:
            quiet = int(argv[3])
        except ValueError:
            print("安静秒数要是整数")
            return USAGE
    try:
        seen = read(argv[2])
        # 对不上（或者给的不像一个 SHA-256）就当没给：照平常的规矩判。
        ended_by_install = bool(installed) and len(installed) == 64 and digest(argv[2]) == installed
    except OSError as error:
        print(f"记录读不了：{error.strerror}")
        return USAGE
    allowed, why = judge(argv[1], seen, datetime.now(timezone.utc), quiet, ended_by_install)
    print(why)
    return 0 if allowed else BUSY


if __name__ == "__main__":
    sys.exit(main(sys.argv))
