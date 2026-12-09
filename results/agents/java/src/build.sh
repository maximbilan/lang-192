#!/usr/bin/env bash
set -e
cd "$(dirname "$0")"
rm -rf out
mkdir -p out
javac -O -d out src/WordFreq.java 2>/dev/null || javac -d out src/WordFreq.java
