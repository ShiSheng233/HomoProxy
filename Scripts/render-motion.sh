#!/bin/bash
# Encode an existing RenderGallery --motion sequence. Never launch the app.
set -euo pipefail

if (( $# < 1 || $# > 2 )); then
  printf '用法为 %s <帧目录> [视频输出目录]\n' "$0" >&2
  exit 64
fi
if ! command -v ffmpeg >/dev/null 2>&1; then
  printf '需要 ffmpeg 才能编码视频。\n' >&2
  exit 69
fi

frames=$(cd -- "$1" && pwd -P)
output=${2:-"$frames"}
mkdir -p "$output"
output=$(cd -- "$output" && pwd -P)
if [[ ! -f "$frames/motion.txt" ]] || ! read -r fps count rest < "$frames/motion.txt" ||
   [[ "$fps" != "25" || ! "$count" =~ ^[1-9][0-9]{2}$ || -n "$rest" ]]; then
  printf '帧序列尚未完成，请使用 RenderGallery <帧目录> --motion 生成。\n' >&2
  exit 65
fi
for ((i=0; i<count; i++)); do
  printf -v image '%s/frame-%04d.png' "$frames" "$i"
  if [[ ! -s "$image" || -L "$image" ]]; then
    printf '预览帧缺失或无效。%s\n' "$image" >&2
    exit 65
  fi
done

scratch=$(mktemp -d "$output/.homoproxy-motion.XXXXXXXX")
mp4="$scratch/HomoProxy-motion.mp4"
gif="$scratch/HomoProxy-motion.gif"
cleanup() {
  rm -f -- "$mp4" "$gif"
  rmdir "$scratch"
}
trap cleanup EXIT

# Restrict the demuxer to these local PNGs. Any leftover frames past the
# manifest's count are excluded from both the movie and GIF palette.
input=(-hide_banner -loglevel error -nostdin -y -xerror -protocol_whitelist file
       -f image2 -framerate "$fps" -start_number 0 -start_number_range 1
       -c:v png -i "$frames/frame-%04d.png")
encoders=$(ffmpeg -hide_banner -encoders 2>/dev/null)
if [[ "$encoders" == *" libx264 "* ]]; then
  codec=(-c:v libx264 -preset medium -crf 16)
elif [[ "$encoders" == *" h264_videotoolbox "* ]]; then
  codec=(-c:v h264_videotoolbox -allow_sw 1 -b:v 7500k)
else
  printf '当前 ffmpeg 缺少 H.264 编码器。\n' >&2
  exit 69
fi
ffmpeg "${input[@]}" -an -frames:v "$count" \
  -vf 'pad=ceil(iw/2)*2:ceil(ih/2)*2,format=yuv420p' \
  "${codec[@]}" -movflags +faststart "$mp4"

# A single palette and ordered dithering keep the static text and controls
# still. Reduce width and colors only if the preceding GIF misses the limit.
limit=$((9 * 1024 * 1024))
while read -r width rate colors dither; do
  graph="trim=end_frame=$count,setpts=PTS-STARTPTS,fps=$rate,scale=$width:-2:flags=lanczos,split[a][b];"
  graph+="[a]palettegen=max_colors=$colors:reserve_transparent=1[pal];"
  graph+="[b][pal]paletteuse=dither=$dither:diff_mode=rectangle[out]"
  ffmpeg "${input[@]}" -an -filter_complex_threads 2 -filter_complex "$graph" \
    -map '[out]' -gifflags +offsetting+transdiff -loop 0 "$gif"
  bytes=$(wc -c < "$gif")
  if (( bytes > 0 && bytes < limit )); then
    break
  fi
done <<'OPTIONS'
820 25 256 bayer:bayer_scale=3
800 25 224 bayer:bayer_scale=4
780 20 192 bayer:bayer_scale=4
750 20 160 bayer:bayer_scale=5
740 20 128 none
740 20 64 none
740 20 32 none
OPTIONS
if (( bytes <= 0 || bytes >= limit )) || [[ ! -s "$mp4" ]]; then
  printf '未能生成小于 9 MiB 的 GIF 和有效的 MP4。\n' >&2
  exit 65
fi

mv -f -- "$mp4" "$output/HomoProxy-motion.mp4"
mv -f -- "$gif" "$output/HomoProxy-motion.gif"
printf '%s/HomoProxy-motion.mp4  %s fps\n' "$output" "$fps"
printf '%s/HomoProxy-motion.gif  %s px  %s fps  %d bytes\n' "$output" "$width" "$rate" "$bytes"
