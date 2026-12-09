#!/usr/bin/env bash
# After batch 1 (C, Go, Python) ends, the other six agents together.
cd "$(dirname "$0")/.."
while kill -0 50257 2>/dev/null; do sleep 10; done
tools/arena-remote.sh 45 rust java js zig swift python-ft
