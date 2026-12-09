#!/usr/bin/env bash
set -e
cd "$(dirname "$0")"
RUSTFLAGS="-C target-cpu=native" cargo build --release --quiet
