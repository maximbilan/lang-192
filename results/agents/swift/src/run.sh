#!/usr/bin/env bash
exec "$(dirname "$0")/.build/wordfreq" "$1" "$2"
