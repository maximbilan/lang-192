#!/usr/bin/env bash
set -e
cd "$(dirname "$0")"
mkdir -p .build
FLAGS="-Ounchecked -wmo -swift-version 5 -enforce-exclusivity=unchecked"
if ! swiftc $FLAGS -static-stdlib main.swift -o .build/wordfreq 2>/dev/null; then
  swiftc $FLAGS main.swift -o .build/wordfreq
fi
