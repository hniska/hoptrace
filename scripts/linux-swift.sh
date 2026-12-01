#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<U
Usage: linux-swift.sh [-H host] [-o outdir] <swift subcommand and args...>
  -H host    SSH host (default: \$HOPTRACE_LINUX_HOST)
  -o outdir  after a successful build, copy the --product binaries here
Examples:
  linux-swift.sh build
  linux-swift.sh test
  linux-swift.sh -o dist build -c release --swift-sdk aarch64-swift-linux-musl --product hoptrace-cli -Xlinker -s
U
  exit 2
}

IMAGE=swift:6.3.3-noble
SDK_URL=https://download.swift.org/swift-6.3.3-release/static-sdk/swift-6.3.3-RELEASE/swift-6.3.3-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz
SDK_SUM=87c3eaf908e67c0e13a84367119e12273cec1d2cd3d81f7d74bb36722d6b607b
SSH=(ssh -T -o BatchMode=yes)

host=${HOPTRACE_LINUX_HOST:-}
outdir=
while getopts "H:o:" opt; do
  case $opt in
    H) host=$OPTARG ;;
    o) outdir=$OPTARG ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[[ -n $host ]] || { echo "error: no host (use -H or HOPTRACE_LINUX_HOST)" >&2; usage; }
[[ $# -gt 0 ]] || usage

pkg=$(cd "$(dirname "${BASH_SOURCE[0]}")/../Packages/HopTraceCore" && pwd)
# One source dir, output dir and .build volume for each checkout (jj workspaces can build at the same time).
ws=$(printf %s "$pkg" | shasum | cut -c1-8)

sdk= products=() prev=
for a in "$@"; do
  [[ $prev == --swift-sdk ]] && sdk=$a
  [[ $prev == --product ]] && products+=("$a")
  prev=$a
done

"${SSH[@]}" -- "$host" "mkdir -p ~/.cache/hoptrace-linux/src-$ws ~/.cache/hoptrace-linux/out-$ws ~/.cache/hoptrace-linux/libc"
rsync -az --delete --exclude .build --exclude .swiftpm \
  -e "${SSH[*]}" "$pkg/" "$host:.cache/hoptrace-linux/src-$ws/"

q() { printf '%q ' "$@"; }

# Raspberry Pi 3/4 are ARMv8.0 (no LSE atomics), but the SDK's aarch64 libc.a
# has mimalloc built with LSE. Link a musl libc.a built for plain ARMv8.0 instead.
libc_mount=
build_volume=hoptrace-linux-build-$ws
if [[ $sdk == aarch64-swift-linux-musl ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")/linux" && pwd)
  sum=$(shasum -a 256 "$here/newdelete.c" "$here/build-libc-armv8.sh" | shasum -a 256 | cut -c1-12)
  libc=.cache/hoptrace-linux/libc/libc-armv8-musl-1.2.5-$sum.a
  rsync -az -e "${SSH[*]}" "$here/" "$host:.cache/hoptrace-linux/libc/src/"
  "${SSH[@]}" -- "$host" bash -s <<BUILD
set -euo pipefail
[ -f ~/$libc ] || {
  [ -f ~/.cache/hoptrace-linux/libc/musl-1.2.5.tar.gz ] ||
    curl -fsSL -o ~/.cache/hoptrace-linux/libc/musl-1.2.5.tar.gz https://musl.libc.org/releases/musl-1.2.5.tar.gz
  docker run --rm --network host -v "\$HOME/.cache/hoptrace-linux/libc:/w" $IMAGE \\
  /w/src/build-libc-armv8.sh /w/musl-1.2.5.tar.gz /w/src/newdelete.c /w/$(basename "$libc").part
  mv ~/$libc.part ~/$libc
}
BUILD
  # SwiftPM does not relink when only the mounted libc.a changes: one .build volume for each archive.
  build_volume=hoptrace-linux-build-$ws-armv8-$sum
  libc_mount="-v \$HOME/$libc:/root/.swiftpm/swift-sdks/swift-6.3.3-RELEASE_static-linux-0.1.0.artifactbundle/swift-6.3.3-RELEASE_static-linux-0.1.0/swift-linux-musl/musl-1.2.5.sdk/aarch64/usr/lib/libc.a:ro"
fi

set +e
"${SSH[@]}" -- "$host" bash -s <<REMOTE
set -euo pipefail
C=\$HOME/.cache/hoptrace-linux
SDK_FILE=\$C/$(basename "$SDK_URL")
rm -rf "\$C"/out-$ws/*
if [ -n $(q "$sdk") ] && [ ! -f "\$SDK_FILE" ]; then
  curl -fsSL -o "\$SDK_FILE.part" $SDK_URL && mv "\$SDK_FILE.part" "\$SDK_FILE"
fi
set +e
docker run --rm --network host \\
  -e HOPTRACE_NETWORK_TESTS=$(q "${HOPTRACE_NETWORK_TESTS:-}") \\
  -v "\$C/src-$ws:/src" -v "\$C:/cache:ro" -v "\$C/out-$ws:/out" \\
  -v $build_volume:/src/.build -v hoptrace-linux-swiftpm:/root/.swiftpm $libc_mount \\
  -w /src $IMAGE bash -c '
    set -uo pipefail
    [ -n "\$HOPTRACE_NETWORK_TESTS" ] || unset HOPTRACE_NETWORK_TESTS
    sdk=\$1; want=\$2; shift 2
    if [ -n "\$sdk" ] && ! swift sdk list | grep -q "static-linux-0.1.0"; then
      swift sdk install "/cache/\$(basename $SDK_URL)" --checksum $SDK_SUM || exit \$?
    fi
    swift "\$@"; rc=\$?
    if [ \$rc -eq 0 ] && [ -n "\$want" ]; then
      bin=\$(swift "\$@" --show-bin-path | tail -1)
      for p in \$want; do cp "\$bin/\$p" /out/ || exit 1; done
    fi
    exit \$rc
  ' _ $(q "$sdk" "${outdir:+${products[*]:-}}" "$@")
REMOTE
rc=$?
set -e

if [[ $rc -eq 0 && -n $outdir && ${#products[@]} -gt 0 ]]; then
  mkdir -p "$outdir"
  for p in "${products[@]}"; do
    scp -q -o BatchMode=yes -- "$host:.cache/hoptrace-linux/out-$ws/$p" "$outdir/"
    echo "$p: $(wc -c <"$outdir/$p") bytes, $(gzip -9 <"$outdir/$p" | wc -c) gzip -9"
  done
fi
echo "swift exit code: $rc" >&2
exit "$rc"
