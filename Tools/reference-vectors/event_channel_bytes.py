#!/usr/bin/env python3
"""独立算出 CarPlay 事件通道的期望字节，给
Tests/CastLinkCoreTests/CarPlayEventChannelReferenceTests.swift 当期望值。

用法：python3 Tools/reference-vectors/event_channel_bytes.py

本脚本不调用任何 Swift 代码，按协议布局独立另算一遍作为期望值：
- 事件通道加密密钥：HKDF-SHA512(secret, salt="Events-Salt",
  info="Events-Write-Encryption-Key" / "Events-Read-Encryption-Key", len=32)
- HID 描述符：触控数字化仪（2 槽，按分辨率参数化）、旋钮、多媒体消费控制、电话键
- HID 上报字节：
  - 触控 12 字节：每槽 6 字节 [slot, tip(0|1), xL, xH, yL, yH]
  - 旋钮 4 字节：[select | home<<1 | back<<2, 0, 0, wheel(int8)]，瞬时键后紧跟 [0, 0, 0, 0] 释放
  - 多媒体 1 字节：[index]（1=play, 2=pause, 3=playPause, 4=next, 5=previous），后紧跟 [0x00] 释放
- 事件通道 POST /command RTSP/1.0 报文头顺序与正文二进制 plist 结构
"""

import hashlib
import hmac
import plistlib
import struct


def hkdf_sha512(ikm: bytes, salt: bytes, info: bytes, length: int = 32) -> bytes:
    prk = hmac.new(salt, ikm, hashlib.sha512).digest()
    okm = b""
    t = b""
    counter = 1
    while len(okm) < length:
        t = hmac.new(prk, t + info + bytes([counter]), hashlib.sha512).digest()
        okm += t
        counter += 1
    return okm[:length]


def touch_descriptor(width: int, height: int, slots: int = 2) -> bytes:
    finger = bytes([
        # 「第几个触点」（09 38）后面紧跟它自己的取值范围 15 00 25 01（0…1），整张一共 117 字节；
        # 对照的那一份没有这四个字节（109 字节）。不写的话
        # 第二指的这一项接着用头一指纵坐标的上限（画面的高），8 位装不下。
        0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02, 0x09, 0x38, 0x15, 0x00, 0x25, 0x01, 0x75, 0x08, 0x95, 0x01,
        0x81, 0x02,
        0x15, 0x00, 0x25, 0x01, 0x09, 0x33, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02, 0x95, 0x07, 0x81, 0x03,
        0x05, 0x01, 0x26, width & 0xFF, (width >> 8) & 0xFF,
        0x09, 0x30, 0x75, 0x10, 0x95, 0x01, 0x81, 0x02,
        0x26, height & 0xFF, (height >> 8) & 0xFF,
        0x09, 0x31, 0x81, 0x02, 0xC0,
    ])
    return bytes([0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01]) + (finger * slots) + bytes([0xC0])


KNOB_DESCRIPTOR = bytes([
    0x05, 0x01, 0x09, 0x08, 0xA1, 0x01,
    0x05, 0x09, 0x09, 0x01, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02,
    0x05, 0x0C, 0x0A, 0x23, 0x02, 0x0A, 0x24, 0x02, 0x95, 0x02, 0x81, 0x02,
    0x95, 0x05, 0x81, 0x01,
    0x05, 0x01, 0x09, 0x01, 0xA1, 0x00,
    0x09, 0x30, 0x09, 0x31, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x02, 0x81, 0x02, 0xC0,
    0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06, 0xC0,
])

MEDIA_DESCRIPTOR = bytes([
    0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01, 0x15, 0x00, 0x25, 0x06, 0x05, 0x0C,
    0x0A, 0x00, 0x00, 0x0A, 0xB0, 0x00, 0x0A, 0xB1, 0x00, 0x0A, 0xCD, 0x00,
    0x0A, 0xB5, 0x00, 0x0A, 0xB6, 0x00, 0x0A, 0x9E, 0x02,
    0x75, 0x08, 0x95, 0x01, 0x81, 0x00, 0xC0,
])

