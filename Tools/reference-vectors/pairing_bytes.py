#!/usr/bin/env python3
"""配对的第 5 / 6 步、验证的四步、验证之后控制通道的加密：站在手机一侧，按配件侧协议布局独立算出
期望值，给 Tests/CarPlayCryptoTests/PairingReferenceBytesTests.swift 用。

用法：python3 Tools/reference-vectors/pairing_bytes.py        （要装 Python 的 cryptography 库）

这里不调用被测 Swift 代码，按协议布局独立另算一遍：
- 密钥派生一律是 HKDF-SHA512，取 32 字节；这里的 HKDF 是照 RFC 5869 自己写的。
- 加密一律是 ChaCha20-Poly1305。配对、验证里的随机数是 4 个零字节 + 8 个字符的标签，没有附加数据；
  控制通道的随机数是 4 个零字节 + 8 字节小端计数（收发各自从 0 数起），附加数据是 2 字节小端的长度。
- 配对六步的外层：第 1 步 TLV{6 状态=1, 0 方法=0}；第 2 步 TLV{6, 3 配件公钥（384 字节，拆成 255 + 129 两段）, 2 盐}；
  第 3 步 TLV{6, 3 手机公钥, 4 手机的证明}；第 4 步 TLV{6, 4 配件的证明}；第 5、6 步 TLV{6, 5 密文}。
- 配对第 5 步（手机 → 配件）：TLV{1 手机标识, 3 手机长期公钥, 10 签名}，签的是
  「HKDF(K, Pair-Setup-Controller-Sign-Salt / -Info) + 手机标识 + 手机长期公钥」，标签 PS-Msg05。
- 配对第 6 步（配件 → 手机）：TLV{1 配件标识, 3 配件长期公钥, 10 签名}，签的是
  「HKDF(K, Pair-Setup-Accessory-Sign-Salt / -Info) + 配件标识 + 配件长期公钥」，标签 PS-Msg06。
- 验证第 2 步（配件 → 手机）：配件临时公钥 + 密文；密文里是 TLV{1 配件标识, 10 签名}，签的是
  「配件临时公钥 + 配件标识 + 手机临时公钥」，标签 PV-Msg02。
- 验证第 3 步（手机 → 配件）：TLV{1 手机标识, 10 签名}，签的是「手机临时公钥 + 手机标识 + 配件临时公钥」，
  标签 PV-Msg03。
- 控制通道：配件读用 HKDF(共享值, Control-Salt, Control-Write-Encryption-Key)，
  配件写用 HKDF(共享值, Control-Salt, Control-Read-Encryption-Key)。

配件的签名不在这里比：系统的签名接口每次给的签名不一样。用例拿这里的密钥解开配件的密文，核里面各项的次序
和值，再验签名对不对。手机一侧的签名是这里算的（定值），用例核的是配件收不收得下。所有密钥、标识都是编的。
"""
import hashlib
import hmac

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

ACCESSORY_ID = b"4D0B9C6E-3A7F-4E21-9B5D-6C2A1F0E8D33"
CONTROLLER_ID = b"9A6F1C0E-7B2D-4F3A-8E15-0D4C6B7A2E91"
ACCESSORY_SIGNING_SEED = bytes(range(0x20, 0x40))
CONTROLLER_SIGNING_SEED = bytes(range(0x40, 0x60))
ACCESSORY_EPHEMERAL = bytes(range(0x01, 0x21))
CONTROLLER_EPHEMERAL = bytes(range(0x61, 0x81))
# 配对前四步（口令证明）谈出来的会话密钥，64 字节。那四步另有 srp_vectors.py。
SETUP_SESSION_KEY = bytes(range(0x80, 0xC0))

