#!/usr/bin/env python3
"""给 libFuzzer 备起步的输入：用例的那两份对照数据（真工具打的包、zlib 压的码流），每份前面加一个字节挑入口。

用法：seed_corpus.py <Tests/ArchiveReadingTests/Resources> <输出目录>      （平时经 run.sh libfuzzer 调）
头一个字节的意思见 FuzzEntry.swift：0 / 1 整个读（默认的上限 / 很紧的上限），2 只解 deflate，3 只解 gzip 的一段。
"""
import base64
import hashlib
import os
import sys


def main():
    resources, out = sys.argv[1], sys.argv[2]
    count = 0

    def put(mode, data):
        nonlocal count
        blob = bytes([mode]) + data
        with open(os.path.join(out, hashlib.sha1(blob).hexdigest()), "wb") as handle:
            handle.write(blob)
        count += 1

    with open(os.path.join(resources, "archives.txt"), encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("#"):
                continue
            data = base64.b64decode(line.rstrip("\n").split("\t")[3])
            put(0, data)
            put(1, data)
            if data[:2] == b"\x1f\x8b":
                put(3, data)
    with open(os.path.join(resources, "deflate.txt"), encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("#"):
                continue
            data = base64.b64decode(line.rstrip("\n").split("\t")[2])
            if len(data) < 4000:
                put(2, data)
    print(f"起步的输入 {count} 份")


if __name__ == "__main__":
    main()
