#!/bin/bash
# The iPhone's player code against a server that refuses, on a Mac: run.sh [MPV.swift to test] [work folder]
# (brew install mpv ffmpeg first). Each group is a process of its own; exit 1 if any fails.
set -euo pipefail
cd "$(dirname "$0")"
MPVSWIFT="${1:-../Aperature/Player/MPV.swift}"; W="${2:-$(mktemp -d)}"; mkdir -p "$W"
P="$(brew --prefix)"; T="$(uname -m)-apple-macosx14.0"
mkdir -p "$W/Libmpv"
printf 'module Libmpv {\n  header "%s/include/mpv/client.h"\n  link "mpv"\n  export *\n}\n' "$P" > "$W/Libmpv/module.modulemap"
xcrun swiftc -target "$T" -parse-as-library -emit-library -static -emit-module -module-name UIKit -emit-module-path "$W/UIKit.swiftmodule" -o "$W/libUIKit.a" UIKit/UIKit.swift
xcrun swiftc -swift-version 5 -target "$T" -D PLAYER_TEST -I "$W" -I "$W/Libmpv" -L "$W" -L "$P/lib" -lUIKit -o "$W/player-list-test" main.swift "$MPVSWIFT" ../Aperature/Player/FastLoad.swift
[ -s "$W/test.mkv" ] || ffmpeg -nostdin -v error -y -f lavfi -i testsrc=s=320x180:r=24:d=150 -f lavfi -i sine=d=150 -c:v mpeg4 -b:v 2M -minrate 2M -maxrate 2M -bufsize 1M -g 24 -c:a aac "$W/test.mkv"
python3 server.py "$W/test.mkv" > "$W/port" & SRV=$!
trap 'kill $SRV' EXIT
until grep -q PORT "$W/port"; do sleep 0.1; done
PORT=$(cut -d' ' -f2 "$W/port")
bad=0; pids=()
for g in list wait give-up mid mid-gone hang; do "$W/player-list-test" "$PORT" $g > "$W/$g.log" 2>&1 & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || bad=1; done
for g in list wait give-up mid mid-gone hang; do echo "== $g"; cat "$W/$g.log"; done
exit $bad
