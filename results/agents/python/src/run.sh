#!/usr/bin/env bash
DIR="$(cd "$(dirname "$0")" && pwd)"
exec python3.15 -S -u "$DIR/wordfreq.py" "$1" "$2"
