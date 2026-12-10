#!/usr/bin/env bash
# 解包（Sources/Protocols/ArchiveReading）在门禁之外的两种长时测法。门禁里的那一组（ArchiveReadingTests）每遍几秒钟、
# 输入是固定的；改了解包的代码，推之前再跑这里的两样，把数写进提交说明。
#
#   Tools/fuzz/archive-reading/run.sh differential [每个种子几轮，默认 1000] [几个种子，默认 20] [起始种子，默认 1]
#       拿 zlib 当对照（经 Python 的 zlib）：好的码流和照几种办法改坏的码流都喂给两边，「收不收、解出什么、
#       用掉几个字节」要一样。裸的 deflate 和 gzip 的一段各跑一遍。有一份不一样，退出码 1。
#   Tools/fuzz/archive-reading/run.sh libfuzzer [跑多少秒，默认 600] [几路，默认 1]
#       libFuzzer（照覆盖率挑输入的乱输入测试）加地址检查，起步的输入是用例的那两份对照数据。只在 Linux 上
#       开源的工具链里有。崩了的输入留在 .build/archive-fuzz/crashes/，退出码不是 0。
#
# 两样都是把解包的源码和这里的入口直接编成一个程序（不经包描述），所以够得着里面不公开的函数。
# 产物都在 .build/archive-fuzz/ 下。跑的时候带 nice -n 19；要限核，在外面套 taskset。
set -eu

here=$(cd "$(dirname "$0")" && pwd -P)
tree=$(cd "$here/../../.." && pwd -P)
out="$tree/.build/archive-fuzz"
sources=("$tree"/Sources/Protocols/ArchiveReading/*.swift)
mkdir -p "$out"

case "${1:-}" in
    differential)
        rounds=${2:-1000}
        seeds=${3:-20}
        first=${4:-1}
        swiftc -O -module-name ArchiveProbe "${sources[@]}" "$here/main.swift" -o "$out/probe"
        failed=0
        for kind in inflate gzip; do
            for seed in $(seq "$first" $((first + seeds - 1))); do
                nice -n 19 python3 "$here/differential.py" "$out/probe" "$kind" "$rounds" "$seed" \
                    | tee -a "$out/differential.log" | tail -n 6 || failed=1
            done
        done
        [ "$failed" -eq 0 ] || echo "有不一样的：上面打了头几份，全的在 $out/differential.log"
        exit "$failed"
        ;;
    libfuzzer)
        seconds=${2:-600}
        lanes=${3:-1}
        swiftc -O -sanitize=fuzzer,address -parse-as-library -module-name ArchiveFuzz \
            "${sources[@]}" "$here/FuzzEntry.swift" -o "$out/fuzzer"
        mkdir -p "$out/corpus" "$out/crashes"
        python3 "$here/seed_corpus.py" "$tree/Tests/ArchiveReadingTests/Resources" "$out/corpus"
        fork=()
        [ "$lanes" -le 1 ] || fork=("-fork=$lanes" -ignore_crashes=0)
        code=0
        nice -n 19 "$out/fuzzer" "$out/corpus" -max_len=12000 -timeout=10 -rss_limit_mb=2048 \
            -max_total_time="$seconds" -artifact_prefix="$out/crashes/" -print_final_stats=1 "${fork[@]}" \
            > "$out/libfuzzer.log" 2>&1 || code=$?
        grep -E 'number_of_executed_units|cov: ' "$out/libfuzzer.log" | tail -n 2 | cut -c1-200
        echo "libFuzzer 退出码 $code；崩了的输入 $(find "$out/crashes" -type f | wc -l) 份（$out/crashes）；全的在 $out/libfuzzer.log"
        exit "$code"
        ;;
    *)
        sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
        exit 2
        ;;
esac
