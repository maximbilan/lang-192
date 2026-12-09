#!/usr/bin/env bash
# One fresh Claude Code agent (Opus 5.5) per language, the same SPEC/BRIEF/prompt, in
# parallel. The agents run on this Mac but can only edit text: compilers are blocked
# by the sandbox, and every build/test goes to the dev box through ./remote, as that
# language's own Linux user (private home, own SSH key, can't see the others).
# At the deadline the agents are stopped and each workspace is snapshotted to
# results/agents/<lang>/, then verified on the box with the pristine check.sh/tests.
#
#   tools/arena-remote.sh MINUTES LANG...   (c rust zig go swift java js python python-ft)
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
MIN=${1:?minutes}; shift
ARENA="$HOME/lang192-arena"
RESULTS="$HERE/results/agents"
DEV="ssh -F $HERE/infra/ssh_config dev"
HOST=$("$HERE/infra/aws.sh" ip dev)
mkdir -p "$ARENA/keys" "$RESULTS"
grep "^$HOST " "$HOME/.ssh/lang192_known_hosts" > "$ARENA/keys/known_hosts"
KH="$ARENA/keys/known_hosts"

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
PROMPT="${ARENA_PROMPT:-Read BRIEF.md in this folder and do the task it describes.}"

pids=()
for lang in "$@"; do
  [ -n "$(name "$lang")" ] || { echo "unknown language $lang"; exit 1; }
  ws="$ARENA/$lang"; key="$ARENA/keys/$lang"
  rm -rf "$ws" "$key" "$key.pub"; mkdir -p "$ws"
  ssh-keygen -q -t ed25519 -N "" -C "agent-$lang" -f "$key"
  scp -q -F "$HERE/infra/ssh_config" "$key.pub" "dev:/tmp/agent-$lang.pub"
  $DEV "sudo bash lang192/infra/agent-user.sh $lang /tmp/agent-$lang.pub" || exit 1
  cp "$HERE/task/SPEC.md" "$HERE/task/check.sh" "$ws/"
  cp -c -R "$HERE/task/tests" "$ws/tests"
  cp "$HERE/task/toolchains/$lang.md" "$ws/TOOLCHAINS.md"
  sed -e "s/__LANG__/$(name "$lang")/" -e "s/__MIN__/$MIN/" -e "s/__END__/$END/" "$HERE/task/BRIEF.md" > "$ws/BRIEF.md"
  sed -e "s#__KEY__#$key#" -e "s#__KH__#$KH#" -e "s#__USER__#agent-$lang#" -e "s#__HOST__#$HOST#" \
      "$HERE/tools/remote.tmpl" > "$ws/remote"
  chmod +x "$ws/remote" "$ws/check.sh"
  sed -e "s/__LANG__/$lang/" "$HERE/tools/sandbox-remote.sb" > "$ARENA/$lang.sb"
  (cd "$ws" && shasum -a 256 check.sh tests/*) > "$ARENA/$lang.kit.sha256"
  ( cd "$ws" && exec perl -e 'setpgrp(0,0); exec @ARGV' \
      sandbox-exec -f "$ARENA/$lang.sb" -D WS="$ws" -D ARENA="$ARENA" -D KEY="$key" -D KH="$KH" \
      env -i HOME="$HOME" USER="$USER" LOGNAME="$USER" SHELL=/bin/bash TMPDIR="$TMPDIR" \
        LANG=en_US.UTF-8 TERM=dumb PATH=/usr/bin:/bin:/usr/sbin:/sbin \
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
  $DEV "sudo pkill -KILL -u agent-$lang" 2>/dev/null
  rm -rf "$out"; mkdir -p "$out"
  rsync -a --exclude=/tests --exclude=/remote "$ws/" "$out/src/"
  cp "$ARENA/$lang.jsonl" "$ARENA/$lang.err" "$out/"
  local_kit=$( (cd "$ws" && shasum -a 256 check.sh tests/*) | diff -q - "$ARENA/$lang.kit.sha256" >/dev/null && echo ok || echo CHANGED)
  remote_kit=$($DEV "sudo bash -c 'cd /home/agent-$lang/ws && sha256sum tests/* | diff -q - /root/agent-$lang.tests.sha256 >/dev/null && echo ok || echo CHANGED'")
  # verify: the agent's files + pristine check.sh and tests, in a fresh folder on the box,
  # run as the agent's own unprivileged user (the agent itself is already stopped)
  rsync -a --del -e "ssh -F $HERE/infra/ssh_config" --exclude=check.sh "$out/src/" "dev:/tmp/verify-$lang/"
  $DEV "sudo bash -c 'u=agent-$lang; v=/home/\$u/verify; rm -rf \$v && cp -r /tmp/verify-$lang \$v && cp /home/ubuntu/lang192/task/check.sh \$v/ && rm -rf \$v/tests && cp -r /opt/lang192-kit/tests \$v/tests && chown -R \$u:\$u \$v && sudo -u \$u bash -c \"cd \$v && PATH=/opt/lang192/bin:/usr/bin:/bin timeout 1800 ./check.sh\"'" > "$out/verify.txt" 2>&1
  verdict=$(tail -1 "$out/verify.txt")
  echo "$lang: $stopped at $(date '+%H:%M:%S'); kit local $local_kit, remote $remote_kit; verify: $verdict" | tee "$out/arena.txt"
done
