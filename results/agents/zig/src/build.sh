#!/usr/bin/env bash
set -e
cd "$(dirname "$0")"
mkdir -p zig-out
zig build-exe main.zig -O ReleaseFast -mcpu=native -fstrip -femit-bin=zig-out/wordfreq --cache-dir .zig-cache --global-cache-dir .zig-cache 2>&1
