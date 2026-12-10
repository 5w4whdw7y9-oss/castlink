#!/usr/bin/env python3
"""Independent reference vector generator for CarPlay audio UDP & timing channel.

Pure Python 3 stdlib (zero third-party dependencies):
  - RFC 5869 HKDF-SHA512 (per-stream DataStream-Salt<connID> output/input keys)
  - RFC 8439 ChaCha20-Poly1305 AEAD (self-checked against RFC 8439 §2.8.2 on startup)
  - Audio RTP downlink / microphone uplink full UDP wire packets
  - 17-entry audioFormat bitmask table + /info 9-profile coverage + ISO/IEC 14496-3 AudioSpecificConfig
  - 32-byte NTP timing request (210) / response (211) packets & offset math
  - bplist00 (stdlib plistlib) unsigned 64-bit NTP timestamp encoding check

Independent Python implementation of the wire layouts, key-derivation labels, and audio format
table so test expectations are computed without calling the Swift code under test.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import math
import plistlib
import struct
import sys

# ---------------------------------------------------------------------------
# Pure-Python RFC 5869 HKDF-SHA512
# ---------------------------------------------------------------------------


def hkdf_sha512(ikm: bytes, salt: bytes, info: bytes, length: int) -> bytes:
    if not salt:
        salt = b"\x00" * 64
    prk = hmac.new(salt, ikm, hashlib.sha512).digest()
    okm = bytearray()
    t = b""
    counter = 1
    while len(okm) < length:
        t = hmac.new(prk, t + info + bytes([counter]), hashlib.sha512).digest()
        okm.extend(t)
        counter += 1
    return bytes(okm[:length])


# ---------------------------------------------------------------------------
# Pure-Python RFC 8439 ChaCha20-Poly1305 AEAD
# ---------------------------------------------------------------------------


def _rotl32(v: int, c: int) -> int:
    return ((v << c) & 0xFFFFFFFF) | (v >> (32 - c))


def _quarter_round(s: list[int], a: int, b: int, c: int, d: int) -> None:
    s[a] = (s[a] + s[b]) & 0xFFFFFFFF
    s[d] = _rotl32(s[d] ^ s[a], 16)
    s[c] = (s[c] + s[d]) & 0xFFFFFFFF
    s[b] = _rotl32(s[b] ^ s[c], 12)
    s[a] = (s[a] + s[b]) & 0xFFFFFFFF
    s[d] = _rotl32(s[d] ^ s[a], 8)
    s[c] = (s[c] + s[d]) & 0xFFFFFFFF
    s[b] = _rotl32(s[b] ^ s[c], 7)


def _chacha20_block(key: bytes, counter: int, nonce: bytes) -> bytes:
    assert len(key) == 32 and len(nonce) == 12
    const = (0x61707865, 0x3320646E, 0x79622D32, 0x6B206574)
    k = struct.unpack("<8I", key)
    n = struct.unpack("<3I", nonce)
    state = list(const + k + (counter & 0xFFFFFFFF,) + n)
    working = list(state)
    for _ in range(10):
        _quarter_round(working, 0, 4, 8, 12)
        _quarter_round(working, 1, 5, 9, 13)
        _quarter_round(working, 2, 6, 10, 14)
        _quarter_round(working, 3, 7, 11, 15)
        _quarter_round(working, 0, 5, 10, 15)
        _quarter_round(working, 1, 6, 11, 12)
        _quarter_round(working, 2, 7, 8, 13)
        _quarter_round(working, 3, 4, 9, 14)
    out = [(w + s) & 0xFFFFFFFF for w, s in zip(working, state)]
    return struct.pack("<16I", *out)


def _chacha20_xor(key: bytes, counter: int, nonce: bytes, data: bytes) -> bytes:
    out = bytearray(len(data))
    for off in range(0, len(data), 64):
        ks = _chacha20_block(key, counter + (off // 64), nonce)
        chunk = data[off : off + 64]
        for i, b in enumerate(chunk):
            out[off + i] = b ^ ks[i]
    return bytes(out)


def _poly1305_mac(one_time_key: bytes, msg: bytes) -> bytes:
    assert len(one_time_key) == 32
    r = int.from_bytes(one_time_key[:16], "little") & 0x0FFFFFFC0FFFFFFC0FFFFFFC0FFFFFFF
    s = int.from_bytes(one_time_key[16:], "little")
    p = (1 << 130) - 5
    acc = 0
    for off in range(0, len(msg), 16):
        block = msg[off : off + 16]
        n = int.from_bytes(block + b"\x01", "little")
        acc = ((acc + n) * r) % p
    return ((acc + s) & ((1 << 128) - 1)).to_bytes(16, "little")


def chacha20_poly1305_seal(key: bytes, nonce: bytes, aad: bytes, plaintext: bytes) -> tuple[bytes, bytes]:
    otk = _chacha20_block(key, 0, nonce)[:32]
    ciphertext = _chacha20_xor(key, 1, nonce, plaintext)

    def pad16(b: bytes) -> bytes:
        rem = len(b) % 16
        return b"\x00" * ((16 - rem) % 16)

    mac_data = (
        aad
        + pad16(aad)
        + ciphertext
        + pad16(ciphertext)
        + struct.pack("<QQ", len(aad), len(ciphertext))
    )
    tag = _poly1305_mac(otk, mac_data)
    return ciphertext, tag


def self_check_rfc8439() -> None:
    """Verify our pure-Python AEAD against official RFC 8439 §2.8.2 test vector."""
    key = bytes.fromhex(
        "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"
    )
    nonce = bytes.fromhex("070000004041424344454647")
    aad = bytes.fromhex("50515253c0c1c2c3c4c5c6c7")
    pt = (
        b"Ladies and Gentlemen of the class of '99: "
        b"If I could offer you only one tip for the future, sunscreen would be it."
    )
    expected_ct = bytes.fromhex(
        "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6"
        "3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36"
        "92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc"
        "3ff4def08e4b7a9de576d26586cec64b6116"
    )
    expected_tag = bytes.fromhex("1ae10b594f09e26a7e902ecbd0600691")
    ct, tag = chacha20_poly1305_seal(key, nonce, aad, pt)
    assert ct == expected_ct, f"RFC 8439 ct mismatch: {ct.hex()}"
    assert tag == expected_tag, f"RFC 8439 tag mismatch: {tag.hex()}"


# ---------------------------------------------------------------------------
# CarPlay Audio & Timing Reference Builders
# ---------------------------------------------------------------------------

NTP_EPOCH_DELTA = 2_208_988_800.0


def encode_ntp(seconds: float) -> bytes:
    whole = int(math.floor(seconds))
    frac = int((seconds - math.floor(seconds)) * 4_294_967_296.0)
    value = ((whole & 0xFFFFFFFF) << 32) | (frac & 0xFFFFFFFF)
    return struct.pack(">Q", value)


def seal_downlink_audio(
    secret: bytes, conn_id: int, pt: int, seq: int, timestamp: int, ssrc: int, nonce_u64: int, payload: bytes
) -> bytes:
    key = hkdf_sha512(secret, f"DataStream-Salt{conn_id}".encode("utf-8"), b"DataStream-Output-Encryption-Key", 32)
    header = struct.pack(">BBHII", 0x80, pt, seq & 0xFFFF, timestamp & 0xFFFFFFFF, ssrc & 0xFFFFFFFF)
    short_nonce = struct.pack("<Q", nonce_u64)
    ct, tag = chacha20_poly1305_seal(key, b"\x00\x00\x00\x00" + short_nonce, header[4:12], payload)
    return header + ct + tag + short_nonce


def seal_uplink_mic(secret: bytes, conn_id: int, seq: int, timestamp: int, counter: int, pcm: bytes) -> bytes:
    key = hkdf_sha512(secret, f"DataStream-Salt{conn_id}".encode("utf-8"), b"DataStream-Input-Encryption-Key", 32)
    header = struct.pack(">BBHII", 0x80, 100, seq & 0xFFFF, timestamp & 0xFFFFFFFF, 0)
    short_nonce = struct.pack("<Q", counter)
    ct, tag = chacha20_poly1305_seal(key, b"\x00\x00\x00\x00" + short_nonce, header[4:12], pcm)
    return header + ct + tag + short_nonce


def generate_vectors() -> dict:
    self_check_rfc8439()
    secret = bytes(range(1, 33))  # 01 02 ... 20

    # 1. Per-stream HKDF-SHA512 keys (including connID >= 2^63)
    conn_ids = [0, 1234, 0x8000_0000_0000_0001, 0xFFFF_FFFF_FFFF_FFFF]
    keys = []
    for cid in conn_ids:
        out_k = hkdf_sha512(secret, f"DataStream-Salt{cid}".encode("utf-8"), b"DataStream-Output-Encryption-Key", 32)
        in_k = hkdf_sha512(secret, f"DataStream-Salt{cid}".encode("utf-8"), b"DataStream-Input-Encryption-Key", 32)
        keys.append({"connID": cid, "outputKey": out_k.hex(), "inputKey": in_k.hex()})

    # 2. Downlink audio UDP RTP wire packets
    pcm_be = bytes.fromhex("1234ffff80007fff")
    pcm_le = bytes.fromhex("3412ffff0080ff7f")
    dl_pcm = seal_downlink_audio(secret, 1234, 96, 1, 1024, 0x11223344, 2, pcm_be)
    aac_raw = bytes.fromhex("210a00112233445566")  # odd length compressed AU
    dl_high_cid = seal_downlink_audio(
        secret, 0x8000_0000_0000_0001, 96, 0xABCD, 0xDEADBEEF, 0xCAFEBABE, 0x0102030405060708, aac_raw
    )
    dl_empty = seal_downlink_audio(secret, 42, 96, 0, 0, 0, 0, b"")

    # 3. Uplink microphone RTP wire packets (2 consecutive packets, frames=960)
    mic_pcm = bytes.fromhex("7fff80000001fffe")
    ul_0 = seal_uplink_mic(secret, 42, 0, 0, 0, mic_pcm)
    ul_1 = seal_uplink_mic(secret, 42, 1, 960, 1, mic_pcm)

    # 4. Audio format table (17 formats) + /info 9 profiles check + AAC AudioSpecificConfig
    formats_17 = [
        (4, "pcm", 8000, 1),
        (8, "pcm", 8000, 2),
        (16, "pcm", 16000, 1),
        (32, "pcm", 16000, 2),
        (64, "pcm", 24000, 1),
        (128, "pcm", 24000, 2),
        (256, "pcm", 32000, 1),
        (512, "pcm", 32000, 2),
        (1024, "pcm", 44100, 1),
        (2048, "pcm", 44100, 2),
        (16384, "pcm", 48000, 1),
        (32768, "pcm", 48000, 2),
        (0x40_0000, "aacLC", 44100, 2),
        (0x80_0000, "aacLC", 48000, 2),
        (0x1000_0000, "opus", 16000, 1),
        (0x2000_0000, "opus", 24000, 1),
        (0x4000_0000, "opus", 48000, 1),
    ]
    valid_bits = {b for b, _, _, _ in formats_17}
    info_profiles = [
        (100, "compatibility", 0x8854, 0x54),
        (101, "compatibility", 0x8800, 0),
        (100, "default", 0x3000_0050, 0x3000_0050),
        (100, "media", 0x8800, 0),
        (100, "alert", 0x4000_8800, 0),
        (100, "telephony", 0x7000_0150, 0x7000_0150),
        (100, "speechRecognition", 0x2000_0040, 0x2000_0040),
        (101, "default", 0x4000_8800, 0),
        (102, "media", 0xC0_0000, 0),
    ]
    for stype, atype, out_mask, in_mask in info_profiles:
        for mask in (out_mask, in_mask):
            bit = 1
            while bit <= mask:
                if mask & bit:
                    assert bit in valid_bits, f"bit 0x{bit:x} in ({stype},{atype}) missing from 17-entry table"
                bit <<= 1

    # 5. NTP timing 32-byte packets (year 2026: unix = 1796480000.5 -> ntp = 4005468800.5 = 0xEEBD388080000000)
    t1_sec = 1_796_480_000.5 + NTP_EPOCH_DELTA
    t1_bytes = encode_ntp(t1_sec)
    req_210 = bytes([0x80, 210, 0, 7]) + bytes(20) + t1_bytes
    t2_sec = t1_sec + 0.260  # phone +0.250s ahead, 10ms one-way
    t3_sec = t1_sec + 0.260
    t4_sec = t1_sec + 0.020  # 20ms RTT
    reply_211 = bytes([0x80, 211, 0, 7, 0, 0, 0, 0]) + t1_bytes + encode_ntp(t2_sec) + encode_ntp(t3_sec)
    offset_expected = ((t2_sec - t1_sec) + (t3_sec - t4_sec)) / 2.0

    # 6. Check Apple/plistlib bplist00 encoding of year-2026 NTP UInt64 timestamp (>= 2^63 -> 0x14 16-byte int)
    ntp_u64 = struct.unpack(">Q", t1_bytes)[0]
    assert ntp_u64 >= (1 << 63), "year-2026 NTP timestamp must have top bit set"
    bplist_fb = plistlib.dumps({"timestamp": ntp_u64}, fmt=plistlib.FMT_BINARY)
    needle_16b = bytes([0x14]) + bytes(8) + t1_bytes
    assert needle_16b in bplist_fb, "plistlib must encode >=2^63 UInt64 with 0x14 16-byte int marker"

    return {
        "secret": secret.hex(),
        "keys": keys,
        "downlink": [
            {
                "name": "pcm_be_normal",
                "connID": 1234,
                "timestamp": 1024,
                "payload": pcm_be.hex(),
                "expectedLePCM": pcm_le.hex(),
                "wire": dl_pcm.hex(),
            },
            {
                "name": "high_connID_and_nonce",
                "connID": 0x8000_0000_0000_0001,
                "timestamp": 0xDEADBEEF,
                "payload": aac_raw.hex(),
                "wire": dl_high_cid.hex(),
            },
            {
                "name": "min_36_byte_empty_payload",
                "connID": 42,
                "timestamp": 0,
                "payload": "",
                "wire": dl_empty.hex(),
            },
        ],
        "uplinkMic": {
            "connID": 42,
            "framesPerPacket": 960,
            "pcm": mic_pcm.hex(),
            "wire0": ul_0.hex(),
            "wire1": ul_1.hex(),
        },
        "aacAudioSpecificConfig": {
            "44100_2": "1210",
            "48000_2": "1190",
        },
        "timing": {
            "originUnixSeconds": 1_796_480_000.5,
            "t1NTPSeconds": t1_sec,
            "t1UInt64Hex": f"{ntp_u64:016x}",
            "req210": req_210.hex(),
            "reply211": reply_211.hex(),
            "expectedOffsetSeconds": offset_expected,
            "bplistTimestamp16ByteMarkerHex": needle_16b.hex(),
        },
    }


def main() -> int:
    print(json.dumps(generate_vectors(), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
