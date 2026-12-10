#!/usr/bin/env python3
"""独立算出 `POST /auth-setup` 的应答字节，给
Tests/CarPlaySameDeviceTests/AuthSetupReferenceBytesTests.swift 当期望值。

用法：python3 Tools/reference-vectors/auth_setup_bytes.py        （要装 Python 的 cryptography 库）

这里不调用被测 Swift 代码，按协议布局与密钥派生规则独立另算一遍：
- 请求：1 个字节的版本号（1）+ 手机的 32 字节临时公钥。
- 共享值 = 我们的临时私钥和手机公钥做一次密钥交换。
- 密钥 = SHA-1("AES-KEY" + 共享值) 的前 16 字节；初始计数块 = SHA-1("AES-IV" + 共享值) 的前 16 字节。
- 交给签名器的摘要 = SHA-256(我们的临时公钥 + 手机的临时公钥)。
- 应答 = 我们的临时公钥 + 4 字节大端的证书链长度 + 证书链 + 4 字节大端的密文长度 + 密文；
  密文是签名用 AES-128-CTR 加密的结果，计数块按大端递增。

签名本身不在这里算：它由系统接口用配件私钥生成，每次不一样。用例里给一个固定的假签名，
核的是「交给签名器的摘要」和「签名之外的每一个字节」。密钥、证书链都是这里编的假值。
"""
import hashlib

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

ACCESSORY_PRIVATE = bytes(range(0x40, 0x60))
PHONE_PRIVATE = bytes(range(0xA0, 0xC0))
CERTIFICATE_CHAIN = bytes.fromhex("3082010203") + b"fake-chain"
# 64 字节的假签名：0x00 … 0x3F。跨四个加密块，计数块的递增方式错了后三块就对不上。
SIGNATURE = bytes(range(64))


def raw_public(private_bytes):
    return X25519PrivateKey.from_private_bytes(private_bytes).public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def respond(accessory_private, phone_public, chain, signature):
    accessory_public = raw_public(accessory_private)
    shared = X25519PrivateKey.from_private_bytes(accessory_private).exchange(
        X25519PublicKey.from_public_bytes(phone_public))
    key = hashlib.sha1(b"AES-KEY" + shared).digest()[:16]
    counter = hashlib.sha1(b"AES-IV" + shared).digest()[:16]
    digest = hashlib.sha256(accessory_public + phone_public).digest()
    encryptor = Cipher(algorithms.AES(key), modes.CTR(counter)).encryptor()
    encrypted = encryptor.update(signature) + encryptor.finalize()
    response = (
        accessory_public + len(chain).to_bytes(4, "big") + chain + len(encrypted).to_bytes(4, "big") + encrypted)
    return digest, response


def show(name, data):
    print(f"{name}（{len(data)} 字节）")
    digits = data.hex()
    for start in range(0, len(digits), 96):
        print("    " + digits[start:start + 96])


if __name__ == "__main__":
    phone_public = raw_public(PHONE_PRIVATE)
    digest, response = respond(ACCESSORY_PRIVATE, phone_public, CERTIFICATE_CHAIN, SIGNATURE)
    show("我们的临时私钥", ACCESSORY_PRIVATE)
    show("我们的临时公钥", raw_public(ACCESSORY_PRIVATE))
    show("请求（版本号 + 手机的临时公钥）", b"\x01" + phone_public)
    show("证书链（假的）", CERTIFICATE_CHAIN)
    show("交给签名器的摘要", digest)
    show("应答", response)
