#!/usr/bin/env bash
# Builds the static Linux agents on $HOPTRACE_LINUX_HOST and writes
# build/agents/hoptrace-agent-linux-<cpu>.gz and .sha256 (hash of the unpacked binary).
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out=$root/build/agents
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$out"
for cpu in x86_64 aarch64; do
  "$root/scripts/linux-swift.sh" -o "$tmp/$cpu" build -c release --swift-sdk "$cpu-swift-linux-musl" \
    --product hoptrace-agent -Xlinker -s
  name=hoptrace-agent-linux-$cpu
  gzip -9 -n -c "$tmp/$cpu/hoptrace-agent" > "$out/$name.gz"
  shasum -a 256 "$tmp/$cpu/hoptrace-agent" | cut -d' ' -f1 > "$out/$name.sha256"
  echo "$name.gz: $(wc -c < "$out/$name.gz") bytes"
done
