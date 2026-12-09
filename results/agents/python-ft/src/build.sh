#!/usr/bin/env bash
# Nothing to compile; just make sure the interpreter is there.
cd "$(dirname "$0")"
command -v python3.15t >/dev/null || { echo "python3.15t not found" >&2; exit 1; }
exit 0
