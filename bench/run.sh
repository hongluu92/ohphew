#!/bin/sh
# Repeats the measurements on a throwaway disk image. ./bench/run.sh [COUNT]; 100000 files need about 1.2 GB for a minute or two.
set -e
cd "$(dirname "$0")"; N=${1:-10000}; T=$(mktemp -d); V="$T/vol"
trap 'hdiutil detach -quiet -force "$V" 2>/dev/null; rm -rf "$T"' EXIT
clang -O2 -Wno-everything -framework CoreServices mech.c -o "$T/mech"
hdiutil create -quiet -size 3g -type SPARSE -fs APFS -volname AUBench "$T/d.sparseimage"
hdiutil attach -quiet -nobrowse -mountpoint "$V" "$T/d.sparseimage"
python3 make_tree.py "$V/t" "$N"
"$T/mech" snapshot "$V"; "$T/mech" dir "$V/t" "$V/c1"; "$T/mech" dir "$V/t" "$V/c2"; "$T/mech" walk "$V/t" "$V/c3"; "$T/mech" stat "$V/t"
"$T/mech" events "$(cd "$V" && pwd -P)" "rm -rf '$V/c1'"
mkdir "$V/tool"; python3 tool.py ../.build/release/agent-undo "$V/tool" "$N"
