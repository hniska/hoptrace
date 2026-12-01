#!/usr/bin/env bash
# Runs in the swift container. Builds musl libc.a for ARMv8.0 (no LSE atomics).
# Usage: build-libc-armv8.sh <musl-1.2.5.tar.gz> <newdelete.c> <output libc.a>
set -euo pipefail
tarball=$1 shim=$2 out=$3
MUSL_SUM=a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4
command -v make >/dev/null || { apt-get update -qq && apt-get install -y -qq make >/dev/null; }
w=$(mktemp -d)
cd "$w"
echo "$MUSL_SUM  $tarball" | sha256sum -c -
tar xzf "$tarball"
cc="clang --target=aarch64-linux-musl -march=armv8-a"
(cd musl-1.2.5 &&
  ./configure --target=aarch64-linux-musl --disable-shared \
    CC="$cc" AR=llvm-ar RANLIB=llvm-ranlib >/dev/null &&
  make -j"$(nproc)" lib/libc.a >/dev/null)
$cc -O2 -c "$shim" -o newdelete.o
cp musl-1.2.5/lib/libc.a libc.a
llvm-ar r libc.a newdelete.o
llvm-ranlib libc.a
n=$(llvm-objdump -d libc.a | grep -cE '\s(ldadd|ldclr|ldset|ldeor|swp|cas)(a|l|al)?[bh]?\s' || true)
[ "$n" -eq 0 ] || { echo "error: $n LSE instructions in libc.a" >&2; exit 1; }
cp libc.a "$out"
