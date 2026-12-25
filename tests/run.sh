#!/bin/sh
# Builds, then runs the independent test groups side by side. Prints a line per group; full output in $OUT.
cd "$(dirname "$0")/.." && { swift build > "${TMPDIR:-/tmp}/ohphew-build.log" 2>&1 || { grep error: "${TMPDIR:-/tmp}/ohphew-build.log"; exit 1; }; } && cd tests || exit 1
PY=${PYTHON:-python3}; OUT=${OUT:-$(mktemp -d)}; pids=""
for c in ${*:-Changes Metadata Safety Killed Fuzz Automatic Upkeep Guard Alarm Blame OnPurpose Window DiskFull}; do $PY -m unittest test_undo.$c > "$OUT/$c.log" 2>&1 & done; wait
for c in ${*:-Changes Metadata Safety Killed Fuzz Automatic Upkeep Guard Alarm Blame OnPurpose Window DiskFull}; do echo "$c: $(grep -E '^Ran ' "$OUT/$c.log") $(grep -E "^(OK|FAILED)" "$OUT/$c.log")"; done
echo "Logs: $OUT"; ! grep -LE '^OK' "$OUT"/*.log | grep -q .
