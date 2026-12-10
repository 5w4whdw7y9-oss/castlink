#!/usr/bin/env python3
"""读一遍真机投屏留下的现场，打出三样：时间线、车载界面这条路走到了哪一步、崩溃报告的摘要。

用法：Tools/xcode/device-report.py <目录>
目录里放着从手机上取回来的东西（Tools/xcode/device-cast.sh 取的）：
    app.jsonl            这一次启动的诊断记录
    app.previous.jsonl   上一次启动的（有就读，只在这一次里找不到投屏时用）
    *.ips                这段时间手机上新出的崩溃报告（有就读）

只读文件，不连手机。输出可以直接贴给别人：不在局域网里的地址（运营商、公网、VPN 给的）一律写成 <地址>；
启动时那条本机地址清单只留网卡名。崩溃报告只取异常类型、所在队列和调用栈里的函数名。
记录里的时刻是世界时；打出来的是跑这个脚本的这台机器的时区，时间线那一行的开头写着是哪个时区。
用系统自带的 python3 就能跑（不用新语法）。
"""
import json
import os
import re
import sys
from datetime import datetime

LAN = re.compile(r"^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.|127\.)")
IPV4 = re.compile(r"\b(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\b")

# 车载界面这条路上按先后会出现的记录：(说给人听的名字, 主题, 还要满足的字段)。
# 次序就是一遍投屏里这些记录该出现的先后。
MILESTONES = [
    ("配件身份读到了", "carplay.identity", {"status": "imported"}),
    ("挑好本机地址", "carplay.same_device.local_address", {}),
    ("开始投屏", "cast.start", {}),
    ("四个口听上了", "carplay.receiver.listening", {}),
    ("广播发出去了", "carplay.same_device.advertised", {}),
    ("系统给了配件连接", "carplay.bridge.started", {}),
    ("端点发布了", "carplay.iap2.endpoint_published", {}),
    ("配件链路开始", "carplay.iap2.started", {}),
    ("系统交来第一批数据", "carplay.bridge.first_inbound", {}),
    ("链路握上了", "carplay.iap2.linked", {}),
    ("配件认证过了", "carplay.iap2.authenticated", {}),
    ("配件识别过了", "carplay.iap2.identified", {}),
    ("手机说车载界面可用", "carplay.iap2.carplay_available", {}),
    ("请手机来连", "carplay.iap2.session_requested", {}),
    ("手机连上控制口", "carplay.receiver.control", {"event": "accepted"}),
    ("配对上了", "carplay.receiver.pairing", {"step": "paired"}),
    ("验证通过、通话开始", "carplay.receiver", {"event": "callStarted"}),
    ("第一帧画面", "cast.picture.first", {}),
]
# 出现了就单独列出来的：失败、超时、被拒、被丢。
TROUBLE = re.compile(r"(failed|timeout|rejected|dropped|refused|error|interrupted|no_local_address)")


def mask(text):
    return IPV4.sub(lambda m: m.group(1) if LAN.match(m.group(1)) else "<地址>", str(text))


def moment(stamp):
    try:
        # 不给时区就是这台机器的：读的人对的是自己的钟。
        return datetime.fromisoformat(str(stamp).replace("Z", "+00:00")).astimezone()
    except ValueError:
        return None


def zone_of(rows):
    """打出来的时刻是哪个时区（照头一条读得出时刻的记录在这台机器上的偏移），写成 UTC+08:00 这样。"""
    for row in rows:
        when = moment(row.get("time"))
        if when is not None:
            offset = when.strftime("%z")
            return "UTC%s:%s" % (offset[:3], offset[3:5])
    return None


