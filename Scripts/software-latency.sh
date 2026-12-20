#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C
clang -O3 -Wall -Wextra Scripts/software-latency.c -o .build/software-latency \
  $(pkg-config --cflags --libs libavcodec libavutil libswscale)
echo 'workload,resolution,frames,libx264_bytes,mean_roundtrip_ms,p95_roundtrip_ms'
for width in 1920 3840; do
  height=$((width * 9 / 16))
  flag=""
  if [[ $width == 3840 ]]; then flag=--retina; fi
  for workload in idle typing scrolling video; do
    count=31
    if [[ $workload == idle ]]; then count=901; fi
    .build/release/Benchmark $flag --raw "$workload" |
      .build/software-latency "$workload" "$width" "$height" "$count"
  done
done
