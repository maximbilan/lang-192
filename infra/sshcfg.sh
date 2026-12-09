#!/usr/bin/env bash
# Writes infra/ssh_config with a Host entry per running lang192 box: ssh -F infra/ssh_config dev
cd "$(dirname "$0")"
{
  for n in "$@"; do
    printf 'Host %s\n  HostName %s\n  User ubuntu\n  IdentityFile ~/.ssh/lang192.pem\n  StrictHostKeyChecking accept-new\n  UserKnownHostsFile ~/.ssh/lang192_known_hosts\n  ServerAliveInterval 30\n' "$n" "$(./aws.sh ip "$n")"
  done
} > ssh_config
cat ssh_config
