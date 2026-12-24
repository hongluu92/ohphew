#!/bin/sh
# Makes docs/demo.mp4 and docs/demo.gif: photographs the real app with made-up files, then draws the scenes. Needs ffmpeg.
# The app's window appears for some seconds; leave it alone meanwhile.
set -e
cd "$(dirname "$0")/.."; swift build > /dev/null
T=$(mktemp -d); F="$T/Family Files"; export OHPHEW_HOME="$T/store"
trap 'chmod u+rwx "$T"/store/*.noindex 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$F/Photos/2024 Mountains" "$F/Photos/2025 Beach" "$F/Invoices 2025" "$F/Recipes"
for i in $(seq 1 60); do echo "a$i" > "$F/Photos/2024 Mountains/IMG_$i.jpg"; echo "b$i" > "$F/Photos/2025 Beach/IMG_$i.jpg"; done
for m in $(seq 1 12); do echo "$m" > "$F/Invoices 2025/Month $m.pdf"; done
for r in Pho Pancakes Bread; do echo "$r" > "$F/Recipes/$r.txt"; done
echo "Dear all" > "$F/Wedding speech.txt"
cat > "$T/wipe.sh" <<W
cd "$F"; rm -rf Photos "Invoices 2025"; echo TODO > "Wedding speech.txt"; mv Recipes Misc; echo "Cleaned up!" > SUMMARY.md
W
OHPHEW_QUIET=3 OHPHEW_REHEARSE="protect:$F;wait;wait;run:sh $T/wipe.sh;alarm:$T/alarm.png;wait;wait;everything;wait;wait;wait;wait;front;wait;shot:$T/after.png" .build/debug/ohphew ui > /dev/null
swift scripts/make-video.swift "$T" "$T/frames"
ffmpeg -loglevel error -y -framerate 30 -i "$T/frames/%04d.png" -c:v libx264 -crf 18 -preset slow -pix_fmt yuv420p -movflags +faststart docs/demo.mp4
ffmpeg -loglevel error -y -framerate 30 -i "$T/frames/%04d.png" -vf "fps=12,scale=800:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=128:stats_mode=diff[p];[b][p]paletteuse=dither=none:diff_mode=rectangle" docs/demo.gif
ls -lh docs/demo.*
