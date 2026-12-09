#!/usr/bin/env bash
set -e
cd "$(dirname "$0")"
export GOTOOLCHAIN=local
export CGO_ENABLED=0
PGO=off
if [ -f default.pgo ]; then PGO=default.pgo; fi
go build -trimpath -pgo=$PGO -o wordfreq main.go
