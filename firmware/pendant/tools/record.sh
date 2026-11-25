#!/usr/bin/env bash
# Flash the mic firmware, record 8 s, and save it as a WAV (default: mic.wav).
#   tools/record.sh [out.wav]
# Speak to the board while the blue LED is on.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-mic.wav}
cargo build --release --bin mic -q
log=$(mktemp)
probe-rs run --chip nRF54LM20A target/thumbv8m.main-none-eabihf/release/mic >"$log" 2>&1 &
pid=$!
until grep -q "rec: done" "$log"; do
  grep -q "rec: 8 s" "$log" && [ -z "${shown:-}" ] && { echo ">>> 録音中（8 秒）: 青 LED が点いている間に話してください"; shown=1; }
  kill -0 $pid 2>/dev/null || { cat "$log"; exit 1; }
  sleep 0.2
done
kill $pid; wait $pid 2>/dev/null || true
grep -E "chunk|pmic" "$log" | sed 's/ (.*//'
tools/dump-audio.sh "$out"
