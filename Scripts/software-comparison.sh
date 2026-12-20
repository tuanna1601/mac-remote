#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
echo 'workload,resolution,libx264_bytes'
for resolution in 1920x1080 3840x2160; do
  flag=""
  if [[ $resolution == 3840x2160 ]]; then flag=--retina; fi
  for workload in idle typing scrolling video; do
    bytes=$(.build/release/Benchmark $flag --raw "$workload" |
      ffmpeg -v error -f rawvideo -pixel_format bgra -video_size "$resolution" -framerate 30 -i pipe:0 \
        -pix_fmt yuv420p -c:v libx264 -preset veryfast -tune zerolatency -b:v 8M -g 60 -f h264 pipe:1 |
      wc -c | tr -d ' ')
    echo "$workload,$resolution,$bytes"
  done
done
