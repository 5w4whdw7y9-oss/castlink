#!/usr/bin/env python3
"""生成 ArchiveReadingTests 用的两份对照数据：真工具打出来的压缩包、zlib 压出来的 deflate 码流。

    python3 Tools/reference-vectors/archive_fixtures.py Tests/ArchiveReadingTests/Resources

要本机有 zip（Info-ZIP）、tar（GNU tar）、gzip、bzip2、xz、7z。包里的「证书」「私钥」都是照固定式子算出来的
假字节（和用例里 `Fake` 的式子一样），不是任何真证书——真证书不进仓库、不进用例。

每个压缩包「该读出什么」不是拿被测的代码算的：用 Python 自己的 zipfile / tarfile 把包列一遍，照
ArchiveReader 写明的规矩（不是普通文件的不给、`__MACOSX/` 下面的、`._` 开头的、`.DS_Store` 不给）筛出来。

两份输出都是文本，一行一条，`#` 开头的是说明：
  archives.txt：名字 <TAB> 怎么打的 <TAB> files:chain,cert,…｜failure:词 <TAB> base64
  deflate.txt： 内容的式子:长度 <TAB> 怎么压的 <TAB> base64
"""
import base64
import io
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile
import zlib

PHRASE = b"CastLink test fixture, not a certificate. "


