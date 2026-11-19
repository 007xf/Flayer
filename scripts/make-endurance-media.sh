#!/bin/bash
# A single 600-second file prevents mpv loop-file counters resetting every 10s.
set -euo pipefail
cd "$(dirname "$0")/.."
FFMPEG="${FLAYER_FFMPEG:-$(command -v ffmpeg)}"
MEDIA_DIR="${1:-.build/regression-media}"
./scripts/make-regression-media.sh --full --output "$MEDIA_DIR"
SHORT="$MEDIA_DIR/11 4K60 HEVC10字体ASS.mkv"
LONG="$MEDIA_DIR/12 4K60 HEVC10字体ASS十分钟.mkv"
if [ ! -e "$SHORT" ]; then
  "$FFMPEG" -nostdin -v error -i "$MEDIA_DIR/09 4K60 HEVC10bit.mkv" -i "$MEDIA_DIR/06 嵌入字体与ASS.mkv" -map 0:v -map 1:s -map 1:t -c copy -t 10 "$SHORT"
fi
if [ ! -e "$LONG" ]; then
  "$FFMPEG" -nostdin -v error -stream_loop 59 -i "$SHORT" -map 0 -c copy -t 600 "$LONG"
fi
