#!/usr/bin/env bash
DIR="$(cd "$(dirname "$0")" && pwd)"
export PYTHON_GIL=0
# Keep freed memory mapped (avoid page-fault churn per chunk).
export MIMALLOC_PURGE_DELAY=-1
exec python3.15t -X gil=0 -S "$DIR/wordfreq.py" "$1" "$2"
