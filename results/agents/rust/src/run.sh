#!/usr/bin/env bash
exec "$(dirname "$0")/target/release/wordfreq" "$1" "$2"
