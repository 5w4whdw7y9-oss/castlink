#!/usr/bin/env python3
"""我们写给手机的二进制 plist（`/info`、SETUP 和 `/feedback` 的应答），拿另一份实现核两样，
给 Tests/CarPlayReceiverControlTests/BinaryPlistWriterReferenceBytesTests.swift 当期望值。

用法：python3 Tools/reference-vectors/plist_writer_bytes.py <参考源码目录>
      （`/info` 里三个固定的 HID 描述符字节从传入的参考源码目录读取，同 info_content.py）

核的三样：
1. **读得回来**：这里写出的每一份，都交给 Python 标准库的 plistlib 读一遍，读出来的要和写进去的相等。plistlib 是和我们
   无关的一份读法——手机上读这些应答的是系统的读法，我们没法直接跑，这是手边最近的替身。
2. **系统的读法开读之前的那几条检查过得去**（`system_reader_refuses`）：苹果公开的那份实现在读任何对象之前先核尾部，
   不过的整份不认。plistlib 不查这些，所以另核。其中一条我们原先不满足：编号的宽度它要求「放得下的数比对象个数多」，
   正好 256 个对象、编号用 1 个字节的不认——我们原先按最大的编号（255）挑宽度，写的就是 1 个字节。
3. **字节对得上**：这里的 `write` 是照同一种排法另写的一份（Python），Swift 那边的用例拿 `BinaryPlist.serialize` 的输出
   和它逐字节比。三样都过，才说明 Swift 写出的那些字节 plistlib 读得回来、系统的那几条检查也过得去。

排法（这个格式允许别的排法，下面只是我们用的这一种）：不去重；先给自己编号，再按先后给里面的编号（数组按元素先后；
字典按键排序，先全部的键、再全部的值）；顶对象是 0 号；编号的宽度按对象个数挑、偏移的宽度按偏移表的位置挑，都是
放得下的最小宽度（1 / 2 / 4 / 8 字节，和苹果自己写的时候一样）；
整数非负的用放得下的最小宽度，负数 8 字节，不小于 2^63 的 16 字节；文字全是 ASCII 的按字节写，否则按 UTF-16 大端写。

小的几份打印整串十六进制；大的打印「长度 + FNV-1a 64 位」，Swift 那边同样算。
"""
import os
import plistlib
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import info_content  # noqa: E402


def width(value):
    for size in (1, 2, 4):
        if value < 1 << (8 * size):
            return size
    return 8


def integer(value):
    """一个整数对象（也用来写超过 14 的长度）。"""
    if value < 0:
        return b"\x13" + struct.pack(">q", value)
    if value >= 1 << 63:
        return b"\x14" + value.to_bytes(16, "big")
    size = width(value)
    return bytes([0x10 | {1: 0, 2: 1, 4: 2, 8: 3}[size]]) + value.to_bytes(size, "big")


def head(kind, count):
    """对象头：种类在高半字节，个数在低半字节；放不下（15 以上）时低半字节写 15，后面跟一个整数对象。"""
    if count < 15:
        return bytes([kind | count])
    return bytes([kind | 0x0F]) + integer(count)


