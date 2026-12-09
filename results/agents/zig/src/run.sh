#!/usr/bin/env bash
exec "$(dirname "$0")/zig-out/wordfreq" "$1" "$2"
