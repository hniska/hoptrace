#!/usr/bin/env bash
# Builds the simulated Go agent for this Mac (darwin/arm64). The Swift tests use it.
# Usage: scripts/build-agent-sim.sh <output path>
set -euo pipefail
if [ $# -ne 1 ]; then
  echo "usage: $0 <output path>" >&2
  exit 2
fi
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
cd "$root/agent-windows"
CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 mise exec go@1.26.6 -- go build -trimpath -o "$out" .
echo "built $out"
