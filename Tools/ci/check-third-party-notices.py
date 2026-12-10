#!/usr/bin/env python3
"""核对 THIRD_PARTY_NOTICES.md 与 Package.resolved 里的全部外部依赖一致。

用法：python3 Tools/ci/check-third-party-notices.py [仓库根目录]
- Package.resolved 里的每一项外部依赖（identity、version/revision、location）都必须在
  THIRD_PARTY_NOTICES.md 的 Pinned Dependencies 表中列出，且不能留着已经删掉的旧项。
- 失败时按 `文件:行: error: ...` 格式输出，方便 Tools/ci/gate.sh 统计。
"""
import json
import os
import re
import sys


ROW_RE = re.compile(
    r"^\|\s*`([^`]+)`\s*\|\s*`([^`]+)`\s*\|\s*[^|]+\|\s*`([^`]+)`\s*\|$"
)


def load_pins(resolved_path: str) -> dict[str, tuple[str, str]]:
    with open(resolved_path, encoding="utf-8") as handle:
        data = json.load(handle)
    pins: dict[str, tuple[str, str]] = {}
    for pin in data.get("pins", []):
        identity = pin["identity"]
        location = pin.get("location", "")
        state = pin.get("state", {})
        version = state.get("version") or state.get("revision") or ""
        pins[identity] = (version, location)
    return pins


def load_notice_rows(notice_path: str) -> tuple[dict[str, tuple[str, str, int]], list[str]]:
    rows: dict[str, tuple[str, str, int]] = {}
    errors: list[str] = []
    with open(notice_path, encoding="utf-8") as handle:
        for lineno, raw in enumerate(handle, start=1):
            match = ROW_RE.match(raw.strip())
            if not match:
                continue
            identity, version, location = match.groups()
            if identity in rows:
                errors.append(
                    f"THIRD_PARTY_NOTICES.md:{lineno}: error: 重复登记依赖 `{identity}`"
                )
            rows[identity] = (version, location, lineno)
    return rows, errors


def main() -> int:
    root = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
    resolved_path = os.path.join(root, "Package.resolved")
    notice_path = os.path.join(root, "THIRD_PARTY_NOTICES.md")

    errors: list[str] = []
    if not os.path.isfile(resolved_path):
        print(f"Package.resolved:1: error: 找不到 {resolved_path}")
        return 1
    if not os.path.isfile(notice_path):
        print("THIRD_PARTY_NOTICES.md:1: error: 缺少第三方开源声明文件 THIRD_PARTY_NOTICES.md")
        return 1

    pins = load_pins(resolved_path)
    noticed, parse_errors = load_notice_rows(notice_path)
    errors.extend(parse_errors)

    for identity, (version, location) in sorted(pins.items()):
        if identity not in noticed:
            errors.append(
                f"THIRD_PARTY_NOTICES.md:1: error: Package.resolved 中的依赖 `{identity}` ({version}) 未写入 THIRD_PARTY_NOTICES.md"
            )
            continue
        got_version, got_location, lineno = noticed[identity]
        if got_version != version:
            errors.append(
                f"THIRD_PARTY_NOTICES.md:{lineno}: error: 依赖 `{identity}` 版本不一致（声明 `{got_version}`，Package.resolved 为 `{version}`）"
            )
        if got_location != location:
            errors.append(
                f"THIRD_PARTY_NOTICES.md:{lineno}: error: 依赖 `{identity}` 仓库地址不一致（声明 `{got_location}`，Package.resolved 为 `{location}`）"
            )

    for identity, (_, _, lineno) in sorted(noticed.items()):
        if identity not in pins:
            errors.append(
                f"THIRD_PARTY_NOTICES.md:{lineno}: error: 声明了已不在 Package.resolved 中的旧依赖 `{identity}`"
            )

    if errors:
        for line in errors:
            print(line)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