RAW = (serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def hkdf(secret, salt, info, length=32):
    prk = hmac.new(salt, secret, hashlib.sha512).digest()
    out, block, counter = b"", b"", 1
    while len(out) < length:
        block = hmac.new(prk, block + info + bytes([counter]), hashlib.sha512).digest()
        out += block
        counter += 1
    return out[:length]


def tlv(items):
    out = b""
    for kind, value in items:
        if not value:
            out += bytes([kind, 0])
        for offset in range(0, len(value), 255):
            chunk = value[offset:offset + 255]
            out += bytes([kind, len(chunk)]) + chunk
    return out


def seal_labelled(key, label, plain):
    assert len(label) == 8
    return ChaCha20Poly1305(key).encrypt(bytes(4) + label, plain, None)


def control_frame(key, counter, plain):
    assert len(plain) <= 16384
    header = len(plain).to_bytes(2, "little")
    nonce = bytes(4) + counter.to_bytes(8, "little")
    return header + ChaCha20Poly1305(key).encrypt(nonce, plain, header)


def show(name, value):
    print(f"{name} = {value.hex()}")


accessory_signing = Ed25519PrivateKey.from_private_bytes(ACCESSORY_SIGNING_SEED)
controller_signing = Ed25519PrivateKey.from_private_bytes(CONTROLLER_SIGNING_SEED)
accessory_ltpk = accessory_signing.public_key().public_bytes(*RAW)
controller_ltpk = controller_signing.public_key().public_bytes(*RAW)
show("accessory_ltpk", accessory_ltpk)
show("controller_ltpk", controller_ltpk)

print("# 配对第 5 / 6 步")
setup_key = hkdf(SETUP_SESSION_KEY, b"Pair-Setup-Encrypt-Salt", b"Pair-Setup-Encrypt-Info")
controller_x = hkdf(SETUP_SESSION_KEY, b"Pair-Setup-Controller-Sign-Salt", b"Pair-Setup-Controller-Sign-Info")
accessory_x = hkdf(SETUP_SESSION_KEY, b"Pair-Setup-Accessory-Sign-Salt", b"Pair-Setup-Accessory-Sign-Info")
show("setup_key", setup_key)
show("accessory_signed_material", accessory_x + ACCESSORY_ID + accessory_ltpk)
# 第 6 步解开之后、签名之前的那一段：各项的编号、长度、次序都在里面。后面跟 10、64 和 64 字节的签名。
show("m6_plain_before_signature", tlv([(1, ACCESSORY_ID), (3, accessory_ltpk)]) + bytes([10, 64]))
m5_plain = tlv([
    (1, CONTROLLER_ID), (3, controller_ltpk),
    (10, controller_signing.sign(controller_x + CONTROLLER_ID + controller_ltpk)),
])
m5_sealed = seal_labelled(setup_key, b"PS-Msg05", m5_plain)
show("m5_encrypted", m5_sealed)
# 签名坏了一个字节的第 5 步：配件要拒。
bad = bytearray(m5_plain)
bad[-1] ^= 0x01
show("m5_bad_signature", seal_labelled(setup_key, b"PS-Msg05", bytes(bad)))

print("# 配对六步的外层。公钥、盐、证明都是编的定值：这里核的是各项的编号、次序和 255 字节一段的拆法，数值另有 srp_vectors.py。")
SERVER_PUBLIC = bytes((index * 7 + 3) & 0xFF for index in range(384))
CLIENT_PUBLIC = bytes((index * 5 + 1) & 0xFF for index in range(384))
SALT = bytes(range(0xD0, 0xE0))
CLIENT_PROOF = bytes(range(0x10, 0x50))
SERVER_PROOF = bytes(range(0x50, 0x90))
show("setup_m1_body", tlv([(6, b"\x01"), (0, b"\x00")]))
show("setup_m2_body", tlv([(6, b"\x02"), (3, SERVER_PUBLIC), (2, SALT)]))
show("setup_m3_body", tlv([(6, b"\x03"), (3, CLIENT_PUBLIC), (4, CLIENT_PROOF)]))
show("setup_m4_body", tlv([(6, b"\x04"), (4, SERVER_PROOF)]))
show("setup_m5_body", tlv([(6, b"\x05"), (5, m5_sealed)]))
# 第 6 步的正文到密文之前：状态、密文那一项的编号和长度（标识 2+36，公钥 2+32，签名 2+64，校验 16）。
show("setup_m6_body_before_ciphertext", tlv([(6, b"\x06")]) + bytes([5, 2 + 36 + 2 + 32 + 2 + 64 + 16]))

print("# 验证四步")
accessory_ephemeral = X25519PrivateKey.from_private_bytes(ACCESSORY_EPHEMERAL)
controller_ephemeral = X25519PrivateKey.from_private_bytes(CONTROLLER_EPHEMERAL)
accessory_ephemeral_public = accessory_ephemeral.public_key().public_bytes(*RAW)
controller_ephemeral_public = controller_ephemeral.public_key().public_bytes(*RAW)
shared = controller_ephemeral.exchange(X25519PublicKey.from_public_bytes(accessory_ephemeral_public))
verify_key = hkdf(shared, b"Pair-Verify-Encrypt-Salt", b"Pair-Verify-Encrypt-Info")
show("accessory_ephemeral_public", accessory_ephemeral_public)
show("controller_ephemeral_public", controller_ephemeral_public)
show("shared", shared)
show("verify_key", verify_key)
show("m1_body", tlv([(6, b"\x01"), (3, controller_ephemeral_public)]))
# 第 2 步的正文到密文之前：状态、配件临时公钥、密文那一项的编号和长度（标识 2+36，签名 2+64，校验 16）。
show("m2_body_before_ciphertext", tlv([(6, b"\x02"), (3, accessory_ephemeral_public)]) + bytes([5, 2 + 36 + 2 + 64 + 16]))
show("m2_plain_before_signature", tlv([(1, ACCESSORY_ID)]) + bytes([10, 64]))
show("m2_signed_material", accessory_ephemeral_public + ACCESSORY_ID + controller_ephemeral_public)
m3_plain = tlv([
    (1, CONTROLLER_ID),
    (10, controller_signing.sign(controller_ephemeral_public + CONTROLLER_ID + accessory_ephemeral_public)),
])
show("m3_body", tlv([(6, b"\x03"), (5, seal_labelled(verify_key, b"PV-Msg03", m3_plain))]))
show("m4_body", tlv([(6, b"\x04")]))
# 签名材料里两把临时公钥放反了的第 3 步：配件要拒。
swapped = tlv([
    (1, CONTROLLER_ID),
    (10, controller_signing.sign(accessory_ephemeral_public + CONTROLLER_ID + controller_ephemeral_public)),
])
show("m3_swapped_body", tlv([(6, b"\x03"), (5, seal_labelled(verify_key, b"PV-Msg03", swapped))]))

print("# 控制通道")
accessory_reads = hkdf(shared, b"Control-Salt", b"Control-Write-Encryption-Key")
accessory_writes = hkdf(shared, b"Control-Salt", b"Control-Read-Encryption-Key")
show("accessory_reads_with", accessory_reads)
show("accessory_writes_with", accessory_writes)
request = b"OPTIONS * RTSP/1.0\r\nCSeq: 7\r\n\r\n"
reply = b"RTSP/1.0 200 OK\r\nCSeq: 7\r\n\r\n"
show("request_plain", request)
show("request_frame_0", control_frame(accessory_reads, 0, request))
show("request_frame_1", control_frame(accessory_reads, 1, request))
show("reply_plain", reply)
show("reply_frame_0", control_frame(accessory_writes, 0, reply))
show("reply_frame_1", control_frame(accessory_writes, 1, reply))
# 一条满 16384 字节的帧：长度的两个字节都用上（0x00 0x40）。内容是下标的低 8 位。
# 只印头 18 个字节和尾 32 个字节：尾上 16 个字节的校验值盖着整条密文和长度，错一个字节它就变。
full = bytes(index & 0xFF for index in range(16384))
for name, key in (("full_request", accessory_reads), ("full_reply", accessory_writes)):
    frame = control_frame(key, 2, full)
    show(f"{name}_head", frame[:18])
    show(f"{name}_tail", frame[-32:])