def text(count):
    return bytes(PHRASE[i % len(PHRASE)] ^ ((i // 97) & 3) for i in range(count))


def squares(count):
    return bytes((i * i + 5 * i + 1) & 0xFF for i in range(count))


def lcg(count):
    state = count
    out = bytearray()
    for _ in range(count):
        state = (state * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF
        out.append(state >> 56)
    return bytes(out)


def mixed(count):
    out = bytearray()
    chunk = 0
    while len(out) < count:
        out += lcg(64) if chunk % 3 == 0 else text(64 + chunk)[chunk:]
        chunk += 1
    return bytes(out[:count])


CONTENT = {"zeros": bytes, "text": text, "squares": squares, "lcg": lcg, "mixed": mixed}

CHAIN_HEAD = bytes([0x30, 0x82, 0x02, 0x54, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02])
FAKE = {
    "chain": CHAIN_HEAD + text(600 - len(CHAIN_HEAD)),
    "cert": bytes([0x30, 0x82, 0x01, 0x28, 0x30, 0x81]) + squares(294),
    "key": b"\x04" + bytes((i * 37 + 11) & 0xFF for i in range(96)),
    "note": b"this is not a certificate\n" * 8,
    "clutter": b"\x00\x05\x16\x07" + bytes(60),
}
KIND_OF = {content: kind for kind, content in FAKE.items()}


def is_clutter(name):
    parts = [part for part in name.split("/") if part]
    return "__MACOSX" in parts or (bool(parts) and (parts[-1].startswith("._") or parts[-1] == ".DS_Store"))


def run(*command, cwd, stdin=None):
    return subprocess.run(command, cwd=cwd, input=stdin, check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE).stdout


def version(*command):
    out = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False).stdout.decode()
    return next((line.strip() for line in out.splitlines() if line.strip()), "?")


def expect_zip(data):
    kinds = []
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        for info in archive.infolist():
            if info.is_dir() or (info.external_attr >> 16) & 0o170000 == 0o120000 or is_clutter(info.filename):
                continue
            kinds.append(KIND_OF[archive.read(info)])
    return "files:" + ",".join(kinds)


def expect_tar(data):
    kinds = []
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:*") as archive:
        for member in archive:
            if not member.isreg() or is_clutter(member.name):
                continue
            kinds.append(KIND_OF[archive.extractfile(member).read()])
    return "files:" + ",".join(kinds)


def stage(root):
    """摆一个要打包的目录：三样假文件、一份无关的说明、苹果系统会附带的几样、一个符号链接。"""
    os.makedirs(os.path.join(root, "id", "docs"))
    os.makedirs(os.path.join(root, "id", "__MACOSX"))
    for name, kind in [("certificate.p7b", "chain"), ("leaf.cer", "cert"), ("private.x963", "key"),
                       ("docs/readme.txt", "note"), (".DS_Store", "clutter"), ("._leaf.cer", "clutter"),
                       ("__MACOSX/._certificate.p7b", "clutter")]:
        with open(os.path.join(root, "id", name), "wb") as handle:
            handle.write(FAKE[kind])
    os.symlink("certificate.p7b", os.path.join(root, "id", "link.p7b"))
    # 小的一份：只有证书链、私钥、一个符号链接。多数包用它，省地方。
    os.makedirs(os.path.join(root, "small"))
    for name, kind in [("certificate.p7b", "chain"), ("private.x963", "key")]:
        with open(os.path.join(root, "small", name), "wb") as handle:
            handle.write(FAKE[kind])
    os.symlink("certificate.p7b", os.path.join(root, "small", "link.p7b"))
    for folder, _, files in os.walk(root):
        for name in files + [""]:
            os.utime(os.path.join(folder, name), (1765000000, 1765000000), follow_symlinks=False)


def archives(root):
    stage(root)
    tar = ("tar", "-b", "1", "--owner=0", "--group=0", "--numeric-owner", "--sort=name")
    long_name = "a-rather-long-folder-name/" * 5 + "leaf.cer"
    made = []

    def add(name, how, data, expected):
        made.append((name, how, expected(data) if callable(expected) else expected, data))

    def zipped(name, how, *options, folder="small", expected=expect_zip, stdin=None):
        path = os.path.join(root, name + ".zip")
        run("zip", "-q", "-r", *options, path, folder, cwd=root, stdin=stdin)
        add(name, how, open(path, "rb").read(), expected)

    zipped("infozip", "zip -r（整个目录：带说明文件、苹果系统附带的那几样、符号链接照内容存）", folder="id")
    zipped("infozip-stored", "zip -0 -r", "-0")
    zipped("infozip-symlinks", "zip -y -r（符号链接照链接存）", "-y", folder="id")
    zipped("infozip-comment", "zip -z -r（包带一段注释）", "-z", stdin=b"a comment at the end\n")
    zipped("infozip-password", "zip -P … -r", "-P", "not-a-secret", expected="failure:encrypted")
    zipped("infozip-forced-zip64", "zip -fz -r", "-fz", expected="failure:zip64")

    def python_zip(name, how, method, files, stream=False, force_zip64=False, expected=expect_zip):
        buffer = io.BytesIO()
        target = buffer
        if stream:
            class NoSeek(io.RawIOBase):
                def writable(self):
                    return True

                def write(self, data):
                    return buffer.write(data)
            target = NoSeek()
        with zipfile.ZipFile(target, "w", method) as archive:
            for arcname, kind in files:
                info = zipfile.ZipInfo(arcname, date_time=(2026, 1, 1, 0, 0, 0))
                info.compress_type = method
                info.external_attr = 0o100644 << 16
                if force_zip64:
                    with archive.open(info, "w", force_zip64=True) as handle:
                        handle.write(FAKE[kind])
                else:
                    archive.writestr(info, FAKE[kind])
        add(name, how, buffer.getvalue(), expected)

    three = [("certificate.p7b", "chain"), ("leaf.cer", "cert"), ("private.x963", "key")]
    python_zip("python-deflate", "Python zipfile，deflate", zipfile.ZIP_DEFLATED, three)
    python_zip("python-stored", "Python zipfile，不压缩", zipfile.ZIP_STORED, three)
    python_zip("python-streamed", "Python zipfile 往不能回头的流里写（大小写在内容后面）", zipfile.ZIP_DEFLATED,
               three, stream=True)
    python_zip("python-zip64-in-entry-header-only", "Python zipfile force_zip64（只有条目自己的头里是 ZIP64 写法，目录里不是）",
               zipfile.ZIP_DEFLATED, three, force_zip64=True)
    python_zip("python-bzip2", "Python zipfile，bzip2", zipfile.ZIP_BZIP2, three,
               expected="failure:unsupportedCompression")
    python_zip("python-lzma", "Python zipfile，lzma", zipfile.ZIP_LZMA, three,
               expected="failure:unsupportedCompression")

    path = os.path.join(root, "seven.zip")
    run("7z", "a", "-tzip", "-bso0", "-bsp0", path, "id", cwd=root)
    add("7z-zip", "7z a -tzip", open(path, "rb").read(), expect_zip)
    path = os.path.join(root, "seven-aes.zip")
    run("7z", "a", "-tzip", "-pnot-a-secret", "-mem=AES256", "-bso0", "-bsp0", path, "small", cwd=root)
    add("7z-zip-aes", "7z a -tzip -p… -mem=AES256", open(path, "rb").read(), "failure:encrypted")

    add("gnutar-gnu", "tar --format=gnu（整个目录）", run(*tar, "--format=gnu", "-cf", "-", "id", cwd=root), expect_tar)
    for flavour in ["ustar", "pax", "v7"]:
        add(f"gnutar-{flavour}", f"tar --format={flavour}",
            run(*tar, f"--format={flavour}", "-cf", "-", "small", cwd=root), expect_tar)

    os.makedirs(os.path.join(root, "deep", os.path.dirname(long_name)))
    with open(os.path.join(root, "deep", long_name), "wb") as handle:
        handle.write(FAKE["cert"])
    with open(os.path.join(root, "deep", "private.x963"), "wb") as handle:
        handle.write(FAKE["key"])
    for flavour in ["gnu", "ustar", "pax"]:
        add(f"gnutar-{flavour}-long-name", f"tar --format={flavour}，路径 {len(long_name) + 5} 个字节",
            run(*tar, f"--format={flavour}", "-cf", "-", "deep/" + long_name, "deep/private.x963", cwd=root),
            expect_tar)

    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for arcname, kind in [("证书/certificate.p7b", "chain"), ("证书/private.x963", "key")]:
            info = tarfile.TarInfo(arcname)
            info.size = len(FAKE[kind])
            archive.addfile(info, io.BytesIO(FAKE[kind]))
    # Python 把结尾垫到 10240 字节的整数倍：只留两块结束标记，省地方（照样是个完整的 tar）。
    add("python-tar-pax-non-ascii-names", "Python tarfile，pax，名字不是 ASCII",
        buffer.getvalue().rstrip(b"\0").ljust(-(-len(buffer.getvalue().rstrip(b"\0")) // 512) * 512, b"\0") + bytes(1024),
        expect_tar)

    plain = run(*tar, "--format=gnu", "-cf", "-", "id", cwd=root)
    add("gnutar-gz", "tar -czf", run(*tar, "-czf", "-", "id", cwd=root), expect_tar)
    with open(os.path.join(root, "named.tar"), "wb") as handle:
        handle.write(plain)
    run("gzip", "-9", "-k", "named.tar", cwd=root)
    add("gzip-of-a-named-tar", "gzip -9 named.tar（头里带原文件名）", open(os.path.join(root, "named.tar.gz"), "rb").read(),
        expect_tar)
    half = len(plain) // 2 // 512 * 512
    add("gzip-two-members", "一个 tar 切成两半各自 gzip，再接起来",
        run("gzip", "-c", cwd=root, stdin=plain[:half]) + run("gzip", "-c", cwd=root, stdin=plain[half:]), expect_tar)
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
        info = tarfile.TarInfo("private.x963")
        info.size = len(FAKE["key"])
        archive.addfile(info, io.BytesIO(FAKE["key"]))
    add("python-tar-gz", "Python tarfile w:gz", buffer.getvalue(), expect_tar)

    add("gzip-of-a-single-file", "gzip leaf.cer（里面不是 tar）", run("gzip", "-c", cwd=root, stdin=FAKE["cert"]),
        "failure:unsupportedCompression")
    # 下面几种只看开头认，留开头 32 个字节就够。
    add("tar-bz2", "tar -cjf（只留开头 32 字节）", run(*tar, "-cjf", "-", "id", cwd=root)[:32],
        "failure:unsupportedCompression")
    add("tar-xz", "tar -cJf（只留开头 32 字节）", run(*tar, "-cJf", "-", "id", cwd=root)[:32],
        "failure:unsupportedCompression")
    path = os.path.join(root, "seven.7z")
    run("7z", "a", "-bso0", "-bsp0", path, "id", cwd=root)
    add("7z", "7z a（只留开头 32 字节）", open(path, "rb").read()[:32], "failure:unsupportedCompression")
    return made


def deflate_vectors():
    flush = {"sync": zlib.Z_SYNC_FLUSH, "full": zlib.Z_FULL_FLUSH, "partial": zlib.Z_PARTIAL_FLUSH,
             "block": zlib.Z_BLOCK}
    strategies = {"default": zlib.Z_DEFAULT_STRATEGY, "fixed": zlib.Z_FIXED, "huffman": zlib.Z_HUFFMAN_ONLY,
                  "rle": zlib.Z_RLE, "filtered": zlib.Z_FILTERED}
    plan = [
        ("text:600", 6, "default", 8, None), ("text:600", 9, "default", 9, None), ("text:600", 1, "default", 8, None),
        ("text:600", 0, "default", 8, None), ("text:600", 6, "fixed", 8, None), ("text:600", 6, "huffman", 8, None),
        ("text:600", 6, "rle", 8, None), ("text:600", 6, "filtered", 8, None),
        ("squares:1000", 6, "default", 8, None), ("lcg:300", 6, "default", 8, None), ("lcg:97", 9, "default", 8, None),
        ("zeros:0", 6, "default", 8, None), ("zeros:1", 6, "default", 8, None), ("zeros:70000", 9, "default", 8, None),
        ("zeros:70000", 6, "rle", 8, None), ("mixed:5000", 6, "default", 1, None), ("mixed:5000", 6, "default", 8, ("sync", 500)),
        ("mixed:5000", 6, "default", 8, ("full", 700)), ("text:20000", 6, "default", 1, None),
        ("text:3000", 6, "default", 8, ("partial", 200)), ("squares:300", 6, "default", 8, ("block", 50)),
        ("mixed:2500", 9, "huffman", 1, None), ("text:40000", 9, "default", 9, None),
    ]
    made = []
    for spec, level, strategy, memory, flushing in plan:
        kind, count = spec.split(":")
        content = CONTENT[kind](int(count))
        compressor = zlib.compressobj(level, zlib.DEFLATED, -15, memory, strategies[strategy])
        out = bytearray()
        if flushing:
            how, step = flushing
            for start in range(0, len(content), step):
                out += compressor.compress(content[start:start + step]) + compressor.flush(flush[how])
        else:
            out += compressor.compress(content)
        out += compressor.flush()
        assert zlib.decompress(bytes(out), -15) == content
        how = f"zlib 第 {level} 档，{strategy}，memLevel {memory}" + (f"，每 {flushing[1]} 字节 {flushing[0]} flush" if flushing else "")
        made.append((spec, how, bytes(out)))
    return made


def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    tools = [version("zip", "-v").replace("Copyright (c) 1990-2008 Info-ZIP - Type 'zip \"-L\"' for software license.", "zip"),
             version("tar", "--version"), version("gzip", "--version"), version("7z", "i"),
             "Python " + sys.version.split()[0] + "，zlib " + zlib.ZLIB_VERSION]
    root = tempfile.mkdtemp(prefix="archive-fixtures-")
    try:
        made = archives(root)
    finally:
        shutil.rmtree(root)
    with open(os.path.join(out, "archives.txt"), "w", encoding="utf-8") as handle:
        handle.write("# Tools/reference-vectors/archive_fixtures.py 生成的，别手改。里面的「证书」「私钥」是照式子算的假字节。\n")
        handle.write("# 名字 <TAB> 怎么打的 <TAB> 该读出什么 <TAB> base64\n")
        for tool in tools:
            handle.write(f"# 用的工具：{tool}\n")
        for name, how, expected, data in made:
            handle.write(f"{name}\t{how}\t{expected}\t{base64.b64encode(data).decode()}\n")
    vectors = deflate_vectors()
    with open(os.path.join(out, "deflate.txt"), "w", encoding="utf-8") as handle:
        handle.write("# Tools/reference-vectors/archive_fixtures.py 生成的，别手改。zlib " + zlib.ZLIB_VERSION + " 压出来的裸 deflate 码流。\n")
        handle.write("# 内容的式子:长度 <TAB> 怎么压的 <TAB> base64\n")
        for spec, how, data in vectors:
            handle.write(f"{spec}\t{how}\t{base64.b64encode(data).decode()}\n")
    size = sum(os.path.getsize(os.path.join(out, name)) for name in ["archives.txt", "deflate.txt"])
    print(f"{len(made)} 个压缩包、{len(vectors)} 条 deflate 码流，两个文件共 {size} 字节")


if __name__ == "__main__":
    main()
