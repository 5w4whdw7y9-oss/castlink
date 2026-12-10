#!/usr/bin/env python3
"""拿 zlib 当对照，测自己写的 deflate / gzip 解压：同一份输入，两边「收不收、解出什么、用掉几个字节」要一样。

用法：differential.py <probe> inflate|gzip <轮数> [种子]      （平时经 run.sh differential 调）
每一轮：现造一份内容，用 zlib 以随机的档位压出来，再照几种办法改坏；好的和改坏的都喂给两边比。
内容都是现编的字节，不读任何文件。
"""
import random
import struct
import subprocess
import sys
import zlib

WORDS = [b"certificate", b"private", b"key", b"\x30\x82", b"\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x07\x02",
         b"Apple", b"\x00\x00\x00\x00", b"MFi", b"\xa0\x03\x02\x01\x02", b"0123456789", b"\xff" * 7, b" "]


def content(rng):
    kind = rng.randrange(7)
    size = rng.choice([0, 1, 2, 3, 17, 97, 300, 1200, 4000, 20000, 70000])
    if kind == 6:
        # 隔得很远再重复一遍：往回抄的距离走到 32768 那一头
        block = rng.randbytes(rng.choice([1000, 8000, 32767, 32768, 32769, 40000]))
        return block * rng.choice([2, 3])
    if kind == 0:
        return rng.randbytes(size)
    if kind == 1:
        return bytes([rng.randrange(4)]) * size
    if kind == 2:
        out = bytearray()
        while len(out) < size:
            out += rng.choice(WORDS)
        return bytes(out[:size])
    if kind == 3:
        out = bytearray()
        while len(out) < size:
            out += rng.randbytes(rng.randrange(1, 40)) if rng.random() < 0.5 else rng.choice(WORDS) * rng.randrange(1, 9)
        return bytes(out[:size])
    if kind == 4:
        alphabet = rng.randbytes(rng.randrange(1, 20))
        return bytes(rng.choice(alphabet) for _ in range(size))
    return bytes((i * i >> rng.randrange(8)) & 0xFF for i in range(size))


def compress(rng, data, wbits):
    level = rng.choice([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
    strategy = rng.choice([zlib.Z_DEFAULT_STRATEGY, zlib.Z_FILTERED, zlib.Z_HUFFMAN_ONLY, zlib.Z_RLE, zlib.Z_FIXED])
    mem = rng.choice([1, 4, 8, 9])
    c = zlib.compressobj(level, zlib.DEFLATED, wbits, mem, strategy)
    out = bytearray()
    at = 0
    while at < len(data):
        step = rng.choice([1, 7, 100, 1000, len(data)])
        out += c.compress(data[at:at + step])
        at += step
        if rng.random() < 0.15:
            out += c.flush(rng.choice([zlib.Z_SYNC_FLUSH, zlib.Z_FULL_FLUSH, zlib.Z_BLOCK, zlib.Z_PARTIAL_FLUSH]))
    out += c.flush()
    return bytes(out)


def mutate(rng, data):
    data = bytearray(data)
    for _ in range(rng.choice([1, 1, 1, 2, 3, 8])):
        how = rng.randrange(8)
        if not data:
            data += rng.randbytes(rng.randrange(1, 9))
            continue
        at = rng.randrange(len(data))
        if how == 0:
            data[at] ^= 1 << rng.randrange(8)
        elif how == 1:
            data[at] = rng.randrange(256)
        elif how == 2:
            del data[at:]
        elif how == 3:
            del data[at:at + rng.randrange(1, 9)]
        elif how == 4:
            data[at:at] = rng.randbytes(rng.randrange(1, 9))
        elif how == 5:
            other = rng.randrange(len(data))
            data[at:at] = data[other:other + rng.randrange(1, 64)]
        elif how == 6:
            data[at] = rng.choice([0, 0xFF, 0x80, 0x7F])
        else:
            # 只改前几个字节：块头和码表在这里，改它最容易走到少见的分支
            at = rng.randrange(min(len(data), 48))
            data[at] ^= 1 << rng.randrange(8)
    return bytes(data)


def oracle(data, wbits):
    d = zlib.decompressobj(wbits)
    try:
        out = d.decompress(data)
    except zlib.error:
        return "fail"
    if not d.eof:
        return "fail"
    return f"ok {len(data) - len(d.unused_data)} {len(out)} {zlib.crc32(out)}"


def main():
    probe, mode, rounds = sys.argv[1], sys.argv[2], int(sys.argv[3])
    seed = int(sys.argv[4]) if len(sys.argv) > 4 else 1
    rng = random.Random(seed)
    wbits = -15 if mode == "inflate" else 31
    cases = []
    for _ in range(rounds):
        good = compress(rng, content(rng), wbits)
        cases.append(good)
        for _ in range(12):
            cases.append(mutate(rng, good))
        if rng.random() < 0.3:
            cases.append(rng.randbytes(rng.randrange(0, 64)))
    framed = b"".join(struct.pack("<I", len(c)) + c for c in cases)
    result = subprocess.run([probe, mode], input=framed, stdout=subprocess.PIPE, check=False)
    if result.returncode != 0:
        print(f"对照程序自己退出了，退出码 {result.returncode}（种子 {seed}）")
        sys.exit(2)
    lines = result.stdout.decode().splitlines()
    assert len(lines) == len(cases), (len(lines), len(cases))
    accepted = 0
    differ = 0
    for index, (case, line) in enumerate(zip(cases, lines)):
        want = oracle(case, wbits)
        got = "fail" if line.startswith("fail") else line
        if want != "fail":
            accepted += 1
        if want != got:
            differ += 1
            if differ <= 5:
                print(f"不一样（种子 {seed} 第 {index} 份，{len(case)} 字节）：zlib={want}｜这里={line}｜{case[:64].hex()}")
    print(f"{mode}｜种子 {seed}｜{len(cases)} 份输入，zlib 收下 {accepted} 份、拒 {len(cases) - accepted} 份｜两边不一样的 {differ} 份")
    sys.exit(1 if differ else 0)


if __name__ == "__main__":
    main()
