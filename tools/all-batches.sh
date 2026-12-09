#!/usr/bin/env bash
# Three batches of three agents, 45 minutes each (remote-only: all builds/tests on the dev box).
cd "$(dirname "$0")/.."
tools/arena-remote.sh 45 c go python
tools/arena-remote.sh 45 rust java js
tools/arena-remote.sh 45 zig swift python-ft