def write(document):
    nodes = []

    def build(value):
        index = len(nodes)
        nodes.append(None)
        if isinstance(value, list):
            nodes[index] = ("array", [build(item) for item in value])
        elif isinstance(value, dict):
            keys = sorted(value)
            refs = [build(key) for key in keys]
            refs += [build(value[key]) for key in keys]
            nodes[index] = ("dict", refs)
        else:
            nodes[index] = ("leaf", value)
        return index

    build(document)
    ref_size = width(len(nodes))

    def encode(node):
        kind, payload = node
        if kind == "array":
            return head(0xA0, len(payload)) + b"".join(ref.to_bytes(ref_size, "big") for ref in payload)
        if kind == "dict":
            return head(0xD0, len(payload) // 2) + b"".join(ref.to_bytes(ref_size, "big") for ref in payload)
        if payload is True:
            return b"\x09"
        if payload is False:
            return b"\x08"
        if isinstance(payload, int):
            return integer(payload)
        if isinstance(payload, float):
            return b"\x23" + struct.pack(">d", payload)
        if isinstance(payload, (bytes, bytearray)):
            return head(0x40, len(payload)) + bytes(payload)
        if isinstance(payload, str):
            if payload.isascii():
                return head(0x50, len(payload)) + payload.encode("ascii")
            units = payload.encode("utf-16-be")
            return head(0x60, len(units) // 2) + units
        raise TypeError(type(payload))

    out = bytearray(b"bplist00")
    offsets = []
    for node in nodes:
        offsets.append(len(out))
        out += encode(node)
    table = len(out)
    offset_size = width(table)
    for offset in offsets:
        out += offset.to_bytes(offset_size, "big")
    out += bytes(6) + bytes([offset_size, ref_size])
    out += len(nodes).to_bytes(8, "big") + bytes(8) + table.to_bytes(8, "big")
    return bytes(out)


def system_reader_refuses(data):
    """系统二进制 plist 读取器开读之前对整份的检查：返回没过的那一条，都过是 None。

    依据公开的二进制 plist 尾部校验逻辑独立另写一份预检；手机上的系统实现是否完全一致，无从核对。
    """
    if len(data) < 32 + 8 + 1 or data[:7] != b"bplist0":
        return "太短，或者开头不是 bplist0"
    offset_size, ref_size = data[-26], data[-25]
    count = int.from_bytes(data[-24:-16], "big")
    top = int.from_bytes(data[-16:-8], "big")
    table = int.from_bytes(data[-8:], "big")
    if count < 1:
        return "一个对象都没有"
    if top >= count:
        return "顶对象的编号不在范围里"
    if table < 9:
        return "偏移表前面不足 9 个字节"
    if len(data) - 32 <= table:
        return "偏移表的位置在尾部或更后面"
    if offset_size < 1 or ref_size < 1:
        return "宽度是 0"
    if 8 + (table - 8) + count * offset_size + 32 != len(data):
        return "各段加起来不等于总长"
    if ref_size < 8 and (1 << (8 * ref_size)) <= count:
        return "编号的宽度放得下的数不比对象个数多（%d 个对象，编号 %d 字节）" % (count, ref_size)
    if offset_size < 8 and (1 << (8 * offset_size)) <= table:
        return "偏移的宽度够不到偏移表"
    offsets = [int.from_bytes(data[table + i * offset_size:table + (i + 1) * offset_size], "big") for i in range(count)]
    if any(offset > table - 1 for offset in offsets):
        return "有对象的偏移落在偏移表里或更后面"
    if offsets[top] < 8:
        return "顶对象的偏移在开头的 8 个字节里"
    return None


def fnv1a64(data):
    value = 0xCBF29CE484222325
    for byte in data:
        value = ((value ^ byte) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return value


def checked(name, document):
    """写出来，交给 plistlib 读回去比一遍。"""
    data = write(document)
    refused = system_reader_refuses(data)
    assert refused is None, "%s：系统的读法不认——%s" % (name, refused)
    back = plistlib.loads(data, fmt=plistlib.FMT_BINARY)
    assert back == document, "%s：plistlib 读回来的和写进去的不一样" % name
    assert type_shape(back) == type_shape(document), "%s：读回来的类型不一样" % name
    return data


def type_shape(value):
    """值相等但类型不同的（True 和 1、1 和 1.0）也要分得开。"""
    if isinstance(value, dict):
        return {key: type_shape(item) for key, item in value.items()}
    if isinstance(value, list):
        return [type_shape(item) for item in value]
    return type(value).__name__


SMALL = [
    ("真假和小整数", {"t": True, "f": False, "zero": 0, "one": 1, "byte": 255}),
    ("整数各种宽度的边", [256, 65535, 65536, 4294967295, 4294967296, 9223372036854775807]),
    ("负数和放不进有符号 64 位的", [-1, -9223372036854775808, 9223372036854775808, 18446744073709551615]),
    ("小数", [0.0, 1.5, -2.25]),
    ("文字", ["", "CastLink", "CastLink 触控屏", "🚗", "a" * 14, "a" * 15, "a" * 16, "旋" * 15]),
    ("字节", [b"", bytes(range(14)), bytes(range(15)), bytes(range(16))]),
    ("个数在 14、15、16 的数组", [list(range(14)), list(range(15)), list(range(16))]),
    ("十五个键的字典", {"k%02d" % index: index for index in range(15)}),
    ("嵌套", {"streams": [{"type": 110, "dataPort": 7100}, {"type": 100, "dataPort": 7200, "controlPort": 7201}],
            "eventPort": 7300, "timingPort": 7400, "enabledFeatures": ["hevc", "viewAreas"]}),
    ("空的", {}),
    ("空数组", []),
]

LARGE = [
    # 对象个数在 255、256、257：256 个起编号就要 2 个字节（按最大的编号 255 算会以为 1 个字节够）。
    ("二百五十五个对象", list(range(254))),
    ("二百五十六个对象", list(range(255))),
    ("二百五十七个对象", list(range(256))),
    # 偏移表正好落在 255、256、257：256 起偏移就要 2 个字节。一块字节，前面是 8 字节的头和它自己 3 字节的头。
    ("偏移表在 255", bytes(244)),
    ("偏移表在 256", bytes(245)),
    ("偏移表在 257", bytes(246)),
    # 300 个对象：编号要 2 个字节；偏移也过了 255。
    ("三百个数", list(range(1000, 1300))),
    # 一大块字节把偏移表顶到 65535 以外：偏移要 4 个字节。
    ("七万字节", {"blob": bytes(index % 251 for index in range(70000)), "after": "x"}),
]


def main(argv):
    if len(argv) != 2:
        sys.exit(__doc__)
    source = open(argv[1].rstrip("/") + "/App/CarPlayInfo.swift").read()
    descriptors = {
        "knob": info_content.fixed_descriptor(source, "knobDescriptor"),
        "media": info_content.fixed_descriptor(source, "mediaDescriptor"),
        "telephony": info_content.fixed_descriptor(source, "telephonyDescriptor"),
    }
    print("== 小的（整串）")
    for name, document in SMALL:
        print("%s = %s" % (name, checked(name, document).hex()))
    print("== 大的（长度 FNV-1a）")
    large = list(LARGE)
    for label, audio, hevc in (("/info 带声音、H.264", True, False), ("/info 不带声音、H.265", False, True)):
        large.append((label, info_content.info(1920, 1080, 60, audio, hevc, "CastLink", "02:43:4C:53:44:01", descriptors)))
    for name, document in large:
        data = checked(name, document)
        print("%s = %d %016x" % (name, len(data), fnv1a64(data)))


if __name__ == "__main__":
    main(sys.argv)
