#!/usr/bin/env bash
# Runs on the dev box as root. One fresh Claude Code agent (Opus 5.5) per language,
# the same SPEC/BRIEF/prompt, in parallel. Each agent is its own Linux user with a
# private home, so it can't read the other workspaces. At the deadline the agents
# are stopped and each workspace is snapshotted to /var/lang192/results/<lang>/.
#
#   sudo ./arena.sh MINUTES LANG...      (c rust zig go swift java js python python-ft)
# Needs: /opt/lang192-kit (task/ from the repo), /opt/lang192/claude, /root/claude-token
set -uo pipefail
MIN=${1:?minutes}; shift
KIT=/opt/lang192-kit
OUT=/var/lang192
mkdir -p "$OUT/logs" "$OUT/results"
# Agents can see only their own processes (the token is never on a command line others can read).
mount -o remount,hidepid=2 /proc

name() {
  case $1 in
    c) echo "C" ;; rust) echo "Rust" ;; zig) echo "Zig" ;; go) echo "Go" ;;
    swift) echo "Swift" ;; java) echo "Java" ;; js) echo "JavaScript (Node.js)" ;;
    python) echo "Python (the standard CPython build, with the GIL)" ;;
    python-ft) echo "Python (the free-threaded CPython build, without the GIL)" ;;
  esac
}
start=$(date +%s); end=$(( start + MIN * 60 ))
END="$(date -u -d @$end '+%H:%M') UTC"
PROMPT="Read BRIEF.md in this folder and do the task it describes."

pids=()
for lang in "$@"; do
  [ -n "$(name "$lang")" ] || { echo "unknown language $lang"; exit 1; }
  user="agent-$lang"
  id "$user" >/dev/null 2>&1 && userdel -r "$user" 2>/dev/null
  useradd -m -s /bin/bash "$user"; chmod 700 "/home/$user"
  ws="/home/$user/ws"; mkdir -p "$ws"
  cp "$KIT/SPEC.md" "$KIT/check.sh" "$ws/"
  cp -R "$KIT/tests" "$ws/tests"
  cp "$KIT/toolchains/$lang.md" "$ws/TOOLCHAINS.md"
  sed -e "s/__LANG__/$(name "$lang")/" -e "s/__MIN__/$MIN/" -e "s/__END__/$END/" "$KIT/BRIEF.md" > "$ws/BRIEF.md"
  install -m 600 -o "$user" -g "$user" /root/claude-token "/home/$user/.claude-token"
  chown -R "$user:$user" "$ws"
  (cd "$ws" && sha256sum check.sh tests/*) > "$OUT/logs/$lang.kit.sha256"
  setsid sudo -u "$user" -H bash -c "cd '$ws' && exec env -i HOME=/home/$user USER=$user SHELL=/bin/bash \
      PATH=/opt/lang192/bin:/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 TERM=dumb \
      CLAUDE_CODE_OAUTH_TOKEN=\"\$(cat /home/$user/.claude-token)\" DISABLE_AUTOUPDATER=1 \
      /opt/lang192/claude -p '$PROMPT' \
      --model claude-opus-5-5 --output-format stream-json --verbose \
      --permission-mode bypassPermissions --disallowedTools WebSearch WebFetch Agent Task \
      --disable-slash-commands --max-turns 400" \
    >"$OUT/logs/$lang.jsonl" 2>"$OUT/logs/$lang.err" &
  pids+=("$lang:$!")
  echo "$lang: pid $!"
done
echo "arena: $(date -u -d @$start '+%H:%M') -> $END ($MIN min): $*"

while [ "$(date +%s)" -lt "$end" ]; do
  alive=0
  for lp in "${pids[@]}"; do kill -0 "${lp#*:}" 2>/dev/null && alive=1; done
  [ $alive = 0 ] && break
  sleep 10
done

for lp in "${pids[@]}"; do
  lang=${lp%%:*}; pid=${lp#*:}; user="agent-$lang"; ws="/home/$user/ws"; res="$OUT/results/$lang"
  if kill -0 "$pid" 2>/dev/null; then
    pkill -TERM -u "$user"; sleep 3; pkill -KILL -u "$user"
    stopped="stopped at the deadline"
  else
    pkill -KILL -u "$user"
    stopped="finished by itself"
  fi
  rm -rf "$res"; mkdir -p "$res"
  rsync -a --exclude tests --exclude target --exclude .build --exclude zig-out --exclude .zig-cache \
        --exclude __pycache__ --exclude node_modules "$ws/" "$res/src/"
  cp "$OUT/logs/$lang.jsonl" "$OUT/logs/$lang.err" "$res/"
  (cd "$ws" && sha256sum check.sh tests/*) | diff -q - "$OUT/logs/$lang.kit.sha256" >/dev/null \
    && kit="kit untouched" || kit="KIT CHANGED"
  echo "$lang: $stopped at $(date -u '+%H:%M:%S') UTC, $kit" | tee "$res/arena.txt"
done
