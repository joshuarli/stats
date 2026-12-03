#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
  echo 'usage: guest-ssh.sh <command>' >&2
  exit 2
fi
if [ -n "${IAC_ROOT:-}" ]; then
  iac=$IAC_ROOT/bin/iac
else
  iac=$(command -v iac) || iac=
fi
[ -n "$iac" ] && [ -x "$iac" ] || { echo 'Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH.' >&2; exit 1; }
exec timeout "${NATIVE_GUEST_TIMEOUT:-120}" "$iac" stats-guest --guest-command="$1"
