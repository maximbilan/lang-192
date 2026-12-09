#!/usr/bin/env bash
D="$(cd "$(dirname "$0")" && pwd)"
exec node --single-threaded-gc "$D/wordfreq.js" "$1" "$2"
