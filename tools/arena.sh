#!/usr/bin/env bash
# One fresh Claude Code agent (Opus 5.5) per language, the same SPEC/BRIEF/prompt,
# in parallel, each in a sandbox that can write only its own folder and can't read
# ~/Developer or the other workspaces. At the deadline the agents are stopped and
# each workspace is snapshotted to results/agents/<lang>/.
#
#   tools/arena.sh MINUTES LANG...        (langs: c rust zig go swift java js python python-ft)
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
MIN=${1:?minutes}; shift
ARENA="$HOME/lang192-arena"
RESULTS="$HERE/results/agents"
mkdir -p "$ARENA" "$RESULTS"
source "$HERE/tools/env-mac.sh"

name() {
  case $1 in
    c) echo "C" ;; rust) echo "Rust" ;; zig) echo "Zig" ;; go) echo "Go" ;;
    swift) echo "Swift" ;; java) echo "Java" ;; js) echo "JavaScript (Node.js)" ;;
    python) echo "Python (the standard CPython build, with the GIL)" ;;
    python-ft) echo "Python (the free-threaded CPython build, without the GIL)" ;;
  esac
}
start=$(date +%s); end=$(( start + MIN * 60 ))
END=$(date -r $end '+%H:%M')
PROMPT="Read BRIEF.md in this folder and do the task it describes."

pids=()
for lang in "$@"; do
  [ -n "$(name "$lang")" ] || { echo "unknown language $lang"; exit 1; }
  ws="$ARENA/$lang"; rm -rf "$ws"; mkdir -p "$ws"
  cp "$HERE/task/SPEC.md" "$HERE/task/check.sh" "$ws/"
  cp -c -R "$HERE/task/tests" "$ws/tests"
  cp "$HERE/task/toolchains/$lang.md" "$ws/TOOLCHAINS.md"
  sed -e "s/__LANG__/$(name "$lang")/" -e "s/__MIN__/$MIN/" -e "s/__END__/$END/" "$HERE/task/BRIEF.md" > "$ws/BRIEF.md"
  sed -e "s/__LANG__/$lang/" "$HERE/tools/sandbox.sb" > "$ARENA/$lang.sb"
  (cd "$ws" && shasum -a 256 check.sh tests/*) > "$ARENA/$lang.kit.sha256"
  ( cd "$ws" && exec perl -e 'setpgrp(0,0); exec @ARGV' \
      sandbox-exec -f "$ARENA/$lang.sb" -D WS="$ws" -D ARENA="$ARENA" \
      env -u ANTHROPIC_API_KEY CARGO_HOME="$ws/.cargo" GOPATH="$ws/.gopath" GOCACHE="$ws/.gocache" \
      "$HOME/.local/bin/claude" -p "$PROMPT" \
      --model claude-opus-5-5 --output-format stream-json --verbose \
      --permission-mode bypassPermissions --disallowedTools WebSearch WebFetch Agent Task \
      --disable-slash-commands --max-turns 400 \
  ) >"$ARENA/$lang.jsonl" 2>"$ARENA/$lang.err" &
  pids+=("$lang:$!")
  echo "$lang: pid $!"
done
echo "arena: $(date -r $start '+%H:%M') -> $END ($MIN min): $*"

while [ "$(date +%s)" -lt "$end" ]; do
  alive=0
  for lp in "${pids[@]}"; do kill -0 "${lp#*:}" 2>/dev/null && alive=1; done
  [ $alive = 0 ] && break
  sleep 10
done

for lp in "${pids[@]}"; do
  lang=${lp%%:*}; pid=${lp#*:}; ws="$ARENA/$lang"; out="$RESULTS/$lang"
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM -- "-$pid" 2>/dev/null; sleep 2; kill -KILL -- "-$pid" 2>/dev/null
    stopped="stopped at the deadline"
  else
    stopped="finished by itself"
  fi
  rm -rf "$out"; mkdir -p "$out"
  rsync -a --exclude tests --exclude .cargo --exclude .gopath --exclude .gocache \
        --exclude target --exclude .build --exclude zig-out --exclude .zig-cache \
        --exclude __pycache__ --exclude node_modules "$ws/" "$out/src/"
  cp "$ARENA/$lang.jsonl" "$ARENA/$lang.err" "$out/"
  (cd "$ws" && shasum -a 256 check.sh tests/*) | diff -q - "$ARENA/$lang.kit.sha256" >/dev/null \
    && kit="kit untouched" || kit="KIT CHANGED"
  echo "$lang: $stopped at $(date '+%H:%M:%S'), $kit" | tee "$out/arena.txt"
done
