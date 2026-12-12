#!/bin/sh
set -eu
PREFIX="${PREFIX:-$HOME/.termux}"

mkdir -p "$PREFIX/bin"

if [ -f zig-out/bin/sleepycat ]; then
    cp zig-out/bin/sleepycat "$PREFIX/bin/sleepycat"
elif [ -n "${SLEEPYCAT_URL:-}" ]; then
    tmp="$(mktemp -d)"
    curl -fsSL "$SLEEPYCAT_URL" -o "$tmp/sleepycat.tar.gz"
    tar -xzf "$tmp/sleepycat.tar.gz" -C "$tmp"
    found="$(find "$tmp" -name sleepycat -type f | head -n 1)"
    cp "$found" "$PREFIX/bin/sleepycat"
    rm -rf "$tmp"
else
    echo "no binary: build first (zig build -Dtarget=aarch64-linux-musl) or set SLEEPYCAT_URL" >&2
    exit 1
fi

chmod +x "$PREFIX/bin/sleepycat"
"$PREFIX/bin/sleepycat" eval "1+1"
echo "installed: $PREFIX/bin/sleepycat"
