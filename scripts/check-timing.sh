#!/bin/sh
# Optional integration check with generated tracks only. Neither calls nor network services are required.
set -eu
cd "$(dirname "$0")/.."
bin="$PWD/dist/Telemio.app/Contents/MacOS/Telemio"
test -x "$bin" || { echo "Run ./scripts/build.sh first." >&2; exit 1; }
command -v ffmpeg >/dev/null || { echo "Timing fixtures require ffmpeg." >&2; exit 1; }
mkdir -p .build
work="$(mktemp -d "$PWD/.build/timing.XXXXXX")"
trap 'rm -rf "$work"' EXIT
check_timing() {
    ffmpeg -nostdin -hide_banner -loglevel error \
        -itsoffset "$1" -f lavfi -i "color=c=black:size=128x72:rate=10:duration=1" \
        -itsoffset "$2" -f lavfi -i "sine=frequency=200:sample_rate=16000:duration=1" \
        -map 0:v -map 1:a -c:v mjpeg -fps_mode passthrough -c:a pcm_s16le "$work/$3.mov"
    report="$("$bin" --probe-timing "$work/$3.mov")"
    echo "$3  $report"
    printf '%s\n' "$report" | awk -v v="$1" -v a="$2" '
        { for(i=1; i<=NF; i++) { split($i,f,"="); values[f[1]]=f[2] } }
        END {
            d=values["firstVideo"]-v
            e=values["firstAudioWindowEnd"]-a-0.1
            hz=values["meanHz"]+0
            if (!("firstVideo" in values) || d>0.001 || d< -0.001 || e>0.001 || e< -0.001 ||
                hz<198 || hz>202 || values["pitchedWindows"]<9) exit 1
        }'
}
check_timing 0 0 aligned
check_timing 0 0.5 late-audio
check_timing 0.5 0 late-video

# Most meeting exports carry compressed audio. The encoder can pad the ends,
# so require a stable pitch and enough decoded windows, not exact packet counts.
ffmpeg -nostdin -hide_banner -loglevel error \
    -f lavfi -i "color=c=black:size=128x72:rate=10:duration=2" \
    -f lavfi -i "sine=frequency=200:sample_rate=48000:duration=2" \
    -map 0:v -map 1:a -c:v mpeg4 -c:a aac "$work/meeting.mp4"
report="$("$bin" --probe-timing "$work/meeting.mp4")"
echo "aac  $report"
printf '%s\n' "$report" | awk '
    { for(i=1; i<=NF; i++) { split($i,f,"="); values[f[1]]=f[2] } }
    END { hz=values["meanHz"]+0
          if (hz<198 || hz>202 || values["pitchedWindows"]+0 < 18) exit 1 }'