TELEPHONY_DESCRIPTOR = bytes([
    0x05, 0x0B, 0x09, 0x07, 0xA1, 0x01, 0x15, 0x00, 0x25, 0x11, 0x05, 0x0B,
    0x09, 0x00, 0x09, 0x20, 0x09, 0x21, 0x09, 0x26, 0x09, 0x2F,
    0x09, 0xB0, 0x09, 0xB1, 0x09, 0xB2, 0x09, 0xB3, 0x09, 0xB4, 0x09, 0xB5,
    0x09, 0xB6, 0x09, 0xB7, 0x09, 0xB8, 0x09, 0xB9, 0x09, 0xBA, 0x09, 0xBB,
    0x05, 0x07, 0x09, 0x2A,
    0x75, 0x08, 0x95, 0x01, 0x81, 0x00, 0xC0,
])


def touch_report(contacts: dict[int, tuple[bool, int, int]], slots: int = 2) -> bytes:
    out = bytearray()
    for slot in range(slots):
        if slot in contacts:
            down, x, y = contacts[slot]
            out += struct.pack("<BBHH", slot, 1 if down else 0, x, y)
        else:
            out += struct.pack("<BBHH", slot, 0, 0, 0)
    return bytes(out)


def knob_report(select: bool = False, home: bool = False, back: bool = False, wheel: int = 0) -> bytes:
    buttons = (1 if select else 0) | (2 if home else 0) | (4 if back else 0)
    return struct.pack("<BBBb", buttons, 0, 0, wheel)


def command_frame(payload: dict, cseq: int) -> bytes:
    body = plistlib.dumps(payload, fmt=plistlib.FMT_BINARY)
    header = (
        f"POST /command RTSP/1.0\r\n"
        f"Content-Type: application/x-apple-binary-plist\r\n"
        f"Content-Length: {len(body)}\r\n"
        f"CSeq: {cseq}\r\n\r\n"
    ).encode("utf-8")
    return header + body


def main() -> None:
    secret = bytes(range(1, 33))
    print("secret =", secret.hex())
    print(
        "events_write_key =",
        hkdf_sha512(secret, b"Events-Salt", b"Events-Write-Encryption-Key", 32).hex(),
    )
    print(
        "events_read_key =",
        hkdf_sha512(secret, b"Events-Salt", b"Events-Read-Encryption-Key", 32).hex(),
    )
    print("touch_desc_1920x1080 =", touch_descriptor(1920, 1080).hex())
    print("touch_desc_2016x756 =", touch_descriptor(2016, 756).hex())
    print("knob_desc =", KNOB_DESCRIPTOR.hex())
    print("media_desc =", MEDIA_DESCRIPTOR.hex())
    print("telephony_desc =", TELEPHONY_DESCRIPTOR.hex())

    print("touch_single_down =", touch_report({0: (True, 960, 540)}).hex())
    print("touch_two_finger =", touch_report({0: (True, 600, 500), 1: (True, 1300, 500)}).hex())
    print("touch_lift_slot0 =", touch_report({0: (False, 600, 500), 1: (True, 1300, 500)}).hex())
    print("touch_all_up =", touch_report({}).hex())

    print("knob_home =", knob_report(home=True).hex())
    print("knob_back =", knob_report(back=True).hex())
    print("knob_select =", knob_report(select=True).hex())
    print("knob_cw =", knob_report(wheel=1).hex())
    print("knob_ccw =", knob_report(wheel=-1).hex())
    print("knob_neutral =", knob_report().hex())

    for label, payload in [
        ("cmd_siri_down", {"type": "requestSiri", "params": {"siriAction": 2}}),
        ("cmd_siri_up", {"type": "requestSiri", "params": {"siriAction": 3}}),
        ("cmd_night_true", {"type": "setNightMode", "params": {"nightMode": True}}),
        ("cmd_night_false", {"type": "setNightMode", "params": {"nightMode": False}}),
        ("cmd_force_kf", {"type": "forceKeyFrame"}),
    ]:
        frame = command_frame(payload, cseq=1)
        head, _ = frame.split(b"\r\n\r\n", 1)
        print(f"{label}_head =", repr(head.decode("utf-8")))


if __name__ == "__main__":
    main()
