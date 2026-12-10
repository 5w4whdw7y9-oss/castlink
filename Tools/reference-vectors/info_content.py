#!/usr/bin/env python3
"""独立组装一份 `GET /info` 的能力表内容，写成「每个顶层键一行」的文本，
给 Tests/CarPlayReceiverControlTests/CarPlayReceiverInfoReferenceTests.swift 当期望值。

用法：python3 Tools/reference-vectors/info_content.py <参考源码目录>
      （目录内须含定义固定 HID 描述符字节的源文件，脚本从那里读取三个固定描述符，不从被测代码取值）

和被测代码独立的一份：键、值、类型按能力表约定构造，
只有品牌字样（型号、厂商、四个 HID 设备名）用我们自己的。
文本的写法：整数十进制、真假 true / false、文字带引号、字节 <十六进制>、字典按键排序。
"""
import re
import sys

DISPLAY = "b7e6c5a0-1111-4000-8000-000000000001"
BRAND = {
    "model": "CastLink1,1", "manufacturer": "CastLink", "touch": "CastLink 触控屏", "knob": "CastLink 旋钮",
    "media": "CastLink 多媒体键", "telephony": "CastLink 电话键",
}


def fixed_descriptor(source, name):
    found = re.search(name + r"[^=]*=\s*Data\(\[(.*?)\]\)", source, re.S)
    return bytes(int(pair, 16) for pair in re.findall(r"0x([0-9a-fA-F]{2})", found.group(1)))


def touch_descriptor(width, height):
    finger = bytes([
        # 「第几个触点」（09 38）后面紧跟它自己的取值范围 15 00 25 01（0…1），整张一共 117 字节；
        # 对照的那一份没有这四个字节（109 字节）。不写的话
        # 第二指的这一项接着用头一指纵坐标的上限（画面的高），8 位装不下。
        0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02, 0x09, 0x38, 0x15, 0x00, 0x25, 0x01, 0x75, 0x08, 0x95, 0x01,
        0x81, 0x02,
        0x15, 0x00, 0x25, 0x01, 0x09, 0x33, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02, 0x95, 0x07, 0x81, 0x03,
        0x05, 0x01, 0x26, width & 0xFF, (width >> 8) & 0xFF,
        0x09, 0x30, 0x75, 0x10, 0x95, 0x01, 0x81, 0x02, 0x26, height & 0xFF, (height >> 8) & 0xFF,
        0x09, 0x31, 0x81, 0x02, 0xC0,
    ])
    return bytes([0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01]) + finger * 2 + bytes([0xC0])


def info(width, height, fps, audio, hevc, name, device_id, descriptors):
    area = {"widthPixels": width, "heightPixels": height, "originXPixels": 0, "originYPixels": 0}
    safe = dict(area, drawUIOutsideSafeArea=True)
    view = dict(area, safeArea=safe)
    width_mm = 200
    height_mm = max(1, int(width_mm * height / width + 0.5))
    display = {
        "uuid": DISPLAY, "type": 110, "maxFPS": ((min(60, max(30, fps)) - 30) + 2) // 5 * 5 + 30,
        "widthPixels": width, "heightPixels": height, "widthPhysical": width_mm, "heightPhysical": height_mm,
        "features": 0x08 | 0x02, "primaryInputDevice": 1,
        "uiAppearanceMode": 0, "uiAppearanceSetting": 0, "mapAppearanceMode": 0, "mapAppearanceSetting": 0,
        "viewAreas": [view], "initialViewArea": 0,
    }
    resource = {
        "resourceID": 1, "transferType": 1, "transferPriority": 100, "takeConstraint": 100,
        "borrowConstraint": 100, "unborrowConstraint": 100,
    }
    modes = {
        "resources": [resource] + ([dict(resource, resourceID=2)] if audio else []),
        "appStates": [
            {"appStateID": 2, "state": False}, {"appStateID": 1, "speechMode": -1},
            {"appStateID": 3, "state": False},
        ],
    }

    def hid(uuid, label, descriptor):
        return {
            "hidProductID": 1, "hidVendorID": 2, "hidCountryCode": 0, "uuid": uuid, "name": label,
            "displayUUID": DISPLAY, "hidDescriptor": descriptor,
        }

    result = {
        "sourceVersion": "509.11",
        "features": 0x615653AEE2 if audio else 0x615653AEE2 & ~0x10004540A00,
        "statusFlags": 4, "model": BRAND["model"], "manufacturer": BRAND["manufacturer"],
        "deviceID": device_id, "bluetoothIDs": [device_id], "name": name, "rightHandDrive": False,
        "keepAliveLowPower": False, "keepAliveSendStatsAsBody": False, "modes": modes,
        "extendedFeatures": ["vocoderInfo", "enhancedRequestCarUI"], "displays": [display],
        "hidDevices": [
            hid("2a2a2a2a", BRAND["touch"], touch_descriptor(width, height)),
            hid("2a2a2a2b", BRAND["knob"], descriptors["knob"]),
            hid("2a2a2a2c", BRAND["media"], descriptors["media"]),
            hid("2a2a2a2d", BRAND["telephony"], descriptors["telephony"]),
        ],
    }
    if hevc:
        result["hevcInfo"] = {}
    if audio:
        profiles = [
            (100, "compatibility", 0x8854, 0x54), (101, "compatibility", 0x8800, 0),
            (100, "default", 0x30000050, 0x30000050), (100, "media", 0x8800, 0), (100, "alert", 0x40008800, 0),
            (100, "telephony", 0x70000150, 0x70000150), (100, "speechRecognition", 0x20000040, 0x20000040),
            (101, "default", 0x40008800, 0), (102, "media", 0xC00000, 0),
        ]
        formats = []
        for kind, audio_type, output, incoming in profiles:
            entry = {"type": kind, "audioType": audio_type, "audioOutputFormats": output}
            if incoming:
                entry["audioInputFormats"] = incoming
            formats.append(entry)
        result["audioFormats"] = formats
        named = [(kind, audio_type) for kind, audio_type, _, _ in profiles[:8]] + [(102, "media"), (102, "default")]
        latency = lambda kind: 200000 if kind == 102 else 50000
        result["audioLatencies"] = [
            {"type": kind, "audioType": audio_type, "inputLatencyMicros": 0, "outputLatencyMicros": latency(kind)}
            for kind, audio_type in named
        ] + [{"type": kind, "inputLatencyMicros": 0, "outputLatencyMicros": latency(kind)} for kind in (100, 101, 102)]
    return result


def canonical(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, str):
        return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
    if isinstance(value, (bytes, bytearray)):
        return "<" + bytes(value).hex() + ">"
    if isinstance(value, list):
        return "[" + ",".join(canonical(item) for item in value) + "]"
    if isinstance(value, dict):
        return "{" + ",".join(f"{key}:{canonical(value[key])}" for key in sorted(value)) + "}"
    raise TypeError(type(value))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    source = open(sys.argv[1].rstrip("/") + "/App/CarPlayInfo.swift").read()
    descriptors = {
        "knob": fixed_descriptor(source, "knobDescriptor"),
        "media": fixed_descriptor(source, "mediaDescriptor"),
        "telephony": fixed_descriptor(source, "telephonyDescriptor"),
    }
    for label, audio, hevc in (("带声音、H.264", True, False), ("不带声音、H.265", False, True)):
        content = info(1920, 1080, 60, audio, hevc, "CastLink", "02:43:4C:53:44:01", descriptors)
        print(f"== {label}")
        for key in sorted(content):
            print(f"{key} = {canonical(content[key])}")
