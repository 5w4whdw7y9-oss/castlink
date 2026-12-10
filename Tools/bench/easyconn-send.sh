#!/usr/bin/env bash
# 量亿连宿发送路径上画面每一帧的开销：从会话的 send 收到一帧，到它的字节被对面取走（分阶段测量处理器时间与内存分配）。
#
#   Tools/bench/easyconn-send.sh                 # 现编一段 1080p60 码流，发布构建，跑两段
#   Tools/bench/easyconn-send.sh --cores 3-5     # 绑在这几个核上（共用的机器上请给）
#   Tools/bench/easyconn-send.sh --h264 a.h264   # 用现成的码流（Annex-B，不带 B 帧）
#   Tools/bench/easyconn-send.sh --perf          # 另外用 perf 采样，列出最费时间的函数（要装了 perf）
#   Tools/bench/easyconn-send.sh --skip-build    # 不重新编，用上一次编好的
#
# 中间文件放在 $CASTLINK_BENCH_DIR（默认 ${TMPDIR:-/tmp}/castlink-bench）。码流和 carplay-picture.sh 现编的是同一段。
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd)"
work="${CASTLINK_BENCH_DIR:-${TMPDIR:-/tmp}/castlink-bench}"
cores=""
clip=""
perf=0
build=1
repeat=3
while [ $# -gt 0 ]; do
  case "$1" in
    --cores) cores="$2"; shift 2 ;;
    --h264) clip="$2"; shift 2 ;;
    --repeat) repeat="$2"; shift 2 ;;
    --perf) perf=1; shift ;;
    --skip-build) build=0; shift ;;
    *) echo "不认识的参数：$1" >&2; exit 2 ;;
  esac
done
mkdir -p "$work"

pin=()
jobs=()
if [ -n "$cores" ]; then
  pin=(taskset -c "$cores")
  jobs=(-j "$(taskset -c "$cores" nproc)")
fi

# 1. 码流：没给就现编一段（和 carplay-picture.sh 同一段：1080p60、8 Mbit/s、不带 B 帧、两秒一个关键帧）。
if [ -z "$clip" ]; then
  clip="$work/clip-1080p60.h264"
  if [ ! -s "$clip" ]; then
    echo "· 现编码流 $clip"
    ffmpeg -loglevel error -y -f lavfi -i "testsrc2=size=1920x1080:rate=60" -t 10 \
      -c:v libx264 -profile:v high -preset veryfast -tune zerolatency -bf 0 -g 120 \
      -b:v 8M -maxrate 8M -bufsize 4M -pix_fmt yuv420p -f h264 "$clip"
  fi
fi

# 2. 发布构建。
cd "$repo"
if [ "$build" = 1 ]; then
  echo "· 发布构建 castlink-preview"
  "${pin[@]}" swift build -c release --product castlink-preview --disable-automatic-resolution "${jobs[@]}" \
    2>&1 | tail -1
fi
bin="$(swift build -c release --show-bin-path --disable-automatic-resolution 2>/dev/null)/castlink-preview"
[ -x "$bin" ] || bin="$(find "$repo/.build" -path '*elease*' -name castlink-preview -type f | head -1)"
[ -x "$bin" ] || { echo "找不到发布构建的 castlink-preview" >&2; exit 1; }

# 3. 分配计数的垫片（只有 Linux / glibc 上有）。
shim=""
if [ "$(uname -s)" = Linux ] && command -v gcc >/dev/null; then
  shim="$work/malloc-count.so"
  gcc -O2 -shared -fPIC -o "$shim" "$repo/Tools/bench/malloc-count.c"
fi

echo "· 被测：$bin"
echo "· 机器：$(uname -sm)，$(nproc) 核${cores:+（绑在 $cores）}，负载 $(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || echo '?')"
echo
echo "== 计时（不垫分配计数）"
"${pin[@]}" "$bin" bench-easyconn --h264 "$clip" --repeat "$repeat"
if [ -n "$shim" ]; then
  echo
  echo "== 分配（垫了计数；这一遍的时间不作数）"
  LD_PRELOAD="$shim" "${pin[@]}" "$bin" bench-easyconn --h264 "$clip" --repeat "$repeat"
fi

# 4. 找热点。
if [ "$perf" = 1 ]; then
  command -v perf >/dev/null || { echo "没有装 perf" >&2; exit 1; }
  for stage in frame session; do
    echo
    echo "== 热点：$stage（按函数自己花的时间排，前 25 个）"
    "${pin[@]}" perf record -q -F 1999 -g -o "$work/perf-easyconn-$stage.data" \
      "$bin" bench-easyconn --h264 "$clip" --repeat "$((repeat * 4))" --stage "$stage" >/dev/null
    perf report -i "$work/perf-easyconn-$stage.data" --stdio --no-children --percent-limit 1 -g none 2>/dev/null \
      | grep -v '^#' | grep -v '^$' | head -25
  done
fi
