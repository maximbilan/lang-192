#!/usr/bin/env bash
exec "$(dirname "$0")/target/wordfreq" "$1" "$2"
