#!/usr/bin/env python3
"""按 iAP2 协议报文布局独立算出各报文的字节，给 Tests/CarPlaySameDeviceTests/IAP2ReferenceBytesTests.swift 当期望值。

用法：python3 Tools/reference-vectors/iap2_bytes.py

这里不调用被测编码器，独立另算一遍作为期望值：
- 链路包：FF 5A、2 字节大端总长、控制位、序号、确认号、会话号、头校验和；有载荷时后面是载荷和载荷校验和。
  校验和是「加起来模 256 得 0」的那个字节。
- 参数：2 字节大端总长（含这 4 字节头）、2 字节大端编号、值。文字以一个零字节结尾。组的值是它的子参数接起来。
- 控制消息：40 40、2 字节大端总长、2 字节大端消息号、参数。
"""


def tlv(number, value):
    return (len(value) + 4).to_bytes(2, "big") + number.to_bytes(2, "big") + value


def text(number, string):
    return tlv(number, string.encode() + b"\0")


def group(number, items):
    return tlv(number, b"".join(items))


def message(number, parameters):
    body = b"".join(parameters)
    return b"\x40\x40" + (len(body) + 6).to_bytes(2, "big") + number.to_bytes(2, "big") + body


def checksum(data):
    return (-sum(data)) & 0xFF


def packet(control, sequence, acknowledgement, session, payload=b""):
    total = 9 + (len(payload) + 1 if payload else 0)
    head = b"\xff\x5a" + total.to_bytes(2, "big") + bytes([control, sequence, acknowledgement, session])
    head += bytes([checksum(head)])
    return head + (payload + bytes([checksum(payload)]) if payload else b"")


def identification(name, device_id, model="CP-Receiver-1", maker="OEM"):
    mac = bytes(int(part, 16) for part in device_id.split(":"))
    return message(0x1D01, [
        text(0, name), text(1, model), text(2, maker), text(3, "SN000001"), text(4, "1.0.0"), text(5, "1.0.0"),
        tlv(6, bytes([0x43, 1])), tlv(7, bytes([0x43, 0])), tlv(8, bytes([0])), tlv(9, bytes([0, 0])),
        text(12, "en"), text(13, "en"),
        group(16, [tlv(0, bytes([0, 1])), text(1, "USBHost"), tlv(2, b""), tlv(3, bytes([1])), tlv(4, b"")]),
        group(17, [tlv(0, bytes([0, 2])), text(1, "Bluetooth"), tlv(2, b""), tlv(3, mac)]),
        group(24, [tlv(0, bytes([0, 3])), text(1, "WiFiCarPlay"), tlv(2, b""), tlv(4, b"")]),
    ])


def start_session(address, port, device_id, wifi=None):
    fields = [group(0, [text(0, address)])]
    if wifi:
        ssid, password, channel = wifi
        fields.append(group(1, [
            text(0, ssid), text(1, password), tlv(2, bytes([channel])), text(3, address),
            tlv(4, bytes([2 if password else 0])),
        ]))
    fields += [tlv(2, bytes([0, 0, port >> 8, port & 0xFF])), text(3, device_id), text(4, ""), text(5, "509.11")]
    return message(0x4301, fields)


SYN_PAYLOAD = bytes([1, 5, 8, 0, 7, 0xD0, 0, 0xFA, 3, 3, 1, 0, 1])
DEVICE = "02:43:4C:53:44:01"

VECTORS = {
    "在线探测": bytes([0xFF, 0x55, 0x02, 0x00, 0xEE, 0x10]),
    "第一个 SYN（序号 0x10）": packet(0x80, 0x10, 0, 0, SYN_PAYLOAD),
    "对手机 SYN（序号 0x2A）的确认": packet(0x40, 0x10, 0x2A, 0),
    "对 0xAA00（序号 0x2B）的确认": packet(0x40, 0x10, 0x2B, 0),
    "0xAA01（序号 0x11，会话 4，证书链 DEADBEEF）": packet(
        0x40, 0x11, 0x2B, 4, message(0xAA01, [tlv(0, bytes.fromhex("deadbeef"))])),
    "识别报文": identification("CastLink", DEVICE),
    "发起会话，不带 Wi-Fi 组": start_session("192.168.1.23", 7000, DEVICE),
    "发起会话，带 Wi-Fi 组（CarAP / password123 / 36）": start_session(
        "192.168.1.23", 7000, DEVICE, ("CarAP", "password123", 36)),
    "发起会话，没有密码的网络（Guest / 149）": start_session("172.20.10.1", 7000, DEVICE, ("Guest", "", 149)),
}

if __name__ == "__main__":
    for name, value in VECTORS.items():
        print(f"{name}（{len(value)} 字节）")
        digits = value.hex()
        for start in range(0, len(digits), 96):
            print("    " + digits[start:start + 96])
