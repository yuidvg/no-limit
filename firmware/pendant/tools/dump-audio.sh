#!/usr/bin/env bash
# Pull the recording left in RAM by `cargo run --release --bin mic` and save it as a WAV.
#   tools/dump-audio.sh [out.wav]
# Run after the firmware logged "rec: done" (the core keeps running after probe-rs exits).
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-mic.wav}
elf=target/thumbv8m.main-none-eabihf/release/mic
nm_tool=$(command -v llvm-nm || find "$(rustc --print sysroot)" -name llvm-nm | head -1)
sym() { "$nm_tool" "$elf" | awk -v s="$1" '$3==s {print "0x"$1}'; }
audio=$(sym AUDIO); done=$(sym AUDIO_DONE)
tmp=$(mktemp -d)
probe-rs read --chip nRF54LM20A --output "$tmp/done.bin" --format binary b32 "$done" 2 >/dev/null
read -r magic samples < <(python3 -c 'import struct,sys; m,n=struct.unpack("<4sI",open(sys.argv[1],"rb").read()); print(m.decode("latin1"), n)' "$tmp/done.bin")
[ "$magic" = DONE ] || { echo "recording not finished (AUDIO_DONE=$magic)" >&2; exit 1; }
probe-rs read --chip nRF54LM20A --output "$tmp/audio.bin" --format binary b8 "$audio" $((samples * 2)) >/dev/null
python3 - "$tmp/audio.bin" "$out" <<'PY'
import sys, wave
pcm = open(sys.argv[1], "rb").read()
with wave.open(sys.argv[2], "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(pcm)
print(f"{sys.argv[2]}: {len(pcm)//2} samples, {len(pcm)/32000:.2f} s")
PY
rm -rf "$tmp"
