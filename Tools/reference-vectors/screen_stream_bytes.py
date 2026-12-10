#!/usr/bin/env python3
"""独立构造一段画面通道上的字节流，给
Tests/CarPlayScreenStreamTests/ScreenStreamReferenceBytesTests.swift 当输入和期望值。

用法：python3 Tools/reference-vectors/screen_stream_bytes.py        （要装 Python 的 cryptography 库）

这里不调用被测 Swift 代码。手机是发的一方，所以这份脚本按协议格式独立构造发送端字节流用于交叉验证：
- 密钥 = HKDF-SHA512(验证得到的共享值, 盐 "DataStream-Salt" + 流号的十进制无符号写法,
  信息 "DataStream-Output-Encryption-Key")，32 字节。
- 一条记录 = 128 字节的头 + 正文。头的前 4 字节是正文长度（小端），第 5 个字节是记录种类。
- 种类 0：加密的画面。ChaCha20-Poly1305，随机数 = 4 个零字节 + 8 字节小端的计数（只有种类 0 的记录让它加一），
  附加数据 = 整个 128 字节的头，正文 = 密文 + 16 字节的校验。明文是「4 字节大端长度 + 一个 NAL」连着排，
  或者已经是带起始码的写法。
- 种类 1：不加密的配置记录（参数集）。可以是光的一条记录，也可以包在一个带 "avcC" / "hvcC" 字样的盒子里；
  正文是空的就跳过。
- 别的种类：没有画面，跳过。
"""
import hashlib
import hmac

from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

SECRET = bytes(range(0x60, 0x80))
# 最高位是 1 的流号：盐里写的是无符号的十进制数。
CONNECTION = 0x8000000000000001

SPS = bytes.fromhex("6764001fac2b")
PPS = bytes.fromhex("68ee3cb0")
SEI = bytes.fromhex("0605ffee")
IDR = bytes.fromhex("6588840a0b0c")
P_FRAME = bytes.fromhex("419a0102")
VPS_H265 = bytes.fromhex("40010c01ff")
SPS_H265 = bytes.fromhex("42010101")
PPS_H265 = bytes.fromhex("4401c172")
IRAP_H265 = bytes.fromhex("2601af0d0e")


def hkdf_sha512(secret, salt, info, length=32):
    pseudo = hmac.new(salt, secret, hashlib.sha512).digest()
    block, output, counter = b"", b"", 1
    while len(output) < length:
        block = hmac.new(pseudo, block + info + bytes([counter]), hashlib.sha512).digest()
        output += block
        counter += 1
    return output[:length]


def key_for(connection):
    return hkdf_sha512(SECRET, b"DataStream-Salt" + str(connection).encode(), b"DataStream-Output-Encryption-Key")


def header(length, kind, stamp):
    """128 字节的头。长度和种类之外的字节没有依据，这里填上非零的值，只为了让「附加数据是整个头」对不上时会红。"""
    head = bytearray(128)
    head[0:4] = length.to_bytes(4, "little")
    head[4] = kind
    head[8:16] = stamp.to_bytes(8, "little")
    head[127] = 0x7F
    return bytes(head)


def length_prefixed(*units):
    return b"".join(len(unit).to_bytes(4, "big") + unit for unit in units)


def start_coded(*units):
    return b"".join(b"\x00\x00\x00\x01" + unit for unit in units)


def avc_record(sps, pps):
    return bytes([1, sps[1], sps[2], sps[3], 0xFF, 0xE1]) + len(sps).to_bytes(2, "big") + sps + bytes([1]) + \
        len(pps).to_bytes(2, "big") + pps


def hevc_record(vps, sps, pps):
    head = bytearray(23)
    head[0] = 1
    head[21] = 0xF3  # 低两位是 11：NAL 长度占 4 字节
    head[22] = 3
    body = bytes(head)
    for kind, unit in ((32, vps), (33, sps), (34, pps)):
        body += bytes([0x80 | kind]) + (1).to_bytes(2, "big") + len(unit).to_bytes(2, "big") + unit
    return body


class Stream:
    def __init__(self, connection):
        self.cipher = ChaCha20Poly1305(key_for(connection))
        self.counter = 0
        self.stamp = 0x1000

    def plain(self, kind, body):
        self.stamp += 1
        return header(len(body), kind, self.stamp) + body

    def picture(self, plaintext):
        self.stamp += 1
        head = header(len(plaintext) + 16, 0, self.stamp)
        nonce = bytes(4) + self.counter.to_bytes(8, "little")
        self.counter += 1
        return head + self.cipher.encrypt(nonce, plaintext, head)


def show(name, data):
    print(f"{name}（{len(data)} 字节）")
    digits = data.hex()
    for start in range(0, len(digits), 96):
        print("    " + digits[start:start + 96])


if __name__ == "__main__":
    h264 = Stream(CONNECTION)
    records = [
        ("配置记录（光的一条）", h264.plain(1, avc_record(SPS, PPS)), start_coded(SPS, PPS)),
        ("画面：补充信息 + 关键帧，长度前缀的写法", h264.picture(length_prefixed(SEI, IDR)), start_coded(SEI, IDR)),
        ("别的种类的记录：跳过，计数不动", h264.plain(2, b"\xaa\xbb\xcc"), None),
        ("画面：已经带起始码的写法", h264.picture(start_coded(P_FRAME)), start_coded(P_FRAME)),
        ("正文是空的配置记录：跳过", h264.plain(1, b""), None),
        ("配置记录（包在盒子里）", h264.plain(1, (8 + 19).to_bytes(4, "big") + b"avcC" + avc_record(SPS, PPS)),
         start_coded(SPS, PPS)),
        ("画面：计数到 2", h264.picture(length_prefixed(P_FRAME)), start_coded(P_FRAME)),
    ]
    print("== H.264，流号", CONNECTION)
    show("这一段流", b"".join(record for _, record, _ in records))
    for name, record, expected in records:
        print(f"-- {name}：记录 {len(record)} 字节，" + ("解出 " + expected.hex() if expected is not None else "不出东西"))

    h265 = Stream(7)
    records = [
        ("配置记录（光的一条，H.265）", h265.plain(1, hevc_record(VPS_H265, SPS_H265, PPS_H265)),
         start_coded(VPS_H265, SPS_H265, PPS_H265)),
        ("画面：关键帧", h265.picture(length_prefixed(IRAP_H265)), start_coded(IRAP_H265)),
    ]
    print("== H.265，流号 7")
    show("这一段流", b"".join(record for _, record, _ in records))
    for name, record, expected in records:
        print(f"-- {name}：记录 {len(record)} 字节，解出 {expected.hex()}")
