#!/usr/bin/env bash
D="$(cd "$(dirname "$0")" && pwd)"
exec java -XX:+UnlockExperimentalVMOptions -XX:+UseEpsilonGC -Xms8g -Xmx190g -XX:+UseTransparentHugePages -XX:-UsePerfData -Xss8m -cp "$D/out" WordFreq "$1" "$2"
