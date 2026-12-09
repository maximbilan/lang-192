#!/usr/bin/env bash
set -e
cd "$(dirname "$0")"
mkdir -p target
cc -O3 -mcpu=neoverse-v2 -pthread -std=gnu17 -o target/wordfreq wordfreq.c
