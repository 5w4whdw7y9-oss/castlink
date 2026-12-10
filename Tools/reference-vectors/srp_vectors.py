#!/usr/bin/env python3
"""按 SRP-6a 协议公式独立计算 pair-setup 的各量，给 Tests/CarPlayCryptoTests/SRPReferenceVectorTests.swift 当期望值（不调用被测 Swift 代码）。

用法：python3 Tools/reference-vectors/srp_vectors.py        （要搜到几种边界情形，约一分钟）

公式：H 是 SHA-512，PAD 是补成 384 字节，MIN 是去掉前导零：
  k = H(PAD(N) | PAD(g))                 x = H(盐 | H("Pair-Setup:" | 口令))        v = g^x
  B = k·v + g^b                           A = g^a                                    u = H(PAD(A) | PAD(B))
  S = (A · v^u)^b                         K = H(MIN(S))
  M1 = H( H(MIN(N)) xor H(MIN(g)) | H("Pair-Setup") | 盐 | PAD(A) | PAD(B) | K )
  M2 = H( PAD(A) | M1 | K )
要盯的是 M1、M2 里的 A、B 用定长：去掉前导零的写法只在 A 或 B 以零字节开头时算得不一样。
"""
import hashlib

N = int(
    "ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74020bbea63b139b22514a08798e3404dd"
    "ef9519b3cd3a431b302b0a6df25f14374fe1356d6d51c245e485b576625e7ec6f44c42e9a637ed6b0bff5cb6f406b7ed"
    "ee386bfb5a899fa5ae9f24117c4b1fe649286651ece45b3dc2007cb8a163bf0598da48361c55d39a69163fa8fd24cf5f"
    "83655d23dca3ad961c62f356208552bb9ed529077096966d670c354e4abc9804f1746c08ca18217c32905e462e36ce3b"
    "e39e772c180e86039b2783a2ec07a28fb5c55df06f4c52c9de2bcbf6955817183995497cea956ae515d2261898fa0510"
    "15728e5a8aaac42dad33170d04507a33a85521abdf1cba64ecfb850458dbef0a8aea71575d060c7db3970f85a6e1e4c7"
    "abf5ae8cdb0933d71e8c94e04a25619dcee3d2261ad2ee6bf12ffa06d98a0864d87602733ec86a64521f2b18177b200c"
    "bbe117577a615d6c770988c0bad946e208e24fa074e5ab3143db5bfce0fd108e4b82d120a93ad2caffffffffffffffff", 16)
G = 5
PIN = b"3939"
SALT = bytes(range(0x10, 0x20))


def digest(*parts):
    return hashlib.sha512(b"".join(parts)).digest()


def pad(value):
    return value.to_bytes(384, "big")


def minimal(value):
    return value.to_bytes(max(1, (value.bit_length() + 7) // 8), "big")


def number(data):
    return int.from_bytes(data, "big")


K_MULTIPLIER = number(digest(pad(N), pad(G)))
X = number(digest(SALT, digest(b"Pair-Setup:" + PIN)))
V = pow(G, X, N)


def run(a, b):
    server_public = (K_MULTIPLIER * V + pow(G, b, N)) % N
    client_public = pow(G, a, N)
    u = number(digest(pad(client_public), pad(server_public)))
    shared = pow(client_public * pow(V, u, N) % N, b, N)
    assert shared == pow((server_public - K_MULTIPLIER * V) % N, a + u * X, N), "两头算的共享值不一样"
    key = digest(minimal(shared))
    mask = bytes(p ^ q for p, q in zip(digest(minimal(N)), digest(minimal(G))))
    client_proof = digest(mask, digest(b"Pair-Setup"), SALT, pad(client_public), pad(server_public), key)
    server_proof = digest(pad(client_public), client_proof, key)
    first = lambda value: pad(value)[0]
    return {
        "A0": first(client_public), "B0": first(server_public), "S0": first(shared),
        "K": key, "M1": client_proof, "M2": server_proof,
    }


def search(want, a, b, vary):
    """从 (a, b) 起，每次把 vary 指的那个私钥加一，直到三个首字节合乎 want（None 表示不能是零）。"""
    while True:
        result = run(a, b)
        if all((result[name] == 0) == (want[name] == 0) for name in ("A0", "B0", "S0")):
            return a, b, result
        if vary == "a":
            a += 1
        else:
            b += 1


if __name__ == "__main__":
    base_a = number(hashlib.sha256(b"castlink srp a").digest())
    base_b = number(hashlib.sha256(b"castlink srp b").digest())
    cases = [
        ("都不以零开头", {"A0": 1, "B0": 1, "S0": 1}, "a"),
        ("A 以零字节开头", {"A0": 0, "B0": 1, "S0": 1}, "a"),
        ("B 以零字节开头", {"A0": 1, "B0": 0, "S0": 1}, "b"),
        ("S 以零字节开头", {"A0": 1, "B0": 1, "S0": 0}, "a"),
    ]
    print("盐：" + SALT.hex())
    for name, want, vary in cases:
        a, b, result = search(want, base_a, base_b, vary)
        print(f"{name}：a={a:064x} b={b:064x}")
        print(f"    首字节 A={result['A0']:02x} B={result['B0']:02x} S={result['S0']:02x}")
        for key in ("K", "M1", "M2"):
            print(f"    {key}={result[key].hex()}")
