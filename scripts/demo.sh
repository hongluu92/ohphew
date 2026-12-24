#!/bin/sh
# A safe demo: made-up files in a temp folder, its own storage, nothing of yours is touched.
# scripts/demo.sh          make the folder, build the app, let it watch that folder
# scripts/demo.sh wipe     play a careless agent: delete most of it, damage and rename the rest
# scripts/demo.sh clean    remove the demo
set -e
cd "$(dirname "$0")/.."
D=/private/tmp/agent-undo-demo; F="$D/Family Files"; export AGENT_UNDO_HOME="$D/storage"
# The app closes its storage while it is not using it, so open the demo's own before deleting it.
remove() { chmod u+rwx "$D"/storage/*.noindex 2>/dev/null || true; rm -rf "$D"; }
case "$1" in
wipe)
  cd "$F"; rm -rf Photos "Hoá đơn 2025"; echo "TODO" > "Wedding speech.txt"; mv Recipes Misc; echo "Cleaned up!" > SUMMARY.md; echo "The agent has 'cleaned up' $F";;
clean) pkill -f "Agent Undo.app/Contents/MacOS/agent-undo ui" || true; remove;;
*)
  remove; mkdir -p "$F/Photos/2024 Đà Lạt" "$F/Photos/2025 Beach" "$F/Hoá đơn 2025" "$F/Recipes" "$F/Old backup"
  cd "$F"; for i in $(seq 1 60); do head -c 20000 /dev/urandom > "Photos/2024 Đà Lạt/IMG_$i.jpg"; head -c 20000 /dev/urandom > "Photos/2025 Beach/IMG_$i.jpg"; done
  for m in $(seq 1 12); do echo "Tiền điện tháng $m: $((m * 41000)) đ" > "Hoá đơn 2025/Tháng $m.txt"; done
  for r in "Phở bò" "Bánh mì" "Pancakes"; do echo "$r: mix, cook, eat." > "Recipes/$r.txt"; done
  echo "Dear all, thank you for coming tonight. I have known these two for ten years..." > "Wedding speech.txt"
  cp "Wedding speech.txt" "Wedding speech copy.txt"; cp "Wedding speech.txt" "Old backup/Wedding speech (1).txt"; cp "Hoá đơn 2025/Tháng 1.txt" "Old backup/"; echo "tmp" > "Old backup/untitled.tmp"
  cd - > /dev/null; [ "$1" = files ] && exit
  scripts/make-app.sh; AGENT_UNDO_QUIET=3 "dist/Agent Undo.app/Contents/MacOS/agent-undo" watch "$F" > "$D/setup.log" & P=$!
  until grep -q Protected "$D/setup.log" 2>/dev/null; do sleep 0.2; done; kill $P
  AGENT_UNDO_QUIET=3 "dist/Agent Undo.app/Contents/MacOS/agent-undo" ui > /dev/null 2>&1 &
  echo "Ready. Now run: scripts/demo.sh wipe";;
esac
