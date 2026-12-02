#!/usr/bin/env bash
# Builds the Windows agents (Go) and writes
# build/agents/hoptrace-agent-windows-<cpu>.gz and .sha256 (hash of the unpacked .exe).
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out=$root/build/agents
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$out"
cd "$root/agent-windows"
for pair in amd64:x86_64 arm64:aarch64; do
  goarch=${pair%%:*}
  cpu=${pair##*:}
  name=hoptrace-agent-windows-$cpu
  CGO_ENABLED=0 GOOS=windows GOARCH=$goarch mise exec go@1.26.6 -- \
    go build -trimpath -ldflags "-s -w" -o "$tmp/$name.exe" .
  gzip -9 -n -c "$tmp/$name.exe" > "$out/$name.gz"
  shasum -a 256 "$tmp/$name.exe" | cut -d' ' -f1 > "$out/$name.sha256"
  echo "$name.gz: $(wc -c < "$out/$name.gz") bytes (exe: $(wc -c < "$tmp/$name.exe") bytes)"
done
