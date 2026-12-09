#!/usr/bin/env bash
# On the dev box, as root: agent-user.sh LANG PUBKEY_FILE
# (Re)creates user agent-LANG: private home, the pristine tests (read-only),
# and this public key as its only way in. Users can't see each other's processes.
set -euo pipefail
lang=$1; pub=$2; u=agent-$lang
mount -o remount,hidepid=2 /proc || true
pkill -KILL -u "$u" 2>/dev/null || true
if id "$u" >/dev/null 2>&1; then userdel -r "$u" 2>/dev/null || true; fi
useradd -m -s /bin/bash "$u"
chmod 700 "/home/$u"
install -d -m 700 -o "$u" -g "$u" "/home/$u/.ssh"
install -m 600 -o "$u" -g "$u" "$pub" "/home/$u/.ssh/authorized_keys"
install -d -m 755 -o "$u" -g "$u" "/home/$u/ws"
cp -r /opt/lang192-kit/tests "/home/$u/ws/tests"
chown -R root:root "/home/$u/ws/tests"; chmod -R a+rX,go-w "/home/$u/ws/tests"
(cd "/home/$u/ws" && sha256sum tests/*) > "/root/agent-$lang.tests.sha256"
echo "agent-$lang ready"
