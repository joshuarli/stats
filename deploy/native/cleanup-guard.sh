#!/bin/sh
# Refuse to remove a recovery directory while a live VM or its configuration still references it.
set -eu

usage() {
  echo "usage: deploy/native/cleanup-guard.sh DIR [CONFIG]" >&2
  exit 2
}

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
directory=$1
config=${2:-/etc/conf.d/stats-recovery-vm}
proc=${GUARD_PROC_ROOT:-/proc}
test -d "$directory" || { echo "cleanup-guard: not a directory: $directory" >&2; exit 2; }
target=$(cd "$directory" && pwd -P)

refuse() {
  echo "cleanup-guard: refusing to remove $target: $*" >&2
  exit 1
}

if [ -r "$config" ]; then
  configured=$(sed -n 's/^[[:space:]]*recovery_dir=//p' "$config" | head -1 | tr -d "\"'")
  case "$configured" in
    "" ) ;;
    "$target"|"$target"/*) refuse "recovery_dir in $config points there" ;;
  esac
fi

if command -v lsof >/dev/null 2>&1; then
  open=$(lsof +D "$target" 2>/dev/null | sed -n '2p')
  [ -z "$open" ] || refuse "open files found by lsof"
fi

if [ -d "$proc" ]; then
  pids=$(pgrep -x qemu-system-x86_64 2>/dev/null || true)
  for pid in $pids; do
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    cwd=$(readlink "$proc/$pid/cwd" 2>/dev/null || true)
    case "$cwd" in
      "$target"|"$target"/*) refuse "qemu pid $pid has its cwd there" ;;
    esac
    if [ -r "$proc/$pid/cmdline" ] && tr '\000' '\n' < "$proc/$pid/cmdline" | grep -Fq -- "$target"; then
      refuse "qemu pid $pid references a file there"
    fi
  done
fi

echo "cleanup-guard: $target is not referenced by a live VM"
