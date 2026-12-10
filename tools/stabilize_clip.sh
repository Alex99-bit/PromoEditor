#!/bin/zsh
set -euo pipefail

# Estabiliza un clip conservando su orientación original.
# Uso: tools/stabilize_clip.sh entrada.mp4 salida.mp4 [zoom] [smoothing]
#
# Requiere ffmpeg con libvidstab. En este Mac:
#   brew install ffmpeg-full
# y el binario queda en /opt/homebrew/opt/ffmpeg-full/bin/ffmpeg.

if [[ $# -lt 2 ]]; then
  echo "Uso: $0 entrada.mp4 salida.mp4 [zoom] [smoothing]"
  exit 1
fi

INPUT="$1"
OUTPUT="$2"
ZOOM="${3:-3}"
SMOOTHING="${4:-30}"

FFMPEG="${FFMPEG:-/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg}"
FFPROBE="${FFPROBE:-/opt/homebrew/opt/ffmpeg-full/bin/ffprobe}"
[[ -x "$FFMPEG" ]] || FFMPEG="$(command -v ffmpeg)"
[[ -x "$FFPROBE" ]] || FFPROBE="$(command -v ffprobe)"

FILTERS="$("$FFMPEG" -hide_banner -filters 2>/dev/null || true)"
if [[ "$FILTERS" != *vidstabtransform* ]]; then
  echo "ffmpeg no incluye vidstab. Instala ffmpeg-full: brew install ffmpeg-full"
  exit 1
fi

TRF="$(mktemp -t stabilize).trf"
trap 'rm -f "$TRF"' EXIT

ROTATION="$("$FFPROBE" -v error -select_streams v:0 \
  -show_entries stream_side_data=rotation -of default=nw=1 "$INPUT" \
  | awk -F= '/^rotation=/{print $2; exit}')"

echo "Analizando movimiento…"
"$FFMPEG" -hide_banner -loglevel error -y -noautorotate -i "$INPUT" \
  -vf "vidstabdetect=shakiness=8:accuracy=15:stepsize=6:result=$TRF" \
  -f null -

echo "Aplicando estabilización…"
ROTATE_ARGS=()
if [[ -n "$ROTATION" ]]; then
  ROTATE_ARGS=(-metadata:s:v:0 "rotate=$ROTATION")
fi

"$FFMPEG" -hide_banner -loglevel error -y -noautorotate -i "$INPUT" \
  -vf "vidstabtransform=input=$TRF:zoom=$ZOOM:optzoom=0:smoothing=$SMOOTHING:interpol=bicubic" \
  -c:v libx264 -crf 16 -preset medium -pix_fmt yuv420p -r 30 -an \
  "${ROTATE_ARGS[@]}" -movflags +faststart "$OUTPUT"

echo "Listo: $OUTPUT"
