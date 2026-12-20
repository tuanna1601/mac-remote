#!/bin/bash
# Recreate the software comparison streams, decode, and compare in RGB.
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C
dir=$(mktemp -d)
trap 'rm -f "$dir/output.h264" "$dir/per-frame.log" "$dir/quality.log"; rmdir "$dir"' EXIT
echo 'workload,resolution,region,frames,avg_rgb_psnr_db,min_rgb_psnr_db'
for resolution in 1920x1080 3840x2160; do
  flag=""
  if [[ $resolution == 3840x2160 ]]; then flag=--retina; fi
  for workload in typing scrolling video; do
    .build/release/Benchmark $flag --raw "$workload" |
      ffmpeg -y -v error -f rawvideo -pixel_format bgra -video_size "$resolution" -framerate 30 -i pipe:0 \
        -pix_fmt yuv420p -c:v libx264 -preset veryfast -tune zerolatency -b:v 8M -g 60 -f h264 "$dir/output.h264"
    region=full
    filter="format=gbrp"
    if [[ $workload != video ]]; then
      # Include editor text, synthetic typing marks and caret, exclude most blank background.
      region=1120x512
      filter="crop=1120:512:0:0,format=gbrp"
    fi
    (
      cd "$dir"
      ffmpeg -nostats -hide_banner -f rawvideo -pixel_format bgra -video_size "$resolution" -framerate 30 -i pipe:0 \
        -framerate 30 -f h264 -i output.h264 \
        -filter_complex "[0:v]$filter,settb=1/30,setpts=N[ref];[1:v]$filter,settb=1/30,setpts=N[out];[out][ref]psnr=stats_file=per-frame.log:shortest=1" \
        -f null - 2>quality.log || { cat quality.log >&2; exit 1; }
    ) < <(.build/release/Benchmark $flag --raw "$workload")
    frames=$(wc -l < "$dir/per-frame.log" | tr -d ' ')
    [[ $frames == 31 ]] || { echo "Unexpected frame count $frames" >&2; exit 1; }
    values=$(sed -nE 's/.*average:([0-9.]+) min:([0-9.]+).*/\1,\2/p' "$dir/quality.log")
    [[ -n $values ]] || { cat "$dir/quality.log" >&2; exit 1; }
    echo "$workload,$resolution,$region,$frames,$values"
  done
done