def clock(stamp):
    when = moment(stamp)
    if when is None:
        return str(stamp)
    return when.strftime("%H:%M:%S.") + "%03d" % (when.microsecond // 1000)


def load(path):
    rows = []
    if not os.path.isfile(path):
        return rows
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except ValueError:
                rows.append({"kind": "unreadable", "time": ""})
    return rows


def note_of(row):
    """(主题, {字段}) —— 不是「记一笔」的记录返回 (None, {})。"""
    if row.get("kind") != "note":
        return None, {}
    note = row.get("note") or {}
    fields = {}
    for field in note.get("fields") or []:
        fields[str(field.get("name"))] = str(field.get("value"))
    return note.get("topic"), fields


def line_of(row):
    topic, fields = note_of(row)
    when = clock(row.get("time"))
    if topic is not None:
        text = " ".join("%s=%s" % (name, value) for name, value in fields.items())
        return "%s  %s %s" % (when, topic, mask(text))
    kind = row.get("kind")
    if kind == "addresses":
        names = " ".join(str(item).split(" ")[-1] for item in row.get("addresses") or [])
        return "%s  [addresses] %s" % (when, names)
    rest = dict((key, value) for key, value in row.items() if key not in ("time", "process", "kind"))
    return "%s  [%s] %s" % (when, kind, mask(json.dumps(rest, ensure_ascii=False))[:400])


def last_attempt(rows):
    """最后一次 cast.start 起到文件末尾；没有 cast.start 时返回空。连同它前面紧挨着的那条挑地址的记录。"""
    start = None
    for index, row in enumerate(rows):
        if note_of(row)[0] == "cast.start":
            start = index
    if start is None:
        return []
    if start > 0 and note_of(rows[start - 1])[0] == "carplay.same_device.local_address":
        start -= 1
    return rows[start:]


def report_attempt(rows, whole):
    began = None
    for row in rows:
        if note_of(row)[0] == "cast.start":
            began = moment(row.get("time"))
            break
    print("== 这一遍走到哪 ==")
    reached = None
    for name, topic, wanted in MILESTONES:
        # 身份那一条是启动时记的，在整份记录里找；别的只在这一遍里找。
        pool = whole if topic == "carplay.identity" else rows
        found = None
        for row in pool:
            got, fields = note_of(row)
            if got == topic and all(fields.get(key) == value for key, value in wanted.items()):
                found = row
                break
        if found is None:
            print("  ·  %s（%s）" % (name, topic))
            continue
        offset = ""
        when = moment(found.get("time"))
        if began is not None and when is not None and topic != "carplay.identity":
            offset = "  +%.3f 秒" % (when - began).total_seconds()
        print("  ✓  %s（%s）%s" % (name, topic, offset))
        reached = name
    print("最后走到：%s" % (reached or "一步都没有"))

    ends = [row for row in rows if note_of(row)[0] == "cast.end"]
    if ends:
        print("结束：" + line_of(ends[-1]))
    else:
        print("结束：没有 cast.end 这一条（到取记录的时候还没结束，或者 App 退出了）")
    trouble = [row for row in rows if note_of(row)[0] and TROUBLE.search(note_of(row)[0])]
    if trouble:
        print("== 失败 / 超时 / 被拒 / 被丢的记录 ==")
        for row in trouble:
            print("  " + line_of(row))


def report_crash(path):
    with open(path, encoding="utf-8", errors="replace") as handle:
        text = handle.read()
    head, _, body = text.partition("\n")
    try:
        body = json.loads(body)
    except ValueError:
        print("== 崩溃报告 %s：读不出 ==" % os.path.basename(path))
        return
    images = body.get("usedImages") or []

    def frame_text(frame):
        index = frame.get("imageIndex", 0)
        image = images[index].get("name", "?") if index < len(images) else "?"
        return "%s  %s" % (image, frame.get("symbol") or "+%s" % frame.get("imageOffset"))

    exception = body.get("exception") or {}
    crashed = None
    for thread in body.get("threads") or []:
        if thread.get("triggered"):
            crashed = thread
    print("== 崩溃报告 %s ==" % os.path.basename(path))
    print("时间 %s｜异常 %s %s" % (str(body.get("captureTime", ""))[:23], exception.get("type"), exception.get("signal")))
    if crashed is not None:
        main = "是" if crashed.get("queue") == "com.apple.main-thread" else "不是"
        print("崩的线程：队列 %s（%s主线程）" % (crashed.get("queue"), main))
    last = body.get("lastExceptionBacktrace") or []
    frames = last if last else ((crashed or {}).get("frames") or [])
    print("最后一次异常的调用栈：" if last else "崩的线程的调用栈：")
    for index, frame in enumerate(frames[:20]):
        print("  %2d %s" % (index, frame_text(frame)))


def main():
    if len(sys.argv) != 2 or not os.path.isdir(sys.argv[1]):
        print(__doc__.strip().split("\n\n")[1])
        return 2
    directory = sys.argv[1]
    current = load(os.path.join(directory, "app.jsonl"))
    previous = load(os.path.join(directory, "app.previous.jsonl"))

    rows, source = current, "app.jsonl"
    attempt = last_attempt(current)
    if not attempt and last_attempt(previous):
        # 这一次启动里没有投屏、上一次有：多半是投着投着 App 退出、又被重新打开了。
        rows, source, attempt = previous, "app.previous.jsonl", last_attempt(previous)

    zone = zone_of(rows)
    print("== 时间线（%s，%d 条%s）==" % (source, len(rows), "；时刻是本机时区 %s" % zone if zone else ""))
    for row in rows:
        print(line_of(row))
    if attempt:
        report_attempt(attempt, rows)
    else:
        print("== 这两份记录里都没有 cast.start：没有开始过投屏 ==")
    for name in sorted(os.listdir(directory)):
        if name.endswith(".ips"):
            report_crash(os.path.join(directory, name))
    return 0


if __name__ == "__main__":
    sys.exit(main())
