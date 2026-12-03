#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
  echo 'usage: guest-ssh.sh <command>' >&2
  exit 2
fi

lisa=${NATIVE_DEPLOY_HOST:-josh@lisa}

quote() {
  remaining=$1
  printf "'" || return
  while [ "${remaining#*\'}" != "$remaining" ]; do
    printf '%s%s' "${remaining%%\'*}" "'\\''" || return
    remaining=${remaining#*\'}
  done
  printf "%s'" "$remaining"
}

quoted_key="\"\$HOME/.local/share/stats-live-recovery/20261118/live-forward\""
quoted_known_hosts="\"\$HOME/.local/share/stats-live-recovery/20261118/known_hosts\""
if [ -n "${NATIVE_GUEST_KEY:-}" ]; then
  quoted_key=$(quote "$NATIVE_GUEST_KEY")
fi
if [ -n "${NATIVE_GUEST_KNOWN_HOSTS:-}" ]; then
  quoted_known_hosts=$(quote "$NATIVE_GUEST_KNOWN_HOSTS")
fi
quoted_command=$(quote "$1")
exec timeout "${NATIVE_GUEST_TIMEOUT:-120}" ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$lisa" \
  "exec ssh -o BatchMode=yes -o ConnectTimeout=15 -J threadripper -i $quoted_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o HostKeyAlias=stats-native-rehearsal -o UserKnownHostsFile=$quoted_known_hosts -p 49177 root@127.0.0.1 $quoted_command"
